import AppKit
import SwiftUI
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
    // 규칙이 놓친 말이 진짜 모델 서버를 켜면 다른 앱이 쓰는 서버를 끄게 되므로, 아무도 없는 주소로 묶습니다.
    editor.aiEditPreference.mode = .customEndpoint
    editor.aiEditPreference.customEndpoint = "http://127.0.0.1:9/v1"
    editor.aiEditPreference.customModel = "none"
    for _ in 0..<100 where (editor.project.clips.first?.sourceDuration ?? 0) < 10 { try await Task.sleep(for: .milliseconds(50)) }
    let chat = editor.editChat, store = chat.store
    chat.speakReplies = false
    chat.proactive = false
    chat.attach(editor)
    func ask(_ text: String) async throws {
      chat.draft = text
      chat.submit(editor, app: app)
      // "영상 정보"는 표본 화면과 글자를 실제로 분석하므로 바쁠 때는 몇 초 걸립니다.
      let start = ContinuousClock.now
      while chat.busy, ContinuousClock.now - start < .seconds(40) { try await Task.sleep(for: .milliseconds(20)) }
      if ContinuousClock.now - start > .seconds(2) { print("기다림", text, ContinuousClock.now - start) }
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
    chat.createRoom(editor, app: app)
    let a = chat.record.id
    chat.updateChat(a) { $0.title = "하이라이트"; $0.isRenamed = true }
    chat.draft = "첫 방 초안"
    let plan = AIEditPlan(summary: "첫 방 편집안", operations: [
        .init(kind: .keepRanges([.init(start: 1, end: 4)]), reason: "검토")
    ], engineLabel: "rooms")
    editor.stageAIPlan(plan, for: editor.project)
    chat.createRoom(editor, app: app)
    let b = chat.record.id
    check(12, a != b && chat.openRooms.suffix(2) == [a,b] && chat.draft.isEmpty && editor.pendingAIPlan == nil)
    try await ask("기능 위키 노이즈")
    chat.draft = "두 번째 초안"
    chat.openChat(a, editor: editor, app: app)
    check(13, chat.record.title == "하이라이트" && chat.messages.isEmpty && chat.draft == "첫 방 초안" && editor.pendingAIPlan?.summary == "첫 방 편집안")
    chat.closeRoom(a, editor: editor, app: app)
    check(14, chat.record.id == b && chat.draft == "두 번째 초안" && chat.messages.count == 2 && store.chat(a) != nil && !chat.openRooms.contains(a))
    chat.openChat(a, editor: editor, app: app)
    check(15, chat.draft == "첫 방 초안" && editor.pendingAIPlan != nil)
    chat.startNewChat(editor, app: app, isPrivate: true)
    chat.draft = "시크릿 초안"
    let secret = chat.record.id
    chat.openChat(b, editor: editor, app: app)
    store.flush()
    let restored = EditChatStore(directory: directory)
    check(16, restored.layout(project.id)?.selected == b && restored.layout(project.id)?.ids == chat.openRooms)
    check(17, restored.draft(a) == "첫 방 초안" && restored.draft(b) == "두 번째 초안" && restored.draft(secret).isEmpty && restored.chat(secret) == nil)
    chat.reset()
    chat.attach(editor)
    check(18, chat.record.id == b && chat.draft == "두 번째 초안" && chat.openRooms.contains(a))
    chat.deleteChat(a, editor: editor)
    check(19, store.chat(a) == nil && store.draft(a).isEmpty && !chat.openRooms.contains(a))
    chat.receiveDictation("기능 위키 노이즈")
    chat.submit(editor, app: app)
    check(20, chat.messages.suffix(2).allSatisfy(\.voiceInput))
    try await ask("기능 위키 무음")
    check(21, chat.messages.suffix(2).allSatisfy { !$0.voiceInput })
    try await ask("음성 대화 목록")
    check(22, chat.showsChats && chat.historyMode == .voice)
    store.flush()
    let saved = EditChatStore(directory: directory)
    check(23, saved.chat(b)?.exchanges(voiceOnly: true).count == 1)
    chat.showsChats = false
    try await ask("영상 정보")
    check(24, chat.messages.last?.text.contains("표본 화면") == true)
    // 이 영상에서 정한 것은 새 채팅방에서도 이어지고, 시크릿 채팅에는 쓰지 않습니다.
    chat.createRoom(editor, app: app)
    chat.say("자막 노란색으로 바꿔줘", user: true)
    chat.say("완료", steps: [.init(summary: "자막 색", succeeded: true)])
    check(25, chat.memories.filter(\.isMidTerm).map(\.text) == ["자막 노란색으로 바꿔줘"])
    chat.createRoom(editor, app: app)
    try await ask("뭘 기억하고 있어?")
    check(26, chat.messages.last?.text.contains("이 영상에서 정한 것\n• 자막 노란색으로 바꿔줘") == true)
    store.flush()
    check(27, EditChatStore(directory: directory).memory.items.contains(where: \.isMidTerm))
    if let out = ProcessInfo.processInfo.environment["SHOTS"] {
      let view = NSHostingView(rootView: EditChatMemorySheet(editor: editor).environment(app).background(.background))
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 680), styleMask: [.titled], backing: .buffered, defer: false)
      window.contentView = view
      try await Task.sleep(for: .milliseconds(600))
      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
      view.cacheDisplay(in: view.bounds, to: rep)
      try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: out).appending(path: "memory.png"))
    }
    chat.startNewChat(editor, app: app, isPrivate: true)
    check(28, chat.memories.isEmpty)
    print("voice transcript, text history and sampled video evidence ok")
    print("multi-room tabs, drafts, proposals, private mode and restore ok")
    try? FileManager.default.removeItem(at: folder)
    try? FileManager.default.removeItem(at: directory)
    print("chat history ok")
    exit(0)
  }

  static func check(_ code: Int32, _ ok: Bool) {
    if !ok { print("실패", code); exit(code) }
  }
}
