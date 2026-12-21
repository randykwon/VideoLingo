import Foundation
import VideoLingoCore

/// 편집 도우미의 대화와 기억을 이 Mac에 저장합니다. 대화마다 파일 하나라 한 파일이 깨져도 나머지는 남습니다.
@MainActor @Observable final class EditChatStore {
    static let shared = EditChatStore(directory: defaultDirectory)

    private(set) var chats: [ChatRecord] = []
    var memory = ChatMemory() { didSet { if memory != oldValue { write(memory, to: memoryURL) } } }

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let queue = DispatchQueue(label: "VideoLingo.EditChatStore", qos: .utility)
    private var memoryURL: URL { directory.appending(path: "memory.json") }
    private func url(_ id: UUID) -> URL { directory.appending(path: "Conversations/\(id.uuidString).json") }

    /// 점검용 실행 파일(번들 없음)은 사용자의 대화를 건드리지 않게 임시 폴더를 씁니다.
    private static var defaultDirectory: URL {
        Bundle.main.bundleIdentifier == nil
            ? .temporaryDirectory.appending(path: "VideoLingoChats-\(ProcessInfo.processInfo.processIdentifier)")
            : .applicationSupportDirectory.appending(path: "VideoLingo/Chats")
    }

    init(directory: URL) {
        self.directory = directory
        let files = FileManager.default
        let folder = directory.appending(path: "Conversations")
        try? files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: memoryURL) {
            if let saved = try? JSONDecoder().decode(ChatMemory.self, from: data) {
                memory = saved
            } else {
                // 못 읽는 파일을 덮어써 잃지 않게 옆에 남겨 둡니다.
                try? files.moveItem(at: memoryURL, to: directory.appending(path: "memory-unreadable-\(Int(Date.now.timeIntervalSince1970)).json"))
            }
        }
        let list = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        chats = list.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(ChatRecord.self, from: Data(contentsOf: $0)) }
            .sorted { $0.updated > $1.updated }
    }

    func chat(_ id: UUID) -> ChatRecord? { chats.first { $0.id == id } }

    func save(_ chat: ChatRecord) {
        guard chat.turns.contains(where: \.user) else { return }
        chats.removeAll { $0.id == chat.id }
        chats.insert(chat, at: chats.firstIndex { $0.updated <= chat.updated } ?? chats.endIndex)
        write(chat, to: url(chat.id))
    }

    /// 대화와, 그 대화에서 앱이 만든 기억을 지웁니다.
    func delete(_ id: UUID) {
        chats.removeAll { $0.id == id }
        memory.items.removeAll { $0.chatID == id }
        let file = url(id)
        queue.async { try? FileManager.default.removeItem(at: file) }
    }

    private func write<T: Encodable & Sendable>(_ value: T, to file: URL) {
        queue.async {
            guard let data = try? JSONEncoder().encode(value) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }

    /// 대기 중인 저장을 마칩니다(앱을 끌 때와 점검용).
    func flush() { queue.sync {} }
}
