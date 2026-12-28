import AppKit
import CryptoKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 워커 관리: 진짜 관리 프로그램과 가짜 번역 서버로 모델 설치·삭제, 다시 시작, 버전 고정, 상태 살피기를 봅니다.
@main struct WorkerManage {
  static let service = """
    #!/bin/bash
    cd "$(dirname "$0")"
    port=$(sed -n 's/^STTLMM_PORT=//p' .env)
    [ ! -f pid ] || kill $(cat pid) 2>/dev/null; rm -f pid
    [ "$1" = start ] || exit 0
    [ ! -f broken ] || { echo "✗ 서버가 켜지지 않았습니다"; exit 1; }
    mkdir -p logs; echo "서버 시작" >> logs/server.log
    nohup /usr/bin/python3 server.py $port > /dev/null 2>&1 < /dev/null & echo $! > pid
    for _ in 1 2 3 4 5 6 7 8 9 10; do sleep 0.3; curl -fs http://127.0.0.1:$port/health > /dev/null && exit 0; done
    exit 1
    """
  static let server = """
    import hashlib, json, os, sys, time, socketserver, http.server
    started = time.time()
    def load():
        return json.load(open("state.json"))
    def save(s): json.dump(s, open("state.json", "w"))
    jobs = {}
    uploads = {}
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def reply(self, body, code=200):
            data = json.dumps(body).encode()
            self.send_response(code); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
        def fail(self, code, message): self.reply({"error": {"message": message, "type": "x"}}, code)
        def body(self): return json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        def handle_any(self):
            s, path, m = load(), self.path, self.command
            if path == "/health": return self.reply({"status": "ok", "version": "test", "accelerator": "metal"})
            if self.headers.get("Authorization") != "Bearer key": return self.fail(401, "키")
            if path == "/v1/system":
                busy = 1 if os.path.exists("busy") else 0
                return self.reply({"version": "test", "uptime_seconds": time.time() - started, "effective_performance": {"stt_concurrency": 2, "llm_concurrency": 1, "profile": "balanced"},
                    "defaults": {"stt_model": s["stt"], "llm_model": s["llm"]}, "runtime": {"loaded_models": [{"model_id": s["stt"], "estimated_gb": 2.0, "busy": False}], "resident_gb": 2.0, "in_flight": {"stt_waiting": busy, "llm_waiting": 0}},
                    "storage": {"model_dir": "/m", "models_size_gb": 5.0, "disk_free_gb": 400.0, "disk_total_gb": 900.0, "installed_count": 2}})
            if path.startswith("/v1/models/local/uploads"):
                parts = path.split("/"); key = parts[5] if len(parts) > 5 else ""
                def once(name):
                    if not os.path.exists(name): return False
                    os.remove(name); return True
                def show(u): return {**{k: v for k, v in u.items() if k != "data"}, "files": [{**f, "received": len(u["data"][f["name"]])} for f in u["files"]]}
                if m == "GET" and not key: return self.reply({"uploads": [show(u) for u in uploads.values()]})
                if m == "POST" and not key:
                    b = self.body()
                    if b["model_id"] in s["installed"]: return self.reply({"error": {"message": "이미 설치됨", "code": "model_id_taken"}}, 400)
                    uid = "up_%d" % time.time_ns(); uploads[uid] = {"upload_id": uid, "model_id": b["model_id"], "files": b["files"], "data": {f["name"]: b"" for f in b["files"]}}
                    s["opened"] = s.get("opened", 0) + 1; save(s)
                    return self.reply(show(uploads[uid]), 201)
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                if key not in uploads: return self.fail(404, "세션 없음")
                u = uploads[key]
                if m == "DELETE": del uploads[key]; return self.reply({"cancelled": True})
                if path.endswith("/chunk"):
                    edge = b"--" + self.headers["Content-Type"].split("boundary=")[1].encode(); form = {}
                    for part in raw.split(edge)[1:-1]:
                        head, value = part.split(b"\\r\\n\\r\\n", 1); form[head.split(b'name="')[1].split(b'"')[0].decode()] = value[:-2]
                    name, offset = form["name"].decode(), int(form["offset"])
                    if os.path.exists("slowchunk"): time.sleep(1)
                    if offset > 0 and once("forget"): uploads.clear(); return self.fail(404, "세션 없음")
                    if offset != len(u["data"][name]): return self.reply({"error": {"message": "위치가 어긋남", "code": "chunk_rejected"}}, 400)
                    u["data"][name] += form["chunk"]
                    if offset > 0 and once("dropchunk"): self.close_connection = True; return self.connection.close()
                    return self.reply({"progress": 0})
                if m == "POST":
                    if os.path.exists("reject"): return self.reply({"error": {"message": "쓸 수 없는 모델입니다", "code": "invalid_model"}}, 400)
                    s["installed"].append(u["model_id"]); s.setdefault("uploaded", {})[u["model_id"]] = {f: hashlib.sha256(d).hexdigest() for f, d in u["data"].items()}; save(s); del uploads[key]
                    if once("lostdone"): self.close_connection = True; return self.connection.close()
                    return self.reply({"registered": True})
                return self.reply(show(u))
            if path == "/v1/translate":
                b = self.body(); return self.reply({"translations": [{"text": t if os.path.exists("badtrial") else "좋은 날입니다"} for t in b["text"]]})
            if path == "/v1/models":
                all = [("whisper-turbo", "stt", 1.6, True), ("whisper-large", "stt", 3.1, True), ("whisper-huge", "stt", 90, False), ("qwen3-8b", "llm", 4.6, True), ("qwen3-14b", "llm", 8.0, True)]
                return self.reply({"data": [{"id": i, "kind": k, "display_name": i.title(), "size_gb": g, "min_ram_gb": g * 2, "installed": i in s["installed"], "fits_memory": fits, "backend_available": True, "languages": [], "backend": "mlx_lm" if k == "llm" else "mlx_whisper", "repo": "mlx-community/" + i} for i, k, g, fits in all]
                    + [{"id": "catalog-gguf", "kind": "llm", "display_name": "G", "size_gb": 1, "min_ram_gb": 2, "installed": False, "fits_memory": True, "backend_available": True, "backend": "llama_cpp", "repo": "x/y"}]
                    + [{"id": i, "kind": "llm", "display_name": "upload:" + i, "size_gb": 1, "min_ram_gb": 2, "installed": True, "fits_memory": True, "backend_available": True, "backend": "llama_cpp", "repo": "upload:" + i} for i in s.get("uploaded", {}) if i in s["installed"]]})
            if path == "/v1/models/download":
                name = self.body()["model"]
                jobs["d1"] = {"job_id": "d1", "model_id": name, "state": "downloading", "at": time.time(), "downloaded_gb": 0.0, "total_gb": 3.1, "progress": 0.0, "error": None}
                return self.reply({"status": "downloading", "job": jobs["d1"]}, 202)
            if path == "/v1/models/downloads" or path.startswith("/v1/models/downloads/"):
                for j in jobs.values():
                    part = (time.time() - j["at"]) / (60 if os.path.exists("slow") else 1.2)
                    if j["state"] == "downloading":
                        j["progress"] = min(1, part); j["downloaded_gb"] = 3.1 * min(1, part)
                        if part >= 1:
                            j["state"] = "failed" if os.path.exists("bad") else "completed"
                            if j["state"] == "failed": j["error"] = "디스크 여유 공간 부족"
                            else: s["installed"].append(j["model_id"]); save(s)
                if path.endswith("/cancel"): jobs["d1"]["state"] = "cancelled"; return self.reply({"cancelled": True})
                return self.reply({"jobs": list(jobs.values())} if path.endswith("downloads") else jobs["d1"])
            if path == "/v1/admin/defaults":
                b = self.body(); s["persist"] = b.get("persist")
                s["stt"] = b.get("default_stt_model") or s["stt"]; s["llm"] = b.get("default_llm_model") or s["llm"]; save(s)
                return self.reply({"changed": {}})
            if path == "/v1/admin/errors": return self.reply({"errors": [{"timestamp": time.time(), "path": "/v1/translate", "status": 503, "message": "대기열이 가득 찼습니다", "count": 3, "code": None}]})
            if m == "DELETE" and path.startswith("/v1/models/"):
                name = path.split("/")[3]
                if name not in s["installed"]: return self.fail(404, "설치되어 있지 않습니다")
                if not path.endswith("/loaded"): s["installed"].remove(name); save(s)
                return self.reply({"deleted": True})
            self.fail(404, "없음")
        do_GET = do_POST = do_DELETE = do_PATCH = handle_any
    class S(socketserver.ThreadingTCPServer): allow_reuse_address = True; daemon_threads = True
    S(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
    """

  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home), let app = env["WORKER_APP"] else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)과 WORKER_APP이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let fm = FileManager.default, domain = ProcessInfo.processInfo.processName
    let root = URL(filePath: home).appending(path: "worker"), stt = root.appending(path: "stt")
    try fm.createDirectory(at: stt.appending(path: "qwen4"), withIntermediateDirectories: true)
    let base = 24_000 + Int(ProcessInfo.processInfo.processIdentifier) % 900 * 3
    let clientEnv = env.merging(["HOME": home, "VAUTOLANG_STT_DIR": stt.path, "VAUTOLANG_WORKER_BIND": "127.0.0.1", "VAUTOLANG_WORKER_PORT": "\(base + 1)"]) { $1 }
    func launch(_ path: String, _ args: [String]) throws -> Process {
      let process = Process()
      process.executableURL = URL(filePath: path); process.arguments = args; process.environment = clientEnv
      process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
      try process.run()
      return process
    }
    var agent: Process?
    func finish(_ code: Int32) -> Never {
      agent?.terminate()
      if let stop = try? launch("/bin/bash", [stt.path + "/service.sh", "stop"]) { stop.waitUntilExit() }
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    func until(_ seconds: Double = 20, _ done: () -> Bool) async throws { for _ in 0..<Int(seconds * 10) where !done() { try await Task.sleep(for: .milliseconds(100)) } }
    func touch(_ name: String) { fm.createFile(atPath: stt.appending(path: name).path, contents: nil) }
    func untouch(_ name: String) { try? fm.removeItem(at: stt.appending(path: name)) }
    func pid() -> String { (try? String(contentsOf: stt.appending(path: "pid"), encoding: .utf8)) ?? "" }

    try service.write(to: stt.appending(path: "service.sh"), atomically: true, encoding: .utf8)
    try server.write(to: stt.appending(path: "server.py"), atomically: true, encoding: .utf8)
    try "STTLMM_PORT=\(base)\n".write(to: stt.appending(path: ".env"), atomically: true, encoding: .utf8)
    try "abc1234\n".write(to: stt.appending(path: "package-revision"), atomically: true, encoding: .utf8)
    try Data(count: 4096).write(to: stt.appending(path: "qwen4/part"))
    try #"{"stt":"whisper-turbo","llm":"qwen3-8b","installed":["whisper-turbo","qwen3-8b"]}"#.write(to: stt.appending(path: "state.json"), atomically: true, encoding: .utf8)
    let boot = try launch("/bin/bash", [stt.path + "/service.sh", "start"]); boot.waitUntilExit()

    let deploy = WorkerDeployServer.shared, pool = RemoteWorkerPool.shared, manager = WorkerManager.shared
    manager.pollInterval = .milliseconds(200); TranslationServerSetup.shared.pollInterval = .milliseconds(200)
    deploy.port = UInt16(base + 2)
    deploy.start()
    try await until { deploy.isRunning }
    deploy.lanAddress = "127.0.0.1"
    var pair = URLRequest(url: URL(string: "http://127.0.0.1:\(deploy.port)/v1/deploy/pair")!)
    pair.httpMethod = "POST"
    pair.httpBody = try JSONEncoder().encode(WorkerPairRequest(bootstrapToken: deploy.bootstrapToken.token, name: "거실 Mac", platform: .macosArm64, workerPort: base + 1))
    try await URLSession.shared.data(for: pair).0.write(to: root.appending(path: "pairing.json"))
    try await pool.connectAndAdd(name: "거실 Mac", address: "http://127.0.0.1:\(base)", token: "key")

    // 관리 기능이 없는 예전 관리 프로그램
    let agentFile = root.appending(path: "watchdog.py")
    try WorkerWatchdogScript.source.replacingOccurrences(of: "/v1/admin/machine", with: "/v1/none").write(to: agentFile, atomically: true, encoding: .utf8)
    agent = try launch("/usr/bin/python3", [agentFile.path])
    try await Task.sleep(for: .seconds(1))
    await manager.refreshAll()
    let node = deploy.pairedWorkers[0]
    check(manager.workers.count == 1 && manager.workers[0].servers.count == 1, "관리 프로그램과 번역 서버가 컴퓨터 한 대로 묶임")
    var worker: ManagedWorker { manager.workers[0] }
    check(manager.agents[node.id] == .outdated && manager.isOnline(worker) == true, "예전 관리 프로그램은 업데이트가 필요하다고 표시")
    agent?.terminate(); agent?.waitUntilExit()
    try WorkerWatchdogScript.source.write(to: agentFile, atomically: true, encoding: .utf8)
    agent = try launch("/usr/bin/python3", [agentFile.path])
    try await Task.sleep(for: .seconds(1))
    await manager.refresh(worker, detail: true)
    let id = worker.servers[0].id
    guard let machine = manager.agents[node.id]?.report else { check(false, "컴퓨터 상태를 받음 \(manager.agents)"); return }
    check(machine.memoryTotal == Int64(ProcessInfo.processInfo.physicalMemory) && (0.05...1).contains(machine.memoryFraction) && machine.diskFree > 0 && machine.bootSeconds > 60 && machine.cores > 0,
          "메모리 \(Int(machine.memoryFraction * 100))% · 부하 \(machine.cpuLoad) · 켜진 지 \(Int(machine.bootSeconds / 3600))시간")
    check(machine.serverInstalled && machine.serverRevision == "abc1234" && machine.qwen4Bytes == 4096 && !machine.serverUsesQwen4, "설치된 서버 버전과 Qwen 4 크기")
    var state: WorkerManager.ServerState { manager.servers[id] ?? .init() }
    check(state.models.count == 6 && state.report?.defaults?.sttModel == "whisper-turbo" && state.errors.first?.count == 3 && state.problem == nil, "모델 목록과 최근 오류 \(state.problem ?? "")")
    check(state.models.filter(\.isUsable).count == 5, "이 컴퓨터에서 못 돌리는 모델을 가려냄")
    func model(_ name: String) -> STTServerModelEntry { state.models.first { $0.id == name }! }

    // 모델 설치·사용·삭제
    var seen: Set<String> = []
    func settle() async throws { try await until(40) { if case .working(let text) = manager.activity(worker) { seen.insert(text); return false }; return true } }
    manager.deployModel(model("whisper-large"), to: id, on: worker, use: true); try await settle()
    check(manager.activity(worker) == nil && state.report?.defaults?.sttModel == "whisper-large" && seen.contains { $0.contains("내려받는 중") && $0.contains("/3.1GB") }, "모델을 받아 기본으로 바꿈 \(manager.activity(worker).map { "\($0)" } ?? "")")
    if case .available(let status) = pool.states[id] { check(status.capabilities.sttModels == ["whisper-large"], "대량 번역도 새 모델을 바로 앎") } else { check(false, "서버 상태") }
    check(try String(contentsOf: stt.appending(path: "state.json"), encoding: .utf8).contains(#""persist": true"#), "다시 켜도 유지되게 저장")
    check(WorkerManagementRules.deletionProblem(model("whisper-large"), in: state.report!) != nil && WorkerManagementRules.deletionProblem(model("whisper-turbo"), in: state.report!) == nil, "쓰는 모델은 지울 수 없음")
    manager.removeModel(model("whisper-turbo"), from: id, on: worker); try await settle()
    check(!model("whisper-turbo").installed && manager.activity(worker) == nil, "안 쓰는 모델을 지움")
    touch("bad"); manager.deployModel(model("qwen3-14b"), to: id, on: worker, use: true); try await settle(); untouch("bad")
    check(manager.activity(worker) == .failed("디스크 여유 공간 부족") && state.report?.defaults?.llmModel == "qwen3-8b", "설치에 실패하면 이유를 알리고 쓰던 모델을 지킴")
    manager.dismiss(worker)
    touch("slow"); manager.deployModel(model("qwen3-14b"), to: id, on: worker, use: true)
    try await Task.sleep(for: .milliseconds(700)); manager.cancel(worker); try await settle(); untouch("slow")
    try await Task.sleep(for: .milliseconds(300)); await manager.refresh(worker, detail: true)
    check(manager.activity(worker) == nil && state.downloads.allSatisfy { $0.state == "cancelled" }, "받는 중에 취소하면 그 컴퓨터도 멈춤")

    // 이 Mac의 모델 보내기
    let weights = root.appending(path: "weights.gguf")
    var bytes = Data("GGUF".utf8); while bytes.count < 40_000_000 { bytes.append(contentsOf: withUnsafeBytes(of: UInt64.random(in: 0...UInt64.max)) { Array(repeating: Array($0), count: 512).flatMap { $0 } }) }
    try bytes.write(to: weights)
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    struct Saved: Decodable { var uploaded: [String: [String: String]]?; var opened: Int?; var installed: [String]; var llm: String }
    func saved() throws -> Saved { try JSONDecoder().decode(Saved.self, from: Data(contentsOf: stt.appending(path: "state.json"))) }
    func central(_ name: String) -> CentralModel { CentralModel.gguf(name: name, at: weights)! }
    seen = []; touch("dropchunk")
    manager.sendModel(central("Neutral Model 4B"), to: id, on: worker, use: true); try await settle()
    var disk = try saved()
    check(manager.activity(worker) == nil && disk.uploaded?["neutral_model_4b"]?.values.first == digest && disk.opened == 1, "보내다 끊겨도 받은 곳부터 이어 똑같은 파일이 됨 \(manager.activity(worker).map { "\($0)" } ?? "")")
    check(disk.llm == "neutral_model_4b" && state.report?.defaults?.llmModel == disk.llm && seen.contains { $0.contains("보내는 중") && $0.contains("/0.0GB") }, "시험 번역 뒤 기본으로 바꿈 \(seen)")
    check(model("neutral_model_4b").title == "neutral_model_4b" && CentralModelFit.of(central("Neutral Model 4B"), models: state.models, platform: .macosArm64, ramGB: 32) == .installed("neutral_model_4b"), "보낸 모델이 목록에 나타나고 다시 보내지 않음")
    touch("forget"); manager.sendModel(central("Second"), to: id, on: worker, use: false); try await settle(); disk = try saved()
    check(manager.activity(worker) == nil && disk.uploaded?["second"]?.values.first == digest && disk.opened == 3 && disk.llm == "neutral_model_4b", "보내는 중에 서버가 다시 켜지면 처음부터 다시 보냄")
    touch("lostdone"); manager.sendModel(central("Third"), to: id, on: worker, use: false); try await settle(); disk = try saved()
    check(manager.activity(worker) == nil && disk.uploaded?["third"]?.values.first == digest, "등록 답을 못 받아도 실패로 보지 않음 \(manager.activity(worker).map { "\($0)" } ?? "")")
    manager.sendModel(central("Qwen3-14B"), to: id, on: worker, use: false); try await settle(); disk = try saved()
    check(disk.uploaded?["mac-qwen3-14b"] != nil, "서버 목록에 있는 이름이면 다른 이름으로 보냄")
    func leftovers() async throws -> Int {
      struct List: Decodable { var uploads: [CentralModelUpload] }
      var request = URLRequest(url: URL(string: "http://127.0.0.1:\(base)/v1/models/local/uploads")!); request.setValue("Bearer key", forHTTPHeaderField: "Authorization")
      return try STTServerReport.decoder.decode(List.self, from: try await URLSession.shared.data(for: request).0).uploads.count
    }
    touch("reject"); manager.sendModel(central("Broken"), to: id, on: worker, use: true); try await settle(); untouch("reject"); try await Task.sleep(for: .milliseconds(500))
    var left = try await leftovers()
    check(manager.activity(worker) == .failed("쓸 수 없는 모델입니다") && left == 0, "서버가 받지 않으면 이유를 알리고 받은 파일을 지움")
    manager.dismiss(worker); touch("badtrial"); manager.sendModel(central("Mumble"), to: id, on: worker, use: true); try await settle(); untouch("badtrial"); disk = try saved()
    if case .failed(let reason) = manager.activity(worker) { check(reason.contains("시험 번역") && disk.llm == "neutral_model_4b", "시험 번역이 안 되면 쓰던 모델을 지킴") } else { check(false, "시험 번역 실패 안내") }
    manager.dismiss(worker); touch("slowchunk"); manager.sendModel(central("Cancelled"), to: id, on: worker, use: true)
    try await until(10) { if case .working(let text) = manager.activity(worker) { text.contains("보내는 중") } else { false } }
    manager.cancel(worker); try await settle(); untouch("slowchunk"); try await Task.sleep(for: .milliseconds(1500)); left = try await leftovers(); disk = try saved()
    check(manager.activity(worker) == nil && left == 0 && !disk.installed.contains("cancelled"), "취소하면 받다 만 파일도 지움")
    let mlx = try AppPaths().models.appending(path: "models/mlx-community/Tiny-4bit")
    try fm.createDirectory(at: mlx, withIntermediateDirectories: true)
    for (name, text) in ["config.json": #"{"architectures":["Qwen3ForCausalLM"]}"#, "tokenizer.json": "{}", "model.safetensors": "weights"] { try Data(text.utf8).write(to: mlx.appending(path: name)) }
    let found = await manager.centralModels()
    check(found.map(\.name) == ["Tiny-4bit"] && found[0].format == .mlx, "이 Mac의 모델을 찾음 \(found.map(\.name))")
    if let shot = env["SHOT"] { try await shoot(shot + "-send.png", WorkerAddModelSheet(worker: worker, server: worker.servers[0], source: .central)) }

    // 다시 시작
    var before = pid()
    manager.restartServer(worker, waits: false); try await settle()
    check(manager.activity(worker) == nil && pid() != before && state.report != nil, "번역 서버를 다시 시작 \(manager.activity(worker).map { "\($0)" } ?? "")")
    before = pid(); touch("busy")
    manager.restartServer(worker, waits: true)
    try await until(5) { manager.activity(worker) == .working("작업 1건이 끝나기를 기다리는 중") }
    check(manager.activity(worker) == .working("작업 1건이 끝나기를 기다리는 중") && pid() == before && pool.availableWorkers.isEmpty, "하던 작업을 기다리고 새 작업은 안 맡김")
    if let shot = env["SHOT"] { try await shoot(shot + "-busy.png") }
    untouch("busy"); try await settle()
    check(pid() != before && !pool.availableWorkers.isEmpty && pool.pausedWorkerIDs.isEmpty, "끝나면 다시 시작하고 다시 맡김")
    touch("busy"); manager.restartServer(worker, waits: true); try await Task.sleep(for: .milliseconds(600)); before = pid()
    manager.cancel(worker); try await settle(); untouch("busy")
    check(pid() == before && pool.pausedWorkerIDs.isEmpty && manager.activity(worker) == nil, "기다리다 취소하면 그대로 둠")
    touch("broken"); manager.restartServer(worker, waits: false); try await settle(); untouch("broken")
    if case .failed(let reason) = manager.activity(worker) { check(reason.contains("서버가 켜지지 않았습니다") && pool.pausedWorkerIDs.isEmpty, "켜지지 않으면 이유를 알림") } else { check(false, "다시 시작 실패 안내") }
    manager.restartServer(worker, waits: false); try await settle()
    check(manager.activity(worker) == nil, "다시 시도하면 켜짐")
    try await Task.sleep(for: .seconds(1))
    let agentPID = agent!.processIdentifier, age = manager.agents[node.id]?.report?.agentSeconds ?? 0
    await manager.refreshAll(); manager.restartAgent(worker); try await settle()
    check(manager.activity(worker) == nil && agent!.isRunning && agent!.processIdentifier == agentPID && (manager.agents[node.id]?.report?.agentSeconds ?? 99) < age, "관리 프로그램만 다시 시작")
    let text = try await manager.logText("server", of: worker)
    check(text.contains("서버 시작"), "서버 기록을 봄")

    // 권한과 Qwen 4 지우기
    func post(_ path: String, _ token: String) async throws -> Int {
      var request = URLRequest(url: URL(string: node.adminBaseURL + path)!)
      request.httpMethod = path.hasPrefix("/v1/admin/machine") || path.contains("logs") ? "GET" : "POST"
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      return (try await URLSession.shared.data(for: request).1 as! HTTPURLResponse).statusCode
    }
    for path in ["/v1/admin/machine", "/v1/admin/logs/server", "/v1/admin/restart", "/v1/translation/restart", "/v1/translation/remove-qwen4"] {
      let code = try await post(path, "wrong"); check(code == 401, "토큰이 틀리면 거절 \(path)")
    }
    let odd = try await post("/v1/admin/logs/..%2Fpairing.json", node.workerToken); check(odd == 404, "정해진 기록 파일만 읽음")
    try "STTLMM_PORT=\(base)\nVAUTOLANG_LLM=qwen4\n".write(to: stt.appending(path: ".env"), atomically: true, encoding: .utf8)
    let used = try await post("/v1/translation/remove-qwen4", node.workerToken)
    check(used == 409 && fm.fileExists(atPath: stt.appending(path: "qwen4/part").path), "쓰고 있는 Qwen 4는 지우지 않음")
    try "STTLMM_PORT=\(base)\n".write(to: stt.appending(path: ".env"), atomically: true, encoding: .utf8)
    let removed = try await post("/v1/translation/remove-qwen4", node.workerToken)
    check(removed == 200 && !fm.fileExists(atPath: stt.appending(path: "qwen4").path) && fm.fileExists(atPath: stt.appending(path: "server.py").path), "안 쓰는 Qwen 4 파일만 지움")

    // 버전 고정
    for version in ["9.0.0", "9.1.0"] { let made = await deploy.publishRelease(version: version, notes: "", app: URL(filePath: app)); check(made, "v\(version) 배포 \(deploy.lastError ?? "")") }
    var now: PairedWorkerNode { deploy.pairedWorkers[0] }
    try await until(5) { now.isOnline() }
    manager.update(worker); try await until(60) { now.installedVersion == "9.1.0" && now.updateState == .updated }
    check(now.installedVersion == "9.1.0", "새 버전으로 업데이트 \(now.updateState) \(now.lastError ?? "")")
    let old = deploy.releases.first { $0.releaseVersion == "9.0.0" }!
    manager.pin(worker, to: old); try await until(60) { now.installedVersion == "9.0.0" && now.updateState == .updated }
    check(now.installedVersion == "9.0.0" && deploy.outdatedOnlineWorkers.isEmpty, "고정한 예전 버전으로 되돌리고 ‘모두 업데이트’에서 빠짐 \(now.lastError ?? "")")
    deploy.deleteRelease(old.id); check(deploy.releases.contains { $0.id == old.id }, "고정해 쓰는 배포본은 지우지 않음")
    try await Task.sleep(for: .seconds(1)); await manager.refreshAll()
    manager.restartAgent(worker); try await settle(); try await Task.sleep(for: .seconds(3))
    check(now.installedVersion == "9.0.0", "다시 켜져도 고정한 버전을 지킴")
    func served(_ worker: String?) async throws -> String {
      var request = URLRequest(url: URL(string: "http://127.0.0.1:\(deploy.port)/v1/deploy/manifest.json")!)
      if let worker { request.setValue(worker, forHTTPHeaderField: "X-Worker-ID") }
      let data = try await URLSession.shared.data(for: request).0
      return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["releaseVersion"] as? String ?? ""
    }
    let other = try await served(UUID().uuidString), mine = try await served(node.id.uuidString)
    check(other == "9.1.0" && mine == "9.0.0", "다른 컴퓨터는 배포 중인 버전을 받음")
    if let shot = env["SHOT"] { try await shoot(shot + "-ready.png") }
    manager.pin(worker, to: nil); try await until(60) { now.installedVersion == "9.1.0" }
    check(now.installedVersion == "9.1.0" && now.pinnedRelease == nil, "고정을 풀면 배포 중인 버전으로 돌아감")

    // 끊김 기록
    agent?.terminate(); agent?.waitUntilExit()
    let stop = try launch("/bin/bash", [stt.path + "/service.sh", "stop"]); stop.waitUntilExit()
    await manager.refreshAll()
    check(manager.isOnline(worker) == false && manager.events.first?.kind == .disconnected, "끊기면 기록에 남음")
    let saved = try JSONDecoder().decode([WorkerEvent].self, from: Data(contentsOf: URL.applicationSupportDirectory.appending(path: "VideoLingo/WorkerDeploy/worker-events.json")))
    check(saved == manager.events && saved.contains { $0.text.contains("9.0.0") }, "기록을 저장")
    if let shot = env["SHOT"] { try await shoot(shot + "-offline.png") }
    print("PASS WorkerManage")
    finish(0)
  }

  @MainActor static func shoot(_ path: String, _ content: some View = DistributedWorkerCenterSheetView(page: .manage)) async throws {
    let view = NSHostingView(rootView: content.background(Color(nsColor: .windowBackgroundColor)).environment(\.locale, Locale(identifier: "ko")))
    let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 960, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    window.orderBack(nil)
    try await Task.sleep(for: .seconds(2))
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: path))
    window.orderOut(nil)
  }
}
