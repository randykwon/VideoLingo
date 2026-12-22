import AVKit
import Metal
import SwiftUI
import Synchronization
import VideoLingoCore

@MainActor @Observable final class DeskMedia {
    private(set) var busy = false
    var progress = 0.0
    var status = ""
    var result: URL?
    var rendered: VideoEditProject?
    var renderPlan: AIEditPlan?
    var renderRipple = false
    func hasRender(_ project: VideoEditProject, plan: AIEditPlan?, ripple: Bool) -> Bool {
        result != nil && renderPlan == plan && (plan == nil || renderRipple == ripple)
            && rendered?.matchesPreview(project) == true
    }
    var monitorWindow: NSWindow?
    var resultWindow: NSWindow?
    var task: Task<Void, Never>?
    var worker: VideoEditExporter?
    var generation = UUID()
    var ownsDirectory: URL?
    var monitorPlayer: AVPlayer?
    var changesTask: Task<Void, Never>?
    var plans: [AIEditPlan] = []
    var source: VideoEditProject?
    var autoProxy = UserDefaults.standard.bool(forKey: "desk.autoProxy") {
        didSet { UserDefaults.standard.set(autoProxy, forKey: "desk.autoProxy") }
    }
    var quality = UserDefaults.standard.integer(forKey: "desk.quality") {
        didSet { UserDefaults.standard.set(quality, forKey: "desk.quality") }
    }
    var attempted: Set<UUID> = []
    func requestProxy(_ e: VideoEditorModel) {
        guard autoProxy, !e.isExporting, e.proxyProgressByAssetID.isEmpty else { return }
        guard
            let a = e.project.mediaBin.first(where: {
                !$0.isImage && max($0.width, $0.height) > 1920 && $0.proxyPath == nil && !attempted.contains($0.id)
            })
        else { return }
        attempted.insert(a.id)
        if !e.project.useProxiesForPreview { e.toggleProxyPreviewMode(true) }
        e.generateProxyForAsset(id: a.id)
    }
    func tune(_ item: AVPlayerItem?) {
        item?.preferredMaximumResolution = quality == 0 ? .zero : CGSize(width: quality * 16 / 9, height: quality)
    }
    func monitor(_ e: VideoEditorModel) {
        if e.isUsingMPVEngine {
            status = "MPV 원본은 렌더 미리보기를 사용하세요."
            e.statusMessage = status
            return
        }
        monitorWindow?.close()
        let w = window("외부 모니터", controls: false, player: e.player)
        monitorWindow = w
        if let screen = NSScreen.screens.first(where: { $0 != NSApp.mainWindow?.screen }) {
            w.setFrame(screen.visibleFrame, display: true)
        }
        w.makeKeyAndOrderFront(nil)
    }
    private func window(_ title: String, controls: Bool, player: AVPlayer) -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 540),
            styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = controls ? .floating : .none
        w.contentView = v
        w.title = title
        w.center()
        return w
    }
    var changeWindows: [Range<Double>] {
        guard let plan = renderPlan, let rendered else { return [] }
        let conform = AIEditConform(plan, project: rendered)
        var ranges: [Range<Double>] = []
        let intervals = plan.deskIntervals.flatMap { a, b, _ in [a, b] }.sorted()
        for time in intervals {
            let t = conform.outputTime(for: time)
            let a = max(0, t - 1.2)
            let b = min(conform.duration, t + 1.2)
            guard a < b else { continue }
            if let prior = ranges.last, prior.upperBound >= a {
                ranges[ranges.count - 1] = prior.lowerBound..<max(b, prior.upperBound)
            } else {
                ranges.append(a..<b)
            }
        }
        return ranges
    }
    func openResult(changesOnly: Bool = false) {
        changesTask?.cancel()
        guard let result else { return }
        monitorPlayer?.pause()
        resultWindow?.close()
        let p = AVPlayer(url: result)
        monitorPlayer = p
        let w = window("렌더 미리보기 · 720p", controls: true, player: p)
        resultWindow = w
        w.delegate = closeHandler
        closeHandler.player = p
        w.makeKeyAndOrderFront(nil)
        let ranges = changeWindows
        if changesOnly && !ranges.isEmpty {
            changesTask = Task { @MainActor [weak p, weak w] in
                guard let p else { return }
                for r in ranges {
                    guard !Task.isCancelled, w?.isVisible == true else { return }
                    let ready = await p.seek(
                        to: CMTime(seconds: r.lowerBound, preferredTimescale: 600), toleranceBefore: .zero,
                        toleranceAfter: .zero)
                    guard ready, !Task.isCancelled, w?.isVisible == true else { return }
                    p.play()
                    while p.currentTime().seconds < r.upperBound - 0.06 {
                        try? await Task.sleep(for: .milliseconds(45))
                        guard !Task.isCancelled, w?.isVisible == true, p.status != .failed,
                            p.timeControlStatus != .paused
                        else { return }
                    }
                }
                p.pause()
            }
        } else {
            p.play()
        }
    }
    private let closeHandler = WindowPause()
    func stop() {
        generation = UUID()
        task?.cancel()
        if let worker { Task { await worker.cancel() } }
        task = nil
        worker = nil
        busy = false
        status = "렌더 취소됨"
    }
    func clear() {
        changesTask?.cancel()
        changesTask = nil
        stop()
        monitorPlayer?.pause()
        monitorPlayer = nil
        resultWindow?.close()
        resultWindow = nil
        if let ownsDirectory { try? FileManager.default.removeItem(at: ownsDirectory) }
        ownsDirectory = nil
        rendered = nil
        renderPlan = nil
        result = nil
        status = ""
    }
    func reset() {
        clear()
        monitorWindow?.close()
        monitorWindow = nil
        plans = []
        source = nil
        attempted = []
    }
    func render(_ snapshot: VideoEditProject, plan: AIEditPlan? = nil, ripple: Bool = false) {
        if hasRender(snapshot, plan: plan, ripple: ripple) {
            openResult()
            return
        }
        guard !busy, !snapshot.clips.isEmpty else { return }
        clear()
        let dir = FileManager.default.temporaryDirectory.appending(path: "desk-" + UUID().uuidString)
        let token = generation
        let exporter = VideoEditExporter()
        worker = exporter
        busy = true
        progress = 0
        status = "미리보기 준비 중…"
        task = Task(priority: .utility) { [weak self] in
            var keep = false
            defer {
                if !keep { try? FileManager.default.removeItem(at: dir) }
                if self?.generation == token {
                    self?.busy = false
                    self?.worker = nil
                    self?.task = nil
                }
            }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                var draft = snapshot
                if let plan {
                    let edited = AIEditPlanExecutor.apply(plan, to: snapshot, rippleSubtitles: ripple)
                    guard edited.appliedCount > 0 else { throw VideoLingoError.invalidPayload }
                    draft = edited.project
                }
                draft.resolutionPreset = .p720
                draft.exportOptions.mode = .burnInMP4
                draft.exportOptions.codec = .h264
                draft.exportOptions.alsoSaveSRTSidecar = false
                draft.exportOptions.broadcast = .init()
                try Task.checkCancellation()
                let url = try await exporter.export(project: draft, to: dir.appending(path: "preview.mp4")) {
                    [weak self] p, s in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.busy else { return }
                        self.progress = p
                        self.status = s
                    }
                }
                guard let self, self.generation == token, !Task.isCancelled else { return }
                keep = true
                self.ownsDirectory = dir
                self.rendered = snapshot
                self.renderPlan = plan
                self.renderRipple = ripple
                self.result = url
                self.status = "미리보기 준비 완료"
            } catch { if self?.generation == token { self?.status = error.localizedDescription } }
        }
    }
}
@MainActor private final class WindowPause: NSObject, NSWindowDelegate {
    weak var player: AVPlayer?
    func windowWillClose(_ notification: Notification) { player?.pause() }
}

