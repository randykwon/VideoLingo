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
    let moved = MacActivity.secondsSinceMouseMove()
    print("지금 맥: 마우스 \(Int(moved))초 전에 움직임")
    check(moved >= 0 && moved < 1e7, "마지막으로 마우스가 움직인 시각을 읽음")

    // 꺼지며 남은 소리 조각만 지우고, 방금 만든 조각과 다른 파일은 둡니다.
    let chunks = try AppPaths().workspace(for: UUID()).appending(path: "AudioChunks")
    try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
    let names = ["chunk-enhanced-00001.m4a", "chunk-enhanced-00002.m4a", "mine.m4a"]
    for name in names {
      try Data(count: 1000).write(to: chunks.appending(path: name))
      if name != names[1] {
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-2 * 86_400)], ofItemAtPath: chunks.appending(path: name).path)
      }
    }
    check(RemoteAudioWorkspaceCleaner.removeOldChunks() == 1000, "하루 지난 소리 조각만 정리")
    check(try FileManager.default.contentsOfDirectory(atPath: chunks.path).sorted() == [names[1], names[2]], "나머지 파일은 그대로")

    let batch = BatchProcessor.shared
    var idle = 0.0
    batch.secondsSinceMouseMove = { idle }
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
    check(try await wait { batch.isRunning && batch.isWaitingForIdle }, "맥을 쓰는 중이면 기다림")
    try await Task.sleep(for: .seconds(2))
    check(!working() && batch.isHeld && !batch.isPaused && item(first)?.message.contains("5분") == true, "시작하지 않고 까닭을 알림: \(item(first)?.message ?? "")")
    check(keepsAwake(), "기다리는 동안 맥이 잠들지 않음")
    try await shot("waiting")

    idle = 299
    try await Task.sleep(for: .seconds(2))
    check(!working() && batch.isWaitingForIdle, "5분이 되기 전에는 기다림")
    idle = 301
    check(try await wait(5) { working() } && !batch.isHeld, "5분 넘게 안 움직이면 시작")
    idle = 0
    check(try await wait(3) { batch.isWaitingForIdle }, "다시 쓰면 곧바로 알아챔")
    check(try await wait(15) { !working() } && batch.isRunning && item(first)?.status == .queued && batch.queueState(for: first)?.isActive == true, "멈추고 대기열에 되돌림: \(item(first)?.message ?? "")")
    idle = 700
    check(try await wait(5) { working() }, "또 안 쓰면 이어서 함")

    // 사용자가 직접 멈춘 영상은 자동으로 되살리지 않습니다.
    idle = 0
    check(try await wait(3) { batch.isWaitingForIdle }, "멈추는 중")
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
