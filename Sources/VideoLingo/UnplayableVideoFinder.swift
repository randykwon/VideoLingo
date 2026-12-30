import AVFoundation
import SwiftUI
import VideoLingoCore

/// 재생되지 않는 영상을 찾습니다. 원본은 읽기만 하고, 지우는 일은 사용자가 고른 것만 휴지통으로 옮깁니다.
@MainActor @Observable
final class UnplayableVideoFinder {
    static let shared = UnplayableVideoFinder()

    struct Found: Identifiable, Sendable {
        let url: URL
        let size: Int64
        let modified: Date
        let defect: PlaybackVerdict.Defect
        var id: String { url.path(percentEncoded: false) }
    }
    struct Skipped: Identifiable, Sendable {
        let url: URL
        let reason: String
        var id: String { url.path(percentEncoded: false) }
    }
    private enum Outcome: Sendable { case plays, found(Found), skipped(Skipped) }
    private struct Remembered: Codable { let size: Int64; let modified: Date; let verdict: PlaybackVerdict }

    private(set) var found: [Found] = []
    /// 드라이브가 끊겼거나 받는 중이라 판단하지 않은 영상입니다. 지울 수 없습니다.
    private(set) var skipped: [Skipped] = []
    private(set) var checked = 0
    private(set) var total = 0
    private(set) var isScanning = false
    private(set) var hasScanned = false
    private(set) var isDeleting = false
    private(set) var message = ""
    var selection: Set<String> = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var remembered: [String: Remembered]?

    var selected: [Found] { found.filter { selection.contains($0.id) } }

    func start(_ urls: [URL]) {
        guard !isScanning, !isDeleting else { return }
        found = []
        skipped = []
        selection = []
        checked = 0
        total = urls.count
        message = ""
        isScanning = true
        hasScanned = false
        task = Task {
            await scan(urls)
            save()
            isScanning = false
            hasScanned = true
            if Task.isCancelled { message = String(localized: "\(total)개 가운데 \(checked)개까지 확인하고 멈췄습니다.") }
        }
    }

    func stop() { task?.cancel() }

    private func scan(_ urls: [URL]) async {
        if remembered == nil {
            remembered = await Task.detached { () -> [String: Remembered] in
                guard let file = Self.file, let data = try? Data(contentsOf: file) else { return [:] }
                return (try? PropertyListDecoder().decode([String: Remembered].self, from: data)) ?? [:]
            }.value
        }
        let known = remembered ?? [:]
        // 외장 하드 하나를 여러 작업이 다투면 오히려 느려져 두 개씩만 봅니다.
        await withTaskGroup(of: (URL, Outcome, Remembered?).self) { group in
            var waiting = urls.makeIterator()
            func next() {
                guard !Task.isCancelled, let url = waiting.next() else { return }
                let old = known[url.path(percentEncoded: false)]
                group.addTask(priority: .utility) { await Self.examine(url, old: old) }
            }
            next()
            next()
            for await (url, outcome, memory) in group {
                if Task.isCancelled { continue }
                checked += 1
                if let memory { remembered?[url.path(percentEncoded: false)] = memory }
                switch outcome {
                case .plays: break
                case .found(let item): found.append(item)
                case .skipped(let item): skipped.append(item)
                }
                next()
            }
        }
        found.sort { ($0.defect.stillPlaysSome ? 1 : 0, $0.id) < ($1.defect.stillPlaysSome ? 1 : 0, $1.id) }
    }

    // MARK: 삭제

    /// 확인한 뒤에 바뀐 파일은 지우지 않고, 나머지를 휴지통으로 옮깁니다.
    func trash(_ items: [Found]) async {
        guard !isScanning, !isDeleting, !items.isEmpty else { return }
        isDeleting = true
        defer { isDeleting = false }
        let same = await Task.detached { items.filter { Self.stamp($0.url).map { stamp in stamp.size == $0.size && stamp.modified == $0.modified } ?? false } }.value
        let outcome = same.isEmpty ? nil : await MediaLibrary.shared.deleteVideos(urls: same.map(\.url), mode: .moveToTrash)
        let gone = Set((outcome?.deletedURLs ?? []).map { $0.path(percentEncoded: false) })
        found.removeAll { gone.contains($0.id) }
        selection.subtract(gone)
        var notes: [String] = []
        if let outcome { notes.append(outcome.summaryMessage) }
        if same.count < items.count { notes.append(String(localized: "확인한 뒤 바뀌었거나 없어진 \(items.count - same.count)개는 그대로 두었습니다. 다시 검사해 주세요.")) }
        message = notes.joined(separator: " ")
    }

