import AVFoundation
import VideoLingoCore

/// 번역 모드에서 STT와 번역을 원격으로 골랐을 때의 전체 과정을 진짜 AI 서비스로 봅니다. 가짜 워커 두 대가 답합니다.
/// 서비스를 찾을 수 있게 run.sh가 시험용 앱 묶음에 넣어 실행합니다. 임시 폴더의 DB만 씁니다.
@main struct RemoteWorkCheck {
  static let script = #"""
  import http.server, json, sys, threading, time
  lock, count, mode = threading.Lock(), {"stt": 0, "llm": 0, "bad": 0}, ["ok"]
  class H(http.server.BaseHTTPRequestHandler):
      protocol_version = "HTTP/1.1"
      def log_message(self, *a): pass
      def reply(self, body, status=200):
          data = json.dumps(body).encode()
          self.send_response(status); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
      def do_GET(self):
          if self.path.startswith("/mode/"): mode[0] = self.path[6:]
          self.reply(count)
      def do_POST(self):
          body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
          if mode[0] == "broken": return self.reply({"error": {"message": "x"}}, 500)
          kind = "stt" if self.path == "/v1/audio/transcriptions" else "llm"
          good = self.headers.get("Authorization") == "Bearer key"
          if kind == "stt": good = good and b"segment,word" in body and b"RIFF" in body
          else:
              asked = json.loads(body)
              good = good and self.path == "/v1/chat/completions" and asked["model"] == "Qwen3-8B" and "/no_think" in asked["messages"][0]["content"]
          with lock:
              count[kind] += 1
              if not good: count["bad"] += 1
          time.sleep(0.5)
          if kind == "stt":
              text = "今日は天気がいいので、みんなで散歩に行きました。"
              self.reply({"text": text, "language": "ja", "segments": [{"start": 2, "end": 6, "text": text, "avg_logprob": -0.1, "no_speech_prob": 0.01}]})
          else: self.reply({"choices": [{"message": {"role": "assistant", "content": "오늘은 날씨가 좋아서 다 함께 산책하러 갔습니다."}, "finish_reason": "stop"}]})
  s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
  print(s.server_address[1], flush=True)
  s.serve_forever()
  """#

  static func main() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    let folder = URL(filePath: "/private/tmp/vr-remote-" + UUID().uuidString, directoryHint: .isDirectory), fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let servers = [Process(), Process()]
    func finish(_ code: Int32) -> Never { servers.forEach { $0.terminate() }; try? fm.removeItem(at: folder); exit(code) }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    var bases: [String] = []
    for (number, process) in servers.enumerated() {
      let pipe = Pipe()
      process.executableURL = URL(filePath: "/usr/bin/python3")
      process.arguments = ["-c", script, String(number)]
      process.standardOutput = pipe
      try process.run()
      bases.append("http://127.0.0.1:" + String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    func seen(_ number: Int) async throws -> [String: Int] {
      try JSONDecoder().decode([String: Int].self, from: await URLSession.shared.data(from: URL(string: bases[number])!).0)
    }
    func set(_ number: Int, _ mode: String) async throws { _ = try await URLSession.shared.data(from: URL(string: bases[number] + "/mode/" + mode)!) }
    let workers = bases.enumerated().map { AIWorker(name: "워커\($0 + 1)", baseURL: URL(string: $1)!, token: "key", slots: 1, model: "Qwen3-8B") }

    let connection = NSXPCConnection(serviceName: "com.vvv.VideoLingo.AIService")
    connection.remoteObjectInterface = NSXPCInterface(with: VideoLingoAIServiceProtocol.self)
    connection.resume()
    func call<T: Sendable>(_ body: (VideoLingoAIServiceProtocol, @escaping @Sendable (T?) -> Void) -> Void) async -> T? {
      await withCheckedContinuation { done in
        let service = connection.remoteObjectProxyWithErrorHandler { print("서비스 연결 실패", $0); done.resume(returning: nil) } as! VideoLingoAIServiceProtocol
        body(service) { done.resume(returning: $0) }
      }
    }
    // 이 Mac의 엔진은 없는 주소라, 원격으로 가지 않으면 실패합니다.
    var options = ProcessingOptions(sourceLanguage: "ja", targetLanguages: ["ko"], translationModel: ProcessingOptions.managedLlamaModelPrefix + "test",
                                    qualityMode: .fast, continuousImprovement: false)
    options.sttEngine = .managedWhisper
    options.managedSTTURL = "http://127.0.0.1:9"
    options.managedTranslationURL = "http://127.0.0.1:9/v1/chat/completions"
    let video = folder.appending(path: "a.mp4"), database = folder.appending(path: "a.sqlite"), store = try JobStore(url: database)
    try fm.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: video)
    func request(_ id: UUID, stt: [AIWorker]?, llm: [AIWorker]?) -> StartJobRequest {
      StartJobRequest(jobID: id, mediaURL: video, securityScopedBookmark: nil, options: options, databaseURL: database,
                      workspaceURL: folder.appending(path: id.uuidString, directoryHint: .isDirectory), sttWorkers: stt, translationWorkers: llm)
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
    func saved(_ id: UUID) throws -> (stt: [Int], translated: Int) {
      let stt = try store.transcript(jobID: id), all = try store.translations(jobID: id, language: "ko", modelID: options.translationModel)
      return (stt.map(\.chunkIndex).sorted(), stt.count { all[$0.id]?.text.isEmpty == false })
    }

    // 1. 두 워커가 나눠서
    let job = UUID()
    try await start(request(job, stt: workers, llm: workers))
    var end = try await ended(job)
    var now = try saved(job)
    let first = try await seen(0), second = try await seen(1)
    check(end.status == .completed && now.stt == Array(0..<5) && now.translated == 5, "원격으로 받아쓰고 번역함: \(now) \(end.error ?? "")")
    check(first["stt"]! > 0 && second["stt"]! > 0 && first["stt"]! + second["stt"]! == 5, "받아쓰기를 나눠 맡고 같은 구간을 두 번 보내지 않음: \(first["stt"]!)+\(second["stt"]!)")
    check(first["llm"]! > 0 && second["llm"]! > 0 && first["llm"]! + second["llm"]! == 5, "번역도 나눠 맡음: \(first["llm"]!)+\(second["llm"]!)")
    check(first["bad"] == 0 && second["bad"] == 0, "키·낱말 시각·문맥·모델 이름을 함께 보냄")
    let lines = try store.transcript(jobID: job).sorted { $0.chunkIndex < $1.chunkIndex }
    check(lines.allSatisfy { ($0.cues ?? []).count == 1 && $0.startTime >= Double($0.chunkIndex) * 60 && $0.qualityNotes?.contains { $0.contains("워커") } == true }, "구간마다 제자리에 저장됨")
    let results = try fm.contentsOfDirectory(atPath: folder.appending(path: "a.videolingo").path).sorted()
    check(results == ["json", "srt", "txt"].map { "stt-worker-qwen3-8b-ja." + $0 } + ["json", "srt", "txt"].map { "translation-ko-worker-qwen3-8b." + $0 }, "결과 파일 이름은 워커의 모델: \(results)")
    check(try store.translations(jobID: job, language: "ko", modelID: options.translationModel).values.allSatisfy { WorkerNote.worker(in: $0.qualityNotes)?.hasSuffix("Qwen3-8B") == true }, "번역마다 맡은 워커와 모델을 남김")
    let bytes = try [database, URL(filePath: database.path + "-wal")].filter { fm.fileExists(atPath: $0.path) }.map { try Data(contentsOf: $0) }
    check(bytes.allSatisfy { $0.range(of: Data("\"token\"".utf8)) == nil }, "워커 키는 저장하지 않음")

    // 2. 한 워커가 오류를 내면 다른 워커가
    try await set(0, "broken")
    let half = UUID()
    try await start(request(half, stt: workers, llm: workers))
    end = try await ended(half)
    now = try saved(half)
    check(end.status == .completed && now.stt.count == 5 && now.translated == 5, "한 워커가 고장 나도 나머지가 끝까지 함: \(now)")

    // 3. 원격을 골랐는데 워커가 없으면 몰래 이 Mac에서 하지 않음
    let none = UUID()
    try await start(request(none, stt: [], llm: []))
    end = try await ended(none)
    check(end.status == .failed && end.error?.hasPrefix("원격 받아쓰기를") == true && end.error?.contains("워커가 없습니다") == true, "까닭을 알리고 멈춤: \(end.error ?? "")")

    // 4. 번역할 워커가 모두 꺼지면 받아쓴 것은 남고, 이어서 할 수 있음
    try await set(0, "ok")
    let dead = [AIWorker(name: "꺼진 워커", baseURL: URL(string: "http://127.0.0.1:9")!, token: "", model: "Qwen3-8B")]
    let later = UUID()
    try await start(request(later, stt: workers, llm: dead))
    end = try await ended(later)
    check(end.status == .failed && end.error?.contains("꺼진 워커") == true, "꺼진 워커를 알림: \(end.error ?? "")")
    try await start(request(later, stt: workers, llm: workers))
    end = try await ended(later)
    now = try saved(later)
    check(end.status == .completed && now.translated == 5, "다시 시작하면 이어서 끝냄: \(now)")

    // 5. 중지
    let stopped = UUID()
    try await start(request(stopped, stt: workers, llm: workers))
    try await Task.sleep(for: .milliseconds(900))
    let _: Bool? = await call { service, done in service.cancelJob(stopped.uuidString) { done($0) } }
    end = try await ended(stopped)
    check(end.status == .cancelled, "중지하면 바로 멈춤")
    print("PASS RemoteWork")
    finish(0)
  }
}
