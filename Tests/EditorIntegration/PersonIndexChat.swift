import AppKit
import VideoLingoCore

@testable import VAutoLang

/// 챗봇에 "각 인물을 찾아 색인을 해줘"를 넣으면 스캔이 끝까지 돌고 편집은 그대로인지 확인합니다.
/// 얼굴이 없는 영상이면 이유를 알려 주고, 중지하면 스캔도 함께 멈춰야 합니다.
@main struct PersonIndexCheck {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    let folder = FileManager.default.temporaryDirectory.appending(path: "personindex-\(UUID().uuidString)")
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
    // 영상 길이를 읽기 전에는 1초짜리 임시 클립입니다.
    for _ in 0..<100 where (editor.project.clips.first?.sourceDuration ?? 0) < 10 { try await Task.sleep(for: .milliseconds(50)) }
    let before = editor.project
    let chat = editor.editChat
    chat.speakReplies = false

    chat.draft = "각 인물을 찾아 색인을 해줘"
    chat.submit(editor, app: app)
    for _ in 0..<100 where !editor.isScanningPeople && chat.busy { try await Task.sleep(for: .milliseconds(5)) }
    if editor.isScanningPeople {
      chat.cancel(editor)
      for _ in 0..<60 where editor.isScanningPeople { try await Task.sleep(for: .milliseconds(50)) }
      check(1, !editor.isScanningPeople && !chat.busy && editor.completedPersonScans == 0)
    }

    chat.draft = "각 인물을 찾아 색인을 해줘"
    chat.submit(editor, app: app)
    for _ in 0..<1000 where chat.busy { try await Task.sleep(for: .milliseconds(50)) }
    guard let answer = chat.messages.last else { return check(2, false) }
    print(answer.text, answer.steps.map { "\($0.succeeded) \($0.summary) \($0.detail ?? "")" }, answer.people.map(\.name))
    check(3, !chat.busy && !answer.user && editor.completedPersonScans == 1)
    check(4, answer.people.isEmpty == editor.recognizedPeople.isEmpty)
    check(5, !answer.people.isEmpty || answer.steps.contains { !$0.succeeded && $0.detail?.contains("얼굴") == true })
    check(6, editor.project.clips == before.clips && !answer.canUndoAction)
    let data = Data(#"{"entities":{"Q1":{"labels":{"ko":{"value":"김가람"}},"claims":{"P31":[{"mainsnak":{"datavalue":{"value":{"id":"Q5"}}}}]}}}}"#.utf8)
    guard let hit = try PersonLookup.matches(entities: data, order: ["Q1"], query: "김가람").matches.first else {return check(7, false)}
    let faces = (1...11).map { RecognizedPerson(name: "인물 \($0)", colorHex: "#CCCCCC", appearances: []) }
    editor.recognizedPeople = faces
    let fill = editor.personAutoFill
    check(8, PersonAutoFill.targets(faces).count == 11)
    let verified = PersonSuggestion(match: hit, canAutoFill: true)
    fill.apply([faces[0].id: verified, faces[1].id: verified], editor: editor)
    check(9, editor.recognizedPeople == faces)
    fill.apply([faces[10].id: .init(match: hit)], editor: editor)
    check(10, editor.recognizedPeople == faces)
    fill.apply([faces[10].id: verified], editor: editor)
    check(11, editor.recognizedPeople[10].profile == hit.profile && editor.recognizedPeople[10].name == hit.name)
    editor.undoPersonEdit()
    check(12, editor.recognizedPeople == faces)
    await editor.personScanVersionSaveTask?.value
    try? FileManager.default.removeItem(at: folder)
    print("person index ok")
    exit(0)
  }

  static func check(_ code: Int32, _ ok: Bool) {
    if !ok { print("실패", code); exit(code) }
  }
}
