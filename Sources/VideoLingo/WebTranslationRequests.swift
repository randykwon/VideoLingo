import Foundation
import VideoLingoCore

/// 웹 공유 페이지에서 보낸 번역 요청을 대량 번역 대기열로 옮깁니다.
/// 웹서버는 앱과 다른 프로세스로도 돌기 때문에 둘은 이 폴더의 파일로만 주고받습니다.
struct WebTranslationMailbox: Sendable {
    struct Status: Codable, Equatable, Sendable {
        /// waiting · working · paused · failed · done, 앱이 아직 받지 않은 요청은 saved
        var state: String
        var progress: Double?
    }

    private struct Request: Codable { var path: String }
    private struct Board: Codable { var pid: Int32; var items: [String: Status] }

    let directory: URL
    init(directory: URL = PlaybackAddress().directory) { self.directory = directory }

    private var inbox: URL { directory.appending(path: "translation-requests", directoryHint: .isDirectory) }
    private var board: URL { directory.appending(path: "translation-status.json") }

    // MARK: 웹서버 쪽

    /// 영상마다 파일 하나라서 여러 번 눌러도 요청은 하나입니다.
    func submit(id: String, video: URL) throws {
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(Request(path: video.path)).write(to: inbox.appending(path: id + ".json"), options: .atomic)
    }

    func statuses() -> [String: Status] {
        var result: [String: Status] = [:]
        // 앱이 꺼졌으면 마지막 진행률은 더 이상 맞지 않습니다.
        if let data = try? Data(contentsOf: board), let saved = try? JSONDecoder().decode(Board.self, from: data), kill(saved.pid, 0) == 0 {
            result = saved.items
        }
        for id in pendingIDs() where !["waiting", "working"].contains(result[id]?.state) { result[id] = Status(state: "saved") }
        return result
    }

    private func pendingIDs() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
    }

    // MARK: 앱 쪽

    /// 요청을 꺼내면서 지웁니다. 그사이 사라진 영상은 버립니다.
    func takeRequests() -> [URL] {
        pendingIDs().sorted().compactMap { id in
            let file = inbox.appending(path: id + ".json")
            defer { try? FileManager.default.removeItem(at: file) }
            guard let data = try? Data(contentsOf: file), let request = try? JSONDecoder().decode(Request.self, from: data) else { return nil }
            let url = URL(filePath: request.path)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    func publish(_ items: [String: Status]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(Board(pid: getpid(), items: items)).write(to: board, options: .atomic)
    }
}

/// 앱이 켜져 있는 동안 요청을 받아 대기열에 넣고 진행 상태를 웹 페이지에 알립니다.
@MainActor
final class WebTranslationReceiver {
    static let shared = WebTranslationReceiver()
    private let mailbox = WebTranslationMailbox()
    private var task: Task<Void, Never>?
    private var published: [String: WebTranslationMailbox.Status]?
    private var ids: [URL: String] = [:]

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                self?.exchange()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func exchange() {
        let batch = BatchProcessor.shared
        for url in mailbox.takeRequests() { batch.enqueue(url, options: batch.currentOptions) }
        var items: [String: WebTranslationMailbox.Status] = [:]
        for item in batch.items {
            let id = ids[item.url] ?? SharedMovie.id(for: item.url)
            ids[item.url] = id
            if let queue = batch.queueState(for: item.url) {
                let state = queue.failure != nil ? "failed" : batch.isPaused && !item.isProcessing ? "paused" : item.isProcessing ? "working" : "waiting"
                items[id] = .init(state: state, progress: item.isProcessing ? (queue.progress * 100).rounded() / 100 : nil)
            } else if item.status == .completed {
                items[id] = .init(state: "done")
            }
        }
        guard items != published else { return }
        if (try? mailbox.publish(items)) != nil { published = items }
    }
}
