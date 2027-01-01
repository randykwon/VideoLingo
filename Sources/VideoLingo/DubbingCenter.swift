import AppKit
import SwiftUI
import VideoLingoCore

/// 더빙을 열어 둔 영상과 상관없이 뒤에서 하나씩 만듭니다.
/// 영상을 바꾸거나 창을 닫아도 계속되고, 진행은 여기에만 있어 재생 화면과 번역 상태를 건드리지 않습니다.
@MainActor @Observable
final class DubbingCenter {
    static let shared = DubbingCenter()

    enum Phase: Equatable { case waiting, running, stopping, saving, done, failed }

    struct Item: Identifiable {
        /// 번역 작업과 같은 ID입니다. 한 영상의 더빙은 하나뿐입니다.
        let id: UUID
        let video: URL
        let options: ProcessingOptions
        let paths: AppPaths
        /// 다 만든 영상을 놓을 폴더입니다. 없으면 원본과 같은 폴더입니다.
        var folder: URL?
        /// 편집 모드가 맡긴 줄입니다. 있으면 영상을 만들지 않고 이 음성만 만듭니다.
        var lines: [SpeechLine]?
        /// 이 화자들의 음성만 다시 만듭니다. 나머지는 마지막 더빙의 음성을 그대로 씁니다.
        var speakers: [String]?
        /// 음성이 다 되면 부르고, 막대에 보여 줄 말을 받습니다.
        var onLines: (@MainActor () async -> String)?
        var title: String?
        /// 맡길 때 고른 엔진입니다. 기다리는 동안 다른 엔진을 골라도 이 작업은 바뀌지 않습니다.
        var engine = SpeechEngine.chosen
        var phase = Phase.waiting
        var progress = 0.0
        var message = String(localized: "더빙 준비 중")
        /// 다 만든 영상입니다.
        var output: URL?
        var isActive: Bool { [.waiting, .running, .stopping, .saving].contains(phase) }
        var name: String { title ?? video.lastPathComponent }
    }

    private(set) var items: [Item] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var connection: NSXPCConnection?
    @ObservationIgnored private var saves: [UUID: Task<URL?, Error>] = [:]

    func item(_ id: UUID?) -> Item? { id.flatMap { id in items.first { $0.id == id } } }
    var isActive: Bool { items.contains(where: \.isActive) }

    func start(jobID: UUID, video: URL, options: ProcessingOptions, paths: AppPaths, speakers: [String]? = nil) {
        enqueue(Item(id: jobID, video: video, options: options, paths: paths, folder: DubbingFolder.chosen, speakers: speakers))
    }

    func enqueue(_ item: Item) {
        guard self.item(item.id)?.isActive != true else { return }
        items.removeAll { $0.id == item.id || $0.phase == .done }
        items.append(item)
        guard worker == nil else { return }
        worker = Task {
            while let next = items.first(where: { $0.phase == .waiting }) { await run(next) }
            worker = nil
            connection?.invalidate()
            connection = nil
        }
    }

    /// 만들던 줄까지는 남겨 두고 멈춥니다. 아직 시작하지 않았으면 바로 빠집니다.
    func stop(_ id: UUID) {
        guard let item = item(id) else { return }
        switch item.phase {
        case .waiting: items.removeAll { $0.id == id }
        case .running:
            update(id) { $0.phase = .stopping }
            service { _ in }?.cancelJob(id.uuidString) { _ in }
        case .saving: saves[id]?.cancel()
        case .stopping, .done, .failed: break
        }
    }

