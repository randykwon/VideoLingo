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

  @MainActor static func snapshot(_ window: NSWindow, _ name: String) throws {
    guard let folder = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], let view = window.contentView,
      let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)
    else { return }
    view.cacheDisplay(in: view.bounds, to: image)
    try image.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "mode-\(name).png"))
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
      window.contentViewController = NSHostingController(rootView: ContentView().environment(model).environment(ThemeManager.shared).frame(minWidth: 1050, minHeight: 680))
      window.setContentSize(NSSize(width: 1500, height: 950))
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
        while start.duration(to: clock.now) < .milliseconds(1300) {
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
          let before = model.mpvEngine?.loadCount ?? 0
          let result = try await go(mode, "\(round) \(mode.title)")
          try snapshot(window, "\(name)-\(round)-\(mode.rawValue)")
          if mode == .editing {
            check(!model.isPlaying, "\(name) \(round) 편집: 뒤의 영상은 멈춤")
          } else {
            check(result.first < 700, "\(name) \(round) \(mode.title): 영상이 이어서 나옴")
          }
          // 편집 화면은 처음 들어갈 때 나눠서 만듭니다. 한 번에 만들면 1초 넘게 멈춥니다.
          if round == 1, mode == .editing { check(result.stall < 400, "\(name) 편집 첫 진입: 화면이 얼지 않음 (\(Int(result.stall))ms)") }
          // 나머지는 처음 한 번 화면을 만들어야 하므로 두 번째부터 봅니다.
          if round > 1 { check(result.stall < 300, "\(name) \(round) \(mode.title): 화면이 얼지 않음 (\(Int(result.stall))ms)") }
          check((model.mpvEngine?.loadCount ?? 0) == before, "\(name) \(round) \(mode.title): 파일을 다시 열지 않음")
        }
      }
      // 숨은 편집 화면이 Space를 먹으면 감상 중에 편집 미리보기가 켜집니다.
      model.playerMode = .viewing
      try await Task.sleep(for: .milliseconds(300))
      if let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                      context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49) {
        _ = window.performKeyEquivalent(with: space)
        try await Task.sleep(for: .milliseconds(200))
        if model.editor.isPlaying { print("leak", window.firstResponder as Any) }
        check(!model.editor.isPlaying, "\(name): 숨은 편집 화면은 단축키를 받지 않음")
        model.playerMode = .editing
        try await Task.sleep(for: .milliseconds(600))
        _ = window.performKeyEquivalent(with: space)
        try await Task.sleep(for: .milliseconds(400))
        check(model.editor.isPlaying, "\(name): 보이는 편집 화면은 Space로 재생")
        model.playerMode = .viewing
        try await Task.sleep(for: .milliseconds(300))
        check(!model.editor.isPlaying && model.isPlaying, "\(name): 돌아오면 편집은 멈추고 영상은 재생")
      }
      // 멈춰 둔 영상은 다녀와도 멈춰 있어야 합니다.
      model.pausePlayback()
      try await Task.sleep(for: .milliseconds(400))
      model.playerMode = .editing
      try await Task.sleep(for: .milliseconds(300))
      model.playerMode = .translation
      try await Task.sleep(for: .milliseconds(400))
      check(!model.isPlaying, "\(name): 멈춰 둔 영상은 멈춘 채로 있음")
      model.pausePlayback(); model.editor.teardown()
      window.orderOut(nil)
    }
    exit(failed ? 1 : 0)
  }
}