    // MARK: 검사

    nonisolated private static var file: URL? { (try? AppPaths())?.root.appending(path: "Library/playback-check-v1.plist") }

    private func save() {
        guard let remembered, let file = Self.file else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try? encoder.encode(remembered).write(to: file, options: .atomic)
        }
    }

    nonisolated private static func stamp(_ url: URL) -> (size: Int64, modified: Date)? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
              let size = values[.size] as? NSNumber, let modified = values[.modificationDate] as? Date else { return nil }
        return (size.int64Value, modified)
    }

    nonisolated private static func examine(_ url: URL, old: Remembered?) async -> (URL, Outcome, Remembered?) {
        func skip(_ reason: String) -> (URL, Outcome, Remembered?) { (url, .skipped(.init(url: url, reason: reason)), nil) }
        guard let stamp = stamp(url) else { return skip(String(localized: "파일을 찾을 수 없음 · 드라이브 연결 확인")) }
        func answer(_ verdict: PlaybackVerdict) -> (URL, Outcome, Remembered?) {
            let memory = Remembered(size: stamp.size, modified: stamp.modified, verdict: verdict)
            guard case .broken(let defect) = verdict else { return (url, .plays, memory) }
            return (url, .found(.init(url: url, size: stamp.size, modified: stamp.modified, defect: defect)), memory)
        }
        if let old, old.size == stamp.size, old.modified == stamp.modified { return answer(old.verdict) }
        guard abs(stamp.modified.timeIntervalSinceNow) > 120 else { return skip(String(localized: "방금 바뀐 파일 · 받는 중일 수 있음")) }
        do {
            let verdict = try await verdict(url, size: stamp.size)
            // 검사하는 사이 드라이브가 끊겼거나 파일이 바뀌었으면 고장으로 보지 않습니다.
            if case .broken = verdict {
                guard let now = Self.stamp(url), now.size == stamp.size, now.modified == stamp.modified, isReadable(url, size: stamp.size) else {
                    return skip(String(localized: "읽지 못함 · 드라이브 연결이나 권한 확인"))
                }
            }
            return answer(verdict)
        } catch {
            return skip(error is Timeout ? String(localized: "시간이 너무 오래 걸려 건너뜀") : String(localized: "검사하지 못함"))
        }
    }

    /// 앞과 끝을 실제로 읽어 봅니다. 드라이브 문제와 파일 문제를 가릅니다.
    nonisolated private static func isReadable(_ url: URL, size: Int64) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard size > 0 else { return true }
        do {
            guard try file.read(upToCount: 4096)?.isEmpty == false else { return false }
            try file.seek(toOffset: UInt64(max(0, size - 4096)))
            return try file.read(upToCount: 4096)?.isEmpty == false
        } catch { return false }
    }

    nonisolated private static func verdict(_ url: URL, size: Int64) async throws -> PlaybackVerdict {
        guard size > 0 else { return .broken(.empty) }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg"), let ffprobe = FFmpegToolLocator.executable(named: "ffprobe") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let path = url.path(percentEncoded: false)
        let info = try await run(ffprobe, ["-v", "error", "-show_entries", "format=duration:stream=codec_type,duration", "-of", "json", path])
        let root = (try? JSONSerialization.jsonObject(with: info)) as? [String: Any]
        let streams = root?["streams"] as? [[String: Any]] ?? []
        guard !streams.isEmpty else { return await systemPlays(url) ? .plays : .broken(.unreadable) }
        // 소리만 든 파일은 소리가 재생되므로 고장이 아닙니다.
        guard let video = streams.first(where: { $0["codec_type"] as? String == "video" }) else {
            return streams.contains { $0["codec_type"] as? String == "audio" } ? .plays : .broken(.noPicture)
        }
        func frame(at time: Double) async throws -> Double? {
            let output = try await run(ffmpeg, ["-nostdin", "-v", "error", "-copyts", "-ss", String(format: "%.2f", time), "-i", path,
                                               "-map", "0:v:0", "-frames:v", "1", "-f", "framemd5", "-"])
            return PlaybackProbe.firstFrameTime(framemd5: String(decoding: output, as: UTF8.self))
        }
        func seconds(_ value: Any?) -> Double? { (value as? String).flatMap(Double.init) }
        // 소리가 화면보다 길 수 있어 화면 길이를 먼저 봅니다.
        let duration = seconds(video["duration"]) ?? seconds((root?["format"] as? [String: Any])?["duration"]) ?? 0
        guard try await frame(at: 0) != nil else {
            if duration > 10, try await frame(at: duration / 2) != nil { return .plays }
            return await systemPlays(url) ? .plays : .broken(.noPicture)
        }
        guard duration > 10 else { return .plays }
        let target = duration * 0.95
        do {
            if PlaybackProbe.reaches(target, frame: try await frame(at: target)) { return .plays }
            // 끝에만 화면이 없는 영상도 있어 조금 앞에서 한 번 더 봅니다.
            return PlaybackProbe.reaches(duration * 0.8, frame: try await frame(at: duration * 0.8)) ? .plays : .broken(.partial)
        } catch is Timeout {
            return .plays // 앞부분은 나왔으므로 의심만으로 목록에 넣지 않습니다.
        }
    }

    /// ffmpeg는 못 읽어도 macOS가 재생할 수 있으면 고장이 아닙니다.
    nonisolated private static func systemPlays(_ url: URL) async -> Bool {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        return (try? await generator.image(at: .zero)) != nil
    }

    private struct Timeout: Error {}

    /// 오류로 끝나도 나온 출력은 돌려줍니다. 취소하거나 30초를 넘기면 끕니다.
    nonisolated private static func run(_ tool: URL, _ arguments: [String]) async throws -> Data {
        try Task.checkCancellation()
        let process = Process(), pipe = Pipe()
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        nonisolated(unsafe) let running = process
        let clock = ContinuousClock.now
        let data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    do { try running.run() } catch { return continuation.resume(throwing: error) }
                    let limit = DispatchWorkItem { if running.isRunning { running.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: limit)
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    running.waitUntilExit()
                    limit.cancel()
                    continuation.resume(returning: data)
                }
            }
        } onCancel: { if running.isRunning { running.terminate() } }
        try Task.checkCancellation()
        if process.terminationReason == .uncaughtSignal, ContinuousClock.now - clock >= .seconds(29) || process.terminationStatus == SIGTERM { throw Timeout() }
        return data
    }
}