    func dismiss(_ id: UUID) { items.removeAll { $0.id == id && !$0.isActive } }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private func run(_ item: Item) async {
        let id = item.id
        update(id) { $0.phase = .running }
        await DubbingServer.prepare(engine: item.engine)
        let workers = DubbingServer.workers(engine: item.engine)
        if DubbingServer.chosen == .remote, workers.isEmpty {
            return finish(id, .failed, DubbingServer.missing(item.engine))
        }
        do {
            // 영상이 외장 드라이브에 있으면 북마크를 만드는 데도 오래 걸릴 수 있어 화면 밖에서 합니다.
            let payload = try await Task.detached(priority: .utility) {
                let workspace = item.paths.workspace(for: id)
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
                let bookmark = try? item.video.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                var request = StartJobRequest(
                    jobID: id, mediaURL: item.video, securityScopedBookmark: bookmark, options: item.options,
                    databaseURL: item.paths.database, workspaceURL: workspace, speechWorkers: workers, speechOnly: true, speechLines: item.lines)
                request.remakingSpeakers = item.speakers
                return try WireCodec.encode(request)
            }.value
            var restarts = 0
            // 준비하는 동안 중단했으면 시작하지 않습니다.
            guard self.item(id)?.phase == .running else { return finish(id, .stopping, "") }
            try await call { $0.startJob(payload, withReply: $1) }
            while true {
                try await Task.sleep(for: .seconds(1))
                let snapshot: JobSnapshot
                do {
                    guard let data = try await call({ $0.snapshot(for: id.uuidString, withReply: $1) }) else { continue }
                    snapshot = try WireCodec.decode(JobSnapshot.self, from: data)
                } catch {
                    // 내장 AI 서버가 다시 켜졌습니다. 만든 줄은 남아 있어 이어서 만듭니다.
                    if self.item(id)?.phase == .stopping { return finish(id, .stopping, "") }
                    restarts += 1
                    guard restarts <= 3 else { throw error }
                    try await Task.sleep(for: .seconds(1))
                    _ = try? await call { $0.startJob(payload, withReply: $1) }
                    continue
                }
                switch snapshot.status {
                case .completed:
                    guard self.item(id)?.phase == .running else { return finish(id, .stopping, "") }
                    if let onLines = item.onLines { return finish(id, .done, await onLines()) }
                    return await deliver(item, snapshot.message)
                case .cancelled: return finish(id, .stopping, snapshot.message)
                case .failed: return finish(id, .failed, snapshot.error ?? snapshot.message)
                default:
                    update(id) {
                        if $0.message != snapshot.message { $0.message = snapshot.message }
                        if $0.progress != snapshot.progress { $0.progress = snapshot.progress }
                    }
                }
            }
        } catch {
            finish(id, .failed, error.localizedDescription)
        }
    }

    private func finish(_ id: UUID, _ phase: Phase, _ message: String, output: URL? = nil) {
        // 스스로 중단한 것은 알릴 필요가 없어 막대에서 뺍니다.
        if phase == .stopping { items.removeAll { $0.id == id }; return }
        update(id) {
            $0.phase = phase
            $0.message = message
            $0.progress = 1
            $0.output = output
        }
    }

    // MARK: 저장

    /// 만든 영상을 고른 폴더나 원본 옆으로 옮깁니다. 못 옮기면 앱 안에 남겨 두고 다른 곳에 저장할 수 있게 합니다.
    private func deliver(_ item: Item, _ message: String) async {
        let workspace = item.paths.workspace(for: item.id), languages = item.options.targetLanguages
        let folder = item.folder ?? DubbingFolder.destination(for: item.video)
        do {
            let saved = try await save(item.id) { report in
                var first: URL?
                for (index, language) in languages.enumerated() {
                    let url = try DubbedFile.deliver(language: language, video: item.video, workspace: workspace, to: folder) {
                        report((Double(index) + $0) / Double(languages.count))
                    }
                    first = first ?? url
                }
                return first
            }
            guard let saved else { return finish(item.id, .done, message) }
            finish(item.id, .done, "\(message) · \(saved.deletingLastPathComponent().lastPathComponent)/\(saved.lastPathComponent)", output: saved)
        } catch is CancellationError {
            finish(item.id, .stopping, "")
        } catch {
            let made = await Task.detached { languages.lazy.compactMap { DubbedFile.latest(language: $0, workspace: workspace) }.first }.value
            finish(item.id, .failed, String(localized: "더빙은 끝났지만 \(folder.lastPathComponent) 폴더에 저장하지 못했습니다. 다른 곳에 저장해 주세요: \(error.localizedDescription)"), output: made)
        }
    }

