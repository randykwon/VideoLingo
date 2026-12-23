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
    let urls = (1...17).map { folder.appending(path: "영상 \($0).mp4") }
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
    check(model.multiView.tiles.count == 16, "멀티 뷰에 영상 16개까지만")
    check(!model.multiView.canAddMore && model.multiView.statusBanner?.contains("16") == true, "17번째는 안내와 함께 막힘")
    for preset in [MultiViewLayoutPreset.autoGrid, .dualSpotlight, .spotlight, .verticalStack] {
      model.multiView.applyPreset(preset)
      await snapshot("multi16-\(preset.rawValue)", width: 1600)
    }
    model.multiView.applyPreset(.autoGrid)
    await snapshot("multi16-small", width: 900)
    // 16개를 한꺼번에 틀어 모두 실제로 진행하는지 봅니다.
    model.multiView.setPlaybackRateAll(1)
    model.multiView.restartAllFromBeginning()
    try? await Task.sleep(for: .seconds(3))
    let before = model.multiView.tiles.map { $0.player.currentTime().seconds }
    try? await Task.sleep(for: .seconds(3))
    let moved = zip(model.multiView.tiles, before).map { $0.player.currentTime().seconds - $1 }
    check(moved.allSatisfy { $0 > 2.5 }, "16개 동시 재생 3초 동안 진행: \(moved.map { ($0 * 10).rounded() / 10 })")
    model.multiView.clearAll()

    // 소리를 끈 화면은 소리 장치를 쓰지 않아야 합니다(여러 개가 서로 기다리다 앱이 멈춘 적이 있음).
    let loud = (1...4).map { folder.appending(path: "소리 \($0).mp4") }
    for url in loud { try! FileManager.default.copyItem(at: URL(filePath: CommandLine.arguments[2]), to: url) }
    model.multiView.addVideos(loud, autoPlay: true)
    let tiles = model.multiView.tiles
    tiles[0].volume = 0.01
    func audible() -> [Int] {
      tiles.indices.filter { i in tiles[i].player.currentItem?.tracks.contains { $0.assetTrack?.mediaType == .audio && $0.isEnabled } == true }
    }
    func settles(_ want: [Int], _ what: String) async {
      for _ in 0..<30 where audible() != want { try? await Task.sleep(for: .milliseconds(100)) }
      check(audible() == want, "\(what): 소리 트랙이 켜진 화면 \(audible())")
    }
    await settles([0], "처음에는 첫 화면만")
    tiles[2].volume = 0.01
    await settles([0, 2], "음량을 올린 화면은 소리가 켜짐")
    model.multiView.soloAudio(for: tiles[1].id)
    tiles[1].volume = 0.01
    await settles([1], "솔로")
    // 4초짜리 영상이 한 바퀴 돌아도 그대로인지
    try? await Task.sleep(for: .seconds(5))
    await settles([1], "반복 재생 뒤")
    check(tiles.allSatisfy(\.isPlaying), "소리를 꺼도 계속 재생")
    tiles[1].volume = 0
    await settles([], "음량 0")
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
