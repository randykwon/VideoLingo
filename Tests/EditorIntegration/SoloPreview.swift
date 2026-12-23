import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 트랙 하나만 보기(S)가 볼 영상이 없는 트랙에 켜져 V1까지 검게 가리지 않는지 봅니다.
@main struct Check {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let app = AppModel(autoloadLastVideo: false)
    let e = app.editor
    defer { e.teardown() }
    var failed = false
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failed = true } }
    let path = CommandLine.arguments[1]
    e.project = VideoEditProject(clips: [VideoClipSegment(sourcePath: path, sourceDuration: 12)])
    e.duration = 12
    let root = VideoEditorWorkspaceView().environment(app).environment(ThemeManager.shared).frame(width: 1450, height: 1030)
    let host = NSHostingView(rootView: root)
    let window = NSWindow(
      contentRect: NSRect(x: -3000, y: 0, width: 1450, height: 1030), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderBack(nil)
    try await Task.sleep(for: .milliseconds(300))
    e.setPreviewLayoutMode(.single)
    e.showsTrackMonitor = false

    /// V1 자리에 흰색을 두고 위 레이어를 겹쳤을 때 V1이 보이는지.
    func showsV1() -> Bool {
      let view = ZStack { Color.white; EditorOverlayPreviewLayer(editor: e) { _ in } }.frame(width: 80, height: 45)
      guard let image = ImageRenderer(content: view).cgImage else { return false }
      let color = NSBitmapImageRep(cgImage: image).colorAt(x: 8, y: 8)?.usingColorSpace(.sRGB)
      return (color?.redComponent ?? 0) > 0.9
    }

    e.addEmptyVideoLane()
    let lane = e.displayedVideoLanes[0].id
    check(showsV1(), "처음에는 V1이 보임")
    e.toggleSoloVideoTrack(.videoOverlay(lane))
    check(showsV1() && e.soloVideoTrackName == nil, "빈 V2에서 S를 눌러도 V1이 보임: \(e.statusMessage)")
    e.soloVideoTrack = .videoOverlay(lane)
    check(showsV1() && e.soloVideoTrackName == nil, "빈 트랙이 단독 보기로 남아 있어도 V1이 보임")
    e.soloVideoTrack = nil

    var layer = VideoOverlayClip(
      sourcePath: path, displayName: "V2", sourceDuration: 12, sourceStart: 0, sourceEnd: 4,
      timelineStart: 5, layout: .fullCutaway, cornerRadius: 0, isMuted: true)
    layer.laneID = lane
    e.project.overlayClips = [layer]
    try await Task.sleep(for: .milliseconds(200))
    e.toggleSoloVideoTrack(.videoOverlay(lane))
    check(e.soloVideoTrackName == "V2" && !showsV1(), "영상이 있는 V2는 단독 보기가 됨: 이름 \(e.soloVideoTrackName ?? "없음") · V1 보임 \(showsV1())")
    e.setMPVEngineEnabled(true)
    try await Task.sleep(for: .milliseconds(1200))
    print("참고 mpv", e.isUsingMPVEngine)
    if let out = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
      host.cacheDisplay(in: host.bounds, to: image)
      try? image.representation(using: .png, properties: [:])?.write(to: URL(filePath: out).appending(path: "solo.png"))
    }
    e.project.overlayClips[0].videoHidden = true
    try await Task.sleep(for: .milliseconds(200))
    check(showsV1() && e.soloVideoTrackName == nil, "V2를 숨기면 V1이 보임")
    e.project.overlayClips = []
    try await Task.sleep(for: .milliseconds(200))
    check(showsV1() && e.soloVideoTrackName == nil, "V2 영상을 지우면 V1이 보임")
    e.toggleSoloVideoTrack(.mainVideo)
    check(showsV1() && e.soloVideoTrackName == "V1", "V1만 보기")
    print(failed ? "FAIL" : "PASS")
    exit(failed ? 1 : 0)
  }
}
