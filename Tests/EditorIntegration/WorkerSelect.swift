import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 대량 번역 서버 선택: 가짜 서버를 띄워, 고르지 않은 서버에 요청이 가지 않고 서버가 꺼져도 멈추지 않는지 봅니다.
/// 진짜 서버 목록과 설정은 쓰지 않습니다(이 실행 파일만의 설정 영역).
@main struct WorkerSelect {
  static let script = """
  import http.server, json, sys
  name, log = sys.argv[1], sys.argv[2]
  accelerator = "cpu" if name == "CPU" else "metal"
  class H(http.server.BaseHTTPRequestHandler):
      def log_message(self, *a): pass
      def reply(self, body):
          data = json.dumps(body).encode()
          self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
      def do_GET(self):
          if self.path == "/health": self.reply({"status": "ok", "version": "test", "accelerator": accelerator})
          else: self.reply({"effective_performance": {"stt_concurrency": 1, "llm_concurrency": 2}})
      def do_POST(self):
          body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
          open(log, "a").write(name + "\\n")
          self.reply({"translations": [{"text": name} for _ in body["text"]]})
  s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
  print(s.server_address[1], flush=True)
  s.serve_forever()
  """

  @MainActor static func main() async throws {
    let domain = ProcessInfo.processInfo.processName
    let log = URL.temporaryDirectory.appending(path: "workerselect-\(UUID().uuidString).log")
    var servers: [Process] = []
    func finish(_ code: Int32) -> Never {
      servers.forEach { $0.terminate() }
      try? FileManager.default.removeItem(at: log)
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    guard Bundle.main.bundleIdentifier == nil else { print("FAIL 앱 번들 안에서 실행하지 마세요"); exit(1) }
    // 배포 센터 객체가 진짜 페어링 폴더를 읽고 쓰지 않도록 임시 홈에서만 돕니다.
    let support = URL.applicationSupportDirectory.path
    guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"].map(support.hasPrefix) == true else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    UserDefaults.standard.removePersistentDomain(forName: domain)

    func serve(_ name: String) throws -> String {
      let process = Process(), pipe = Pipe()
      process.executableURL = URL(filePath: "/usr/bin/python3")
      process.arguments = ["-c", script, name, log.path]
      process.standardOutput = pipe
      try process.run()
      servers.append(process)
      let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      return "http://127.0.0.1:\(port)"
    }
    let pool = RemoteWorkerPool.shared, batch = BatchProcessor.shared
    check(pool.workers.isEmpty && batch.items.isEmpty, "빈 설정에서 시작")
    check(batch.workerSelection == .all, "설정하지 않으면 모든 서버")
    try await pool.connectAndAdd(name: "작업실", address: serve("A"), token: "", usesAuthentication: false)
    try await pool.connectAndAdd(name: "거실", address: serve("B"), token: "", usesAuthentication: false)
    let a = pool.workers[0].id, b = pool.workers[1].id
    check(batch.workerSelectionStatus == .ready(count: 2, unavailable: []), "두 서버 연결됨")

    // 그래픽카드가 없는 서버는 받아쓰기만 맡고, 직접 켜면 번역도 맡습니다.
    try await pool.connectAndAdd(name: "윈도우", address: serve("CPU"), token: "", usesAuthentication: false)
    let c = pool.workers[2].id, onlyC = WorkerSelection(mode: .selected, workerIDs: [c])
    check(pool.sttSlots(in: onlyC) == 1 && pool.translationSlots(in: onlyC) == 0 && pool.acquire(for: .translation, selection: onlyC) == nil, "CPU 서버에는 번역을 맡기지 않음")
    let waitStart = ContinuousClock.now
    check(await pool.acquireWaiting(for: .translation, selection: { onlyC }) == nil && ContinuousClock.now - waitStart < .seconds(1), "번역을 기다리지 않고 다른 곳으로 넘어감")
    check(pool.acquire(for: .stt, selection: onlyC)?.id == c, "CPU 서버도 받아쓰기는 맡음")
    pool.release(c, purpose: .stt)
    pool.setTranslates(true, for: c)
    let kept = UserDefaults.standard.data(forKey: "remoteWorkerConfigurations.v1").flatMap { try? JSONDecoder().decode([RemoteWorkerConfiguration].self, from: $0) }
    check(pool.translationSlots(in: onlyC) == 2 && kept?.last?.translates == true, "직접 켜면 번역도 맡고 저장됨")
    pool.setTranslates(false, for: a)
    check(pool.translationSlots(in: WorkerSelection(mode: .selected, workerIDs: [a])) == 0, "빠른 서버도 받아쓰기만 맡길 수 있음")
    pool.setTranslates(true, for: a)
    if let out = ProcessInfo.processInfo.environment["SHOTS"] { pool.setTranslates(false, for: c); try await shoot("roles", to: out) }
    pool.remove(c)

    batch.usesWorker(a).wrappedValue = false
    check(batch.workerSelection == WorkerSelection(mode: .selected, workerIDs: [b]), "체크를 끄면 그 서버만 빠짐")
    check(WorkerSelection.load(from: .standard, key: "batchWorkerSelection.v1") == batch.workerSelection, "선택이 저장됨")
    check(pool.translationSlots(in: batch.workerSelection) == 2 && pool.totalTranslationSlots == 4, "고른 서버의 자리만 셈")
    for _ in 0..<2 {
      guard let worker = pool.acquire(for: .translation, selection: batch.workerSelection) else { check(false, "서버 배정"); return }
      _ = try await RemoteWorkerClient(worker: worker).translateOnly(texts: ["hi"], sourceLanguage: "en", targetLanguage: "ko", options: ProcessingOptions())
    }
    check(pool.acquire(for: .translation, selection: batch.workerSelection) == nil, "고른 서버가 꽉 차도 다른 서버로 새지 않음")
    check(try String(contentsOf: log, encoding: .utf8) == "B\nB\n", "번역 요청은 고른 서버에만 도착")

    // 긴 영상은 나눠 보내며 중간에도 진행 상황을 알립니다.
    var steps: [Int] = []
    let long = try await RemoteWorkerClient(worker: pool.workers[1]).translateOnly(
      texts: (0..<95).map(String.init), sourceLanguage: "en", targetLanguage: "ko", options: ProcessingOptions()) { steps.append($0) }
    check(long.count == 95 && steps == [40, 80, 95], "원격 번역 진행률이 중간에도 보임 \(steps)")

    // 빈 자리를 기다리는 중에 ‘이 Mac만’으로 바꾸면 기다림을 끝냅니다.
    let clock = ContinuousClock()
    var started = clock.now
    Task { try? await Task.sleep(for: .milliseconds(400)); batch.workerSelection.setMode(.localOnly, registered: [a, b]) }
    check(await pool.acquireWaiting(for: .translation, selection: { batch.workerSelection }) == nil && clock.now - started < .seconds(3), "실행 중에 바꾼 선택을 바로 따름")
    check(batch.workerSelectionStatus == .localOnly && batch.effectiveConcurrentJobs >= 1, "이 Mac만 써도 처리 자리는 남음")
    pool.release(b, purpose: .translation); pool.release(b, purpose: .translation)

    // 재 둔 응답 속도로 이 Mac과 서버 가운데 어디서 번역할지 정합니다. (서버 자리 2 × 2대, 글자 1000)
    batch.workerSelection.setMode(.all, registered: [a, b])
    let clip = FileManager.default.temporaryDirectory.appending(path: "speed-\(UUID().uuidString).mp4")
    try Data().write(to: clip)
    defer { try? FileManager.default.removeItem(at: clip) }
    _ = batch.add([clip])
    for _ in 0..<50 where batch.items.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
    guard let item = batch.items.first?.id else { check(false, "영상 추가"); return }
    var options = ProcessingOptions()
    options.targetLanguages = ["ko"]
    batch.configure(options: options)
    let model = options.translationModel
    func here(_ excluded: Set<UUID> = []) async throws -> Bool {
      try await batch.translatesFasterHere(itemID: item, letters: (all: 1000, missing: 1000), excluding: excluded)
    }
    func set(_ worker: UUID?, _ seconds: Double) {
      // 최근 값에 섞이므로 여러 번 넣어 맞춥니다.
      for _ in 0..<30 {
        if let worker { pool.recordSpeed(worker, kind: LLMSpeedBoard.bulk, units: 1, seconds: seconds) }
        else { LLMSpeedBoard.shared.record(LLMSpeedBoard.bulk, worker: nil, model: model, units: 1, seconds: seconds) }
      }
    }
    check(try await !here(), "속도를 모르면 예전처럼 서버에 먼저 맡김")
    set(nil, 0.01); set(a, 0.05)
    check(try await !here(), "재지 않은 서버는 한 번 써 봄")
    set(b, 0.05)
    check(try await here(), "서버가 다섯 배 느리면 이 Mac이 함")
    set(a, 0.002)
    check(try await !here() && pool.acquire(for: .translation)?.id == a, "빠른 서버를 골라 맡김")
    check(pool.acquire(for: .translation)?.id == a, "빠른 서버의 남은 자리를 느린 서버보다 먼저 씀")
    started = clock.now
    Task { try? await Task.sleep(for: .milliseconds(1500)); pool.release(a, purpose: .translation) }
    check(try await !here() && clock.now - started > .seconds(1) && clock.now - started < .seconds(5), "훨씬 빠른 서버가 꽉 차면 빌 때까지 기다림")
    let waiting = Task { try await here() }
    _ = pool.acquire(for: .translation)
    waiting.cancel()
    var stopped = false
    do { _ = try await waiting.value } catch { stopped = error is CancellationError }
    check(stopped, "기다리는 중에도 바로 중단됨")
    check(try await here([a]), "실패한 빠른 서버는 빼고 다시 정함")
    pool.release(a, purpose: .translation); pool.release(a, purpose: .translation)
    batch.workerSelection.setMode(.localOnly, registered: [a, b])
    check(try await !here(), "‘이 Mac만’이면 기다리지 않음")

    batch.workerSelection.setMode(.selected, registered: [a, b])
    batch.workerSelection.set(a, used: false, registered: [a, b])
    if let out = ProcessInfo.processInfo.environment["SHOTS"] { try await shoot("ready", to: out) }
    servers[1].terminate(); servers[1].waitUntilExit()
    await pool.refresh(b)
    started = clock.now
    check(batch.workerSelectionStatus == .allUnavailable(["거실"]), "꺼진 서버를 이름으로 알림")
    check(await pool.acquireWaiting(for: .stt, selection: { batch.workerSelection }) == nil && clock.now - started < .seconds(1), "꺼진 서버를 기다리지 않고 이 Mac으로 넘어감")
    if let out = ProcessInfo.processInfo.environment["SHOTS"] { try await shoot("down", to: out) }
    batch.workerSelection.setMode(.all, registered: [a, b])
    check(batch.workerSelectionStatus == .ready(count: 1, unavailable: ["거실"]), "전체로 바꾸면 남은 서버가 이어받음")
    print("PASS")
    finish(0)
  }

  @MainActor static func shoot(_ name: String, to folder: String) async throws {
    let view = NSHostingView(rootView: BatchRemoteServerSection().environment(BatchProcessor.shared).padding(20).frame(width: 640)
      .background(Color.white).environment(\.colorScheme, .light))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = view
    window.layoutIfNeeded()
    try await Task.sleep(for: .seconds(1))
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "\(name).png"))
  }
}
