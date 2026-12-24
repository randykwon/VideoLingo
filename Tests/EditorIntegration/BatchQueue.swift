import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 미디어 목록의 '백그라운드에서 STT·번역 시작'이 대량 번역 대기열로 들어가는지 봅니다. 설정과 작업 기록은 임시 홈에만 씁니다.
@main struct BatchQueue {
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
    let batch = BatchProcessor.shared
    @MainActor func shot(_ name: String, _ content: some View = BatchTranslationView()) async throws {
      guard let folder = env["SHOT"] else { return }
      let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 920, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.appearance = NSAppearance(named: .darkAqua)
      let root = content.environment(batch).environment(LocalizationManager.shared).environment(ThemeManager.shared).environment(\.locale, Locale(identifier: "ko"))
      window.contentView = NSHostingView(rootView: root)
      window.orderBack(nil)
      try await Task.sleep(for: .seconds(1))
      let view = window.contentView!
      if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "batch-\(name).png"))
      }
      window.close()
    }
    UserDefaults.standard.set("없는 모델", forKey: "VideoLingo.managedSTTModel")

    var options = ProcessingOptions()
    options.targetLanguages = ["ko"]
    options.sourceLanguage = "ja"
    options.sttEngine = .managedWhisper  // 받아쓰기 모델이 없어 곧바로 실패합니다.

    // 이미 끝난 영상은 다시 번역하지 않습니다.
    let done = try video("done")
    let store = try JobStore(url: AppPaths().database)
    let id = AppModel.stableJobID(forPath: done.path, sttModel: options.sttModel, sourceLanguage: "ja", chunkDuration: options.chunkDuration)
    try store.createJob(id: id, mediaURL: done, options: options)
    let part = TranscriptSegment(jobID: id, chunkIndex: 0, startTime: 0, endTime: 1, text: "こんにちは")
    try store.saveChunk(transcript: part, translations: [TranslationSegment(transcriptID: part.id, jobID: id, targetLanguage: "ko", modelID: options.translationModel, text: "안녕")], snapshot: store.snapshot(jobID: id)!)
    check(batch.enqueue(done, options: options) && batch.batchSourceLanguage == "ja", "대량 번역 창을 연 적이 없어도 보내고, 지금 설정을 씀")
    check(batch.queueState(for: done)?.isActive == true && !batch.enqueue(done, options: options), "보낸 영상은 바로 처리 중으로 보이고 두 번 들어가지 않음")
    check(try await wait { batch.items.first?.status == .completed } && !batch.isRunning && batch.queueState(for: done) == nil, "이미 번역된 영상은 다시 번역하지 않음")

    // 새 영상은 시작 버튼 없이 바로 돌고, 실패하면 다시 보낼 수 있습니다.
    let first = try video("first")
    batch.enqueue(first, options: options)
    check(try await wait { batch.queueState(for: first)?.failure != nil }, "바로 시작함(모델이 없어 실패로 표시): \(batch.queueState(for: first)?.failure ?? "")")
    check(try await wait { !batch.isRunning } && batch.items.count == 2, "대량 번역 목록에 남음")
    try await shot("idle")
    try await shot("settings", BatchProcessingSettingsView())
    check(batch.enqueue(first, options: options), "실패한 영상을 다시 보냄")
    check(try await wait { batch.queueState(for: first)?.failure != nil && !batch.isRunning }, "다시 시도함")

    // 열 수 없는 파일은 서버로 보내기 전에 이유를 알리고, 파일이 바뀌기 전에는 자동으로 다시 하지 않습니다.
    let broken = try video("broken")
    try Data(count: 200_000).write(to: broken)
    batch.enqueue(broken, options: options)
    check(try await wait { batch.queueState(for: broken)?.failure?.contains("열 수 없습니다") == true && !batch.isRunning }, "손상된 파일의 이유를 보여 줌: \(batch.queueState(for: broken)?.failure ?? "")")
    check(batch.isKnownUnusable(broken) && !batch.isKnownUnusable(first), "파일 문제만 자동 재시도에서 빠짐")
    try FileManager.default.removeItem(at: broken)
    try FileManager.default.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: broken)
    check(!batch.isKnownUnusable(broken), "파일을 다시 받으면 자동 재시도 대상이 됨")

    // 한 영상이 도는 동안 보낸 영상도 빈자리가 있으면 기다리지 않고 시작합니다.
    // 테스트에는 내장 AI 서비스가 없어, 이 설정의 작업은 연결을 다시 시도하며 몇 초 동안 처리 중으로 남습니다.
    options.sttEngine = .whisperKit
    let slow = try video("slow"), second = try video("second"), third = try video("third")
    func processing(_ url: URL) -> Bool { batch.items.first { $0.url == url }?.isProcessing == true }
    batch.enqueue(slow, options: options)
    check(try await wait { processing(slow) }, "첫 영상 처리 중")
    var other = options
    other.targetLanguages = ["en"]
    batch.enqueue(second, options: other)
    check(try await wait(2) { processing(second) } && processing(slow), "도는 중에 보낸 영상도 빈자리에서 바로 시작")
    check(batch.optionsSummary.contains("한국어") || !batch.optionsSummary.contains("영어"), "도는 중에는 실행 중인 설정을 유지")
    try await shot("running")
    // 번역이 도는 중에도 이름이 같은 영상을 지울 수 있고, 처리 중인 영상은 지키며, 못 옮긴 영상은 대기열에 남습니다.
    let bin = URL.temporaryDirectory.appending(path: "bin-\(UUID())", directoryHint: .isDirectory)
    var copies: [URL] = []
    for name in ["a", "b"] {
      let folder = bin.appending(path: name, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let copy = folder.appending(path: slow.lastPathComponent).standardizedFileURL
      try FileManager.default.copyItem(at: slow, to: copy)
      copies.append(copy)
    }
    files.append(bin)
    batch.pause()
    for copy in copies { batch.enqueue(copy, options: options) }
    let locked = copies[1]
    batch.moveToTrash = { url in
      if url == locked { throw CocoaError(.fileWriteNoPermission) }
      try FileManager.default.moveItem(at: url, to: bin.appending(path: "trashed.mp4"))
    }
    check(batch.isRunning && processing(slow) && batch.duplicateFilenameRemovalCount == 2 && batch.duplicateFilenameGroups.first?.items.first?.url == slow, "처리 중인 영상을 남길 영상으로 고름")
    let trashed = await batch.moveVideosToTrash(ids: Set(batch.duplicateFilenameGroups.flatMap(\.items).map(\.id)))
    check(trashed.movedCount == 1 && !FileManager.default.fileExists(atPath: copies[0].path) && FileManager.default.fileExists(atPath: slow.path), "번역 중에도 휴지통으로 옮기고 처리 중인 영상은 그대로 둠")
    check(trashed.failureMessage?.contains("번역 중인 영상 1개") == true && batch.queueState(for: locked)?.isActive == true, "못 옮긴 이유를 알리고 대기열에 남김: \(trashed.failureMessage ?? "")")
    batch.stop(url: locked)
    batch.enqueue(third, options: options)
    check(try await wait(3) { batch.queueState(for: third)?.message.contains("일시 정지") == true } && !processing(third), "일시 정지 중에는 기다림")
    batch.stop(url: third)
    check(batch.queueState(for: third) == nil && batch.queueState(for: slow) != nil, "한 영상만 멈추고 나머지는 계속함")
    // 전체 취소 직후에 보낸 영상도 잃지 않습니다.
    batch.cancelAll()
    batch.enqueue(third, options: options)
    check(try await wait(40) { processing(third) }, "전체 취소가 끝나는 중에 보낸 영상도 시작됨")
    batch.cancelAll()
    check(try await wait(40) { !batch.isRunning }, "전체 취소가 끝남")
    check(!batch.items.contains { $0.message.contains("CancellationError") }, "중단을 실패로 표시하지 않음")

    // 이 Mac이 빨라도 영상이 밀리면 다른 컴퓨터로 보냅니다.
    let log = URL.temporaryDirectory.appending(path: "stt-\(UUID()).log")
    files.append(log)
    let server = Process(), pipe = Pipe()
    server.executableURL = URL(filePath: "/usr/bin/python3")
    server.arguments = ["-c", """
      import http.server, json, sys
      class H(http.server.BaseHTTPRequestHandler):
          def log_message(self, *a): pass
          def do_GET(self):
              d = json.dumps({"status": "ok", "version": "t", "accelerator": "metal", "effective_performance": {"stt_concurrency": 4, "llm_concurrency": 1}}).encode()
              self.send_response(200); self.send_header("Content-Length", str(len(d))); self.end_headers(); self.wfile.write(d)
          def do_POST(self):
              open(sys.argv[1], "a").write(self.path + "\\n")
              self.rfile.read(int(self.headers.get("Content-Length") or 0))
              self.send_response(500); self.send_header("Content-Length", "0"); self.end_headers()
      s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H); print(s.server_address[1], flush=True); s.serve_forever()
      """, log.path]
    server.standardOutput = pipe
    try server.run()
    let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    try await RemoteWorkerPool.shared.connectAndAdd(name: "다른 PC", address: "http://127.0.0.1:\(port)", token: "", usesAuthentication: false)
    batch.prefersRemoteWorkers = true
    UserDefaults.standard.set(25.0, forKey: "batchLocalSTTRealtimeFactor.v2")
    for n in 0..<10 { batch.enqueue(try video("many\(n)"), options: options) }
    let sent = try await wait(20) { (try? String(contentsOf: log, encoding: .utf8))?.isEmpty == false }
    let messages = Set(batch.items.suffix(10).map(\.message))
    server.terminate()
    check(sent, "이 Mac에 밀린 영상은 다른 컴퓨터로 보냄 \(sent ? "" : "\(messages)")")
    batch.cancelAll()
    print("PASS BatchQueue")
    finish(0)
  }
}