    /// 다 만든 더빙 영상을 사용자가 고른 이름으로 한 벌 더 저장합니다.
    func saveAs(_ source: URL, for item: Item) {
        guard self.item(item.id)?.isActive != true else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "더빙 영상 저장")
        panel.nameFieldStringValue = DubbedFile.isDubbed(source) ? source.lastPathComponent
            : DubbedFile.name(for: item.video, language: source.deletingPathExtension().lastPathComponent.replacing("dubbed-", with: ""))
        panel.directoryURL = item.video.deletingLastPathComponent()
        PanelLocationMemory.restore(into: panel, purpose: .dubbing)
        panel.allowedContentTypes = [.mpeg4Movie]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        PanelLocationMemory.remember(destination, purpose: .dubbing)
        saveCopy(source, to: destination, for: item)
    }

    func saveCopy(_ source: URL, to destination: URL, for item: Item) {
        guard self.item(item.id)?.isActive != true else { return }
        items.removeAll { $0.id == item.id }
        items.append(item)
        beginSaving(item.id)
        Task {
            do {
                // 같은 이름을 바꿀지는 저장 창에서 이미 물었습니다.
                _ = try await save(item.id) { report in
                    try DubbedFile.place(source, at: destination, moving: false, replacing: true, progress: report)
                    return destination
                }
                finish(item.id, .done, String(localized: "\(destination.lastPathComponent)(으)로 저장했습니다"), output: destination)
            } catch is CancellationError {
                finish(item.id, .stopping, "")
            } catch {
                finish(item.id, .failed, String(localized: "저장하지 못했습니다: \(error.localizedDescription)"), output: source)
            }
        }
    }

    private func beginSaving(_ id: UUID) {
        update(id) {
            $0.phase = .saving
            $0.message = String(localized: "더빙 영상 저장 중")
            $0.progress = 0
        }
    }

    /// 큰 파일을 외장 드라이브로 옮기면 오래 걸리므로 화면 밖에서 하고 진행을 보여 줍니다.
    private func save(_ id: UUID, _ work: @escaping @Sendable (@escaping @Sendable (Double) -> Void) throws -> URL?) async throws -> URL? {
        beginSaving(id)
        let task = Task.detached(priority: .utility) {
            try work { fraction in
                Task { @MainActor in self.update(id) { if $0.phase == .saving, fraction > $0.progress { $0.progress = fraction } } }
            }
        }
        saves[id] = task
        defer { saves[id] = nil }
        return try await task.value
    }

    /// 저장한 영상은 사용자가 옮기거나 지웠을 수 있습니다.
    func open(_ video: URL, inFinder: Bool = false) {
        guard FileManager.default.fileExists(atPath: video.path) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "더빙 영상을 찾을 수 없습니다")
            alert.informativeText = String(localized: "\(video.path(percentEncoded: false))에 파일이 없습니다. 옮겼거나 지웠다면 더빙을 다시 눌러 만들 수 있습니다. 이미 만든 음성은 다시 씁니다.")
            alert.runModal()
            return
        }
        if inFinder { NSWorkspace.shared.activateFileViewerSelecting([video]) } else { NSWorkspace.shared.open(video) }
    }

    // MARK: 내장 AI 서버

    private func service(_ onError: @escaping @Sendable (Error) -> Void) -> VideoLingoAIServiceProtocol? {
        if connection == nil {
            let new = NSXPCConnection(serviceName: "com.vvv.VideoLingo.AIService")
            new.remoteObjectInterface = NSXPCInterface(with: VideoLingoAIServiceProtocol.self)
            let mark = ObjectIdentifier(new)
            new.invalidationHandler = { @Sendable [weak self] in
                Task { @MainActor in if let self, self.connection.map(ObjectIdentifier.init) == mark { self.connection = nil } }
            }
            new.resume()
            connection = new
        }
        return connection?.remoteObjectProxyWithErrorHandler(onError) as? VideoLingoAIServiceProtocol
    }

    /// 답이나 오류 중 먼저 온 것 하나만 받습니다.
    @discardableResult
    private func call(_ body: (VideoLingoAIServiceProtocol, @escaping @Sendable (Data?, String?) -> Void) -> Void) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            guard let service = service({ once.resume(.failure($0)) }) else {
                return once.resume(.failure(VideoLingoError.serviceUnavailable))
            }
            body(service) { data, error in
                once.resume(error.map { .failure(NSError(domain: "VideoLingo", code: 1, userInfo: [NSLocalizedDescriptionKey: $0])) } ?? .success(data))
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data?, Error>?
        init(_ continuation: CheckedContinuation<Data?, Error>) { self.continuation = continuation }
        func resume(_ result: Result<Data?, Error>) {
            lock.withLock { let value = continuation; continuation = nil; return value }?.resume(with: result)
        }
    }

    #if DEBUG
    /// 음성을 만들지 않고 화면만 보기 위한 검사용 상태입니다.
    func pretend(_ items: [Item]) { self.items = items }
    #endif
}

