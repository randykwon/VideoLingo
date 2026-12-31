import AVFoundation
import CryptoKit
import VideoLingoCore

/// "여기까지만 받아쓰고 번역"과 "앞부분만 하기"를 진짜 AI 서비스로 봅니다. 받아쓰기와 번역은 가짜 서버가 답합니다.
/// 서비스를 찾을 수 있게 run.sh가 시험용 앱 묶음에 넣어 실행합니다. 임시 폴더의 DB만 씁니다.
@main struct PartialWorkCheck {
  static let script = #"""
  import http.server, json, sys, threading, time
  lock, count = threading.Lock(), {"stt": 0, "llm": 0}
  class H(http.server.BaseHTTPRequestHandler):
      protocol_version = "HTTP/1.1"
      def log_message(self, *a): pass
      def reply(self, body):
          data = json.dumps(body).encode()
          self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
      def do_GET(self): self.reply(count)
      def do_POST(self):
          self.rfile.read(int(self.headers.get("Content-Length") or 0))
          kind = "stt" if "inference" in self.path else "llm"
          with lock: count[kind] += 1; n = count[kind]
          time.sleep(0.8 if kind == "stt" else 0.05)
          if kind == "stt":
              text = "今日は天気がいいので%d人で散歩に行きました。" % (n + 10)
              self.reply({"text": text, "language": "ja", "segments": [{"start": 1, "end": 5, "text": text, "avg_logprob": -0.1, "no_speech_prob": 0.01}]})
          else: self.reply({"choices": [{"message": {"role": "assistant", "content": "오늘은 날씨가 좋아서 여럿이 산책하러 갔습니다."}, "finish_reason": "stop"}]})
  s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
  print(s.server_address[1], flush=True)
  s.serve_forever()
  """#

  static func main() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    let folder = URL(filePath: "/private/tmp/vr-part-" + UUID().uuidString, directoryHint: .isDirectory), fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let server = Process(), pipe = Pipe()
    func finish(_ code: Int32) -> Never { server.terminate(); try? fm.removeItem(at: folder); exit(code) }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    server.executableURL = URL(filePath: "/usr/bin/python3")
    server.arguments = ["-c", script]
    server.standardOutput = pipe
    try server.run()
    let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let base = "http://127.0.0.1:\(port)"
    func asked() async throws -> Int {
      try JSONDecoder().decode([String: Int].self, from: await URLSession.shared.data(from: URL(string: base)!).0)["stt"] ?? 0
    }

    let connection = NSXPCConnection(serviceName: "com.vvv.VideoLingo.AIService")
    connection.remoteObjectInterface = NSXPCInterface(with: VideoLingoAIServiceProtocol.self)
    connection.resume()
    func call<T: Sendable>(_ body: (VideoLingoAIServiceProtocol, @escaping @Sendable (T?) -> Void) -> Void) async -> T? {
      await withCheckedContinuation { done in
        let service = connection.remoteObjectProxyWithErrorHandler { print("서비스 연결 실패", $0); done.resume(returning: nil) } as! VideoLingoAIServiceProtocol
        body(service) { done.resume(returning: $0) }
      }
    }
    var options = ProcessingOptions(sourceLanguage: "ja", targetLanguages: ["ko"], translationModel: ProcessingOptions.managedLlamaModelPrefix + "test",
                                    qualityMode: .fast, continuousImprovement: false)
    options.sttEngine = .managedWhisper
    options.managedSTTURL = base
    options.managedTranslationURL = base + "/v1/chat/completions"
    let video = folder.appending(path: "a.mp4"), database = folder.appending(path: "a.sqlite"), store = try JobStore(url: database)
    try fm.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: video)
    func request(_ id: UUID, until: TimeInterval? = nil, workers: [SpeechWorker] = []) -> StartJobRequest {
      StartJobRequest(jobID: id, mediaURL: video, securityScopedBookmark: nil, options: options, databaseURL: database,
                      workspaceURL: folder.appending(path: id.uuidString, directoryHint: .isDirectory),
                      speechWorkers: workers, speechOnly: !workers.isEmpty, untilTime: until)
    }
    func start(_ request: StartJobRequest) async throws {
      let payload = try WireCodec.encode(request)
      let error: String? = await call { service, done in service.startJob(payload) { done($0 == nil ? $1 ?? "응답 없음" : nil) } }
      check(error == nil, "작업을 시작함 \(error ?? "")")
    }
    func snapshot(_ id: UUID) async throws -> JobSnapshot? {
      let data: Data? = await call { service, done in service.snapshot(for: id.uuidString) { data, _ in done(data) } }
      return try data.map { try WireCodec.decode(JobSnapshot.self, from: $0) }
    }
    func ended(_ id: UUID, _ seen: (JobSnapshot) -> Void = { _ in }) async throws -> JobSnapshot {
      for _ in 0..<600 {
        if let now = try await snapshot(id) { seen(now); if [.completed, .cancelled, .failed].contains(now.status) { return now } }
        try await Task.sleep(for: .milliseconds(50))
      }
      check(false, "30초 안에 끝남")
      fatalError()
    }
    func stopHere(_ id: UUID) async -> Bool { await call { service, done in service.finishJobHere(id.uuidString) { done($0) } } ?? false }
    func saved(_ id: UUID) throws -> (stt: [Int], translated: Int) {
      let stt = try store.transcript(jobID: id), all = try store.translations(jobID: id, language: "ko", modelID: options.translationModel)
      return (stt.map(\.chunkIndex).sorted(), stt.count { all[$0.id]?.text.isEmpty == false })
    }

    // 1. 받아쓰는 도중에 "여기까지만"
    let job = UUID()
    try await start(request(job))
    while try await asked() < 2 { try await Task.sleep(for: .milliseconds(20)) }
    check(await stopHere(job), "받아쓰는 중에 여기까지만 하기를 받음")
    var end = try await ended(job)
    var now = try saved(job)
    check(now.stt == [0, 1] && now.translated == 2, "받아쓰던 둘째 구간까지 저장하고 둘 다 번역함: \(now)")
    check(try await asked() == 2, "셋째 구간은 받아쓰지 않음")
    check(end.status == .cancelled && end.message.hasPrefix("2:00까지 받아쓰기·번역 완료") && end.error == nil, "끝난 곳을 알림: \(end.message)")
    check(abs(end.sttProgress - 0.4) < 0.01 && end.progress < 0.5, "전체 가운데 40%로 남김")

    // 2. 앞부분만 이어서
    var highest = 0.0
    try await start(request(job, until: 240))
    end = try await ended(job) { if ![.completed, .cancelled].contains($0.status) { highest = max(highest, $0.progress) } }
    now = try saved(job)
    check(now.stt == [0, 1, 2, 3] && now.translated == 4, "4분까지만 이어서 함: \(now)")
    check(try await asked() == 4 && highest > 0.6, "받아쓴 구간은 다시 하지 않고, 진행률은 앞부분 기준(\(Int(highest * 100))%)")
    check(try store.snapshot(jobID: job)?.status == .cancelled, "나머지가 남은 작업으로 저장됨")

    // 3. 받아쓴 데까지만 더빙
    let worker = SpeechWorker(name: "가짜", baseURL: URL(string: base)!, token: "")
    let lines = DubbingPlan.lines(transcript: try store.transcript(jobID: job), translations: try store.translations(jobID: job, language: "ko", modelID: options.translationModel))
    let speech = folder.appending(path: job.uuidString).appending(path: "TranslatedSpeech")
    try fm.createDirectory(at: speech, withIntermediateDirectories: true)
    for line in lines {
      let key = SHA256.hash(data: Data("\(worker.engine.cacheID)-\(SpeechVoice.woman.rawValue)|ko|\(line.text)".utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
      try? fm.copyItem(at: URL(filePath: CommandLine.arguments[2]), to: speech.appending(path: "line-\(key).wav"))
    }
    check(lines.count == 4, "번역한 네 줄을 읽음")
    try await start(request(job, workers: [worker]))
    end = try await ended(job)
    let dubbed = folder.appending(path: job.uuidString).appending(path: "dubbed-ko.mp4")
    let length = fm.fileExists(atPath: dubbed.path) ? try await AVURLAsset(url: dubbed).load(.duration).seconds : 0
    check(end.status == .completed && abs(length - 240) < 0.5, "더빙 영상이 받아쓴 4분까지임: \(length)초 · \(end.message)")
    check(try store.snapshot(jobID: job)?.status == .cancelled, "더빙해도 나머지가 남은 작업임")

    // 4. 나머지까지
    try await start(request(job))
    end = try await ended(job)
    now = try saved(job)
    check(end.status == .completed && now.stt == Array(0..<5) && now.translated == 5, "시작/재개로 끝까지 함: \(now)")
    check(try await asked() == 5, "남은 한 구간만 받아씀")
    check(await stopHere(job) == false, "끝난 작업은 끊지 않음")

    // 5. 처음부터 앞부분만, 그리고 시작하자마자 끊기
    let first = UUID()
    try await start(request(first, until: 60))
    end = try await ended(first)
    check(try saved(first).stt == [0] && end.message.hasPrefix("1:00까지"), "처음 1분만 함")
    let quick = UUID()
    try await start(request(quick))
    while await !stopHere(quick) { try await Task.sleep(for: .milliseconds(5)) }
    end = try await ended(quick)
    now = try saved(quick)
    check(now.stt == [0] && now.translated == 1, "시작하자마자 눌러도 첫 구간은 함")

    // 6. 그냥 중지는 전과 같음
    let stopped = UUID()
    try await start(request(stopped))
    try await Task.sleep(for: .milliseconds(1200))
    let _: Bool? = await call { service, done in service.cancelJob(stopped.uuidString) { done($0) } }
    end = try await ended(stopped)
    check(end.status == .cancelled && end.message.contains("취소"), "중지는 바로 멈춤")
    print("PASS PartialWork")
    finish(0)
  }
}
