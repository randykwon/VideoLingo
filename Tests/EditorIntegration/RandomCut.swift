import AppKit
import VideoLingoCore

@testable import VAutoLang

/// 챗봇에 "v1, v2,v3에서 랜던하게…"를 넣으면 실제 편집기에서 새 영상이 만들어지고 한 번에 되돌아가는지 확인합니다.
@main struct RandomCutCheck {
  @MainActor static func main() async throws {
    let source = URL(filePath: CommandLine.arguments[1])
    _ = NSApplication.shared
    let folder = FileManager.default.temporaryDirectory.appending(path: "randomcut-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let media = try ["a", "b", "c"].map { name in
      let url = folder.appending(path: "\(name).mp4")
      try FileManager.default.copyItem(at: source, to: url)
      return url
    }
    let app = AppModel(autoloadLastVideo: false)
    app.mediaURL = media[0]
    let editor = app.editor
    editor.syncFromAppModel(app)
    // 규칙이 놓친 말이 진짜 모델 서버를 켜면 다른 앱이 쓰는 서버를 끄게 되므로, 검토에만 답하는 흉내 서버로 묶습니다.
    let stub = try await ReviewStub()
    editor.aiEditPreference.mode = .customEndpoint
    editor.aiEditPreference.customEndpoint = stub.endpoint
    editor.aiEditPreference.customModel = "none"
    for _ in 0..<100 where abs(editor.project.totalDuration - 12) > 0.2 { try await Task.sleep(for: .milliseconds(50)) }
    editor.mutateProject { p in
      p.overlayClips = media.dropFirst().enumerated().map { i, url in
        var clip = VideoOverlayClip(sourcePath: url.path, sourceDuration: 12, sourceStart: 0, sourceEnd: 12, layerOrder: i)
        clip.laneID = UUID()
        return clip
      }
    }
    let before = editor.project
    let chat = editor.editChat
    chat.draft = "v1, v2,v3에서 랜던하게 영상을 뽑아서 30초짜리 영상 만들어줘"
    chat.submit(editor, app: app)
    for _ in 0..<200 where chat.busy { try await Task.sleep(for: .milliseconds(50)) }
    let made = editor.project
    check(7, stub.takeCalls() == ["edit_direction", "edit_task_review"])
    for m in chat.messages { print(m.user ? "사용자:" : "도우미:", m.text); for s in m.steps { print("  -", s.succeeded, s.summary, s.detail ?? "") } }
    check(1, abs(made.totalDuration - 30) < 0.2)
    check(2, Set(made.clips.map(\.sourcePath)) == Set(media.map(\.path)))
    check(3, made.overlayClips.isEmpty && editor.canUndo && chat.pendingAgent == nil)
    for _ in 0..<200 where editor.isBuildingPreview { try await Task.sleep(for: .milliseconds(50)) }
    let playable = editor.player.currentItem?.duration.seconds ?? 0
    print("미리보기 길이", playable, "mpv", editor.isUsingMPVEngine)
    check(4, editor.isUsingMPVEngine || abs(playable - 30) < 0.3)
    guard let done = chat.messages.last(where: { $0.canUndoAction }) else { return check(5, false) }
    chat.revert(done.id, editor: editor)
    check(6, editor.project.clips == before.clips && editor.project.overlayClips == before.overlayClips)
    print("random cut ok")
    exit(0)
  }

  static func check(_ code: Int32, _ ok: Bool) {
    if !ok { print("실패", code); exit(code) }
  }
}
