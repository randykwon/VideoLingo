import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 편집용 글 작업 나누기: 가짜 서버로 실제로 나뉘는지, 틀린 답·끊긴 서버의 몫을 이 Mac이 다시 하는지 봅니다.
@main struct EditShare {
  static let script = """
  import http.server, json, re, sys, time
  name = sys.argv[1]
  class H(http.server.BaseHTTPRequestHandler):
      def log_message(self, *a): pass
      def reply(self, body, code=200):
          data = json.dumps(body).encode()
          self.send_response(code); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
      def do_GET(self):
          if self.path.endswith("/health"): self.reply({"status": "ok", "version": "t", "accelerator": "cpu" if name == "cpu" else "metal"})
          elif self.path.endswith("/v1/models") and name == "gguf": self.reply({"data": [{"id": "qwen3-8b-test", "backend": "llama_cpp", "context_length": None}]})
          else: self.reply({"effective_performance": {"stt_concurrency": 1, "llm_concurrency": 2}, "defaults": {"llm_model": "qwen4-35b-a3b" if name == "qwen4" else "qwen3-8b-test"},
              "runtime": {"vision": {"models": ["gemma3-4b", "qwen3-vl-4b"]}} if name == "gguf" else {}})
      def do_POST(self):
          b = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
          system, user = b["messages"][0]["content"], b["messages"][1]["content"]
          time.sleep(2.5 if name == "slow" else 0.3)
          if name == "broken": return self.reply({"error": "x"}, 500)
          if name == "away":
              ok = "response_format" not in b and "conforming to this schema" in system and "/no_think" in system
              if not ok: return self.reply({"error": "schema"}, 400)
          if name in ("qwen4", "gguf") and ("response_format" not in b or "conforming to this schema" in system): return self.reply({"error": "schema"}, 400)
          # 한글은 실행 인자로 넘어오며 자모로 풀리므로, 번호로만 줄을 찾습니다.
          rows = re.findall(r"^(\\d+)\\. (.*)$", user, re.M)
          lines = [{"n": int(i), "text": name + t} for i, t in rows]
          if name == "partial": lines = lines[:-1]
          self.reply({"choices": [{"message": {"content": json.dumps({"lines": lines})}}]})
  s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
  print(s.server_address[1], flush=True)
  s.serve_forever()
  """

  @MainActor static var servers: [Process] = []
  @MainActor static func finish(_ code: Int32) -> Never { servers.forEach { $0.terminate() }; exit(code) }

  @MainActor static func main() async {
    // 오류로 끝나도 가짜 서버를 남기지 않습니다.
    do { try await run() } catch { print("FAIL", error); finish(1) }
  }

