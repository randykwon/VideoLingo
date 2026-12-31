import Foundation
import VideoLingoCore

@testable import VAutoLang

/// 대량 번역을 중지하면 워커에 보낸 요청이 바로 끊기는지, 일부러 늦게 답하는 가짜 워커 두 대로 봅니다.
/// 업로드 중, 답을 기다리는 중, 다시 시도하려고 기다리는 중을 모두 확인하고 걸린 시간을 적습니다.
@main struct BatchStop {
  /// 방식은 mode.json에서 읽습니다. hold는 답을 미루고, busy는 503을, slow는 업로드를 천천히 받습니다.
  static let script = """
  import http.server, json, select, socket, sys, time
  name, folder = sys.argv[1], sys.argv[2]
  def mode(kind): return json.load(open(folder + "/mode.json")).get(kind, "ok")
  def log(*what): open(folder + "/log", "a").write(" ".join([repr(time.time()), name, *map(str, what)]) + "\\n")
  class H(http.server.BaseHTTPRequestHandler):
      protocol_version = "HTTP/1.1"
      def log_message(self, *a): pass
      def reply(self, body, code=200, headers={}):
          data = json.dumps(body).encode()
          self.send_response(code); self.send_header("Content-Length", str(len(data)))
          for k, v in headers.items(): self.send_header(k, v)
          self.end_headers(); self.wfile.write(data)
      def body(self, slow=False):
          left, parts = int(self.headers.get("Content-Length") or 0), []
          while left:
              part = self.rfile.read(min(left, 65536))
              if not part: raise ConnectionResetError
              left -= len(part); parts.append(part)
              if slow: time.sleep(0.05)
          return b"".join(parts)
      def held(self, kind):
          while mode(kind) == "hold":
              if select.select([self.connection], [], [], 0.02)[0] and not self.connection.recv(1, socket.MSG_PEEK): raise ConnectionResetError
          return mode(kind)
      def do_GET(self):
          if self.path == "/health": self.reply({"status": "ok", "version": "test", "accelerator": "metal"})
          else: self.reply({"effective_performance": {"stt_concurrency": 2, "llm_concurrency": 2}})
      def do_DELETE(self): log("delete", self.path); self.reply({"deleted": True})
      def do_POST(self):
          kind = "llm" if self.path == "/v1/translate" else "stt"
          slow = kind == "stt" and mode("stt") == "slow"
          if slow: log("uploading", self.path)
          try:
              raw = self.body(slow)
              texts = json.loads(raw)["text"] if kind == "llm" else []
              if self.path == "/v1/audio/uploads":
                  return self.reply({"upload_id": "u1", "chunk_size": 30 << 20, "next_offset": 0})
              log("got", kind, len(texts))
              if mode(kind) == "second" and len(texts) == 40 and texts[0] == "0": pass
              elif mode(kind) == "second":
                  while True:
                      if select.select([self.connection], [], [], 0.02)[0] and not self.connection.recv(1, socket.MSG_PEEK): raise ConnectionResetError
              elif self.held(kind) == "busy":
                  return self.reply({"error": {"code": "model_busy", "message": "busy"}}, 503, {"Retry-After": "30"})
              if kind == "llm": self.reply({"translations": [{"text": "번역 " + t} for t in texts]})
              elif mode("stt") in ("words", "nowords") and b"segment,word" in raw:
                  log("asked words")
                  if mode("stt") == "nowords": return self.reply({"error": {"code": "stt_failed", "message": "no alignment heads"}}, 500)
                  word = lambda t, a, b: {"word": t, "start": a, "end": b, "probability": 0.9}
                  self.reply({"language": "ja", "duration": 12, "segments": [{"start": 0, "end": 11, "text": "こんにちは。 お元気ですか。", "avg_logprob": -0.2,
                      "words": [word("こんにちは。", 1, 1.8), word(" お元気", 8, 8.5), word("ですか。", 8.5, 9.2)]}]})
              else: self.reply({"language": "ja", "duration": 12, "segments": [{"start": 0, "end": 2, "text": "こんにちは"}]})
              log("answered", kind)
          except (ConnectionError, OSError):
              log("gone", kind); self.close_connection = True
  s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
  s.handle_error = lambda *a: None
  print(s.server_address[1], flush=True)
  s.serve_forever()
  """

  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment, domain = ProcessInfo.processInfo.processName
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home)
    else { print("FAIL run.sh로 실행하세요"); exit(1) }
    let folder = URL.temporaryDirectory.appending(path: "batchstop-\(UUID())", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var servers: [Process] = []
    func finish(_ code: Int32) -> Never {
      servers.forEach { $0.terminate() }
      if code != 0 { print((try? String(contentsOf: folder.appending(path: "log"), encoding: .utf8)) ?? "") }
      try? FileManager.default.removeItem(at: folder)
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    func set(stt: String = "ok", llm: String = "ok") throws {
      try JSONEncoder().encode(["stt": stt, "llm": llm]).write(to: folder.appending(path: "mode.json"), options: .atomic)
    }
    /// 가짜 워커가 적은 일입니다. "A got stt 0"처럼 시각을 뺀 글과 시각을 함께 냅니다.
    func events(_ what: String) -> [(at: Double, text: String)] {
      ((try? String(contentsOf: folder.appending(path: "log"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
        let parts = $0.split(separator: " ", maxSplits: 1)
        return parts[1].contains(what) ? (Double(parts[0])!, String(parts[1])) : nil
      }
    }
    @MainActor func wait(_ seconds: Double = 20, _ done: () -> Bool) async throws -> Bool {
      for _ in 0..<Int(seconds * 100) { if done() { return true }; try await Task.sleep(for: .milliseconds(10)) }
      return done()
    }
    func video(_ name: String) throws -> URL {
      let url = folder.appending(path: "\(name).mp4").standardizedFileURL
      try FileManager.default.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: url)
      return url
    }
    func serve(_ name: String) throws -> String {
      let process = Process(), pipe = Pipe()
      process.executableURL = URL(filePath: "/usr/bin/python3")
      process.arguments = ["-c", script, name, folder.path]
      process.standardOutput = pipe
      try process.run()
      servers.append(process)
      let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      return "http://127.0.0.1:\(port)"
    }
    try set()
    let pool = RemoteWorkerPool.shared, batch = BatchProcessor.shared, metrics = RemoteServerMetrics.shared
    try await pool.connectAndAdd(name: "작업실", address: serve("A"), token: "", usesAuthentication: false)
    try await pool.connectAndAdd(name: "거실", address: serve("B"), token: "", usesAuthentication: false)
    var options = ProcessingOptions()
    options.targetLanguages = ["ko"]; options.sourceLanguage = "ja"

    func item(_ url: URL) -> BatchProcessor.Item? { batch.items.first { $0.url == url } }
    /// 중지한 때부터 화면이 멈춘 상태가 되고 워커가 끊긴 것을 알 때까지 걸린 시간입니다.
    @MainActor func stops(_ what: String, _ urls: [URL], gone: Int, as status: JobStatus = .cancelled, by stop: () -> Void) async throws {
      let before = events("gone").count, clock = ContinuousClock(), start = clock.now, began = Date.now.timeIntervalSince1970
      stop()
      let settled = try await wait(5) { urls.allSatisfy { item($0)?.status == status && item($0)?.isProcessing == false } }
      let screen = clock.now - start
      let cut = try await wait(5) { events("gone").count >= before + gone }
      let last = events("gone").last?.at ?? began
      check(settled && screen < .seconds(1), "\(what): 화면이 멈춤 \(screen.formatted(.units(allowed: [.milliseconds])))")
      check(cut && events("gone").count == before + gone && (gone == 0 || last - began < 1), gone == 0 ? "\(what): 끊을 요청 없음" : "\(what): 워커 연결이 끊김 \(Int((last - began) * 1000))ms")
    }
    func clean(_ what: String) {
      check(metrics.stats.values.allSatisfy { $0.totalFailures == 0 && $0.totalInFlight == 0 }, "\(what): 워커 실패로 세지 않고 진행 중인 요청도 없음")
      check(pool.translationSlots(in: .all) == 4 && pool.sttSlots(in: .all) == 4, "\(what): 워커를 빼거나 쉬게 하지 않음")
    }

    // 1. 답을 기다리는 중: 하나만 중지하고 다른 영상은 그대로 둡니다.
    let first = try video("first"), second = try video("second")
    try set(stt: "hold")
    batch.enqueue(first, options: options); batch.enqueue(second, options: options)
    check(try await wait { events("got stt").count == 2 }, "두 영상의 받아쓰기를 워커가 받음")
    try await stops("답을 기다리는 중", [first], gone: 1) { batch.stop(url: first) }
    try await Task.sleep(for: .seconds(1))
    check(events("got stt").count == 2, "다른 워커로 넘겨 다시 보내지 않음")
    check(item(second)?.isProcessing == true && batch.isRunning, "다른 영상은 계속함")
    try set()
    check(try await wait { item(second)?.status == .completed && !batch.isRunning }, "다른 영상은 끝까지 번역됨")
    clean("하나 중지")
    batch.enqueue(first, options: options)
    check(try await wait { item(first)?.status == .completed && !batch.isRunning }, "중지한 영상을 다시 시작하면 끝까지 됨")

    // 2. 번역 도중: 저장된 묶음은 남고 다시 시작하면 나머지만 보냅니다.
    let long = try video("long"), store = try JobStore(url: AppPaths().database)
    let id = AppModel.stableJobID(forPath: long.path, sttModel: options.sttModel, sourceLanguage: "ja", chunkDuration: options.chunkDuration)
    try store.createJob(id: id, mediaURL: long, options: options)
    for n in 0..<95 {
      try store.saveTranscript(TranscriptSegment(jobID: id, chunkIndex: n, startTime: Double(n), endTime: Double(n + 1), text: "\(n)"), snapshot: store.snapshot(jobID: id)!)
    }
    func saved() throws -> Int { try store.translations(jobID: id, language: "ko", modelID: options.translationModel).count }
    try set(llm: "second")
    let sent = events("got llm").count
    batch.enqueue(long, options: options)
    check(try await wait { events("got llm").count == sent + 2 }, "번역 둘째 묶음을 보냄")
    try await stops("번역 답을 기다리는 중", [long], gone: 1) { batch.stop(url: long) }
    check(try saved() == 40, "끝난 묶음 40줄은 저장됨")
    try set()
    batch.enqueue(long, options: options)
    check(try await wait { item(long)?.status == .completed && !batch.isRunning }, "이어서 번역을 끝냄")
    check(try saved() == 95 && events("got llm").suffix(2).map { $0.text.suffix(2) } == ["40", "15"], "남은 55줄만 다시 보냄")
    clean("번역 중지")

    // 3. 바쁘다는 답을 받고 30초 뒤 다시 시도하려고 기다리는 중.
    let busy = try video("busy")
    try set(stt: "busy")
    let tries = events("got stt").count
    batch.enqueue(busy, options: options)
    check(try await wait { events("got stt").count == tries + 1 }, "워커가 바쁘다고 답함")
    try await Task.sleep(for: .milliseconds(300))
    try await stops("재시도를 기다리는 중", [busy], gone: 0) { batch.stop(url: busy) }
    check(events("got stt").count == tries + 1, "다시 시도하지 않음")
    check(try await wait(3) { !batch.isRunning }, "대량 번역이 끝남")
    clean("재시도 중지")

    // 4. 일시 정지도 요청을 바로 끊고, 전체 중지는 모두 끊습니다.
    let third = try video("third")
    try set(stt: "hold")
    batch.enqueue(busy, options: options); batch.enqueue(third, options: options)
    check(try await wait { events("got stt").count == tries + 3 }, "두 영상이 답을 기다림")
    try await stops("영상 하나 일시 정지", [busy], gone: 1, as: .paused) { batch.pause(ids: [item(busy)!.id]) }
    batch.start(ids: [item(busy)!.id])
    check(try await wait { events("got stt").count == tries + 4 }, "일시 정지한 영상을 바로 다시 시작")
    try await stops("전체 중지", [busy, third], gone: 2) { batch.cancelAll() }
    check(try await wait(1) { !batch.isRunning }, "전체 중지 뒤 대량 번역이 끝남")
    try await Task.sleep(for: .seconds(1))
    check(events("got stt").count == tries + 4, "전체 중지 뒤 새 요청이 없음")
    clean("전체 중지")

    // 5. 큰 오디오를 올리는 중: 한 번에 보낼 때와 나눠 보낼 때.
    let audio = folder.appending(path: "big.m4a")
    try Data(count: 40 << 20).write(to: audio)
    try set(stt: "slow")
    for chunked in [false, true] {
      let uploads = events("uploading").count, gone = events("gone").count, client = RemoteWorkerClient(worker: pool.workers[0])
      let task = Task { _ = try await client.transcribeAudio(audioURL: audio, language: "ja", usesChunkedUpload: chunked, splitThresholdBytes: 1) }
      check(try await wait { events("uploading").count > uploads && (!chunked || events("chunk").count == 1) }, chunked ? "나눠 올리는 중" : "한 번에 올리는 중")
      try await Task.sleep(for: .milliseconds(300))
      let clock = ContinuousClock(), start = clock.now
      task.cancel()
      let result = await task.result, took = clock.now - start
      var stopped = false
      if case let .failure(error) = result { stopped = error is CancellationError }
      check(stopped && took < .seconds(1), "업로드 중(\(chunked ? "나눠서" : "한 번에")): 앱이 멈춤 \(took.formatted(.units(allowed: [.milliseconds])))")
      check(try await wait(5) { events("gone").count == gone + 1 }, "업로드가 끊김")
    }
    check(try await wait(3) { events("delete /v1/audio/uploads/u1").count == 1 }, "올리다 만 오디오를 워커에서 지움")
    clean("업로드 중지")

    // 6. 보내기 전 준비: 긴 오디오를 꺼내는 중과 SSD로 복사하는 중.
    let hours = URL(filePath: CommandLine.arguments[2]), out = folder.appending(path: "out.m4a"), copied = folder.appending(path: "copy")
    let whole = ContinuousClock().now
    try await NormalizedAudioExporter.export(asset: .init(url: hours), duration: 7200, to: out)
    let full = ContinuousClock().now - whole
    let extracting = Task { try await NormalizedAudioExporter.export(asset: .init(url: hours), duration: 7200, to: out) }
    try await Task.sleep(for: full / 4)
    let cut = ContinuousClock().now
    extracting.cancel()
    var ended = false
    if case let .failure(error) = await extracting.result { ended = error is CancellationError }
    check(ended && ContinuousClock().now - cut < .seconds(1), "오디오 추출 중(전체 \(full.formatted(.units(allowed: [.milliseconds])))): 멈춤 \((ContinuousClock().now - cut).formatted(.units(allowed: [.milliseconds])))")
    try await ExternalMediaStager.copy(hours, to: copied)
    check(FileManager.default.contentsEqual(atPath: hours.path, andPath: copied.path), "나눠 복사한 파일이 원본과 같음")
    let copying = Task { try await ExternalMediaStager.copy(audio, to: copied) }
    copying.cancel()
    if case .success = await copying.result { check(false, "복사를 멈춤") }
    // 7. 낱말 시각을 받아 긴 줄을 말한 때에 맞춰 나누고, 못 만드는 서버면 줄 시각만 받습니다.
    func cues(_ url: URL) throws -> [TranscriptCue] {
      let id = AppModel.stableJobID(forPath: url.path, sttModel: options.sttModel, sourceLanguage: "ja", chunkDuration: options.chunkDuration)
      return try store.transcript(jobID: id).flatMap { $0.cues ?? [] }
    }
    try set(stt: "words")
    let spoken = try video("spoken")
    batch.enqueue(spoken, options: options)
    check(try await wait { item(spoken)?.status == .completed && !batch.isRunning }, "낱말 시각을 주는 서버로 끝까지 번역됨")
    let lines = try cues(spoken)
    check(lines.map(\.text) == ["こんにちは。", "お元気ですか。"] && lines.map(\.startTime) == [1, 8] && lines.map(\.endTime) == [1.8, 9.2], "11초짜리 한 줄을 말한 때에 맞춰 두 줄로 나눔")
    check(lines.map { $0.words?.count } == [1, 2], "낱말 시각을 저장함")
    try set(stt: "nowords")
    let plain = try video("plain"), asked = events("asked words").count
    batch.enqueue(plain, options: options)
    check(try await wait { item(plain)?.status == .completed && !batch.isRunning }, "낱말 시각을 못 만드는 서버로도 끝까지 번역됨")
    check(try events("asked words").count == asked + 1 && cues(plain).map(\.text) == ["こんにちは"], "한 번만 더 물어 줄 시각으로 받음")
    clean("낱말 시각")
    print("PASS BatchStop")
    finish(0)
  }
}
