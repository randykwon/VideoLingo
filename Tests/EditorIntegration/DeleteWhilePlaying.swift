import AppKit
import AVFoundation
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 여러 영상을 틀어 둔 채 파일을 지워도 나머지가 끊기지 않는지, 화면(메인 스레드)이 얼마나 멈추는지 봅니다.
/// 임시 홈과 임시 폴더에서만 돌며, 이 검사가 만든 파일만 영구 삭제합니다.
@main struct DeleteWhilePlaying {
  @MainActor static func main() {
    setvbuf(stdout, nil, _IONBF, 0)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { do { try await run() } catch { print("FAIL", error); exit(1) } }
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
    let root = URL(filePath: "/private/tmp/vr-delete-" + UUID().uuidString, directoryHint: .isDirectory)
    func finish(_ code: Int32) -> Never {
      try? fm.removeItem(at: root)
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    var failed = false
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failed = true } }
    func ms(_ s: Double) -> String { "\(Int(s * 1000))ms" }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let total = Int(env["LIBRARY_SIZE"] ?? "") ?? 5000
    let clips = (1...6).map { root.appending(path: "재생 \($0).mp4") }
    for clip in clips { try fm.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: clip) }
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
    for _ in 0..<300 where library.items.count < total + 6 || library.isScanning { try await Task.sleep(for: .milliseconds(100)) }
    check(library.items.count == total + 6, "라이브러리에 영상 \(library.items.count)개")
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
    func state(_ when: String) {
      for tile in model.multiView.tiles {
        print("  ", when, tile.url.lastPathComponent, "isPlaying", tile.isPlaying, "rate", tile.player.rate, "t", tile.player.currentTime().seconds,
              "status", tile.player.timeControlStatus.rawValue, "item", tile.player.currentItem?.status.rawValue ?? -1, tile.player.reasonForWaitingToPlay?.rawValue ?? "", tile.player.currentItem?.error?.localizedDescription ?? "")
      }
    }
    func players() -> [AVPlayer] { model.multiView.tiles.map(\.player) }
    state("시작")
    _ = try await measure("가만히 재생", players()) {}
    state("삭제 전")
    let survivors = model.multiView.tiles.filter { $0.url != clips[1] }
    let open = try await measure("멀티뷰에 열린 영상 삭제", survivors.map(\.player)) {
      let outcome = await model.multiView.deleteVideoFiles(urls: [clips[1]], mode: .permanentlyDelete)
      check(outcome.deletedCount == 1 && !fm.fileExists(atPath: clips[1].path), "열린 영상 하나를 지움")
    }
    state("삭제 후")
    check(model.multiView.tiles.map(\.id) == survivors.map(\.id) && survivors.allSatisfy { $0.isPlaying && $0.player.rate > 0 }, "나머지 3개는 계속 재생")
    let other = try await measure("재생하지 않는 영상 삭제", players()) {
      _ = await library.deleteVideos(urls: [root.appending(path: "영상 7.mp4")], mode: .permanentlyDelete)
    }
    check(open.players < 0.25 && other.players < 0.25, "지우는 동안 다른 영상의 재생이 끊기지 않음")
    check(open.main < 0.25 && other.main < 0.25, "지우는 동안 화면이 멈추지 않음")

    model.multiView.maximizedTileID = survivors[0].id
    check(library.items.count == total + 4, "지운 영상이 목록에서 빠짐")
    print(failed ? "FAIL DeleteWhilePlaying" : "PASS DeleteWhilePlaying")
    finish(failed ? 1 : 0)
  }
}
