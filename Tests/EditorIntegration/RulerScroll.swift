import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 타임라인을 뒤쪽까지 옮긴 채 편집 길이가 짧아지거나 축소돼도 눈금자가 죽지 않는지 봅니다(2026-12-23 충돌 기록).
/// 문제가 있으면 FAIL 출력 없이 프로세스가 죽습니다.
@main struct Check {
  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let app = AppModel(autoloadLastVideo: false)
    let e = app.editor
    defer { e.teardown() }
    func project(_ count: Int) -> VideoEditProject {
      VideoEditProject(clips: (0..<count).map { _ in VideoClipSegment(sourcePath: CommandLine.arguments[1], sourceDuration: 12) })
    }
    let root = VideoEditorWorkspaceView().environment(app).environment(ThemeManager.shared).frame(width: 1450, height: 1030)
    let host = NSHostingView(rootView: root)
    let window = NSWindow(
      contentRect: NSRect(x: -3000, y: 0, width: 1450, height: 1030), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderBack(nil)

    func all(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(all) }
    func draw() {
      host.layoutSubtreeIfNeeded()
      if let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) { host.cacheDisplay(in: host.bounds, to: image) }
    }
    /// 가장 넓은 가로 스크롤(타임라인)을 맨 뒤로 옮기고 그 위치를 돌려줍니다.
    func scrollToEnd() async throws -> CGFloat {
      try await Task.sleep(for: .milliseconds(500))
      guard let timeline = all(host).max(by: { ($0.documentView?.frame.width ?? 0) < ($1.documentView?.frame.width ?? 0) }),
        let document = timeline.documentView
      else { return 0 }
      let x = max(0, document.frame.width - timeline.contentView.bounds.width)
      timeline.contentView.scroll(to: NSPoint(x: x, y: timeline.contentView.bounds.minY))
      timeline.reflectScrolledClipView(timeline.contentView)
      try await Task.sleep(for: .milliseconds(400))
      draw()
      return x
    }

    for name in ["클립을 대부분 지움", "타임라인을 축소", "모두 지움"] {
      e.project = project(20)
      e.duration = 240
      e.pixelsPerSecond = 100
      let x = try await scrollToEnd()
      guard x > 5000 else { print("FAIL 타임라인을 뒤로 옮기지 못함", x); exit(1) }
      print("시도", name, "스크롤", Int(x))
      switch name {
      case "클립을 대부분 지움": e.project = project(1); e.duration = 12
      case "타임라인을 축소": e.pixelsPerSecond = 1
      default: e.project = VideoEditProject(); e.duration = 0
      }
      draw()
      try await Task.sleep(for: .milliseconds(400))
      draw()
      print("OK", name)
    }
    print("PASS")
    exit(0)
  }
}
