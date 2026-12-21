import AppKit
import VideoLingoCore

@testable import VAutoLang

/// 대화 저장·새 채팅·기억·시크릿 채팅을 모델 없이 확인합니다. 번들이 없는 실행 파일이라 저장은 임시 폴더에 합니다.
@main struct ChatHistoryCheck {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    let folder = URL.temporaryDirectory.appending(path: "chathistory-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let media = folder.appending(path: "a.mp4")
    try FileManager.default.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: media)
    let app = AppModel(autoloadLastVideo: false)
    app.mediaURL = media
    let editor = app.editor
    editor.syncFromAppModel(app)
    for _ in 0..<100 where (editor.project.clips.first?.sourceDuration ?? 0) < 10 { try await Task.sleep(for: .milliseconds(50)) }
    let chat = editor.editChat, store = chat.store
    chat.speakReplies = false
    chat.proactive = false
    chat.attach(editor)
    func ask(_ text: String) async throws {
      chat.draft = text
      chat.submit(editor, app: app)
      for _ in 0..<200 where chat.busy { try await Task.sleep(for: .milliseconds(20)) }
    }

    try await ask("자막은 노란색으로 기억해 줘")
    try await ask("2초로 이동해줘")
    check(1, store.chats.count == 1 && chat.messages.count == 4 && chat.memories.map(\.text) == ["자막은 노란색으로"])
    let first = chat.record.id
    chat.startNewChat(editor, app: app)
    check(2, chat.messages.isEmpty && store.chats.count == 1 && chat.memories.count == 1)
    try await ask("이 영상은 쇼츠용이라고 기억해 줘")
    check(3, store.chats.count == 2 && chat.memories.count == 2 && store.memory.items.last?.projectID == editor.project.id)
    try await ask("지난 대화에서 노란색 찾아줘")
    check(4, chat.messages.last?.chats == [first])

    chat.openChat(first, editor: editor, app: app)
    check(5, chat.messages.count == 4 && chat.record.title == "자막은 노란색으로 기억해 줘")

    let project = editor.project
    editor.project = VideoEditProject()
    check(6, chat.messages.isEmpty)
    editor.project = project
    chat.attach(editor)
    check(7, !chat.messages.isEmpty)

    chat.startNewChat(editor, app: app, isPrivate: true)
    let memory = store.memory
    try await ask("고양이를 좋아한다고 기억해 줘")
    check(8, chat.isPrivate && store.chats.count == 2 && store.memory == memory && chat.memories.isEmpty)

    store.flush()
    let directory = URL.temporaryDirectory.appending(path: "VideoLingoChats-\(ProcessInfo.processInfo.processIdentifier)")
    let again = EditChatStore(directory: directory)
    check(9, again.chats == store.chats && again.memory == store.memory)

    chat.openChat(first, editor: editor, app: app)
    try await ask("노란색 잊어 줘")
    check(10, chat.memories.map(\.text) == ["이 영상은 쇼츠용"])
    chat.deleteChat(first, editor: editor)
    check(11, chat.messages.isEmpty && store.chats.count == 1)
    try? FileManager.default.removeItem(at: folder)
    try? FileManager.default.removeItem(at: directory)
    print("chat history ok")
    exit(0)
  }

  static func check(_ code: Int32, _ ok: Bool) {
    if !ok { print("실패", code); exit(code) }
  }
}
