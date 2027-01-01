import AVFoundation
import VideoLingoCore

/// 줄 번호, 빠진 줄 다시 묻기, 넘친 줄 줄이기, 화자 정보, 번역만 다시 하기를 진짜 AI 서비스로 봅니다. 번역은 가짜 서버가 답합니다.
/// run.sh가 시험용 앱 묶음에 넣어 실행합니다. LLM_URL과 SCENES를 주면 그 모델로 장면들을 번역해 숫자만 찍습니다.
@main struct RetranslateCheck {
  static let script = #"""
  import http.server, json, re, sys, threading, unicodedata
  asked, lock = [], threading.Lock()
  say = {1: "1| [화자 1] 오늘은 정말로 날씨가 아주 많이 좋네요", 2: "2| [화자 2] 그래", 3: "3| ⟨2~9⟩ [화자 1] 3시에 가요"}
  class H(http.server.BaseHTTPRequestHandler):
      protocol_version = "HTTP/1.1"
      def log_message(self, *a): pass
      def reply(self, body):
          data = json.dumps(body).encode()
          self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
      def do_GET(self): self.reply(asked)
      def do_POST(self):
          body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
          system, user = [m["content"] for m in body["messages"]][:2]
          with lock: asked.append(system + "\n@@\n" + user)
          lines = [int(n) for n in re.findall(r"(?m)^(\d)\| ", user.split("CURRENT SUBTITLE:")[-1])]
          if "CURRENT SUBTITLE" not in user: text = "날씨 좋네요"
          elif lines == [1, 2, 3]: text = say[1] + "\n" + say[3]
          else: text = "\n".join(say[n] for n in lines)
          self.reply({"choices": [{"message": {"role": "assistant", "content": unicodedata.normalize("NFC", text)}, "finish_reason": "stop"}]})
  s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
  print(s.server_address[1], flush=True)
  s.serve_forever()
  """#

  static func main() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    let env = ProcessInfo.processInfo.environment
    let folder = URL(filePath: "/private/tmp/vr-again-" + UUID().uuidString, directoryHint: .isDirectory), fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let server = Process(), pipe = Pipe()
    func finish(_ code: Int32) -> Never { server.terminate(); try? fm.removeItem(at: folder); exit(code) }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    server.executableURL = URL(filePath: "/usr/bin/python3")
    server.arguments = ["-c", script]
    server.standardOutput = pipe
    try server.run()
    let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let base = env["LLM_URL"] ?? "http://127.0.0.1:\(port)"

    let connection = NSXPCConnection(serviceName: "com.vvv.VideoLingo.AIService")
    connection.remoteObjectInterface = NSXPCInterface(with: VideoLingoAIServiceProtocol.self)
    connection.resume()
    func call<T: Sendable>(_ body: (VideoLingoAIServiceProtocol, @escaping @Sendable (T?) -> Void) -> Void) async -> T? {
      await withCheckedContinuation { done in
        let service = connection.remoteObjectProxyWithErrorHandler { print("서비스 연결 실패", $0); done.resume(returning: nil) } as! VideoLingoAIServiceProtocol
        body(service) { done.resume(returning: $0) }
      }
    }
    let video = folder.appending(path: "a.mp4"), database = folder.appending(path: "a.sqlite"), store = try JobStore(url: database)
    try fm.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: video)
    var options = ProcessingOptions(sourceLanguage: "ja", targetLanguages: ["ko"], translationModel: ProcessingOptions.managedLlamaModelPrefix + "test",
                                    qualityMode: .enhanced, continuousImprovement: false)
    options.managedTranslationURL = base + "/v1/chat/completions"

    /// 저장된 받아쓰기를 번역만 다시 하고 구간마다의 번역을 돌려줍니다.
    func retranslate(_ job: UUID, _ options: ProcessingOptions) async throws -> [TranslationSegment] {
      let payload = try WireCodec.encode(StartJobRequest(
        jobID: job, mediaURL: video, securityScopedBookmark: nil, options: options, databaseURL: database,
        workspaceURL: folder.appending(path: job.uuidString, directoryHint: .isDirectory), speakerTask: .retranslate))
      let error: String? = await call { service, done in service.startJob(payload) { done($0 == nil ? $1 ?? "응답 없음" : nil) } }
      check(error == nil, "작업을 시작함 \(error ?? "")")
      for _ in 0..<6000 {
        let data: Data? = await call { service, done in service.snapshot(for: job.uuidString) { data, _ in done(data) } }
        if let now = try data.map({ try WireCodec.decode(JobSnapshot.self, from: $0) }), [.completed, .cancelled, .failed].contains(now.status) {
          check(now.status != .failed, "끝남: \(now.message) \(now.error ?? "")")
          let saved = try store.translations(jobID: job, language: "ko", modelID: options.translationModel)
          return try store.transcript(jobID: job).compactMap { saved[$0.id] }
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      check(false, "제때 끝남"); fatalError()
    }

    if let scenes = env["SCENES"] {
      try await measure(URL(filePath: scenes), store: store, video: video, options: options, run: retranslate)
      finish(0)
    }

    let job = UUID()
    try store.createJob(id: job, mediaURL: video, options: options)
    let lines = [(1.0, 2.5, "[화자 1] 今日はいい天気ですね"), (3, 4, "[화자 2] そうだな"), (5, 6.2, "[화자 1] 3時に行きましょう")]
    let segment = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 0, endTime: 60, text: lines.map(\.2).joined(separator: "\n"), language: "ja",
                                    cues: lines.map { .init(startTime: $0.0, endTime: $0.1, text: $0.2) }, qualityNotes: [SpeakerTimeline.note])
    let old = TranslationSegment(transcriptID: segment.id, jobID: job, targetLanguage: "ko", modelID: options.translationModel, text: "옛 번역", qualityStatus: .reviewed)
    try store.saveSpeakerResolvedResults(transcripts: [segment], translations: [old], snapshot: JobSnapshot(id: job, status: .completed, progress: 1))
    options.speakerCards = ["화자 2": .init(gender: .male, level: .casual, note: "팀장")]
    let result = try await retranslate(job, options)
    let asked = try JSONDecoder().decode([String].self, from: await URLSession.shared.data(from: URL(string: base)!).0)
    if env["SHOW"] == "1" { print(asked.joined(separator: "\n=====\n")) }
    check(result.map(\.text) == ["[화자 1] 날씨 좋네요\n[화자 2] 그래\n[화자 1] 3시에 가요"], "빠진 줄을 채우고 넘친 줄을 줄이고 표시를 뺌: \(result.map(\.text))")
    check(asked.count == 3, "한 번 번역하고, 빠진 줄과 넘친 줄만 한 번씩 더 물음 \(asked.count)")
    check(asked[0].contains("SPEAKERS:\n[화자 2] 남성, 팀장, 반말을 씀") && asked[0].contains("1| ⟨") && asked[0].contains("더빙 대본"), "화자 정보와 음절 범위를 보냄")
    check(asked[1].hasSuffix("[화자 2] そうだな") && asked[1].components(separatedBy: "CURRENT SUBTITLE").last?.contains("3| ") == false, "둘째 줄만 다시 물음")
    check(asked[2].contains("음절 이하)") && !asked[2].contains("3時"), "첫 줄만 줄여 달라고 함")
    check(try store.transcript(jobID: job) == [segment], "받아쓰기는 그대로")
    options.fitsDubbing = false
    options.speakerCards = nil
    let plain = try await retranslate(job, options)
    let after = try JSONDecoder().decode([String].self, from: await URLSession.shared.data(from: URL(string: base)!).0).dropFirst(3)
    check(after.count == 2 && after.allSatisfy { !$0.contains("⟨") && !$0.contains("SPEAKERS") } && plain[0].text.contains("아주 많이"), "끄면 길이를 맞추지 않음")
    finish(0)
  }

  struct Scene: Decodable {
    struct Line: Decodable { let speaker: String, start: Double, end: Double, text: String }
    let language: String, lines: [Line], cards: [String: SpeakerCard]
  }

  /// 같은 장면을 끈 채로와 켠 채로 번역해 견줍니다.
  static func measure(_ file: URL, store: JobStore, video: URL, options: ProcessingOptions,
                      run: (UUID, ProcessingOptions) async throws -> [TranslationSegment]) async throws {
    let scenes = try JSONDecoder().decode([Scene].self, from: Data(contentsOf: file))
    for fits in [false, true] {
      let job = UUID(), began = Date.now
      var options = options
      options.fitsDubbing = fits
      try store.createJob(id: job, mediaURL: video, options: options)
      let segments = scenes.enumerated().map { index, scene in
        let offset = Double(index) * 60
        let cues = scene.lines.map { TranscriptCue(startTime: offset + $0.start, endTime: offset + $0.end, text: "[화자 \(index)\($0.speaker)] \($0.text)") }
        return TranscriptSegment(jobID: job, chunkIndex: index, startTime: offset, endTime: offset + 60, text: cues.map(\.text).joined(separator: "\n"), language: scene.language,
                                 cues: cues, qualityNotes: [SpeakerTimeline.note])
      }
      if fits {
        options.speakerCards = Dictionary(uniqueKeysWithValues: scenes.enumerated().flatMap { index, scene in scene.cards.map { ("화자 \(index)\($0.key)", $0.value) } })
      }
      try store.saveSpeakerResolvedResults(transcripts: segments, translations: [], snapshot: JobSnapshot(id: job, status: .completed, progress: 1))
      let done = Dictionary(uniqueKeysWithValues: try await run(job, options).map { ($0.transcriptID, $0) })
      var total = 0, long = 0, over = 0, kept = 0, blank = 0
      for (index, segment) in segments.enumerated() {
        let limits = TranslationBrief.limits(for: segment, next: nil, language: "ko")
        let rows = (done[segment.id]?.text ?? "").split(separator: "\n").map { SpeakerLines.body(of: String($0), labels: [SpeakerLines.leadingLabel(String($0)) ?? ""]) }
        total += limits.count
        kept += rows.count == limits.count ? 1 : 0
        blank += rows.count { $0 == "…" }
        for (row, cue) in zip(rows, segment.cues ?? []) {
          let size = Double(TranslationBrief.syllables(row)) / TranslationBrief.koreanRate, length = cue.endTime - cue.startTime
          over += size > length * 1.25 ? 1 : 0
        }
        for (row, limit) in zip(rows, limits) where TranslationBrief.syllables(row) > limit.upperBound { long += 1 }
        if ProcessInfo.processInfo.environment["SHOW"] == "1" { print("--- \(index) \(fits)\n" + (done[segment.id]?.text ?? "")) }
      }
      print("길이 맞춤 \(fits ? "켬" : "끔"): \(total)줄 · 줄 수 맞은 장면 \(kept)/\(segments.count) · 못 받은 줄 \(blank) · 범위 넘음 \(long * 100 / total)% · 원래 말의 1.25배 넘음 \(over * 100 / total)% · \(Int(Date.now.timeIntervalSince(began)))초")
    }
  }
}
