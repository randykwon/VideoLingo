import AppKit
import AVFoundation
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 영상을 틀어 둔 채 파일을 지워도 재생이 이어지는지, 화면(메인 스레드)이 얼마나 멈추는지 봅니다.
/// 보던 영상을 지우면 다음 영상으로 넘어가고, 지우지 못하면 보던 위치로 돌아와야 합니다.
/// 임시 홈과 임시 폴더에서만 돌며, 이 검사가 만든 파일만 영구 삭제합니다.
@main struct DeleteWhilePlaying {
  static let root = URL(filePath: "/tmp/vr-delete-" + UUID().uuidString, directoryHint: .isDirectory)
  static func clean() {
    chmod(root.appending(path: "잠금").path, 0o755)
    try? FileManager.default.removeItem(at: root)
  }

  @MainActor static func main() {
    setvbuf(stdout, nil, _IONBF, 0)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { do { try await run() } catch { print("FAIL", error); clean(); exit(1) } }
    app.run()
  }

  /// 메인 스레드가 가장 오래 답하지 않은 시간과, 그동안 각 플레이어가 멈춰 있던 가장 긴 시간을 잽니다.
  final class Watch: @unchecked Sendable {
    private let lock = NSLock()
    private var stop = false, worstMain = 0.0, frozen: [Double]
    init(_ players: [AVPlayer]) {
      frozen = .init(repeating: 0, count: players.count)
      nonisolated(unsafe) let players = players
      Thread.detachNewThread { [self] in
        while !lock.withLock({ stop }) {
          let sent = CACurrentMediaTime(), done = DispatchSemaphore(value: 0)
          DispatchQueue.main.async { done.signal() }
          done.wait()
          let late = CACurrentMediaTime() - sent
          lock.withLock { worstMain = max(worstMain, late) }
          usleep(4_000)
        }
      }
      Thread.detachNewThread { [self] in
        var last = players.map { $0.currentTime().seconds }, since = last.map { _ in CACurrentMediaTime() }
        while !lock.withLock({ stop }) {
          let now = CACurrentMediaTime()
          for i in players.indices {
            let time = players[i].currentTime().seconds
            if time != last[i] { last[i] = time; since[i] = now }
            else { lock.withLock { frozen[i] = max(frozen[i], now - since[i]) } }
          }
          usleep(5_000)
        }
      }
    }
    func end() -> (main: Double, players: Double) { lock.withLock { stop = true; return (worstMain, frozen.max() ?? 0) } }
  }