/// 더빙 영상을 놓을 폴더입니다. 고르지 않으면 원본과 같은 폴더에 둡니다.
enum DubbingFolder {
    static let key = "dubbingFolder"
    static var chosen: URL? {
        UserDefaults.standard.string(forKey: key).flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
    }

    static func destination(for video: URL) -> URL { chosen ?? video.deletingLastPathComponent() }

    @MainActor static func choose() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "더빙 영상을 저장할 폴더")
        panel.prompt = String(localized: "이 폴더 사용")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = chosen
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path(percentEncoded: false), forKey: key)
    }
}

struct DubbingStopButton: View {
    let item: DubbingCenter.Item
    var fills = false

    var body: some View {
        Button(role: .destructive) { DubbingCenter.shared.stop(item.id) } label: {
            Label(item.phase == .stopping ? "중단하는 중…" : item.phase == .saving ? "저장 중단" : "더빙 중단", systemImage: "stop.fill")
                .frame(maxWidth: fills ? .infinity : nil)
        }
        .disabled(item.phase == .stopping)
        .help(item.phase == .saving
              ? "저장만 멈춥니다. 다 만든 더빙 영상은 앱 안에 남습니다"
              : "지금까지 만든 음성은 남겨 두고 멈춥니다. 번역과 전에 만든 더빙 영상은 그대로입니다")
    }
}

/// 창 아래에 나오는 더빙 진행 막대입니다. 어느 영상을 보든, 어느 모드에서나 보입니다.
struct DubbingStatusBar: View {
    var body: some View {
        let items = DubbingCenter.shared.items
        if !items.isEmpty {
            VStack(spacing: 0) {
                ForEach(items) { item in
                    Divider()
                    row(item)
                }
            }
            .background(.bar)
        }
    }

    private func row(_ item: DubbingCenter.Item) -> some View {
        HStack(spacing: 12) {
            Label("더빙", systemImage: item.phase == .failed ? "exclamationmark.triangle.fill" : item.phase == .done ? "checkmark.circle.fill" : "person.wave.2")
                .font(.callout.weight(.semibold))
                .foregroundStyle(item.phase == .failed ? AnyShapeStyle(.orange) : item.phase == .done ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
                .fixedSize()
            Text(item.name)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .leading)
                .help(item.name)
            Text(item.phase == .waiting ? String(localized: "앞의 더빙이 끝나면 시작합니다") : item.message)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(item.message)
            if [.running, .stopping, .saving].contains(item.phase) {
                ProgressView(value: min(1, max(0, item.progress)))
                    .frame(minWidth: 80, maxWidth: .infinity)
                    .accessibilityLabel("더빙 진행률")
                Text(item.progress, format: .percent.precision(.fractionLength(0)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            } else {
                Spacer(minLength: 0)
            }
            Group {
                if item.isActive {
                    DubbingStopButton(item: item)
                } else {
                    if let output = item.output {
                        Button("더빙 영상 보기", systemImage: "play.rectangle") { DubbingCenter.shared.open(output) }
                        Button("다른 이름으로 저장…", systemImage: "square.and.arrow.down") {
                            DubbingCenter.shared.saveAs(output, for: item)
                        }
                        .help("더빙 영상을 원하는 폴더와 이름으로 저장합니다")
                    }
                    Button("닫기", systemImage: "xmark") { DubbingCenter.shared.dismiss(item.id) }
                        .labelStyle(.iconOnly)
                        .help("이 알림을 닫습니다")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
