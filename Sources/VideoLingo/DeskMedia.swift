import AVKit
import Metal
import SwiftUI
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
            HistoryMenu(editor: editor)
            Picker("AVPlayer 해상도 상한", selection: $media.quality) {
                Text("자동").tag(0)
                Text("1080p").tag(1080)
                Text("720p").tag(720)
                Text("540p").tag(540)
            }.onChange(of: media.quality) { media.tune(editor.player.currentItem) }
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

// Keep at most five previous autosaves, sampled no more than once per minute.
actor DeskHistory {
    static let shared = DeskHistory()
    private func folder(_ file: URL) -> URL { file.deletingLastPathComponent().appending(path: "EditHistory") }
    func versions(_ file: URL) -> [URL] {
        let urls =
            (try? FileManager.default.contentsOfDirectory(at: folder(file), includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" && Int($0.deletingPathExtension().lastPathComponent) != nil }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    func write(_ snapshot: VideoEditProject, to file: URL, now: Date = .now) throws {
        let fm = FileManager.default
        let data = try JSONEncoder().encode(snapshot)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: file.path) {
            let entries = versions(file)
            let stamp = Int(now.timeIntervalSince1970)
            let latest = entries.first.flatMap { Int($0.deletingPathExtension().lastPathComponent) } ?? 0
            if stamp - latest >= 60 {
                let destination = folder(file).appending(path: "\(stamp).json")
                do {
                    try fm.createDirectory(at: folder(file), withIntermediateDirectories: true)
                    try fm.copyItem(at: file, to: destination)
                    for old in entries.dropFirst(4) { try? fm.removeItem(at: old) }
                } catch { NSLog("Edit history: %@", error.localizedDescription) }
            }
        }
        try data.write(to: file, options: .atomic)
    }
    func read(_ file: URL) throws -> VideoEditProject {
        try JSONDecoder().decode(VideoEditProject.self, from: Data(contentsOf: file))
    }
}
struct HistoryMenu: View {
    let editor: VideoEditorModel
    @State private var entries: [URL] = []
    var body: some View {
        Menu("자동 저장 이전 버전 복원") {
            if entries.isEmpty { Text("이전 버전 없음") }
            ForEach(entries, id: \.self) { url in
                let stamp = Double(url.deletingPathExtension().lastPathComponent) ?? 0
                Button(Date(timeIntervalSince1970: stamp).formatted(date: .abbreviated, time: .standard)) {
                    let previous = editor.project
                    Task {
                        do {
                            let saved = try await DeskHistory.shared.read(url)
                            guard previous == editor.project else { return }
                            editor.commitProject(saved, rebuildComposition: true, targetTime: 0)
                        } catch { editor.errorMessage = error.localizedDescription }
                    }
                }
            }
        }.task {
            if let source = editor.primarySourceURL {
                entries = await DeskHistory.shared.versions(editor.projectFileURL(for: source))
            }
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
