import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 배포 센터의 설치 기능: 서버 파일 묶기, 주소 보호, 안내 페이지, 자동 등록을 봅니다. 임시 홈에서만 돕니다.
/// REAL_INSTALL=1이면 복사한 명령을 실제로 실행해 이 Mac에 서버를 임시로 설치하고 켰다가 지웁니다(몇 분, 인터넷 필요).
@main struct InstallCenter {
  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home),
      let scripts = env["WORKER_SCRIPTS"].map({ URL(filePath: $0) }) else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)과 WORKER_SCRIPTS가 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let real = env["REAL_INSTALL"] == "1"
    let domain = ProcessInfo.processInfo.processName
    let box = URL(filePath: home).appending(path: "client")
    let label = "com.vvv.VideoLingo.stt-test-\(ProcessInfo.processInfo.processIdentifier)"
    let clientEnv = env.merging(["HOME": home, "VAUTOLANG_STT_DIR": box.path, "VAUTOLANG_STT_LABEL": label]) { $1 }
    func shell(_ command: String, _ extra: [String: String] = [:]) async -> (Int32, String) {
      await Task.detached {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: "/bin/bash"); process.arguments = ["-c", command]
        process.environment = clientEnv.merging(extra) { $1 }
        process.standardOutput = pipe; process.standardError = pipe
        try? process.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
      }.value
    }
    func finish(_ code: Int32) async -> Never {
      _ = await shell("[ ! -x \"$VAUTOLANG_STT_DIR/service.sh\" ] || \"$VAUTOLANG_STT_DIR/service.sh\" stop")
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) async { print(ok ? "OK" : "FAIL", what); if !ok { await finish(1) } }

    // 저장소 흉내: 소스와 함께 새면 안 되는 키 파일을 넣습니다.
    let repo = URL(filePath: home).appending(path: "repo").path
    _ = await shell("""
      mkdir -p '\(repo)/src/sttlmm' '\(repo)/config' && cd '\(repo)' && echo '[project]' > pyproject.toml && echo hi > README.md \
      && touch src/sttlmm/__init__.py && echo SECRET > config/apikeys.json && git init -q && git add -A \
      && git -c user.name=t -c user.email=t@example.com commit -qm t
      """)
    let server = WorkerDeployServer.shared
    let missing = await server.fetchSTTServer(from: repo + "-none", scripts: scripts)
    await check(!missing && server.sttPackage == nil && server.lastError != nil, "받지 못하면 이유를 알림")
    let fetched = real ? await server.fetchSTTServer(scripts: scripts) : await server.fetchSTTServer(from: repo, scripts: scripts)
    await check(fetched, "서버 파일 준비 \(server.lastError ?? "")")
    let again = real ? true : await server.fetchSTTServer(from: repo, scripts: scripts)
    await check(again && server.sttPackage?.revision.count == 7, "새로 받아 바꾸기 \(server.sttPackage?.revision ?? "")")
    let listing = await shell("cd '\(home)' && mkdir -p look && unzip -qo '\(server.sttZipURL.path)' -d look && cd look/* && ls -A && tar -tzf server.tar.gz").1
    await check(["install.sh", "service.sh", "start.ps1", ".env.example", "src/sttlmm/__init__.py"].allSatisfy(listing.contains), "설치 파일이 모두 들어 있음")
    await check(!listing.contains("config/") && !listing.contains("apikeys.json"), "저장소의 API 키 파일은 빠짐")

    server.port = UInt16(29_000 + Int.random(in: 0..<800))
    server.start()
    for _ in 0..<50 where !server.isRunning { try await Task.sleep(for: .milliseconds(100)) }
    server.lanAddress = "127.0.0.1"
    let base = "http://127.0.0.1:\(server.port)"
    func get(_ path: String) async throws -> (String, Int) {
      let (data, response) = try await URLSession.shared.data(from: URL(string: base + path)!)
      return (String(decoding: data, as: UTF8.self), (response as! HTTPURLResponse).statusCode)
    }
    let token = server.bootstrapToken.token
    let bare = try await get("/deploy").0
    await check(!bare.contains(token) && !bare.contains("/stt/install"), "주소에 토큰이 없으면 설치 명령을 보여 주지 않음")
    for path in ["install.sh", "install.ps1", "package.tar.gz", "VAutoLang-STT-Server.zip"] {
      let code = try await get("/stt/\(path)?token=wrong").1
      await check(code == 403, "토큰 없이는 \(path)을(를) 받지 못함")
    }
    let page = try await get("/deploy?token=\(token)").0
    await check(page.contains("대량번역 나누기") && page.contains("영상 분석 나누기") && page.contains("/stt/install.sh?token=\(token)"), "안내 페이지에 두 설치 방법")
    if let out = env["PAGE"] { try page.write(toFile: out, atomically: true, encoding: .utf8) }

    func ready(_ script: String, port: Int, key: String? = nil) async throws -> (String, Int) {
      func value(_ pattern: String) -> String { script.firstMatch(of: try! Regex(pattern))?.output[1].substring.map(String.init) ?? "" }
      var request = URLRequest(url: URL(string: base + "/v1/deploy/stt-ready")!)
      request.httpMethod = "POST"
      request.setValue("Bearer \(key ?? value(#"API_KEY="([0-9a-f]+)""#))", forHTTPHeaderField: "Authorization")
      request.httpBody = try JSONEncoder().encode(STTServerReady(id: value(#"\\"id\\":\\"([0-9a-f]+)"#), name: "시험 서버", port: port))
      let (data, response) = try await URLSession.shared.data(for: request)
      return (String(decoding: data, as: UTF8.self), (response as! HTTPURLResponse).statusCode)
    }
    let pool = RemoteWorkerPool.shared
    let first = try await get("/stt/install.sh?token=\(token)").0
    let forged = try await ready(first, port: 9, key: "nope").1
    await check(forged == 401, "키가 틀리면 등록하지 않음")
    let closed = try await ready(first, port: 9).0
    await check(closed != "ok" && pool.workers.isEmpty, "연결되지 않는 서버는 등록하지 않음")

    if real {
      // 큰 모델 대신 작은 모델을 임시 폴더에 받습니다.
      try FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
      try (String(contentsOf: scripts.appending(path: ".env.example"), encoding: .utf8)
        + "\nSTTLMM_MODELS__DEFAULT_STT_MODEL=whisper-tiny-mlx\nSTTLMM_MODELS__DEFAULT_LLM_MODEL=qwen3-1.7b-mlx-4bit\nSTTLMM_MODEL_DIR=\(home)/models\n")
        .write(to: box.appending(path: ".env"), atomically: true, encoding: .utf8)
      let clock = ContinuousClock.now
      let (code, log) = await shell(server.sttUnixCommand)
      print(log.split(separator: "\n").suffix(14).joined(separator: "\n"))
      await check(code == 0 && log.contains("✅ 완료"), "복사한 명령 하나로 설치·실행·등록 (\(clock.duration(to: .now)))")
      await check(pool.workers.count == 1, "서버 목록에 자동 등록")
      let worker = pool.workers[0]
      let denied = await shell("curl -s -o /dev/null -w '%{http_code} ' -X POST -d '{}' \(worker.baseURL)/v1/translate; curl -s -o /dev/null -w '%{http_code}' -X POST \(worker.baseURL)/v1/audio/transcriptions").1
      await check(denied == "401 401", "API 키 없이는 번역·받아쓰기를 쓸 수 없음 (\(denied))")
      let allowed = await shell("curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Authorization: Bearer \(worker.authenticationToken)' -H 'Content-Type: application/json' -d '{}' \(worker.baseURL)/v1/translate").1
      await check(allowed == "422" || allowed == "400", "등록된 키로는 통과함 (\(allowed))")
      await pool.refresh(worker.id)
      if case .available(let status) = pool.states[worker.id] {
        await check(true, "연결됨: STT \(status.capabilities.sttSlots) · 번역 \(status.capabilities.translationSlots)")
      } else { await check(false, "연결됨") }
      let (second, log2) = await shell(server.sttUnixCommand)
      await check(second == 0 && log2.contains("✅ 완료") && pool.workers.map(\.id) == [worker.id], "다시 설치해도 같은 서버로 이어짐")
      let stopped = await shell("\"$VAUTOLANG_STT_DIR/service.sh\" stop; sleep 1; launchctl print gui/$(id -u)/\(label) >/dev/null 2>&1 && echo LEFT; ls \"$HOME/Library/LaunchAgents\"").1
      await check(!stopped.contains("LEFT") && !stopped.contains(label), "끄면 자동 시작도 해제됨")
    }

    server.stop()
    try await Task.sleep(for: .milliseconds(500))  // 포트가 닫힐 때까지
    server.start()
    for _ in 0..<50 where !server.isRunning { try await Task.sleep(for: .milliseconds(100)) }
    let saved = URL.applicationSupportDirectory.appending(path: "VideoLingo/WorkerDeploy/install-token")
    await check(server.bootstrapToken.token == token && WorkerBootstrapToken.load(from: saved).token == token, "웹서비스나 앱을 다시 켜도 같은 주소")
    await check(try await get("/deploy?token=\(token)").0.contains("/stt/install"), "나눠 준 주소가 계속 열림")
    // 자동 시작은 처음에 꺼져 있고, 켠 뒤에만 앱과 함께 시작합니다.
    server.stop()
    try await Task.sleep(for: .milliseconds(300))
    server.startWithAppIfNeeded()
    try await Task.sleep(for: .milliseconds(500))
    await check(!server.startsWithApp && !server.isRunning, "자동 시작을 켜지 않으면 앱을 열어도 시작하지 않음")
    server.startsWithApp = true
    server.startWithAppIfNeeded()
    for _ in 0..<50 where !server.isRunning { try await Task.sleep(for: .milliseconds(100)) }
    await check(server.isRunning && UserDefaults.standard.bool(forKey: "workerDeployStartsWithApp"), "자동 시작을 켜면 저장되고 앱과 함께 시작함")
    server.lanAddress = "127.0.0.1"
    server.regenerateBootstrapToken()
    let oldCode = try await get("/stt/install.sh?token=\(token)").1, newCode = try await get("/stt/install.sh?token=\(server.bootstrapToken.token)").1
    await check(oldCode == 403 && newCode == 200, "새 주소를 만들면 옛 주소만 막힘")
    if let shot = env["SHOT"] {
      let host = NSHostingView(rootView: DistributedWorkerCenterSheetView().background(Color.white).environment(\.locale, Locale(identifier: "ko")))
      let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 860, height: 960), styleMask: [.titled], backing: .buffered, defer: false)
      window.appearance = NSAppearance(named: .aqua)
      window.contentView = host
      window.orderBack(nil)
      try await Task.sleep(for: .seconds(1))
      if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shot))
      }
    }
    server.stop()
    print("PASS InstallCenter")
    await finish(0)
  }
}
