import AppKit
import AVFoundation
import VideoLingoCore

@testable import VAutoLang

/// 채팅 도구가 실제 편집기와 내보낸 파일에서 말한 대로 되는지 봅니다: 구간별 색, 소리 크기, 자막 모양, 시각을 정한 효과음과 정지 화면.
@main struct ChatTools {
  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    let folder = URL.temporaryDirectory.appending(path: "chattools-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    // 빨간 화면 8초: 흑백이 되면 빨강과 초록 값이 같아집니다.
    let media = folder.appending(path: "red.mp4")
    let made = Process()
    made.executableURL = FFmpegToolLocator.executable(named: "ffmpeg")
    made.arguments = ["-v", "error", "-f", "lavfi", "-i", "color=0xC03020:size=320x180:rate=24:duration=8", "-f", "lavfi", "-i", "sine=frequency=440:duration=8",
                      "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", media.path]
    try made.run(); made.waitUntilExit()
    let app = AppModel(autoloadLastVideo: false)
    app.mediaURL = media
    let editor = app.editor
    editor.syncFromAppModel(app)
    // 규칙이 놓친 말이 진짜 모델 서버를 켜면 다른 앱이 쓰는 서버를 끄게 되므로, 검토에만 답하는 흉내 서버로 묶습니다.
    let stub = try await ReviewStub()
    editor.aiEditPreference.mode = .customEndpoint
    editor.aiEditPreference.customEndpoint = stub.endpoint
    editor.aiEditPreference.customModel = "none"
    for _ in 0..<100 where (editor.project.clips.first?.sourceDuration ?? 0) < 7 { try await Task.sleep(for: .milliseconds(50)) }
    let chat = editor.editChat
    chat.speakReplies = false; chat.proactive = false; chat.autoApply = true
    var p = editor.project
    p.subtitleTracks = [EditableSubtitleTrack(name: "자막", cues: [.init(startTime: 1, endTime: 2, text: "하나"), .init(startTime: 5, endTime: 6, text: "둘")])]
    p.bgmTrack = AudioBGMTrack(sourcePath: media.path, displayName: "음악", sourceDuration: 8, timelineStart: 0, volume: 0.4)
    editor.project = p
    func ask(_ text: String) async throws {
      chat.draft = text
      chat.submit(editor, app: app)
      for _ in 0..<200 where chat.busy { try await Task.sleep(for: .milliseconds(50)) }
    }
    func check(_ ok: Bool, _ what: String) {
      print(ok ? "OK" : "FAIL", what)
      if !ok { print(chat.messages.suffix(2).map(\.text)); exit(1) }
    }
    func pixel(_ asset: AVAsset, _ time: Double, _ composition: AVVideoComposition? = nil) throws -> (r: Int, g: Int, b: Int) {
      let maker = AVAssetImageGenerator(asset: asset)
      maker.requestedTimeToleranceBefore = .zero; maker.requestedTimeToleranceAfter = .zero
      maker.videoComposition = composition
      let color = NSBitmapImageRep(cgImage: try maker.copyCGImage(at: CMTime(seconds: time, preferredTimescale: 600), actualTime: nil)).colorAt(x: 40, y: 40)!
      return (Int(color.redComponent * 255), Int(color.greenComponent * 255), Int(color.blueComponent * 255))
    }

    // 검토를 받지 못하거나 통과하지 못하면 아무것도 바꾸지 않습니다.
    let untouched = editor.project
    editor.aiEditPreference.customEndpoint = "http://127.0.0.1:9/v1"
    try await ask("2초부터 4초까지만 흑백으로 해줘")
    check(editor.project == untouched && chat.messages.last?.text.contains("실패") == true, "모델에 연결하지 못하면 적용하지 않고 알림")
    editor.aiEditPreference.customEndpoint = stub.endpoint
    stub.approve(false)
    try await ask("2초부터 4초까지만 흑백으로 해줘")
    check(editor.project == untouched && chat.messages.last?.text.contains("이대로 할까요?") == true, "검토에서 되물으면 적용하지 않고 물음")
    stub.approve(true)
    _ = stub.takeCalls()

    try await ask("2초부터 4초까지만 흑백으로 해줘")
    check(stub.takeCalls() == ["edit_direction", "edit_task_review"], "두 단계 검토를 거쳐 적용")
    check(editor.project.colorLayers.count == 1, "구간별 색이 조정 레이어로 들어감")
    let built = try await VideoEditCompositionBuilder.build(project: editor.project, useProxies: true)
    let effects = VideoEditCompositionBuilder.makeVideoComposition(for: built, project: editor.project, burnInSubtitles: false, previewHeight: 720)
    let before = try pixel(built.composition, 1, effects), inside = try pixel(built.composition, 3, effects), after = try pixel(built.composition, 5, effects)
    print("미리보기", before, inside, after)
    check(before.r - before.g > 80 && abs(inside.r - inside.g) < 12 && after.r - after.g > 80, "미리보기는 2~4초만 흑백")
    var plain = editor.project
    plain.subtitleTracks = []
    let out = folder.appending(path: "out.mp4")
    _ = try await VideoEditExporter().export(project: plain, to: out, onProgress: { _, _ in })
    let file = AVURLAsset(url: out)
    let e1 = try pixel(file, 1), e3 = try pixel(file, 3), e5 = try pixel(file, 5)
    print("내보낸 파일", e1, e3, e5)
    check(e1.r - e1.g > 80 && abs(e3.r - e3.g) < 12 && e5.r - e5.g > 80 && abs(e3.r - inside.r) < 25, "내보낸 파일도 같은 구간만 흑백이고 밝기가 비슷함")
    editor.undo()
    check(editor.project.colorLayers.isEmpty, "되돌리면 색도 돌아옴")

    try await ask("배경음악 볼륨을 반으로 줄여줘")
    check(editor.project.bgmTrack?.volume == 0.2 && editor.project.clips[0].volume == 1, "배경음악만 40% → 20%")
    try await ask("자막 크게 하고 위로 올려줘")
    check(editor.project.subtitleTracks[0].style.fontSize > 24 && editor.project.subtitleTracks[0].style.positionY < 0.2, "자막이 커지고 위로 감")
    try await ask("6초에 딩동 효과음 넣어줘")
    check(editor.project.audioTracks.contains { abs($0.timelineStart - 6) < 0.05 }, "효과음이 6초에 들어감")
    try await ask("3초에서 2초 동안 멈춰줘")
    check(abs(editor.project.totalDuration - 10) < 0.05, "정지 화면이 들어가 10초가 됨")
    check(editor.project.subtitleTracks[0].cues.map { Int($0.startTime.rounded()) } == [1, 7] && editor.project.audioTracks.contains { abs($0.timelineStart - 8) < 0.05 }, "뒤쪽 자막과 효과음도 2초 밀림")
    try await ask("마지막 자막 지워줘")
    check(editor.project.subtitleTracks[0].cues.map(\.text) == ["하나"] && abs(editor.project.totalDuration - 10) < 0.05, "자막만 지워지고 영상 길이는 그대로")
    print("PASS")
    exit(0)
  }
}
