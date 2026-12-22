import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 영상 분석 워커: 진짜 관리 프로그램(watchdog.py)을 이 Mac에서 두 대 띄워, 고른 워커만 일하고
/// 결과가 이 Mac에서 분석한 것과 같으며 워커가 끊겨도 끝까지 가는지 봅니다. 임시 홈에서만 돕니다.
@main struct AnalysisWorker {
  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home),
      URL.cachesDirectory.path.hasPrefix(home), let app = env["WORKER_APP"] else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)과 WORKER_APP이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let fm = FileManager.default
    let domain = ProcessInfo.processInfo.processName
    let root = URL(filePath: home).appending(path: "workers")
    var running: [Process] = []
    func finish(_ code: Int32) -> Never {
      running.forEach { $0.terminate() }
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    func python(_ args: [String], _ extra: [String: String] = [:], at folder: URL) throws -> Process {
      let process = Process()
      process.executableURL = URL(filePath: "/usr/bin/python3")
      process.arguments = args
      process.currentDirectoryURL = folder
      process.environment = env.merging(extra) { $1 }
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      running.append(process)
      return process
    }

    // 배포본을 만들어 내려받게 합니다(실제 설치와 같은 길). 버전 정보와 앱, 관리 프로그램이 들어갑니다.
    let master = root.appending(path: "master"), staging = root.appending(path: "staging")
    for folder in [master, staging] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data(#"{"version":"9.0.0","buildNumber":7}"#.utf8).write(to: staging.appending(path: "worker_version.json"))
    try WorkerWatchdogScript.source.write(to: staging.appending(path: "watchdog.py"), atomically: true, encoding: .utf8)
    try WorkerDeployServer.addAnalysisApp(from: URL(filePath: app), to: staging)
    let zip = Process()
    zip.executableURL = URL(filePath: "/usr/bin/ditto")
    zip.arguments = ["-c", "-k", "--norsrc", staging.path, master.appending(path: "worker.zip").path]
    try zip.run(); zip.waitUntilExit()
    try fm.removeItem(at: staging)
    let archive = try Data(contentsOf: master.appending(path: "worker.zip"), options: .mappedIfSafe)
    print("배포본 \(archive.count / 1_048_576)MB")
    let base = 28_890 + Int.random(in: 0..<500) * 4
    let masterURL = "http://127.0.0.1:\(base)"
    let manifest = WorkerReleaseManifest(releaseVersion: "9.0.0", buildNumber: 7, artifacts: [
      "macos-arm64": .init(url: "/worker.zip", sha256: WorkerDeployCrypto.sha256Hex(of: archive), sizeBytes: Int64(archive.count), signature: "")])
    let iso = JSONEncoder(); iso.dateEncodingStrategy = .iso8601
    try iso.encode(manifest).write(to: master.appending(path: "manifest.json"))
    _ = try python(["-m", "http.server", String(base), "--bind", "127.0.0.1"], at: master)

    var nodes: [PairedWorkerNode] = []
    for (offset, name) in ["작업실", "거실"].enumerated() {
      let folder = root.appending(path: "w\(offset)")
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      let node = PairedWorkerNode(name: name, platform: .macosArm64, address: "127.0.0.1", workerPort: base + 1 + offset, workerToken: "token\(offset)")
      nodes.append(node)
      // 첫 워커는 예전 관리 프로그램에서 시작해 배포본의 것으로 스스로 바꿉니다.
      try (WorkerWatchdogScript.source + (offset == 0 ? "\n# old\n" : "")).write(to: folder.appending(path: "watchdog.py"), atomically: true, encoding: .utf8)
      try JSONEncoder().encode(WorkerPairResponse(workerID: node.id, workerToken: node.workerToken, masterBaseURL: masterURL,
        signingKeyFingerprint: "", manifestURL: masterURL + "/manifest.json")).write(to: folder.appending(path: "pairing.json"))
    }
    let deploy = URL.applicationSupportDirectory.appending(path: "VideoLingo/WorkerDeploy")
    try fm.createDirectory(at: deploy, withIntermediateDirectories: true)
    try iso.encode(nodes).write(to: deploy.appending(path: "paired_workers.json"))
    var reserve = "0"
    func launch(_ i: Int) throws -> Process {
      try python([root.appending(path: "w\(i)/watchdog.py").path],
        ["VAUTOLANG_WORKER_PORT": String(nodes[i].workerPort), "VAUTOLANG_WORKER_BIND": "127.0.0.1",
         "VAUTOLANG_WORKER_RESERVE_BYTES": reserve], at: root)
    }
    func media(_ i: Int) -> [String] { (try? fm.contentsOfDirectory(atPath: root.appending(path: "w\(i)/analysis/media").path)) ?? [] }
    func jobs(_ i: Int) -> [String] { (try? fm.contentsOfDirectory(atPath: root.appending(path: "w\(i)/analysis/jobs").path)) ?? [] }
    func clearCache() { try? fm.removeItem(at: URL.cachesDirectory.appending(path: "VideoLingo/SceneAnalysis")) }

    let center = AnalysisWorkerCenter.shared
    let a = nodes[0].id, b = nodes[1].id
    check(center.workers.map(\.id) == [a, b] && center.selection.mode == .localOnly, "설정하지 않으면 이 Mac만")
    center.selection = .init(mode: .selected, workerIDs: [b])
    await center.refresh()
    check(center.status(for: .scenes) == .allUnavailable(["거실 (꺼져 있거나 연결되지 않음)"]), "꺼진 워커를 이름과 이유로 알림")

    // 워커가 배포본을 내려받아 설치하고 실행해 볼 때까지 기다립니다.
    var processes = [try launch(0), try launch(1)]
    for _ in 0..<120 {
      await center.refresh(all: true)
      if center.readiness(a, for: .scenes) == .ready, center.readiness(b, for: .scenes) == .ready { break }
      try await Task.sleep(for: .seconds(1))
    }
    check(center.readiness(a, for: .scenes) == .ready && center.readiness(b, for: .scenes) == .ready, "배포본 설치 뒤 분석 가능")
    check(try String(contentsOf: root.appending(path: "w0/watchdog.py"), encoding: .utf8) == WorkerWatchdogScript.source && processes[0].isRunning,
      "관리 프로그램이 스스로 새 버전으로 바뀜")
    check(center.readiness(b, for: .faces) == .ready, "얼굴 모델 일치")

    let fixture = CommandLine.arguments[1]
    let copy = URL(filePath: home).appending(path: "둘째 영상.mp4")
    try fm.copyItem(atPath: fixture, toPath: copy.path)
    let project = VideoEditProject(clips: [
      VideoClipSegment(sourcePath: fixture, sourceDuration: 12), VideoClipSegment(sourcePath: copy.path, sourceDuration: 12)])
    var lines: [String] = []
    func index() async throws -> FootageIndex {
      lines = []
      return try await FootageIndexService.build(project: project, vision: nil, analyzeSounds: true) { lines.append($0) }
    }

    center.selection = .init(mode: .localOnly)
    let local = try await index()
    check(media(0).isEmpty && media(1).isEmpty, "‘이 Mac만’이면 영상을 보내지 않음")
    check(local.cards.count >= 8, "기준 색인 샷 \(local.cards.count)개")

    clearCache()
    center.selection = .init(mode: .selected, workerIDs: [b])
    let remote = try await index()
    check(remote.cards == local.cards && remote.sceneBoundaries == local.sceneBoundaries, "워커 결과가 이 Mac 결과와 같음")
    check(media(1).count == 2 && media(0).isEmpty, "고른 워커에만 영상을 보냄")
    check(lines.contains { $0.hasPrefix("거실 · ") } && center.notes.isEmpty, "어느 워커가 하는지 보임")
    let sent = media(1)
    _ = try await index()
    check(!lines.contains { $0.hasPrefix("거실") }, "이미 분석한 원본은 다시 맡기지 않음")

    // 자동 컷과 얼굴
    clearCache()
    let placements = EditTimelineEngine.clipPlacements(in: project.clips)
    var asked = 0
    try await AnalysisWorkerCenter.prepareCuts(placements: placements, sensitivity: .balanced, minCutGap: 0.8) { _, _ in asked += 1 }
    check(asked > 0 && center.notes.isEmpty && media(1).sorted() == sent.sorted(), "자동 컷도 워커가 하고, 보낸 영상은 다시 보내지 않음")
    let faces = try await AnalysisWorkerCenter.scanFaces(sources: [.init(path: fixture, duration: 12, ranges: [0...4])], rangeStep: 1) { _, _ in }
    check(faces.isEmpty && center.notes.isEmpty, "얼굴 분석을 워커가 끝냄(얼굴 없는 영상)")
    if let photo = env["FACE_VIDEO"] {
      let source = PersonRecognitionService.ScanSource(path: photo, duration: 3)
      let far = try await AnalysisWorkerCenter.scanFaces(sources: [source], rangeStep: 1) { _, _ in }
      let near = try await PersonRecognitionService.shared.scanFaces(sources: [source], rangeStep: 1)
      check(!near.isEmpty && far.map(\.embedding) == near.map(\.embedding) && far.allSatisfy { $0.sourcePath == photo }, "얼굴 \(near.count)개의 특징값이 같음")
    }

    // 두 대에 나눔
    clearCache()
    center.selection = .all
    _ = try await index()
    check(!media(0).isEmpty && center.notes.isEmpty, "모든 워커를 고르면 나눠서 분석")

    // 취소하면 워커에 작업이 남지 않음
    clearCache()
    center.selection = .init(mode: .selected, workerIDs: [b])
    let cancelled = Task { try await index() }
    while jobs(1).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    cancelled.cancel()
    var threw = false
    do { _ = try await cancelled.value } catch is CancellationError { threw = true } catch {}
    try await Task.sleep(for: .seconds(1))
    check(threw && jobs(1).isEmpty, "중지하면 워커의 작업도 지움")

    // 도중에 끊겨도 이 Mac이 이어받음
    clearCache()
    let interrupted = Task { try await index() }
    while jobs(1).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    kill(processes[1].processIdentifier, SIGKILL)
    let clock = ContinuousClock(), started = clock.now
    let rescued = try await interrupted.value
    check(rescued.cards == local.cards, "워커가 끊기면 이 Mac이 이어서 끝냄 (\(started.duration(to: clock.now)))")
    check(rescued.analysisWarnings?.contains { $0.hasPrefix("거실 (") } == true, "끊긴 워커를 결과에 알림")

    // 다시 켜면 내려받지 않고 바로 일함
    try fm.removeItem(at: master.appending(path: "worker.zip"))
    processes[1] = try launch(1)
    for _ in 0..<60 {
      await center.refresh()
      if center.readiness(b, for: .scenes) == .ready { break }
      try await Task.sleep(for: .milliseconds(500))
    }
    check(center.status(for: .scenes) == .ready(count: 1, unavailable: []), "워커를 다시 켜면 설치된 버전으로 바로 준비됨")

    // 자리가 없는 워커에는 보내지 않고 이 Mac이 처리
    processes[1].terminate(); processes[1].waitUntilExit()
    reserve = String(1 << 60)
    processes[1] = try launch(1)
    for _ in 0..<60 {
      await center.refresh()
      if center.readiness(b, for: .scenes) == .ready { break }
      try await Task.sleep(for: .milliseconds(500))
    }
    clearCache()
    try fm.setAttributes([.modificationDate: Date.now], ofItemAtPath: copy.path)
    let full = try await index()
    check(full.cards.map(\.visual) == local.cards.map(\.visual) && center.notes.contains { $0.contains("저장 공간") }, "워커에 자리가 없으면 이유를 알리고 이 Mac이 처리")
    if let out = env["SHOTS"] {
      try shoot("analysis-ready", to: out)
      center.selection = .all
      kill(processes[0].processIdentifier, SIGKILL)
      try await Task.sleep(for: .milliseconds(300))
      await center.refresh()
      try shoot("analysis-one-down", to: out)
    }
    print("PASS")
    finish(0)
  }

  @MainActor static func shoot(_ name: String, to folder: String) throws {
    let view = NSHostingView(rootView: AnalysisWorkerControl(kind: .scenes).padding(16).frame(width: 340, height: 130, alignment: .topLeading)
      .background(Color.white).environment(\.colorScheme, .light))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 130), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = view
    window.layoutIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: folder).appending(path: "\(name).png"))
  }
}
