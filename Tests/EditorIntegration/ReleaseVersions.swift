import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 배포 센터: 앱을 두 버전으로 배포하고, 내려받아 실행되는지, 예전 버전으로 되돌리고 지울 수 있는지 봅니다. 임시 홈에서만 돕니다.
@main struct ReleaseVersions {
  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home),
      let app = env["WORKER_APP"].map({ URL(filePath: $0) }) else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)과 WORKER_APP이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { exit(1) } }
    func run(_ tool: String, _ args: [String]) throws -> (Int32, String) {
      let process = Process(), pipe = Pipe()
      process.executableURL = URL(filePath: tool); process.arguments = args
      process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
      try process.run()
      let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      process.waitUntilExit()
      return (process.terminationStatus, text)
    }
    let fm = FileManager.default
    let root = URL.applicationSupportDirectory.appending(path: "VideoLingo/WorkerDeploy")
    // 예전 방식이 남긴 배포 정보(폴더 안에 정보 없음)에서 시작합니다.
    try fm.createDirectory(at: root.appending(path: "releases/1.0.0-b4"), withIntermediateDirectories: true)
    try Data(#"{"releaseVersion":"1.0.0","buildNumber":4,"publishedAt":"2026-12-22T08:37:56Z","autoUpdatePolicy":"masterPush","releaseNotes":"","artifacts":{}}"#.utf8)
      .write(to: root.appending(path: "manifest.json"))

    let server = WorkerDeployServer.shared
    check(server.releases.map(\.id) == ["1.0.0-b4"], "예전 배포본이 목록에 보임")
    let refused = await server.publishRelease(version: "1.0.0", notes: "", app: app)
    check(!refused && server.lastError != nil, "이미 쓴 버전은 거절")
    let first = await server.publishRelease(version: "1.0.1", notes: "첫 배포", app: app)
    check(first, "1.0.1 배포 \(server.lastError ?? "")")
    let second = await server.publishRelease(version: "1.1.0", notes: "<b>둘째</b>", app: app)
    check(second && server.manifest?.id == "1.1.0-b6", "1.1.0 배포")
    check(server.releases.map(\.id) == ["1.1.0-b6", "1.0.1-b5", "1.0.0-b4"], "세 버전이 모두 남음")
    let left = try fm.contentsOfDirectory(atPath: root.appending(path: "releases").path).filter { $0.hasPrefix(".") }
    check(left.isEmpty, "만들던 임시 폴더가 남지 않음")

    server.port = UInt16(28_000 + Int.random(in: 0..<800))
    server.start()
    for _ in 0..<50 where !server.isRunning { try await Task.sleep(for: .milliseconds(100)) }
    check(server.isRunning, "배포 웹서비스 시작")
    let base = "http://127.0.0.1:\(server.port)"
    func get(_ path: String) async throws -> (Data, Int) {
      let (data, response) = try await URLSession.shared.data(from: URL(string: base + path)!)
      return (data, (response as! HTTPURLResponse).statusCode)
    }
    let page = String(decoding: try await get("/deploy").0, as: UTF8.self)
    check(page.contains("VAutoLang-1.0.1.zip") && page.contains("VAutoLang-1.1.0.zip"), "웹 페이지에 두 버전의 앱")
    check(page.contains("&lt;b&gt;둘째") && !page.contains("<b>둘째"), "변경 내용은 글자로만 표시")

    let old = server.releases[1].app!
    let (archive, code) = try await get(old.url)
    check(code == 200 && WorkerDeployCrypto.sha256Hex(of: archive) == old.sha256, "예전 버전 앱 내려받기 (\(archive.count / 1_048_576)MB)")
    let box = URL(filePath: home).appending(path: "download")
    try fm.createDirectory(at: box, withIntermediateDirectories: true)
    try archive.write(to: box.appending(path: "a.zip"))
    check(try run("/usr/bin/ditto", ["-x", "-k", box.appending(path: "a.zip").path, box.path]).0 == 0, "압축 풀기")
    let got = box.appending(path: "VAutoLang.app").path
    check(try run("/usr/libexec/PlistBuddy", ["-c", "Print :CFBundleShortVersionString", got + "/Contents/Info.plist"]).1.hasPrefix("1.0.1"), "앱에 배포 버전이 적힘")
    check(try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", got]).0 == 0, "서명이 올바름")
    let rights = ["-d", "--entitlements", "-", "--xml"]
    check(try run("/usr/bin/codesign", rights + [got]).1 == run("/usr/bin/codesign", rights + [app.path]).1, "앱 권한이 그대로임")
    check(try run(got + "/Contents/MacOS/VAutoLang", ["--analysis-worker", "probe"]).1.contains("@@"), "내려받은 앱이 실행됨")

    let worker = server.releases[1].artifacts["macos-arm64"]!
    check(try await get(worker.url).0.count == Int(worker.sizeBytes), "예전 버전 워커 묶음 내려받기")

    server.activateRelease("1.0.1-b5")
    let json = String(decoding: try await get("/v1/deploy/manifest.json").0, as: UTF8.self)
    check(json.contains(#""releaseVersion" : "1.0.1""#), "예전 버전으로 되돌리면 워커도 그 버전을 받음")
    server.deleteRelease("1.0.1-b5")
    check(server.releases.count == 3, "배포 중인 버전은 지워지지 않음")

    let host = NSHostingView(rootView: DistributedWorkerCenterSheetView().background(Color.white).environment(\.locale, Locale(identifier: "ko")))
    let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 860, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = host
    window.orderBack(nil)
    try await Task.sleep(for: .seconds(1))
    if let shot = env["SHOT"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
      host.cacheDisplay(in: host.bounds, to: rep)
      try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shot))
    }

    server.deleteRelease("1.1.0-b6")
    let gone = try await get("/releases/1.1.0-b6/VAutoLang-1.1.0.zip").1
    check(server.releases.map(\.id) == ["1.0.1-b5", "1.0.0-b4"] && gone == 404, "다른 버전은 지울 수 있음")
    server.stop()
    print("PASS ReleaseVersions")
    exit(0)
  }
}
