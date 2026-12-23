import SwiftUI
import VideoLingoCore

@testable import VAutoLang

private final class CheckWindow: NSWindow {
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// 번역·감상·편집을 오갈 때 영상이 끊기거나 검게 비지 않는지 잽니다.
/// 인자: mp4(기본 재생기) mkv(mpv 재생기)
@main struct ModeSwitch {
  @MainActor static func main() {
    setvbuf(stdout, nil, _IONBF, 0)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { do { try await run() } catch { print("FAIL", error); exit(1) } }
    app.run()
  }

  @MainActor static func run() async throws {
    guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"].map(URL.applicationSupportDirectory.path.hasPrefix) == true else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    var failed = false
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failed = true } }

    for (name, path) in [("AVPlayer", CommandLine.arguments[1]), ("mpv", CommandLine.arguments[2])] {
      let model = AppModel(autoloadLastVideo: false)
      model.playerMode = .translation
      let window = CheckWindow(contentRect: NSRect(x: 40, y: 40, width: 1500, height: 950), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentViewController = NSHostingController(rootView: ContentView().environment(model).environment(ThemeManager.shared))
      window.orderBack(nil)
      model.openDownloadedVideo(URL(filePath: path))
      model.playerMode = .translation
      model.playerVolume = 0
      try await Task.sleep(for: .seconds(2))
      if name == "mpv", !model.isUsingMPVEngine { model.setMPVEngineEnabled(true) }
      try await Task.sleep(for: .seconds(1))
      if !model.isPlaying { model.togglePlayback() }
      try await Task.sleep(for: .seconds(1))
      check(model.isPlaying, "\(name): 재생 중")

      /// 전환한 뒤 화면이 다시 움직이기까지 걸린 시간과 주 스레드가 가장 오래 멈춘 시간.
      func go(_ mode: PlayerWorkspaceMode, _ label: String) async throws -> (first: Double, stall: Double) {
        let clock = ContinuousClock(), start = clock.now
        let frames = model.mpvEngine?.renderedFrameCount ?? 0, time = model.player.currentTime().seconds
        model.playerMode = mode
        var last = start, stall = Duration.zero, first: Duration?
        while start.duration(to: clock.now) < .milliseconds(2500) {
          try await Task.sleep(for: .milliseconds(4))
          let now = clock.now
          stall = max(stall, last.duration(to: now)); last = now
          let moving = name == "mpv" ? (model.mpvEngine?.renderedFrameCount ?? 0) > frames + 3 : model.player.currentTime().seconds > time + 0.05
          if first == nil, moving { first = start.duration(to: now) }
        }
        let f = first.map { $0 / .milliseconds(1) } ?? .infinity, s = stall / .milliseconds(1)
        print(String(format: "%@ %@ → 첫 화면 %.0fms, 가장 긴 멈춤 %.0fms, 재생 %@", name, label, f, s, model.isPlaying ? "중" : "멈춤"))
        return (f, s)
      }
      for round in 1...2 {
        for mode in [PlayerWorkspaceMode.viewing, .translation, .editing, .viewing, .editing, .translation] {
          _ = try await go(mode, "\(round) \(mode.title)")
        }
      }
      model.pausePlayback(); model.editor.teardown()
      window.orderOut(nil)
    }
    exit(failed ? 1 : 0)
  }
}
