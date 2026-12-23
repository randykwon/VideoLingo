import AppKit
import Foundation
import Network
import VideoLingoCore

@testable import VAutoLang

/// 하이라이트 후보를 고르는 흐름과, 실행 결과를 보고 한 번 고치는 흐름을 정해진 답만 하는 가짜 모델로 봅니다.
final class FakeModel: @unchecked Sendable {
  let listener = try! NWListener(using: .tcp, on: .any)
  private let lock = NSLock()
  private var first = "", second = "", seen: [String] = []
  func plan(_ a: String, then b: String) { lock.withLock { first = a; second = b; seen = [] } }
  var prompts: [String] { lock.withLock { seen } }

  func start() async -> UInt16 {
    listener.newConnectionHandler = { [weak self] link in
      link.start(queue: .global())
      self?.read(link, Data())
    }
    listener.start(queue: .global())
    while listener.port == nil || listener.port == .any { try? await Task.sleep(for: .milliseconds(20)) }
    return listener.port!.rawValue
  }

  private func read(_ link: NWConnection, _ old: Data) {
    link.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
      guard let self else { return }
      var all = old
      if let data { all.append(data) }
      if let gap = all.range(of: Data("\r\n\r\n".utf8)) {
        let head = String(decoding: all[..<gap.lowerBound], as: UTF8.self)
        let size = head.lowercased().firstMatch(of: /content-length: *([0-9]+)/).flatMap { Int($0.1) } ?? 0
        if all.count - gap.upperBound >= size { self.answer(link, head, Data(all[gap.upperBound...])); return }
      }
      if done || error != nil { link.cancel() } else { self.read(link, all) }
    }
  }

  private func answer(_ link: NWConnection, _ head: String, _ body: Data) {
    var status = "404 Not Found", out = Data("{}".utf8)
    if head.contains("chat/completions") {
      let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
      let prompt = (json?["messages"] as? [[String: Any]])?.last?["content"] as? String ?? ""
      let schema = (json?["response_format"] as? [String: Any])?["json_schema"] as? [String: Any]
      let text: String
      switch schema?["name"] as? String {
      // 계획을 세우기 전의 방향 판단과 후보 검토에는 늘 통과로 답하고, 셈에는 넣지 않습니다.
      case "edit_direction":
        text = #"{"goal":"요청한 편집","lookup":"none","query":"","tasks":["요청한 편집"]}"#
      case "edit_task_review":
        let properties = (schema?["schema"] as? [String: Any])?["properties"] as? [String: Any]
        let count = (properties?["decisions"] as? [String: Any])?["minItems"] as? Int ?? 0
        text = #"{"decisions":["# + Array(repeating: #""ok""#, count: count).joined(separator: ",") + #"],"question":""}"#
      default:
        text = lock.withLock { seen.append(prompt); return prompt.contains("실제로 실행해 본 결과") ? second : first }
      }
      status = "200 OK"
      out = try! JSONSerialization.data(withJSONObject: ["choices": [["index": 0, "finish_reason": "stop", "message": ["role": "assistant", "content": text]]]])
    }
    let top = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(out.count)\r\nConnection: close\r\n\r\n"
    link.send(content: Data(top.utf8) + out, completion: .contentProcessed { _ in link.cancel() })
  }
}

@main struct AgentReview {
  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    let folder = URL.temporaryDirectory.appending(path: "agentreview-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let media = folder.appending(path: "a.mp4")
    let made = Process()
    made.executableURL = FFmpegToolLocator.executable(named: "ffmpeg")
    made.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=duration=60:size=320x180:rate=12", "-f", "lavfi", "-i", "sine=frequency=440:duration=60",
                      "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", media.path]
    try made.run(); made.waitUntilExit()
    let model = FakeModel()
    let port = await model.start()
    let app = AppModel(autoloadLastVideo: false)
    app.mediaURL = media
    let editor = app.editor
    editor.syncFromAppModel(app)
    for _ in 0..<100 where (editor.project.clips.first?.sourceDuration ?? 0) < 50 { try await Task.sleep(for: .milliseconds(50)) }
    editor.aiEditPreference.mode = .customEndpoint
    editor.aiEditPreference.customEndpoint = "http://127.0.0.1:\(port)/v1"
    editor.aiEditPreference.customModel = "fake"
    let chat = editor.editChat
    chat.speakReplies = false; chat.proactive = false; chat.autoApply = true
    var base = editor.project
    base.subtitleTracks = [EditableSubtitleTrack(name: "자막", cues: [(2.0, "안녕하세요 제주도입니다"), (14, "이제 이동합니다"), (30, "와 대박 진짜 맛있네요!"), (45, "바다가 보여요"), (55, "구독 부탁드려요")].map { .init(startTime: $0.0, endTime: $0.0 + 2, text: $0.1) })]
    editor.project = base
    chat.startNewChat(editor, app: app, isPrivate: true)
    func wait() async throws { for _ in 0..<900 where chat.busy { try await Task.sleep(for: .milliseconds(50)) } }
    func ask(_ text: String) async throws { chat.draft = text; chat.submit(editor, app: app); try await wait() }
    func check(_ ok: Bool, _ what: String) {
      print(ok ? "OK" : "FAIL", what)
      if !ok { print(chat.messages.suffix(3).map { ($0.text, $0.steps.map(\.summary)) }, "모델 호출", model.prompts.count); try? FileManager.default.removeItem(at: folder); exit(1) }
    }
    func same(_ a: VideoEditProject, _ b: VideoEditProject) -> Bool { var a = a; a.updatedAt = b.updatedAt; return a == b }

