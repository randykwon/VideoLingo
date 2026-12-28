import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 연결된 컴퓨터를 대량번역 서버로 켜기: 진짜 관리 프로그램에 명령을 보내 업데이트, 설치, 등록, 실패, 중단, 끄기를 봅니다.
/// 기본은 가짜 서버로 빠르게 돕니다. REAL_INSTALL=1이면 진짜 서버와 작은 모델을 설치해 영상 하나를 대량번역으로 끝냅니다.
@main struct TranslationWorker {
  static let install = """
    #!/bin/bash
    cd "$(dirname "$0")"
    [ ! -f ../fail ] || { echo "✗ ffmpeg이(가) 필요합니다. 설치한 뒤 다시 실행하세요." >&2; echo "안내" >&2; exit 1; }
    echo "==> 번역 모델 내려받는 중 1.0/2.0GB"
    if [ -f ../slow ]; then sleep 60; else sleep 1; fi
    [ ! -f ../engine ] || touch gguf-engine
    """
  static let qwen4 = """
    #!/bin/bash
    echo "==> Qwen 4 시험 번역 중"; sleep 1
    [ ! -f ../slow4 ] || { echo "✗ Qwen 4가 이 Mac에서는 너무 느려 지금 모델을 계속 씁니다." >&2; exit 1; }
    """
  static let service = """
    #!/bin/bash
    cd "$(dirname "$0")"
    port=$(sed -n 's/^STTLMM_PORT=//p' .env)
    case $1 in
      start) nohup /usr/bin/python3 server.py $port > /dev/null 2>&1 < /dev/null & echo $! > pid; sleep 1 ;;
      stop) [ ! -f pid ] || kill $(cat pid); rm -f pid ;;
    esac
    exit 0
    """
  static let server = """
    import http.server, json, os, sys
    sent = {}
    def models(): return json.load(open("models.json")) if os.path.exists("models.json") else {"installed": [], "llm": "qwen3-8b"}
    def save(m): json.dump(m, open("models.json", "w"))
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_GET(self):
            body = {"status": "ok", "version": "test", "accelerator": "metal"} if self.path == "/health" else self.manage() if self.path.startswith("/v1/models") else {"effective_performance": {"stt_concurrency": 1, "llm_concurrency": 2},
                "defaults": {"llm_model": "qwen4-35b-a3b" if "VAUTOLANG_LLM=qwen4" in open(".env").read() else models()["llm"]}}
            self.reply(body)
        def reply(self, body):
            data = json.dumps(body).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
        def do_POST(self): self.reply(self.manage())
        do_PATCH = do_POST
        def manage(self):
            raw = self.rfile.read(int(self.headers.get("Content-Length") or 0)); m = models()
            if self.path == "/v1/models":
                return {"data": [{"id": i, "kind": "llm", "display_name": i, "size_gb": 1, "min_ram_gb": 1, "installed": n, "backend": "llama_cpp", "backend_available": os.path.exists("gguf-engine"), "repo": "upload:" + i if n else ""}
                    for i, n in [("catalog", False)] + [(i, True) for i in m["installed"]]]}
            if self.path == "/v1/admin/defaults": m["llm"] = json.loads(raw)["default_llm_model"]; save(m)
            if self.path == "/v1/translate": return {"translations": [{"text": "좋은 날입니다"}] * 2}
            if self.path == "/v1/models/local/uploads" and self.command == "POST":
                b = json.loads(raw); sent.update({"upload_id": "u", "model_id": b["model_id"], "files": [{**f, "received": 0} for f in b["files"]]}); return sent
            if self.path.endswith("/complete"): m["installed"].append(sent["model_id"]); save(m)
            return {"uploads": [], "jobs": [], "errors": []}
    http.server.ThreadingHTTPServer(("0.0.0.0", int(sys.argv[1])), H).serve_forever()
    """

  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home),
      let app = env["WORKER_APP"], let scripts = env["WORKER_SCRIPTS"] else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME), WORKER_APP, WORKER_SCRIPTS가 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let real = env["REAL_INSTALL"] == "1"
    let fm = FileManager.default, domain = ProcessInfo.processInfo.processName
    let root = URL(filePath: home).appending(path: "worker"), stt = root.appending(path: "stt")
    try fm.createDirectory(at: stt, withIntermediateDirectories: true)
    let clientEnv = env.merging(["HOME": home, "VAUTOLANG_STT_DIR": stt.path, "VAUTOLANG_WORKER_BIND": "127.0.0.1",
      // 함께 도는 다른 테스트와 같은 포트를 고르지 않게 합니다.
      "VAUTOLANG_STT_PORT": "\(20000 + Int(ProcessInfo.processInfo.processIdentifier) % 2000 * 10)",
      "VAUTOLANG_STT_LABEL": "com.vvv.VideoLingo.stt-test-\(ProcessInfo.processInfo.processIdentifier)"]) { $1 }
    func launch(_ path: String, _ args: [String], _ extra: [String: String] = [:]) throws -> Process {
      let process = Process()
      process.executableURL = URL(filePath: path); process.arguments = args
      process.environment = clientEnv.merging(extra) { $1 }
      process.standardOutput = FileHandle.nullDevice
      try process.run()
      return process
    }
    var agent: Process?
    func finish(_ code: Int32) -> Never {
      agent?.terminate()
      if let stop = try? launch("/bin/bash", ["-c", "[ ! -f '\(stt.path)/service.sh' ] || /bin/bash '\(stt.path)/service.sh' stop"]) { stop.waitUntilExit() }
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }

    // 가짜 서버 저장소와 설치 스크립트
    let repo = URL(filePath: home).appending(path: "repo"), fake = URL(filePath: home).appending(path: "fake")
    try fm.createDirectory(at: fake, withIntermediateDirectories: true)
    for (name, text) in ["install.sh": install, "qwen4.sh": qwen4, "service.sh": service, "server.py": server] {
      try text.write(to: fake.appending(path: name), atomically: true, encoding: .utf8)
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.appending(path: name).path)
    }
    try fm.copyItem(atPath: scripts + "/.env.example", toPath: fake.appending(path: ".env.example").path)
    let make = try launch("/bin/bash", ["-c", """
      mkdir -p '\(repo.path)/src' && cd '\(repo.path)' && touch pyproject.toml README.md src/a.py && git init -q && git add -A \
      && git -c user.name=t -c user.email=t@example.com commit -qm t
      """])
    make.waitUntilExit()

    let deploy = WorkerDeployServer.shared, setup = TranslationServerSetup.shared, pool = RemoteWorkerPool.shared
    setup.pollInterval = .milliseconds(300)
    deploy.port = UInt16(27_000 + Int.random(in: 0..<800))
    deploy.lanAddress = "127.0.0.1"
    let fetched = real ? await deploy.fetchSTTServer(scripts: URL(filePath: scripts)) : await deploy.fetchSTTServer(from: repo.path, scripts: fake)
    check(fetched, "서버 파일 준비 \(deploy.lastError ?? "")")

    // 번역 서버 기능이 없는 예전 관리 프로그램에서 시작합니다.
    let old = WorkerWatchdogScript.source.replacingOccurrences(of: #", "translation": TRANSLATION}"#, with: "}")
    check(old != WorkerWatchdogScript.source, "예전 관리 프로그램 준비")
    let agentFile = root.appending(path: "watchdog.py")
    try old.write(to: agentFile, atomically: true, encoding: .utf8)
    deploy.start()
    for _ in 0..<50 where !deploy.isRunning { try await Task.sleep(for: .milliseconds(100)) }
    deploy.lanAddress = "127.0.0.1"
    let port = Int(deploy.port) + 1_000
    var pair = URLRequest(url: URL(string: "http://127.0.0.1:\(deploy.port)/v1/deploy/pair")!)
    pair.httpMethod = "POST"
    pair.httpBody = try JSONEncoder().encode(WorkerPairRequest(bootstrapToken: deploy.bootstrapToken.token, name: "거실 Mac", platform: .macosArm64, workerPort: port))
    try await URLSession.shared.data(for: pair).0.write(to: root.appending(path: "pairing.json"))
    check(deploy.pairedWorkers.count == 1 && setup.candidates.map(\.name) == ["거실 Mac"], "연결된 Mac이 대량번역 목록에 나타남")
    let node = deploy.pairedWorkers[0]
    agent = try launch("/usr/bin/python3", [agentFile.path], ["VAUTOLANG_WORKER_PORT": String(port)])
    func settle(_ seconds: Double = 60) async throws -> [String] {
      var seen: [String] = []
      let end = Date.now.addingTimeInterval(seconds)
      while case let .working(text) = setup.states[node.id], Date.now < end {
        if seen.last != text { seen.append(text); if real { print("  ", text) } }
        try await Task.sleep(for: .milliseconds(100))
      }
      return seen
    }
    try await Task.sleep(for: .seconds(2))
    setup.start(node)
    _ = try await settle()
    check(setup.states[node.id] == .failed("배포 센터에서 앱을 새 버전으로 배포한 뒤 다시 누르세요."), "배포본이 없으면 할 일을 알림")
    let published = await deploy.publishRelease(version: "9.0.0", notes: "", app: URL(filePath: app))
    check(published, "새 버전 배포 \(deploy.lastError ?? "")")

    if real {
      // 시험에는 작은 모델을 씁니다.
      let small = try String(contentsOfFile: scripts + "/.env.example", encoding: .utf8)
        + "\nSTTLMM_MODELS__DEFAULT_STT_MODEL=\(env["STT_MODEL"] ?? "")\nSTTLMM_MODELS__DEFAULT_LLM_MODEL=\(env["LLM_MODEL"] ?? "")\nSTTLMM_MODEL_DIR=\(home)/models\n"
      try small.write(to: stt.appending(path: ".env"), atomically: true, encoding: .utf8)
    }
    setup.start(node)
    var seen = try await settle(real ? 900 : 90)
    check(setup.states[node.id] == nil, "업데이트부터 설치까지 한 번에 끝남 \(setup.states[node.id].map { "\($0)" } ?? "")")
    check(seen.contains { $0.hasPrefix("v9.0.0") } && seen.contains { $0.contains("모델 내려받는 중") }, "진행 상황이 보임")
    check(pool.workers.map(\.name).count == 1 && setup.candidates.isEmpty, "서버 목록에 자동 등록")
    check(pool.totalSTTSlots > 0 && pool.totalTranslationSlots > 0, "STT \(pool.totalSTTSlots)자리 · 번역 \(pool.totalTranslationSlots)자리")
    check(setup.pairedNode(for: pool.workers[0])?.id == node.id, "등록된 서버를 끌 수 있음")

    if real {
      try await translate(CommandLine.arguments[1], check)
    } else {
      // Qwen 4로 바꾸기: 시험이 안 되면 쓰던 서버가 그대로 돌고, 되면 바뀝니다.
      let first = pool.workers[0]
      check(!pool.usesQwen4(first.id), "처음에는 기본 모델")
      fm.createFile(atPath: root.appending(path: "slow4").path, contents: nil)
      setup.start(node, model: .qwen4); _ = try await settle()
      check(setup.states[node.id] == .failed("Qwen 4가 이 Mac에서는 너무 느려 지금 모델을 계속 씁니다."), "Qwen 4를 쓸 수 없으면 이유를 알림")
      await pool.refresh(first.id)
      check(pool.workers.count == 1 && pool.totalTranslationSlots > 0 && !pool.usesQwen4(first.id), "그동안 쓰던 서버는 그대로 켜져 있음")
      setup.dismiss(node)
      check(setup.states[node.id] == nil && setup.candidates.isEmpty, "실패 안내를 닫을 수 있음")
      try fm.removeItem(at: root.appending(path: "slow4"))
      setup.start(node, model: .qwen4); let steps = try await settle()
      check(setup.states[node.id] == nil && steps.contains("Qwen 4 시험 번역 중"), "Qwen 4 설치 \(setup.states[node.id].map { "\($0)" } ?? "")")
      check(pool.workers.count == 1 && pool.usesQwen4(pool.workers[0].id), "같은 서버가 Qwen 4로 바뀜")
      if let shot = env["SHOT"] { try await shoot(shot + "-qwen4.png") }
      let remote = await EditLLMPool.qwen4Server()
      check(remote?.configuration.model == STTServerModel.qwen4ID, "편집용 모델도 이 서버를 씀")
      // GGUF 엔진이 없는 예전 서버에 이 Mac의 모델을 보내면 서버를 새로 깔고, 시험한 뒤 Qwen 4에서 바꿉니다.
      let manager = WorkerManager.shared, weights = root.appending(path: "weights.gguf")
      manager.pollInterval = .milliseconds(300)
      try Data("GGUF weights".utf8).write(to: weights)
      let mine = CentralModel.gguf(name: "Mine", at: weights)!, serverID = pool.workers[0].id
      func send() async throws -> [String] {
        manager.sendModel(mine, to: serverID, on: manager.workers[0], use: true)
        var seen: [String] = []
        let end = Date.now.addingTimeInterval(60)
        while case .working(let text) = manager.activity(manager.workers[0]), Date.now < end { if seen.last != text { seen.append(text) }; try await Task.sleep(for: .milliseconds(50)) }
        return seen
      }
      _ = try await send()
      check(manager.activity(manager.workers[0]) == .failed("그 컴퓨터에 GGUF 엔진을 설치하지 못했습니다. 인터넷 연결을 확인하고 다시 시도하세요.") && pool.usesQwen4(serverID), "엔진을 못 깔면 이유를 알리고 쓰던 모델을 지킴")
      manager.dismiss(manager.workers[0])
      fm.createFile(atPath: root.appending(path: "engine").path, contents: nil)
      let sending = try await send()
      check(manager.activity(manager.workers[0]) == nil && sending.contains { $0.contains("시험 번역 중") } && pool.pausedWorkerIDs.isEmpty && pool.workers.map(\.id) == [serverID],
            "엔진을 깔고 모델을 보냄 \(manager.activity(manager.workers[0]).map { "\($0)" } ?? "")")
      check(!pool.usesQwen4(serverID) && manager.servers[serverID]?.report?.defaults?.llmModel == "mine", "Qwen 4에서 보낸 모델로 바뀜")
      setup.start(node, model: .qwen4); _ = try await settle()
      setup.start(node, model: .automatic); _ = try await settle()
      check(setup.states[node.id] == nil && !pool.usesQwen4(pool.workers[0].id), "기본 모델로 되돌릴 수 있음")
      // 실패 이유, 다시 시도, ‘선택한 서버만’일 때 자동 선택
      await setup.stop(node)
      check(setup.states[node.id] == nil && pool.workers.isEmpty && setup.candidates.count == 1, "끄면 서버 목록에서 빠짐")
      let batch = BatchProcessor.shared
      batch.workerSelection = .init(mode: .selected)
      fm.createFile(atPath: root.appending(path: "fail").path, contents: nil)
      setup.start(node); _ = try await settle()
      check(setup.states[node.id] == .failed("ffmpeg이(가) 필요합니다. 설치한 뒤 다시 실행하세요."), "실패하면 이유를 보여 줌")
      if let shot = env["SHOT"] { try await shoot(shot + "-failed.png") }
      try fm.removeItem(at: root.appending(path: "fail"))
      fm.createFile(atPath: root.appending(path: "slow").path, contents: nil)
      setup.start(node)
      for _ in 0..<100 where setup.states[node.id] != .working("번역 모델 내려받는 중 1.0/2.0GB") { try await Task.sleep(for: .milliseconds(100)) }
      check(setup.states[node.id] == .working("번역 모델 내려받는 중 1.0/2.0GB"), "내려받는 양이 보임")
      if let shot = env["SHOT"] { try await shoot(shot + "-working.png") }
      await setup.stop(node)
      check(setup.states[node.id] == nil && pool.workers.isEmpty, "설치 중에 중단할 수 있음")
      try fm.removeItem(at: root.appending(path: "slow"))
      setup.start(node); seen = try await settle()
      check(setup.states[node.id] == nil && pool.workers.count == 1, "중단한 뒤 다시 켤 수 있음 \(seen) \(setup.states[node.id].map { "\($0)" } ?? "")")
      check(batch.workerSelection.allows(pool.workers[0].id), "‘선택한 서버만’이면 새 서버도 골라 둠")
      if let shot = env["SHOT"] { try await shoot(shot + "-ready.png") }
      agent?.terminate(); agent?.waitUntilExit()
      await setup.stop(node)
      check(setup.states[node.id] != nil && pool.workers.count == 1, "꺼진 컴퓨터는 끄지 못했다고 알림")
    }
    print("PASS TranslationWorker")
    finish(0)
  }

  /// 이 실행 파일에는 내장 AI 서버가 없어, 끝까지 가면 연결된 서버가 다 처리한 것입니다.
  @MainActor static func translate(_ path: String, _ check: (Bool, String) -> Void) async throws {
    let batch = BatchProcessor.shared, clock = ContinuousClock.now
    var options = ProcessingOptions()
    options.sourceLanguage = "en"
    options.targetLanguages = ["ko"]
    batch.configure(options: options)
    batch.prefersRemoteWorkers = true
    _ = batch.add([URL(filePath: path)])
    for _ in 0..<100 where batch.isCheckingExistingResults { try await Task.sleep(for: .milliseconds(100)) }
    batch.start()
    var last = ""
    for _ in 0..<600 {
      guard let item = batch.items.first else { break }
      if item.message != last { last = item.message; print("  ", item.status, last) }
      if item.status == .completed || item.status == .failed { break }
      try await Task.sleep(for: .milliseconds(500))
    }
    check(batch.items.first?.status == .completed, "연결된 서버로 대량번역 완료 (\(clock.duration(to: .now)))")
    let store = try JobStore(url: AppPaths().database)
    if let id = batch.items.first?.jobID {
      let spoken = try store.transcript(jobID: id).map(\.text).joined(separator: " ")
      let korean = try store.translations(jobID: id, language: "ko").values.map(\.text).joined(separator: " ")
      print("  받아쓰기:", spoken); print("  번역:", korean)
      check(spoken.lowercased().contains("weather") && korean.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }, "받아쓰기와 한국어 번역이 저장됨")
    } else { check(false, "작업 저장") }
  }

  @MainActor static func shoot(_ path: String) async throws {
    let view = NSHostingView(rootView: BatchRemoteServerSection().environment(BatchProcessor.shared).padding(20).frame(width: 640)
      .background(Color.white).environment(\.colorScheme, .light).environment(\.locale, Locale(identifier: "ko")))
    let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 640, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = view
    window.orderBack(nil)
    try await Task.sleep(for: .seconds(1))
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: path))
  }
}
