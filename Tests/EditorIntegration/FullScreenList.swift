import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

private final class CheckApp: NSApplication {
  override var isActive: Bool { true }
}

private final class CheckWindow: NSWindow {
  override var isKeyWindow: Bool { true }
  override var isMainWindow: Bool { true }
  override var canBecomeKey: Bool { true }
  /// 화면 밖에 둔 창을 macOS가 안으로 끌어오지 않게 합니다.
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// 사이드바 파일 목록이 보이는 채로 전체 화면에 들어가고 나와도 죽지 않는지 봅니다.
/// 화면을 빼앗지 않도록 진짜 전체 화면 대신, macOS가 하는 순서(시작 알림 → 크기 조절 → 레이아웃 → 끝 알림)를 화면 밖 창에 그대로 줍니다.
@main struct FullScreenList {
  @MainActor static func main() {
    setvbuf(stdout, nil, _IONBF, 0)
    let app = CheckApp.shared
    app.setActivationPolicy(.accessory)
    Task { do { try await run() } catch { print("FAIL", error); exit(1) } }
    app.run()
  }

  @MainActor static func tables(in view: NSView?) -> [NSTableView] {
    guard let view else { return [] }
    return (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap { tables(in: $0) }
  }

  @MainActor static func run() async throws {
    guard Bundle.main.bundleIdentifier == nil,
          ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"].map(URL.applicationSupportDirectory.path.hasPrefix) == true else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let fm = FileManager.default, domain = ProcessInfo.processInfo.processName
    let root = URL(filePath: "/private/tmp/vr-full-" + UUID().uuidString, directoryHint: .isDirectory)
    func finish(_ code: Int32) -> Never {
      try? fm.removeItem(at: root)
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    for n in 1...200 { try fm.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: root.appending(path: "영상 \(n).mp4")) }
    UserDefaults.standard.set([root.path], forKey: "mediaLibraryFolderPaths")

    for mode in [PlayerWorkspaceMode.viewing, .translation] {
      let model = AppModel(autoloadLastVideo: false)
      model.playerMode = mode
      let small = NSRect(x: -6000, y: -6000, width: 1200, height: 720), large = NSRect(x: -6000, y: -6000, width: 2560, height: 1400)
      let window = CheckWindow(contentRect: small, styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentViewController = NSHostingController(rootView: ContentView().environment(model).environment(ThemeManager.shared))
      window.setFrame(small, display: true)
      window.orderBack(nil)
      func rows() -> Int { tables(in: window.contentView).map(\.numberOfRows).max() ?? 0 }
      func until(_ done: () -> Bool) async throws { for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(50)) } }
      try await until { rows() >= 200 }
      check(rows() >= 200, "\(mode): 사이드바에 파일 목록이 보임 (\(rows())줄)")

      for round in 1...3 {
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        window.perform(Selector(("_startLiveResize")))
        window.setFrame(large, display: true)
        window.contentView?.layoutSubtreeIfNeeded()
        check(window.inLiveResize, "\(mode) \(round): 크기를 바꾸는 중")
        for _ in 0..<6 { try await Task.sleep(for: .milliseconds(50)); window.contentView?.layoutSubtreeIfNeeded() }
        // 여기서 목록을 없애면 AppKit이 없어지는 목록에 새 행을 요청하다 죽습니다(2026-12-23 충돌 기록).
        check(rows() >= 200 && !model.isTheaterMode, "\(mode) \(round): 크기를 바꾸는 동안 목록을 없애지 않음")
        // 끝 알림이 크기 조절이 끝나기 조금 전에 와도 안전해야 합니다.
        NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
        for _ in 0..<4 { try await Task.sleep(for: .milliseconds(50)); window.contentView?.layoutSubtreeIfNeeded() }
        check(rows() >= 200, "\(mode) \(round): 끝 알림이 먼저 와도 크기 조절이 끝날 때까지 기다림")
        window.perform(Selector(("_endLiveResize")))
        try await until { model.isTheaterMode && rows() == 0 }
        check(model.isTheaterMode && rows() == 0, "\(mode) \(round): 전체 화면에서는 사이드바 없이 영상만")
        NotificationCenter.default.post(name: NSWindow.willExitFullScreenNotification, object: window)
        window.setFrame(small, display: true)
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
        try await until { !model.isTheaterMode && rows() >= 200 }
        check(!model.isTheaterMode && rows() >= 200, "\(mode) \(round): 나오면 목록이 돌아옴")
      }
      // 들어가자마자 나오면 영화관 화면이 남지 않습니다.
      NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: window)
      window.perform(Selector(("_startLiveResize")))
      NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
      NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
      window.perform(Selector(("_endLiveResize")))
      try await Task.sleep(for: .milliseconds(400))
      check(!model.isTheaterMode && rows() >= 200, "\(mode): 바로 나와도 원래 화면")
      window.close()
    }
    print("PASS")
    finish(0)
  }
}
