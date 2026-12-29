import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// '맥을 쓰지 않을 때만 번역'을 켜면 기다리고, 시작하고, 다시 쓰면 멈췄다가 이어 하는지 봅니다. 맥 사용 여부는 가짜 값을 씁니다.
@main struct BatchIdle {
  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment, domain = ProcessInfo.processInfo.processName
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home)
    else { print("FAIL run.sh로 실행하세요"); exit(1) }
    var files: [URL] = []
    func finish(_ code: Int32) -> Never {
      for url in files { try? FileManager.default.removeItem(at: url) }
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    func video(_ name: String) throws -> URL {
      let url = URL.temporaryDirectory.appending(path: "\(name)-\(UUID()).mp4").standardizedFileURL
      try FileManager.default.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: url)
      files.append(url)
      return url
    }
    @MainActor func wait(_ seconds: Double = 20, _ done: () -> Bool) async throws -> Bool {
      for _ in 0..<Int(seconds * 20) { if done() { return true }; try await Task.sleep(for: .milliseconds(50)) }
      return done()
    }
    /// 이 프로세스가 맥이 잠들지 않게 하고 있는지.
    func keepsAwake() -> Bool {
      let p = Process(), pipe = Pipe()
      p.executableURL = URL(filePath: "/usr/bin/pmset"); p.arguments = ["-g", "assertions"]; p.standardOutput = pipe
      try? p.run()
      let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      return text.split(separator: "\n").contains { $0.contains("pid \(ProcessInfo.processInfo.processIdentifier)(") && $0.contains("Sleep") }
    }
    print("지금 맥: 입력 \(Int(MacActivity.secondsSinceInput()))초 전, 화면 켜 두는 앱 \(MacActivity.holdsScreen() ? "있음" : "없음")")
    check(MacActivity.secondsSinceInput() >= 0 && MacActivity.secondsSinceInput() < 1e7, "마지막 입력 시각을 읽음")

    let batch = BatchProcessor.shared
    var idle = 0.0, screen = false
    batch.secondsSinceInput = { idle }
    batch.holdsScreen = { screen }
    @MainActor func shot(_ name: String) async throws {
      guard let folder = env["SHOT"] else { return }
      let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 920, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.appearance = NSAppearance(named: .darkAqua)
      window.contentView = NSHostingView(rootView: BatchTranslationView().environment(batch).environment(LocalizationManager.shared).environment(ThemeManager.shared).environment(\.locale, Locale(identifier: "ko")))
      window.orderBack(nil)
      try await Task.sleep(for: .seconds(1))
      let view = window.contentView!
      if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "idle-\(name).png"))
      }
      window.close()
    }
    check(!batch.runsOnlyWhenIdle, "기본은 꺼짐")
    // 테스트에는 내장 AI 서비스가 없어 작업은 연결을 다시 시도하며 몇 초 동안 처리 중으로 남습니다.
    var options = ProcessingOptions()
    options.targetLanguages = ["ko"]; options.sourceLanguage = "ja"; options.sttEngine = .whisperKit
    let first = try video("first"), second = try video("second")
    func item(_ url: URL) -> BatchProcessor.Item? { batch.items.first { $0.url == url } }
    func working() -> Bool { item(first)?.isProcessing == true }

    batch.runsOnlyWhenIdle = true
    check(UserDefaults.standard.bool(forKey: "batchRunsOnlyWhenIdle"), "고른 값을 저장")
    batch.enqueue(first, options: options)
    check(try await wait { batch.isRunning && batch.idleBlocker == .input }, "맥을 쓰는 중이면 기다림")
    try await Task.sleep(for: .seconds(2))
    check(!working() && batch.isHeld && !batch.isPaused && item(first)?.message.contains("10분") == true, "시작하지 않고 까닭을 알림: \(item(first)?.message ?? "")")
    check(keepsAwake(), "기다리는 동안 맥이 잠들지 않음")
    try await shot("waiting")

    idle = 601
    check(try await wait(5) { working() } && !batch.isHeld, "10분 넘게 안 쓰면 시작")
    idle = 0
    check(try await wait(3) { batch.idleBlocker == .input }, "다시 쓰면 곧바로 알아챔")
    check(try await wait(15) { !working() } && batch.isRunning && item(first)?.status == .queued && batch.queueState(for: first)?.isActive == true, "멈추고 대기열에 되돌림: \(item(first)?.message ?? "")")
    idle = 700
    check(try await wait(5) { working() }, "또 안 쓰면 이어서 함")

    screen = true
    let noticed = try await wait(3) { batch.idleBlocker == .screen }
    check(try await wait(15) { !working() } && noticed, "영상을 재생하면 멈춤")
    screen = false
    try await Task.sleep(for: .seconds(2))
    check(!working() && batch.idleBlocker == .screen, "재생이 끝난 뒤에도 10분을 기다림")
    batch.idleGate = IdleGate()
    check(try await wait(5) { working() }, "그 뒤 다시 시작")

    // 사용자가 직접 멈춘 영상은 자동으로 되살리지 않습니다.
    idle = 0
    check(try await wait(3) { batch.idleBlocker != nil }, "멈추는 중")
    batch.stop(url: first)
    batch.enqueue(second, options: options)
    check(try await wait(15) { batch.queueState(for: first) == nil && !working() } , "직접 중단한 영상은 되돌리지 않음")
    idle = 700
    check(try await wait(8) { item(second)?.isProcessing == true } && !working(), "나머지만 이어서 함")
    batch.pause(); idle = 0
    check(try await wait(15) { item(second)?.isProcessing == false } && batch.isPaused && batch.isRunning, "일시 정지와 겹쳐도 멈춤")
    idle = 700
    try await Task.sleep(for: .seconds(2))
    check(item(second)?.isProcessing == false && !keepsAwake(), "일시 정지했으면 안 써도 시작하지 않고 잠드는 것도 막지 않음")
    batch.resume(); idle = 0
    check(try await wait(3) { batch.isHeld && !batch.isPaused }, "계속을 눌러도 맥을 쓰는 동안에는 기다림")
    batch.runsOnlyWhenIdle = false
    check(try await wait(5) { item(second)?.isProcessing == true } && !batch.isHeld && !keepsAwake(), "끄면 바로 시작")
    batch.cancelAll()
    check(try await wait(40) { !batch.isRunning }, "전체 취소")
    print("PASS BatchIdle")
    finish(0)
  }
}