  @MainActor static func run() async throws {
    let env = ProcessInfo.processInfo.environment, support = URL.applicationSupportDirectory.path
    guard Bundle.main.bundleIdentifier == nil, env["CFFIXED_USER_HOME"].map(support.hasPrefix) == true else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let fm = FileManager.default, domain = ProcessInfo.processInfo.processName
    func finish(_ code: Int32) -> Never {
      clean()
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    var failed = false
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failed = true } }
    func ms(_ s: Double) -> String { "\(Int(s * 1000))ms" }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let total = Int(env["LIBRARY_SIZE"] ?? "") ?? 600
    let clips = (1...6).map { root.appending(path: "재생 \($0).mp4") }
    for clip in clips { try fm.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: clip) }
    // 쓰기를 막은 폴더의 영상은 지울 수 없습니다.
    let locked = root.appending(path: "잠금/재생 잠김.mp4")
    try fm.createDirectory(at: locked.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.copyItem(at: clips[0], to: locked)
    chmod(locked.deletingLastPathComponent().path, 0o555)
    let real = 7
    for n in 1...total { fm.createFile(atPath: root.appending(path: "영상 \(n).mp4").path, contents: nil) }

    UserDefaults.standard.removePersistentDomain(forName: domain)
    UserDefaults.standard.set([root.path], forKey: "mediaLibraryFolderPaths")
    let library = MediaLibrary.shared, model = AppModel(autoloadLastVideo: false)
    model.playerMode = .viewing
    model.setViewingMultiView(true)
    let view = NSHostingView(rootView: HStack(spacing: 0) {
      PlayerMediaLibraryView().padding(12).frame(width: 320)
      ViewingMultiViewWorkspace()
    }.environment(model).environment(ThemeManager.shared).environment(\.locale, Locale(identifier: "ko")))
    view.sizingOptions = []
    let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1400, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    window.orderFrontRegardless()
    for _ in 0..<300 where library.items.count < total + real || library.isScanning { try await Task.sleep(for: .milliseconds(100)) }
    check(library.items.count == total + real, "라이브러리에 영상 \(library.items.count)개")
    model.multiView.addVideos(Array(clips.prefix(4)), autoPlay: true)
    try await Task.sleep(for: .seconds(4))

    @MainActor func measure(_ what: String, _ players: [AVPlayer], _ work: () async -> Void) async throws -> (main: Double, players: Double) {
      let watch = Watch(players)
      await work()
      // 목록 갱신까지 지켜봅니다.
      try await Task.sleep(for: .seconds(3))
      let worst = watch.end()
      print("--", what, "· 화면 멈춤 \(ms(worst.main)) · 재생 멈춤 \(ms(worst.players))")
      return worst
    }
    func players() -> [AVPlayer] { model.multiView.tiles.map(\.player) }
    _ = try await measure("가만히 재생", players()) {}
    let survivors = model.multiView.tiles.filter { $0.url != clips[1] }
    let open = try await measure("멀티뷰에 열린 영상 삭제", survivors.map(\.player)) {
      let outcome = await model.multiView.deleteVideoFiles(urls: [clips[1]], mode: .permanentlyDelete)
      check(outcome.deletedCount == 1 && !fm.fileExists(atPath: clips[1].path), "열린 영상 하나를 지움")
    }
    check(model.multiView.tiles.map(\.id) == survivors.map(\.id) && survivors.allSatisfy { $0.isPlaying && $0.player.rate > 0 }, "나머지 3개는 계속 재생")
    let other = try await measure("재생하지 않는 영상 삭제", players()) {
      _ = await library.deleteVideos(urls: [root.appending(path: "영상 7.mp4")], mode: .permanentlyDelete)
    }
    check(open.players < 0.25 && other.players < 0.25, "지우는 동안 다른 영상의 재생이 끊기지 않음")
    check(open.main < 0.25 && other.main < 0.25, "지우는 동안 화면이 멈추지 않음")

    check(library.items.count == total + real - 2, "지운 영상이 목록에서 빠짐")

    // 크게 보던 영상은 다른 영상을 지워도 그대로 크게 보입니다.
    model.multiView.maximizedTileID = survivors[0].id
    _ = await model.multiView.deleteVideoFiles(urls: [clips[2]], mode: .permanentlyDelete)
    check(model.multiView.maximizedTileID == survivors[0].id && model.multiView.tiles.count == 2, "다른 영상을 지워도 크게 보기가 유지됨")
    model.multiView.addVideos([locked], autoPlay: true)
    try await Task.sleep(for: .seconds(2))
    let reached = model.multiView.tiles.last!.player.currentTime().seconds
    let refused = await model.multiView.deleteVideoFiles(urls: [locked], mode: .permanentlyDelete)
    try await Task.sleep(for: .seconds(1))
    let back = model.multiView.tiles.last!
    check(refused.deletedCount == 0 && back.url == locked && back.isPlaying && back.player.currentTime().seconds >= reached,
          "멀티뷰에서 지우지 못한 영상은 보던 위치에서 계속")
    model.multiView.clearAll()

    // 한 영상만 볼 때. AVPlayer와 mpv 모두 봅니다.
    model.setViewingMultiView(false)
    // mpv는 실제 재생 화면이 붙어야 파일을 불러옵니다.
    window.contentView = nil
    window.contentViewController = NSHostingController(rootView: ContentView().environment(model).environment(ThemeManager.shared)
      .environment(\.locale, Locale(identifier: "ko")).frame(minWidth: 1050, minHeight: 680))
    @MainActor func moving() async throws -> Bool {
      for _ in 0..<50 {
        let before = model.currentTime
        try await Task.sleep(for: .milliseconds(200))
        if model.isPlaying && model.currentTime > before { return true }
      }
      return false
    }
    func plays(_ url: URL) -> Bool { model.mediaURL == url.standardizedFileURL }
    var left = [clips[0], clips[3], clips[4], clips[5]]
    for mpv in [false, true] where !mpv || MPVLibrary.isAvailable {
      let name = mpv ? "mpv" : "AVPlayer"
      if mpv { try fm.copyItem(at: clips[5], to: clips[0]); try fm.copyItem(at: clips[5], to: clips[3]); library.refresh(); left = [clips[0], clips[3], clips[4]] }
      for _ in 0..<100 where !left.allSatisfy({ model.libraryOrder.contains($0.standardizedFileURL) }) { try await Task.sleep(for: .milliseconds(100)) }
      model.alwaysUseMPVEngine = mpv
      model.playLibraryVideo(left[0])
      check(try await moving() && model.isUsingMPVEngine == mpv, "\(name): 재생 시작")
      _ = await library.deleteVideos(urls: [root.appending(path: "영상 \(mpv ? 8 : 9).mp4")], mode: .permanentlyDelete)
      check(try await moving() && plays(left[0]), "\(name): 다른 영상을 지워도 보던 영상이 계속됨")
      // 다음 영상까지 함께 지우면 그다음으로 넘어갑니다.
      let doomed = Array(left.dropLast(mpv ? 1 : 2)), next = left[doomed.count]
      let clock = ContinuousClock(), start = clock.now
      let outcome = await library.deleteVideos(urls: doomed, mode: .permanentlyDelete)
      check(outcome.deletedCount == doomed.count && plays(next), "\(name): 보던 영상을 지우면 남은 다음 영상으로 넘어감")
      check(try await moving(), "\(name): 다음 영상이 바로 재생됨 \((clock.now - start).formatted(.units(allowed: [.milliseconds])))")
      model.playLibraryVideo(locked)
      _ = try await moving()
      try await Task.sleep(for: .seconds(2))
      let time = model.currentTime
      let kept = await library.deleteVideos(urls: [locked], mode: .permanentlyDelete)
      let resumed = try await moving()
      check(kept.deletedCount == 0 && plays(locked) && resumed && model.currentTime >= time - 0.6, "\(name): 지우지 못하면 보던 위치에서 계속 (\(time.rounded())초)")
      if mpv { model.togglePlayback(); try await Task.sleep(for: .milliseconds(500)) }
    }
    // 멈춰 둔 영상을 지우면 다음 영상도 멈춘 채로 엽니다.
    model.alwaysUseMPVEngine = false
    model.playLibraryVideo(clips[5])
    _ = try await moving()
    model.togglePlayback()
    _ = await library.deleteVideos(urls: [clips[5]], mode: .permanentlyDelete)
    try await Task.sleep(for: .milliseconds(600))
    check(model.mediaURL != nil && !model.isPlaying && model.player.rate == 0, "멈춰 둔 영상을 지우면 다음 영상도 멈춘 채로 열림")
    print(failed ? "FAIL DeleteWhilePlaying" : "PASS DeleteWhilePlaying")
    finish(failed ? 1 : 0)
  }
}
