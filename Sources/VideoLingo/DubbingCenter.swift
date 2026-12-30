import AppKit
import SwiftUI
import VideoLingoCore

/// 더빙을 열어 둔 영상과 상관없이 뒤에서 하나씩 만듭니다.
/// 영상을 바꾸거나 창을 닫아도 계속되고, 진행은 여기에만 있어 재생 화면과 번역 상태를 건드리지 않습니다.
@MainActor @Observable
final class DubbingCenter {
    static let shared = DubbingCenter()

    enum Phase: Equatable { case waiting, running, stopping, done, failed }

    struct Item: Identifiable {
        /// 번역 작업과 같은 ID입니다. 한 영상의 더빙은 하나뿐입니다.
        let id: UUID
        let video: URL
        let options: ProcessingOptions
        let paths: AppPaths
        var phase = Phase.waiting
        var progress = 0.0
        var message = String(localized: "더빙 준비 중")
        /// 다 만든 영상입니다.
        var output: URL?
        var isActive: Bool { [.waiting, .running, .stopping].contains(phase) }
        var name: String { video.lastPathComponent }
    }

    private(set) var items: [Item] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var connection: NSXPCConnection?

    func item(_ id: UUID?) -> Item? { id.flatMap { id in items.first { $0.id == id } } }
    var isActive: Bool { items.contains(where: \.isActive) }

    func start(jobID: UUID, video: URL, options: ProcessingOptions, paths: AppPaths) {
        guard item(jobID)?.isActive != true else { return }
        items.removeAll { $0.id == jobID || $0.phase == .done }
        items.append(Item(id: jobID, video: video, options: options, paths: paths))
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
        await DubbingServer.prepare()
        let workers = DubbingServer.workers()
        if DubbingServer.chosen == .remote, workers.isEmpty {
            return finish(id, .failed, String(localized: "음성을 만들 수 있는 서버가 연결되어 있지 않습니다."))
        }
        do {
            // 영상이 외장 드라이브에 있으면 북마크를 만드는 데도 오래 걸릴 수 있어 화면 밖에서 합니다.
            let payload = try await Task.detached(priority: .utility) {
                let workspace = item.paths.workspace(for: id)
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
                let bookmark = try? item.video.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
                return try WireCodec.encode(StartJobRequest(
                    jobID: id, mediaURL: item.video, securityScopedBookmark: bookmark, options: item.options,
                    databaseURL: item.paths.database, workspaceURL: workspace, speechWorkers: workers, speechOnly: true))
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
                    return finish(id, self.item(id)?.phase == .stopping ? .stopping : .done, snapshot.message)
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

    private func finish(_ id: UUID, _ phase: Phase, _ message: String) {
        // 스스로 중단한 것은 알릴 필요가 없어 막대에서 뺍니다.
        if phase == .stopping { items.removeAll { $0.id == id }; return }
        update(id) {
            $0.phase = phase
            $0.message = message
            $0.progress = 1
            let folder = $0.paths.workspace(for: id)
            $0.output = phase == .failed ? nil : $0.options.targetLanguages.map { folder.appending(path: "dubbed-\($0).mp4") }
                .first { FileManager.default.fileExists(atPath: $0.path) }
        }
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

struct DubbingStopButton: View {
    let item: DubbingCenter.Item
    var fills = false

    var body: some View {
        Button(role: .destructive) { DubbingCenter.shared.stop(item.id) } label: {
            Label(item.phase == .stopping ? "중단하는 중…" : "더빙 중단", systemImage: "stop.fill")
                .frame(maxWidth: fills ? .infinity : nil)
        }
        .disabled(item.phase == .stopping)
        .help("지금까지 만든 음성은 남겨 두고 멈춥니다. 번역과 전에 만든 더빙 영상은 그대로입니다")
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
            if item.phase == .running || item.phase == .stopping {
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
                        Button("더빙 영상 보기", systemImage: "play.rectangle") { NSWorkspace.shared.open(output) }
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
