import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 사이드바를 넓혀 영상 영역이 좁아져도 화면이 창 밖이나 사이드바 밑으로 밀리지 않는지 봅니다.
/// 임시 홈에서만 돕니다.
@main struct MultiViewFit {
  @MainActor static func main() {
    setvbuf(stdout, nil, _IONBF, 0)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { await run() }
    app.run()
  }

  @MainActor static func run() async {
    guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"].map(URL.applicationSupportDirectory.path.hasPrefix) == true else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    var failed = false
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failed = true } }
    let folder = FileManager.default.temporaryDirectory.appending(path: "multi-fit-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let urls = (1...8).map { folder.appending(path: "영상 \($0).mp4") }
    for url in urls { try! FileManager.default.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: url) }

    let model = AppModel(autoloadLastVideo: false)
    func width(_ view: some View, in width: CGFloat) -> CGFloat {
      let controller = NSHostingController(rootView: view.environment(model).environment(ThemeManager.shared)
        .environment(\.locale, Locale(identifier: "ko")))
      return controller.sizeThatFits(in: NSSize(width: width, height: 760)).width
    }
    func snapshot(_ name: String, width: CGFloat) async {
      guard let out = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"] else { return }
      let view = NSHostingView(rootView: ViewingMultiViewWorkspace().environment(model).environment(ThemeManager.shared)
        .environment(\.locale, Locale(identifier: "ko")))
      view.sizingOptions = []
      let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: width, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = view
      window.orderBack(nil)
      try? await Task.sleep(for: .milliseconds(900))
      if let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: image)
        try? image.representation(using: .png, properties: [:])?.write(to: URL(filePath: out).appending(path: name + ".png"))
      }
      window.close()
    }

    model.playerMode = .viewing
    model.setViewingMultiView(true)
    model.multiView.addVideos(Array(urls.prefix(4)), autoPlay: false)
    check(model.multiView.tiles.count == 4, "멀티 뷰에 영상 4개")
    // 1120: 1605 너비 창에서 사이드바를 485로 넓힌 실제 상황
    for available: CGFloat in [1600, 1120, 900, 600, 420] {
      let needed = width(ViewingMultiViewWorkspace(), in: available)
      check(needed <= available + 0.5, "멀티 뷰 · 영역 \(Int(available)) → 필요한 너비 \(Int(needed))")
      await snapshot("multi-\(Int(available))", width: available)
    }
    model.multiView.addVideos(urls, autoPlay: false)
    check(model.multiView.tiles.count == 8, "멀티 뷰에 영상 8개")
    await snapshot("multi8-1120", width: 1120)
    model.multiView.clearAll()
    for available: CGFloat in [1120, 900] {
      let needed = width(VideoEditorWorkspaceView(), in: available)
      print("참고 편집 · 영역 \(Int(available)) → 필요한 너비 \(Int(needed))")
    }
    try? FileManager.default.removeItem(at: folder)
    print(failed ? "FAIL" : "PASS")
    exit(failed ? 1 : 0)
  }
}