    model.plan(#"{"picks":[{"n":2,"why":"바다가 나옴"}]}"#, then: "")
    try await ask("가장 재밌는 부분으로 15초짜리 쇼츠 만들어줘")
    let offered = chat.messages.last!
    check(offered.options.first == "1번으로 만들기" && offered.text.contains("바다가 나옴") && offered.text.contains("맛있네요") && same(editor.project, base), "후보와 이유만 보여 주고 영상은 그대로")
    print(offered.text)
    try await ask("2번 보여줘")
    check(editor.isPlaying && editor.currentTime > 5 && same(editor.project, base) && !chat.messages.last!.options.isEmpty, "미리 재생해도 영상은 그대로")
    editor.pause()
    chat.answer("2번으로 만들기", editor: editor, app: app); try await wait()
    check(abs(editor.project.totalDuration - 15) < 3 && editor.project.aspectPreset == .shortForm9x16 && editor.project.subtitleTracks[0].cues.contains { $0.text.contains("맛있네요") }, "고른 구간만 남고 세로가 됨 (\(editor.project.totalDuration)초)")
    editor.undo()
    check(same(editor.project, base), "한 번에 되돌아옴")
    try await ask("1번으로 만들기")
    check(same(editor.project, base) && chat.messages.last!.text.contains("다시 요청"), "끝난 후보는 다시 쓰지 않음")

    // 시각이 잘못되어 실패한 계획을 결과를 보고 고칩니다.
    let bad = #"{"reply":"나눕니다","actions":[{"tool":"split_at","args":{"time":0.1}}]}"#
    model.plan(bad, then: #"{"reply":"나눕니다","actions":[{"tool":"split_at","args":{"time":20}}]}"#)
    try await ask("적당한 데서 클립 좀 나눠줄래")
    check(editor.project.clips.count == 2 && chat.messages.last!.text.contains("한 번 고쳐") && chat.messages.last!.canUndoAction, "실패한 계획을 고쳐 다시 함")
    check(model.prompts.count == 2 && model.prompts[1].contains("짧은 조각"), "실패한 이유를 모델에게 보여 줌")
    editor.undo()
    check(same(editor.project, base), "고친 뒤에도 한 번에 되돌아옴")

    // 나아지지 않으면 처음 결과를 지킵니다.
    let half = #"{"reply":"나눕니다","actions":[{"tool":"split_at","args":{"time":20}},{"tool":"split_at","args":{"time":0.1}}]}"#
    model.plan(half, then: #"{"reply":"나눕니다","actions":[{"tool":"split_at","args":{"time":0.05}}]}"#)
    try await ask("적당한 데서 클립 좀 나눠줄래")
    check(editor.project.clips.count == 3 && !chat.messages.last!.text.contains("한 번 고쳐"), "나아지지 않으면 처음 결과를 지킴")
    editor.undo()
    check(same(editor.project, base), "되돌리기도 한 번")
    // 새로 지우는 계획은 받지 않습니다.
    model.plan(half, then: #"{"reply":"","actions":[{"tool":"split_at","args":{"time":20}},{"tool":"cut_range","args":{"start":0,"end":30}}]}"#)
    try await ask("적당한 데서 클립 좀 나눠줄래")
    check(abs(editor.project.totalDuration - 60) < 0.1 && editor.project.clips.count == 3, "고치면서 새로 지우지는 못함")
    editor.undo()
    // 겹친 자막을 피하려고 원래 자막을 덮어쓰는 계획도 받지 않습니다.
    model.plan(#"{"reply":"","actions":[{"tool":"add_subtitle","args":{"start":30.2,"end":31.5,"text":"먹방 시작"}}]}"#, then: #"{"reply":"","actions":[{"tool":"edit_subtitle","args":{"time":30.5,"text":"먹방 시작"}}]}"#)
    try await ask("먹는 장면에 먹방 시작이라고 자막 좀 띄워줄래")
    check(editor.project.subtitleTracks.flatMap(\.cues).contains { $0.text.contains("맛있네요") } && model.prompts.count <= 3, "고치면서 원래 자막을 덮어쓰지 않음")
    print(chat.messages.last!.text, chat.messages.last!.steps.map(\.summary), model.prompts.count)
    while editor.project != base, editor.canUndo { editor.undo() }
    // 문제가 없으면 모델을 한 번 더 부르지 않습니다.
    model.plan(#"{"reply":"나눕니다","actions":[{"tool":"split_at","args":{"time":20}}]}"#, then: bad)
    try await ask("적당한 데서 클립 좀 나눠줄래")
    check(model.prompts.count == 1 && editor.project.clips.count == 2, "문제가 없으면 한 번만 물음")
    try? FileManager.default.removeItem(at: folder)
    print("PASS")
    exit(0)
  }
}
