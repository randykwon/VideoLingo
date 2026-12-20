import SwiftUI
import VideoLingoCore

@testable import VAutoLang

@main struct Check {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let app = AppModel(autoloadLastVideo: false)
    let e = app.editor
    defer { e.teardown() }
    guard CommandLine.arguments.count > 1 else { exit(1) }
    let clip = VideoClipSegment(sourcePath: CommandLine.arguments[1], sourceDuration: 12)
    let base = VideoEditProject(clips: [clip])
    e.project = base
    e.duration = 12
    let root = VideoEditorWorkspaceView().environment(app).frame(width: 1450, height: 1030)
    let host = NSHostingView(rootView: root)
    let window = NSWindow(
      contentRect: NSRect(x: -3000, y: 0, width: 1450, height: 1030), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderBack(nil)
    try await Task.sleep(for: .milliseconds(300))
    e.addEmptyVideoLane()
    e.addEmptyVideoLane()
    e.timelineOnly = true
    try await Task.sleep(for: .milliseconds(500))
    let lanes = e.displayedVideoLanes.map { $0.id }
    let frames = lanes.compactMap { e.videoRowFrames[$0] }
    print("rows", frames)
    guard frames.count == 3 else { exit(2) }
    for i in 0...2 {
      guard e.videoRow(at: CGPoint(x: frames[i].midX, y: frames[i].midY)) == lanes[i] else {
        exit(3)
      }
    }
    let x = frames[0].minX + 42
    let y = frames[0].maxY + 58
    func mouse(_ type: NSEvent.EventType, _ top: Double) {
      let point = host.convert(NSPoint(x: x, y: top), to: nil)
      if let ev = NSEvent.mouseEvent(
        with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
      {
        window.sendEvent(ev)
      }
    }
    mouse(.leftMouseDown, y)
    for j in 1...8 {
      mouse(.leftMouseDragged, y + (frames[2].midY - y) * Double(j) / 8)
      try await Task.sleep(for: .milliseconds(30))
    }
    print("hover", e.hoveredVideoRow == lanes[2])
    mouse(.leftMouseUp, frames[2].midY)
    try await Task.sleep(for: .milliseconds(240))
    print("V1 to V4", e.displayedVideoLanes[2].items.count, e.statusMessage)
    guard e.displayedVideoLanes[2].items.count == 1 else { exit(4) }
    for idx in [0, 1, 2] {
      let origin = e.videoRowFrames[e.project.overlayClips[0].lane]!.midY
      let dest = frames[idx].midY
      mouse(.leftMouseDown, origin)
      for j in 1...8 {
        mouse(.leftMouseDragged, origin + (dest - origin) * Double(j) / 8)
        try await Task.sleep(for: .milliseconds(35))
      }
      mouse(.leftMouseUp, dest)
      try await Task.sleep(for: .milliseconds(180))
      print("to", idx + 2, e.displayedVideoLanes.map { $0.items.count })
      guard e.displayedVideoLanes[idx].items.count == 1 && e.project.overlayClips.count == 1 else {
        exit(Int32(5 + idx))
      }
    }
    window.close()
  }
}