struct DeskPerformance: View {
    let editor: VideoEditorModel
    var body: some View {
        @Bindable var media = editor.deskMedia
        VStack(alignment: .leading, spacing: 12) {
            Text("재생 성능과 작업").font(.headline)
            Text(DeskGPU.device.map { "Metal · " + $0.name } ?? "Core Image 자동 처리").font(.caption)
            Button("편집 기록…") { editor.isShowingEditHistory = true }
            Picker("편집 미리보기 해상도 상한", selection: $media.quality) {
                Text("자동").tag(0)
                Text("1080p").tag(1080)
                Text("720p").tag(720)
                Text("540p").tag(540)
            }.onChange(of: media.quality) {
                if editor.player.currentItem?.videoComposition != nil {
                    editor.rebuildPreviewComposition(resumeAt: editor.currentTime, autoPlay: editor.isPlaying)
                } else {
                    media.tune(editor.player.currentItem)
                }
            }
            Toggle("고해상도 영상 자동 프록시 · 720p", isOn: $media.autoProxy)
                .onChange(of: media.autoProxy) {
                    if media.autoProxy {
                        editor.ensurePrimaryClipInMediaBin()
                        media.requestProxy(editor)
                    }
                }
            Toggle(
                "프록시로 편집",
                isOn: Binding(get: { editor.project.useProxiesForPreview }, set: { editor.toggleProxyPreviewMode($0) }))
            Text("자동 프록시는 긴 변 1920px 초과 소스를 디스크에 저장합니다. 최종 출력은 원본을 사용합니다.").font(.caption).foregroundStyle(.secondary)
            ForEach(editor.project.mediaBin) { a in
                if let p = editor.proxyProgressByAssetID[a.id] { ProgressView(a.displayName, value: p) }
            }
            Divider()
            RenderControls(editor: editor, project: editor.project)
            if editor.isExporting { ProgressView(editor.exportStatusMessage, value: editor.exportProgress) }
            if editor.isRunningAIEdit { ProgressView("AI 편집 분석 중…").controlSize(.small) }
            Divider()
            Text("썸네일 \(editor.clipThumbnails.count)클립 · 파형 \(editor.clipWaveforms.count)클립")
            Button("썸네일·파형 메모리 비우기") { editor.purgeDeskImages() }
        }.padding().frame(width: 360)
    }
}
struct RenderControls: View {
    let editor: VideoEditorModel
    let project: VideoEditProject
    var plan: AIEditPlan? = nil
    var body: some View {
        let media = editor.deskMedia
        VStack(alignment: .leading) {
            HStack {
                if media.busy {
                    Button("렌더 취소") { media.stop() }
                } else if media.hasRender(project, plan: plan, ripple: editor.rippleSubtitles) {
                    Button("결과 재생", systemImage: "play.fill") {
                        editor.pause()
                        media.openResult()
                    }
                } else {
                    Button("720p 백그라운드 렌더", systemImage: "film") {
                        media.render(project, plan: plan, ripple: editor.rippleSubtitles)
                    }.disabled(editor.isExporting)
                }
                if media.result != nil { Button("렌더 캐시 삭제") { media.clear() } }
            }
            if plan != nil, media.hasRender(project, plan: plan, ripple: editor.rippleSubtitles),
                !media.changeWindows.isEmpty
            {
                Button("변경 경계만 이어 보기", systemImage: "forward.end") {
                    editor.pause()
                    media.openResult(changesOnly: true)
                }
            }
            if media.busy { ProgressView(value: media.progress) }
            if !media.status.isEmpty { Text(media.status).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

enum DeskGPU {
    static let device = MTLCreateSystemDefaultDevice()
    static func context(_ options: [CIContextOption: Any]) -> CIContext {
        if let device { return CIContext(mtlDevice: device, options: options) }
        return CIContext(options: options)
    }
    static let composition = context([.cacheIntermediates: false])
}

/// 자동 저장 한 번에 필요한 값입니다.
struct DeskSave: Sendable {
    var project: VideoEditProject
    /// 직전에 기록한 상태입니다. 원본이 막 바뀌어 알 수 없으면 nil입니다.
    var before: VideoEditProject?
    var kind: EditHistoryKind
    var note: String?
    var file: URL
    /// 만든 순서입니다. 늦게 도착한 옛 저장이 새 저장을 덮어쓰지 않게 합니다.
    var serial: Int = 0

    @MainActor private static var lastSerial = 0
    @MainActor static func nextSerial() -> Int { lastSerial += 1; return lastSerial }
}

enum DeskHistoryError: LocalizedError {
    case changedWhileLoading
    case lockedTrack
    case historyNotSaved(String)

    var errorDescription: String? {
        switch self {
        case .changedWhileLoading: "기록을 읽는 동안 편집 내용이 바뀌어 복원하지 않았습니다. 다시 시도하세요."
        case .lockedTrack: "잠긴 트랙이 달라지는 시점입니다. 타임라인의 자물쇠에서 잠금을 해제한 뒤 복원하세요."
        case .historyNotSaved(let reason): "프로젝트는 저장했지만 편집 기록을 남기지 못했습니다. \(reason)"
        }
    }
}

/// 프로젝트 자동 저장과 편집 기록을 디스크에 순서대로 씁니다.
actor DeskHistory {
    static let shared = DeskHistory()

    private static func folder(_ file: URL) -> URL { file.deletingLastPathComponent().appending(path: "EditHistory") }
    private static func store(_ file: URL) -> EditHistoryStore {
        EditHistoryStore(directory: folder(file).appending(path: "Timeline", directoryHint: .isDirectory))
    }

    func write(_ save: DeskSave) throws { try Self.save(save) }

    /// 파일마다 마지막으로 쓴 저장의 순서입니다. 잠금이 있어 종료·전환 때의 즉시 저장과 뒤에서 쓰던 저장이 겹치지 않습니다.
    private static let written = Mutex<[String: Int]>([:])

    static func save(_ save: DeskSave) throws {
        try written.withLock { written in
            if let last = written[save.file.path], save.serial < last { return }
            defer { written[save.file.path] = save.serial }
            try write(contentsOf: save)
        }
    }

    private static func write(contentsOf save: DeskSave) throws {
        let data = try JSONEncoder().encode(save.project)
        try FileManager.default.createDirectory(at: save.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 처음 기록할 때만, 덮어쓰기 전의 프로젝트 파일과 예전 자동 저장본을 함께 보존합니다.
        let store = store(save.file)
        let needsImport = (try? store.entries().isEmpty) ?? false
        let earlier = needsImport ? olderVersions(save.file) : []
        try data.write(to: save.file, options: .atomic)
        do {
            try store.record(before: save.before, after: save.project, kind: save.kind, note: save.note) { earlier }
        } catch { throw DeskHistoryError.historyNotSaved(error.localizedDescription) }
    }

    func entries(file: URL) throws -> [EditHistoryEntry] { try Self.store(file).entries() }

    func project(for id: UUID, side: EditHistoryStore.Side, file: URL) throws -> VideoEditProject {
        try Self.store(file).project(for: id, side: side)
    }

    /// 예전 방식의 1분 간격 자동 저장본(`EditHistory/<초>.json`)과 현재 프로젝트 파일입니다.
    private static func olderVersions(_ file: URL) -> [(date: Date, project: VideoEditProject)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder(file), includingPropertiesForKeys: nil)) ?? []
        var found = urls.compactMap { url -> (date: Date, url: URL)? in
            guard url.pathExtension == "json", let stamp = Int(url.deletingPathExtension().lastPathComponent) else { return nil }
            return (Date(timeIntervalSince1970: Double(stamp)), url)
        }.sorted { $0.date < $1.date }
        if let modified = try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date {
            found.append((modified, file))
        }
        return found.compactMap { item in
            guard let data = try? Data(contentsOf: item.url),
                  let project = try? JSONDecoder().decode(VideoEditProject.self, from: data) else { return nil }
            return (item.date, project)
        }
    }
}

extension VideoEditProject {
    func matchesPreview(_ other: VideoEditProject) -> Bool {
        var normalized = other
        normalized.updatedAt = updatedAt
        normalized.mediaBin = mediaBin
        normalized.useProxiesForPreview = useProxiesForPreview
        return self == normalized
    }
}