  @MainActor static func run() async throws {
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    guard Bundle.main.bundleIdentifier == nil,
      ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"].map(URL.applicationSupportDirectory.path.hasPrefix) == true
    else { print("FAIL 임시 홈이 필요합니다. run.sh로 실행하세요"); exit(1) }
    UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
    func serve(_ name: String) throws -> String {
      let process = Process(), pipe = Pipe()
      process.executableURL = URL(filePath: "/usr/bin/python3")
      process.arguments = ["-c", script, name]
      process.standardOutput = pipe
      try process.run()
      servers.append(process)
      return "http://127.0.0.1:" + String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let here = try serve("here")
    let client = ExternalLLMClient(configuration: .init(endpoint: here, model: "local", apiKey: nil)!, timeout: 20, maxAttempts: 1)
    let pool = RemoteWorkerPool.shared, share = EditLLMPool.shared
    var project = VideoEditProject()
    let cues = (0..<96).map { EditableSubtitleCue(startTime: Double($0), endTime: Double($0) + 1, text: "줄\($0)") }
    project.subtitleTracks = [EditableSubtitleTrack(name: "자막", language: "ko", cues: cues)]
    func rewrite() async throws -> (lines: [SubtitleRewrite], seconds: Double, note: String?) {
      let start = ContinuousClock.now
      let made = try await EditAgentService.rewritten("짧게", project: project, client: client) { _ in }
      guard case .rewriteSubtitles(_, let lines) = made.action.kind else { return ([], 0, nil) }
      return (lines, Double((ContinuousClock.now - start).components.attoseconds) / 1e18 + Double((ContinuousClock.now - start).components.seconds), made.note)
    }
    /// 줄이 빠지거나 섞이지 않고 원래 순서인지.
    func whole(_ lines: [SubtitleRewrite]) -> Bool {
      lines.map(\.id) == cues.map(\.id) && zip(lines, cues).allSatisfy { $0.text.hasSuffix($1.text) }
    }
    func count(_ name: String) -> Int { share.lastSplit.first { $0.name == name }?.count ?? 0 }

    let alone = try await rewrite()
    check(whole(alone.lines) && count("이 Mac") == 8, "서버가 없으면 이 Mac이 모두 함")

    share.isOwnModel = { $0.absoluteString.hasPrefix(here) }
    try await pool.connectAndAdd(name: "거실", address: serve("away"), token: "", usesAuthentication: false)
    let both = try await rewrite()
    print("   혼자 \(alone.seconds)초 → 나눠서 \(both.seconds)초", share.lastSplit)
    check(whole(both.lines) && both.note == nil && count("거실") >= 3 && count("이 Mac") >= 1, "나눠서 하고 순서가 지켜짐")
    check(both.seconds < alone.seconds * 0.7, "나누면 빨라짐")
    check(both.lines.contains { $0.text.hasPrefix("away") }, "형식을 지시문에 적어 보냄")
    check(pool.activeLeaseCount(for: pool.workers[0].id) == 0, "빌린 자리를 돌려줌")

    share.selection.setMode(.localOnly, registered: pool.workers.map(\.id))
    let off = try await rewrite()
    check(whole(off.lines) && count("거실") == 0, "‘이 Mac만’이면 보내지 않음")
    share.selection.setMode(.all, registered: [])
    share.isOwnModel = { _ in false }
    _ = try await rewrite()
    check(count("거실") == 0, "직접 고른 외부 모델이면 나누지 않음")
    share.isOwnModel = { $0.absoluteString.hasPrefix(here) }

    for (name, what) in [("partial", "줄을 빠뜨린 서버"), ("broken", "오류를 내는 서버"), ("cpu", "그래픽카드가 없는 서버")] {
      pool.remove(pool.workers[0].id)
      try await pool.connectAndAdd(name: "거실", address: serve(name), token: "", usesAuthentication: false)
      let made = try await rewrite()
      check(whole(made.lines) && made.lines.allSatisfy { $0.text.hasPrefix("here") } && count("이 Mac") == 8, "\(what)의 몫은 이 Mac이 다시 함")
      check(pool.activeLeaseCount(for: pool.workers[0].id) == 0, "\(what): 빌린 자리를 돌려줌")
    }

    pool.remove(pool.workers[0].id)
    try await pool.connectAndAdd(name: "거실", address: serve("away"), token: "", usesAuthentication: false)
    servers.last?.terminate()
    try await Task.sleep(for: .milliseconds(300))
    let dead = try await rewrite()
    check(whole(dead.lines) && count("거실") == 0 && dead.seconds < 15, "연결됐던 서버가 꺼져도 멈추지 않음")

    let task = Task { try await rewrite() }
    try await Task.sleep(for: .milliseconds(200))
    task.cancel()
    var cancelled = false
    do { _ = try await task.value } catch { cancelled = error is CancellationError }
    check(cancelled, "취소하면 바로 멈춤")

    // 응답 속도에 맞춰 나누기: 여덟 배 느린 서버는 한 번 재 본 뒤로는 끝을 붙잡지 않습니다.
    pool.remove(pool.workers[0].id)
    try await pool.connectAndAdd(name: "느린 방", address: serve("slow"), token: "", usesAuthentication: false)
    let measuring = try await rewrite()
    check(whole(measuring.lines) && count("느린 방") >= 1, "처음에는 느린 서버도 한 번 써 봄")
    let paced = try await rewrite()
    print("   처음 \(measuring.seconds)초 → 속도를 안 뒤 \(paced.seconds)초", share.lastSplit)
    check(whole(paced.lines) && count("느린 방") <= 1 && paced.seconds < measuring.seconds + 0.3, "느린 서버를 덜 부름")
    pool.remove(pool.workers[0].id)
    try await pool.connectAndAdd(name: "빠른 방", address: serve("away"), token: "", usesAuthentication: false)
    let slowHere = try serve("slow")
    let slowClient = ExternalLLMClient(configuration: .init(endpoint: slowHere, model: "slow-local", apiKey: nil)!, timeout: 20, maxAttempts: 1)
    share.isOwnModel = { $0.absoluteString.hasPrefix(slowHere) }
    for round in 1...2 {
      let start = ContinuousClock.now
      _ = try await EditAgentService.rewritten("짧게", project: project, client: slowClient) { _ in }
      let took = start.duration(to: .now)
      print("   이 Mac이 느릴 때 \(round)번째 \(took)", share.lastSplit)
      check(count("빠른 방") >= 6 && took < .seconds(4), "이 Mac이 느리면 빠른 서버가 더 많이 함")
    }
    share.isOwnModel = { $0.absoluteString.hasPrefix(here) }

    // 편집 판단까지 분산 워커에 맡기기
    let app = AppModel(autoloadLastVideo: false)
    var preference = AIEditLLMPreference.load()
    preference.mode = .remoteWorker
    var refused = false
    pool.remove(pool.workers[0].id)
    do { _ = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: app) } catch { refused = error.localizedDescription.contains("‘로컬’") }
    check(refused, "맡을 워커가 없으면 이 Mac으로 넘기지 않고 알림")
    /// 워커에게 맡긴 편집 모델로 자막을 다시 써 봅니다.
    func judged(_ llm: ResolvedAIEditLLM) async throws -> [SubtitleRewrite] {
      let made = try await EditAgentService.rewritten("짧게", project: project, client: ExternalLLMClient(configuration: llm.configuration, timeout: 20, maxAttempts: 1)) { _ in }
      guard case .rewriteSubtitles(_, let lines) = made.action.kind else { return [] }
      return lines
    }
    try await pool.connectAndAdd(name: "거실", address: serve("away"), token: "", usesAuthentication: false)
    share.selection.setMode(.localOnly, registered: pool.workers.map(\.id))
    let plain = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: app)
    check(plain.displayLabel == "qwen3-8b-test (거실)" && plain.contextSize == 8192, "Qwen 4가 아니어도 번역 워커의 모델로 편집함")
    check(ExternalLLMClient(configuration: plain.configuration, timeout: 90).timeout == 300, "번역과 겹쳐 답이 늦어도 기다림")
    for request in ["30초부터 40초까지 잘라내고 자막을 노란색으로 바꿔 줘", "9:16 숏폼으로 바꾸고 움직이는 인물 추적해 줘", "예능 템플릿 적용하고 모든 클립에 줌인 전환 넣어 줘"] {
      let system = EditAgentCatalog.systemPrompt(allowReads: false, wiki: EditFeatureWiki.search(request), compact: true)
      let fitted = try? await plain.fittedPrompt(system: system, user: request + "\n" + String(repeating: "자료 ", count: 300))
      check(fitted != nil, "편집 지시문이 워커의 입력 한도에 들어감 (\(system.utf8.count)바이트): \(request)")
    }
    let plainLines = try await judged(plain)
    check(whole(plainLines) && plainLines.allSatisfy { $0.text.hasPrefix("away") }, "형식을 강제하지 못하는 워커에는 지시문에 적어 보냄")
    share.selection.setMode(.all, registered: [])
    let localSight = try? await app.editor.resolveEditingVision(appModel: app)
    check(localSight?.onWorker != true, "그림 모델이 없는 워커에는 장면 이미지를 보내지 않음")
    try await pool.connectAndAdd(name: "작업실", address: serve("gguf"), token: "", usesAuthentication: false)
    share.selection.set(pool.workers[0].id, used: false, registered: pool.workers.map(\.id))
    let gguf = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: app)
    let ggufLines = try await judged(gguf)
    check(gguf.displayLabel == "qwen3-8b-test (작업실)" && ggufLines.allSatisfy { $0.text.hasPrefix("gguf") } && whole(ggufLines), "고른 워커만 쓰고, GGUF 모델은 서버가 형식을 강제함")
    EditingLLMSettings.shared.update({ var next = preference; next.mode = .inheritApp; return next }())
    EditingLLMSettings.shared.usesWorker = true
    let sight = try await app.editor.resolveEditingVision(appModel: app)
    check(sight.onWorker && sight.llm.configuration.model == "qwen3-vl-4b" && AIEditLLMPreference.load().mode == .remoteWorker, "장면 이미지도 워커의 그림 모델이 봄")
    EditingLLMSettings.shared.usesWorker = false
    check(EditingLLMSettings.shared.preference.mode == .inheritApp && AIEditLLMPreference.load().mode == .inheritApp, "로컬로 바꾸면 전에 쓰던 방식으로 돌아감")
    share.selection = .all
    while let first = pool.workers.first { pool.remove(first.id) }
    try await pool.connectAndAdd(name: "거실", address: serve("away"), token: "", usesAuthentication: false)
    try await pool.connectAndAdd(name: "서재", address: serve("qwen4"), token: "", usesAuthentication: false)
    let remote = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: app)
    check(remote.displayLabel == "Qwen 4 (서재)" && remote.configuration.model == STTServerModel.qwen4ID, "여러 워커 중 Qwen 4를 먼저 씀")
    let judgedLines = try await judged(remote)
    check(whole(judgedLines) && judgedLines.allSatisfy { $0.text.hasPrefix("qwen4") }, "답 형식을 서버가 강제하도록 보냄")
    pool.remove(pool.workers[0].id)
    let shared = try await rewrite()
    check(whole(shared.lines) && count("서재") >= 1, "이 Mac의 모델을 쓸 때도 Qwen 4 서버와 나눔")

    if let out = ProcessInfo.processInfo.environment["SHOTS"] {
      _ = NSApplication.shared
      pool.remove(pool.workers[0].id)
      try await pool.connectAndAdd(name: "거실 맥", address: serve("away"), token: "", usesAuthentication: false)
      try await pool.connectAndAdd(name: "윈도우 PC", address: serve("cpu"), token: "", usesAuthentication: false)
      _ = try await rewrite()
      let view = NSHostingView(rootView: EditLLMWorkerSection().padding(16).frame(width: 460).background(.background))
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
      window.contentView = view
      try await Task.sleep(for: .milliseconds(500))
      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
      view.cacheDisplay(in: view.bounds, to: rep)
      try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: out).appending(path: "share.png"))
      // 편집 채팅의 로컬·분산 워커 선택과 모델 설정
      for (name, worker, alive) in [("local", false, true), ("worker", true, true), ("none", true, false)] {
        EditingLLMSettings.shared.usesWorker = worker
        if !alive { while let first = pool.workers.first { pool.remove(first.id) } }
        let view = NSHostingView(rootView: VStack(alignment: .leading, spacing: 16) { EditModelPlaceBar(locked: false); EditRemoteModelStatus() }.padding(12).frame(width: 340).background(.background))
        window.setContentSize(view.fittingSize)
        window.contentView = view
        try await Task.sleep(for: .milliseconds(500))
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: out).appending(path: "place-\(name).png"))
      }
    }
    finish(0)
  }
}