extension PlaybackVerdict.Defect {
    var title: LocalizedStringKey {
        switch self {
        case .empty: "빈 파일"
        case .unreadable: "영상 정보 없음"
        case .noPicture: "화면이 나오지 않음"
        case .partial: "뒷부분 없음"
        }
    }
    var help: LocalizedStringKey {
        switch self {
        case .empty: "크기가 0인 파일입니다"
        case .unreadable: "받다 말았거나 영상이 아닌 파일입니다"
        case .noPicture: "영상 정보는 있지만 화면을 한 장도 읽을 수 없습니다"
        case .partial: "앞부분은 재생되지만 끝까지 받지 못했거나 잘린 영상입니다"
        }
    }
}

struct UnplayableVideosButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("재생 안 되는 영상 찾기…", systemImage: "film.stack") { openWindow(id: "unplayable-videos") }
            .help("라이브러리에서 재생되지 않는 영상을 찾아 골라서 휴지통으로 옮깁니다")
    }
}

struct UnplayableVideosView: View {
    @State private var finder = UnplayableVideoFinder.shared
    @State private var library = MediaLibrary.shared
    @State private var folder = ""
    @State private var confirms = false

    private var targets: [URL] {
        library.items.filter { folder.isEmpty || $0.rootPath == folder }.map(\.videoURL)
    }
    private func size(_ items: [UnplayableVideoFinder.Found]) -> String {
        ByteCountFormatter.string(fromByteCount: items.reduce(0) { $0 + $1.size }, countStyle: .file)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(12)
        }
        .frame(minWidth: 620, minHeight: 420)
        .confirmationDialog("고른 영상 \(finder.selected.count)개를 휴지통으로 옮길까요?", isPresented: $confirms) {
            Button("휴지통으로 이동", role: .destructive) {
                let items = finder.selected
                Task { await finder.trash(items) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("\(size(finder.selected))입니다. 휴지통을 비우기 전에는 되돌릴 수 있습니다.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("재생 안 되는 영상 찾기").font(.title2.weight(.semibold))
                Text("영상마다 앞과 뒤의 화면을 실제로 열어 봅니다. 파일은 바꾸지 않습니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Picker("영상 폴더", selection: $folder) {
                    Text("모든 폴더").tag("")
                    ForEach(library.enabledFolders, id: \.path) { url in
                        Text(verbatim: "\(url.lastPathComponent) (\(library.videoCount(in: url)))")
                            .tag(url.diskFreeFileURL.path(percentEncoded: false))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 260)
                .disabled(finder.isScanning)
                if finder.isScanning {
                    ProgressView(value: Double(finder.checked), total: Double(max(1, finder.total)))
                    Text(verbatim: "\(finder.checked)/\(finder.total)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Button("중지", role: .cancel) { finder.stop() }.keyboardShortcut(.cancelAction)
                } else {
                    Spacer()
                    if finder.found.isEmpty { scanButton.buttonStyle(.borderedProminent) } else { scanButton }
                }
            }
        }
    }

    private var scanButton: some View {
        Button(finder.hasScanned ? "다시 검사" : "검사 시작", systemImage: "magnifyingglass") { finder.start(targets) }
            .disabled(targets.isEmpty || finder.isDeleting || !FFmpegToolLocator.isAvailable)
            .help(FFmpegToolLocator.isAvailable ? "이미 확인했고 바뀌지 않은 영상은 바로 넘어갑니다" : "검사하려면 ffmpeg와 ffprobe가 필요합니다")
    }

    @ViewBuilder private var content: some View {
        if !finder.found.isEmpty || !finder.skipped.isEmpty {
            List {
                section("재생 안 됨", finder.found.filter { !$0.defect.stillPlaysSome })
                section("일부만 재생됨", finder.found.filter(\.defect.stillPlaysSome))
                if !finder.skipped.isEmpty {
                    Section {
                        DisclosureGroup("확인하지 못한 영상 \(finder.skipped.count)개") {
                            ForEach(finder.skipped) { item in
                                LabeledContent(item.url.lastPathComponent) { Text(item.reason) }.font(.callout)
                            }
                        }
                        .help("고장인지 알 수 없어 지울 수 없습니다")
                    }
                }
            }
        } else if finder.isScanning {
            ContentUnavailableView("영상을 확인하는 중", systemImage: "film.stack", description: Text("재생되지 않는 영상이 있으면 찾는 대로 나옵니다."))
        } else if finder.hasScanned, finder.checked == finder.total {
            ContentUnavailableView("모두 재생됩니다", systemImage: "checkmark.circle", description: Text("영상 \(finder.checked)개를 확인했습니다."))
        } else if library.folders.isEmpty {
            ContentUnavailableView("영상 폴더가 없습니다", systemImage: "folder.badge.plus", description: Text("영상 목록에서 폴더를 먼저 추가해 주세요."))
        } else {
            ContentUnavailableView("아직 검사하지 않았습니다", systemImage: "film.stack", description: Text("영상 \(targets.count)개를 확인합니다. 외장 드라이브에서는 시간이 걸릴 수 있습니다."))
        }
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ items: [UnplayableVideoFinder.Found]) -> some View {
        if !items.isEmpty {
            let ids = Set(items.map(\.id))
            Section {
                ForEach(items) { row($0) }
            } header: {
                HStack {
                    Text(title) + Text(verbatim: " \(items.count)")
                    Spacer()
                    Button(ids.isSubset(of: finder.selection) ? "선택 해제" : "모두 선택") {
                        if ids.isSubset(of: finder.selection) { finder.selection.subtract(ids) } else { finder.selection.formUnion(ids) }
                    }
                    .buttonStyle(.link)
                }
            }
        }
    }

    private func row(_ item: UnplayableVideoFinder.Found) -> some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { finder.selection.contains(item.id) },
                                 set: { if $0 { finder.selection.insert(item.id) } else { finder.selection.remove(item.id) } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Text(item.url.deletingLastPathComponent().path(percentEncoded: false))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .toggleStyle(.checkbox)
            Spacer(minLength: 8)
            Label(item.defect.title, systemImage: item.defect.stillPlaysSome ? "scissors" : "exclamationmark.triangle")
                .font(.caption).foregroundStyle(item.defect.stillPlaysSome ? Color.secondary : .orange).fixedSize().help(item.defect.help)
            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 72, alignment: .trailing)
            Button("Finder에서 보기", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Finder에서 보기")
        }
        .contextMenu {
            Button("Finder에서 보기", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            Button("기본 앱으로 열어 보기", systemImage: "play") { NSWorkspace.shared.open(item.url) }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if finder.isDeleting { ProgressView().controlSize(.small) }
            Text(finder.message.isEmpty && !finder.selection.isEmpty ? String(localized: "\(finder.selected.count)개 선택 · \(size(finder.selected))") : finder.message)
                .font(.callout).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
            Spacer()
            let button = Button("휴지통으로 이동…", systemImage: "trash", role: .destructive) { confirms = true }
                .disabled(finder.selected.isEmpty || finder.isScanning || finder.isDeleting)
                .help(finder.isScanning ? "검사가 끝나거나 멈춘 뒤에 옮길 수 있습니다" : "고른 영상을 휴지통으로 옮깁니다")
            if finder.found.isEmpty { button } else { button.buttonStyle(.borderedProminent) }
        }
    }
}
