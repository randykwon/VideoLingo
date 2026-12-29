import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 영상이 있는 디스크가 느리게 답해도 화면을 그리는 일이 그 답을 기다리지 않아야 합니다.
/// SlowDisk.c가 메인 스레드의 파일 확인을 기록하고 늦춥니다. 임시 홈과 임시 폴더에서만 돕니다.
@main struct SlowDisk {
  static let root = URL(filePath: "/tmp/vr-slow-disk-" + UUID().uuidString, directoryHint: .isDirectory)

  @MainActor static func main() {
    setvbuf(stdout, nil, _IONBF, 0)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    // 화면이 디스크를 계속 기다리면 끝나지 않으므로 시간을 정해 둡니다.
    Thread.detachNewThread {
      sleep(120)
      print("FAIL 2분 안에 끝나지 않음")
      try? FileManager.default.removeItem(at: root)
      exit(1)
    }
    Task { do { try await run() } catch { print("FAIL", error); try? FileManager.default.removeItem(at: root); exit(1) } }
    app.run()
  }

  @MainActor static func run() async throws {
    let env = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier == nil, env["CFFIXED_USER_HOME"].map(URL.applicationSupportDirectory.path.hasPrefix) == true,
          let armSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "slow_disk_arm"),
          let hitSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "slow_disk_hits") else {
      print("FAIL 임시 홈과 SlowDisk.c가 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let arm = unsafeBitCast(armSymbol, to: (@convention(c) (Int32, Int32) -> Void).self)
    let hits = unsafeBitCast(hitSymbol, to: (@convention(c) () -> Int32).self)
    let fm = FileManager.default, domain = ProcessInfo.processInfo.processName
    let delay = Int32(env["DELAY_MS"] ?? "") ?? 100
    var failed = false
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failed = true } }
    let clip = URL(filePath: CommandLine.arguments[1])
    for folder in ["첫 폴더", "둘째 폴더"] {
      let folder = root.appending(path: folder)
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      for n in 1...40 { try fm.copyItem(at: clip, to: folder.appending(path: "영상 \(n).mp4")) }
    }
    let first = root.appending(path: "첫 폴더"), second = root.appending(path: "둘째 폴더")
    UserDefaults.standard.removePersistentDomain(forName: domain)
    UserDefaults.standard.set([first.path, second.path], forKey: "mediaLibraryFolderPaths")
    let library = MediaLibrary.shared, model = AppModel(autoloadLastVideo: false)
    model.playerMode = .viewing
    model.setViewingMultiView(true)
    @MainActor func show<V: View>(_ view: V) -> NSWindow {
      let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1500, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentViewController = NSHostingController(rootView: view.environment(model).environment(ThemeManager.shared)
        .environment(\.locale, Locale(identifier: "ko")).frame(minWidth: 1400, minHeight: 800))
      window.orderFrontRegardless()
      return window
    }
    let window = show(ContentView())
    defer { window.close() }
    for _ in 0..<200 where library.items.count < 80 || library.isScanning { try await Task.sleep(for: .milliseconds(100)) }
    check(library.items.count == 80, "라이브러리에 영상 \(library.items.count)개")
    let items = library.items
    model.multiView.addVideos(Array(items.prefix(3).map(\.videoURL)), autoPlay: true)
    try await Task.sleep(for: .seconds(3))

    /// 확인 한 번에 0.1초가 걸리는 디스크에서 일을 시키고, 메인 스레드가 디스크를 기다렸는지 봅니다.
    @MainActor func quiet(_ what: String, _ work: () async throws -> Void) async throws {
      arm(1, delay)
      try await work()
      try await Task.sleep(for: .seconds(1.5))
      let count = hits()
      arm(0, 0)
      check(count == 0, "\(what) · 화면이 디스크를 기다린 횟수 \(count)")
    }
    try await quiet("멀티뷰 재생") {}
    try await quiet("영상이 늘어 목록이 바뀜") {
      let added = second.appending(path: "새 영상.mp4")
      try await Task.detached { try FileManager.default.copyItem(at: clip, to: added) }.value
      for _ in 0..<60 where library.items.count < 81 { try await Task.sleep(for: .milliseconds(100)) }
      check(library.items.count == 81, "새 영상이 목록에 나타남")
    }
    try await quiet("폴더를 골라 봄") {
      model.playerFolderPath = library.items[0].rootPath
      try await Task.sleep(for: .seconds(1))
      model.playerFolderPath = ""
    }
    try await quiet("크게 보기와 배치 바꾸기") {
      model.multiView.maximizedTileID = model.multiView.tiles[1].id
      try await Task.sleep(for: .milliseconds(500))
      model.multiView.maximizedTileID = nil
      model.multiView.applyPreset(.dualSpotlight)
      try await Task.sleep(for: .milliseconds(500))
      model.multiView.applyPreset(.spotlight)
    }
    try await quiet("멀티뷰에 영상 추가") { model.multiView.addVideos([items[5].videoURL], autoPlay: true) }
    try await quiet("중복 정리 창") {
      model.multiView.openDuplicateManager(focusing: items[0].videoURL)
      try await Task.sleep(for: .seconds(1.5))
      model.multiView.showingDuplicateManager = false
    }
    model.setViewingMultiView(false)
    try await quiet("영상 하나 열기") { model.playLibraryVideo(items[7].videoURL) }
    try await quiet("영상 하나 재생") {}
    print(failed ? "FAIL SlowDisk" : "PASS SlowDisk")
    try? fm.removeItem(at: root)
    UserDefaults.standard.removePersistentDomain(forName: domain)
    exit(failed ? 1 : 0)
  }
}
