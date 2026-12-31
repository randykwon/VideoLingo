import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct WorkerAnalysisTests {
    private func health(ready: Bool = true, checking: Bool = false, ffmpeg: Bool = true, face: String = "A", error: String? = nil) -> WorkerAnalysisHealth {
        .init(analysis: .init(ready: ready, checking: checking, ffmpeg: ffmpeg, faceBackend: face, error: error))
    }

    @Test func readinessExplainsWhyAWorkerCannotAnalyze() {
        #expect(WorkerAnalysisReadiness(health: nil) == .offline)
        #expect(WorkerAnalysisReadiness(health: .init(analysis: nil)) == .needsReinstall)
        #expect(WorkerAnalysisReadiness(health: health(ready: false, checking: true)) == .checking)
        #expect(WorkerAnalysisReadiness(health: health(ready: false, error: "x")) == .failed("x"))
        let noFFmpeg = health(ffmpeg: false)
        #expect(WorkerAnalysisReadiness(health: noFFmpeg, kind: .scenes) == .needsFFmpeg)
        #expect(WorkerAnalysisReadiness(health: noFFmpeg, kind: .faces, faceBackend: "A") == .ready)
        #expect(WorkerAnalysisReadiness(health: health(), kind: .faces, faceBackend: "B") == .differentFaceModel)
        #expect(WorkerAnalysisReadiness(health: health(), kind: .cuts) == .ready)
    }

    @Test func oldWorkerHealthStillDecodes() throws {
        let old = Data(#"{"ok":true,"version":"1.0.0","build":1,"updateState":"updated","lastError":null,"activeJobs":0}"#.utf8)
        #expect(try JSONDecoder().decode(WorkerAnalysisHealth.self, from: old).analysis == nil)
    }

    @Test func queueNeverGivesWorkToUnselectedWorkers() {
        let a = UUID(), b = UUID()
        var queue = WorkerAnalysisQueue(count: 3)
        let onlyB = WorkerSelection(mode: .selected, workerIDs: [b])
        #expect(queue.take(for: a, selection: onlyB) == nil)
        #expect(queue.take(for: b, selection: onlyB) == 0)
        #expect(queue.take(for: b, selection: .init(mode: .localOnly)) == nil)
        // 끊긴 워커가 하던 원본은 다음 워커가 먼저 가져갑니다.
        queue.putBack(0)
        #expect(queue.take(for: a, selection: .all) == 0)
        #expect(queue.pending == [1, 2])
    }

    @Test func analysisStaysOnThisMacUntilChosen() throws {
        let name = "WorkerAnalysisTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(WorkerSelection.load(from: defaults, key: "k", default: .init(mode: .localOnly)).mode == .localOnly)
        let chosen = WorkerSelection(mode: .selected, workerIDs: [UUID()])
        chosen.save(to: defaults, key: "k")
        #expect(WorkerSelection.load(from: defaults, key: "k", default: .init(mode: .localOnly)) == chosen)
    }

    @Test func mediaNameHidesThePathAndMatchesTheWorkerRule() {
        let name = WorkerAnalysisMedia.name(version: "/Users/me/비밀 영상.MP4|1|2|3", pathExtension: "MP4")
        #expect(name.wholeMatch(of: /[0-9a-f]{40}\.mp4/) != nil)
        #expect(name != WorkerAnalysisMedia.name(version: "/Users/me/비밀 영상.MP4|1|2|4", pathExtension: "MP4"))
        #expect(WorkerAnalysisMedia.name(version: "x", pathExtension: "../한글").hasSuffix(".mov"))
    }

    @Test func installerCarriesTheWholeWatchdog() {
        let script = WorkerInstallerScriptBuilder.buildUnixInstallScript(masterBaseURL: "http://10.0.0.2:8890", bootstrapToken: "t")
        #expect(script.contains("<<'PYEOF'\n#!/usr/bin/env python3\n"))
        #expect(script.contains("server.serve_forever()\nPYEOF\n"))
        #expect(script.contains("/v1/analysis/jobs"))
        #expect(!WorkerWatchdogScript.source.contains("PYEOF"))
    }
}

@Test func releaseVersionsAreSuggestedAndChecked() {
    #expect(WorkerReleaseVersion.next(app: "1.0.0", published: []) == "1.0.0")
    #expect(WorkerReleaseVersion.next(app: "1.0.0", published: ["1.0.0"]) == "1.0.1")
    #expect(WorkerReleaseVersion.next(app: "1.0.0", published: ["1.0.9", "1.0.10"]) == "1.0.11")
    #expect(WorkerReleaseVersion.next(app: "1.2.0", published: ["1.0.10"]) == "1.2.0")
    #expect(WorkerReleaseVersion.problem("1.1", published: ["1.0.0"]) == nil)
    for bad in ["1.0.0", "1.0", "", "1", "1..2", "../1.2", "1.2.3.4", "1.a", "v1.2"] {
        #expect(WorkerReleaseVersion.problem(bad, published: ["1.0.0"]) != nil, "\(bad)")
    }
}

@Test func goingBackToAnOlderReleaseCountsAsAnUpdate() throws {
    let older = WorkerReleaseManifest(releaseVersion: "1.0.0", buildNumber: 4)
    let worker = PairedWorkerNode(name: "Mac", platform: .macosArm64, address: "10.0.0.2", workerToken: "t", installedVersion: "1.0.0", installedBuild: 5)
    #expect(worker.needsUpdate(comparedTo: older))
    // 앱 항목이 없는 예전 배포 정보도 읽습니다.
    let old = #"{"releaseVersion":"1.0.0","buildNumber":4,"publishedAt":0,"autoUpdatePolicy":"masterPush","releaseNotes":"","artifacts":{}}"#
    let read = try JSONDecoder().decode(WorkerReleaseManifest.self, from: Data(old.utf8))
    #expect(read.app == nil && read.id == "1.0.0-b4")
}

@Test func sttInstallScriptsCarryTheirOwnKeyAndParse() throws {
    let install = STTServerInstall(id: "abcd", apiKey: "k1", createdAt: .now)
    #expect(install.accepts(key: "k1") && !install.accepts(key: "k2") && !install.accepts(key: ""))
    #expect(!install.accepts(key: "k1", at: .now.addingTimeInterval(25 * 3600)))
    let unix = STTServerInstallScript.unix(masterBaseURL: "http://10.0.0.1:8890/", token: "tok", install: install, sha256: "ff")
    let windows = STTServerInstallScript.windows(masterBaseURL: "http://10.0.0.1:8890/", token: "tok", install: install, sha256: "ff")
    for script in [unix, windows] {
        #expect(script.contains("http://10.0.0.1:8890") && script.contains("/stt/package.tar.gz?token=tok"))
        #expect(script.contains("abcd") && script.contains("k1") && !script.contains("\\#("))
    }
    let bash = Process(), input = Pipe()
    bash.executableURL = URL(filePath: "/bin/bash")
    bash.arguments = ["-n"]
    bash.standardInput = input
    try bash.run()
    input.fileHandleForWriting.write(Data(unix.utf8))
    try input.fileHandleForWriting.close()
    bash.waitUntilExit()
    #expect(bash.terminationStatus == 0)
}

/// 설치 스크립트를 실제로 돌려, Qwen 4가 안 되면 쓰던 서버를 끄지 않고, 되면 그 뒤에 바꾸는지 봅니다.
@Test(arguments: [("qwen4", "", true, "stop install start", "qwen4"), ("qwen4", "", false, "", ""), ("", "qwen4", true, "stop install start", "qwen4"),
                  ("auto", "qwen4", true, "stop install start", ""), ("", "", true, "stop install start", "")])
func qwen4ReplacesTheModelOnlyAfterItsTrial(asked: String, before: String, works: Bool, steps: String, after: String) throws {
    let fm = FileManager.default, root = fm.temporaryDirectory.appending(path: "stt-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    let bin = root.appending(path: "bin"), package = root.appending(path: "package"), home = root.appending(path: "server")
    for folder in [bin, package, home] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    func write(_ text: String, _ url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    func run(_ path: String, _ arguments: [String], _ environment: [String: String]? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: path); process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        return process.terminationStatus
    }
    // 네트워크 대신 이 폴더의 묶음을 줍니다.
    try write("#!/bin/bash\nwhile [ $# -gt 0 ]; do if [ \"$1\" = -o ]; then cp '\(root.path)/package.tar.gz' \"$2\"; exit; fi; shift; done\necho ok\n", bin.appending(path: "curl"))
    try write("#!/bin/bash\necho $1 >> steps\n", package.appending(path: "service.sh"))
    try write("#!/bin/bash\necho install >> steps\n", package.appending(path: "install.sh"))
    try write("#!/bin/bash\nexit \(works ? 0 : 1)\n", package.appending(path: "qwen4.sh"))
    try write("STTLMM_API_KEY=x\nSTTLMM_PORT=8848\n", package.appending(path: ".env.example"))
    if !before.isEmpty { try write("STTLMM_API_KEY=old\nSTTLMM_PORT=18849\nVAUTOLANG_LLM=\(before)\n", home.appending(path: ".env")) }
    #expect(try run("/usr/bin/tar", ["-czf", root.appending(path: "package.tar.gz").path, "-C", package.path, "."]) == 0)
    let sum = WorkerDeployCrypto.sha256Hex(of: try Data(contentsOf: root.appending(path: "package.tar.gz")))
    let script = STTServerInstallScript.unix(masterBaseURL: "http://m", token: "t", install: .init(id: "a", apiKey: "new"), sha256: sum,
                                             model: STTServerModel(rawValue: asked))
    try write(script, root.appending(path: "go.sh"))
    let code = try run("/bin/bash", [root.appending(path: "go.sh").path], ["PATH": bin.path + ":/usr/bin:/bin:/usr/sbin", "HOME": root.path, "VAUTOLANG_STT_DIR": home.path])
    #expect((code == 0) == (works || asked != "qwen4"))
    let did = (try? String(contentsOf: home.appending(path: "steps"), encoding: .utf8))?.split(separator: "\n").joined(separator: " ") ?? ""
    #expect(did == steps)
    let env = (try? String(contentsOf: home.appending(path: ".env"), encoding: .utf8)) ?? ""
    #expect(env.contains("VAUTOLANG_LLM=qwen4") == (after == "qwen4") && env.components(separatedBy: "VAUTOLANG_LLM").count <= 2)
    if works { #expect(env.contains("STTLMM_API_KEY=new")) }
    // 쓰던 포트를 지켜야 등록된 주소가 그대로 이어집니다.
    if !before.isEmpty { #expect(env.contains("STTLMM_PORT=18849\n")) }
}

/// 음성 합성을 고르면 시험까지 마친 뒤에 서버를 바꾸고, 다시 설치할 때도 기억합니다. 시험에 실패하면 쓰던 서버를 건드리지 않습니다.
@Test(arguments: [
    (asked: SpeechEngine.qwen, before: "", works: true, steps: "tts: stop install start", after: ["VAUTOLANG_TTS=1"]),
    (asked: nil, before: "VAUTOLANG_TTS=1\n", works: true, steps: "tts: stop install start", after: ["VAUTOLANG_TTS=1"]),
    (asked: nil, before: "", works: true, steps: "stop install start", after: []),
    (asked: .qwen, before: "", works: false, steps: "tts:", after: []),
    // 둘째 엔진을 더해도 쓰던 엔진이 남고, 다시 설치해도 둘 다 기억합니다.
    (asked: .vox, before: "", works: true, steps: "tts:voxcpm2 stop install start", after: ["VAUTOLANG_TTS_VOX=1"]),
    (asked: .vox, before: "VAUTOLANG_TTS=1\n", works: true, steps: "tts: tts:voxcpm2 stop install start", after: ["VAUTOLANG_TTS=1", "VAUTOLANG_TTS_VOX=1"]),
    (asked: nil, before: "VAUTOLANG_TTS=1\nVAUTOLANG_TTS_VOX=1\n", works: true, steps: "tts: tts:voxcpm2 stop install start", after: ["VAUTOLANG_TTS=1", "VAUTOLANG_TTS_VOX=1"])
] as [(asked: SpeechEngine?, before: String, works: Bool, steps: String, after: [String])])
func speechInstallKeepsTheServerUntilTheVoiceWorks(asked: SpeechEngine?, before: String, works: Bool, steps: String, after: [String]) throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "speech-install-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? fm.removeItem(at: root) }
    let package = root.appending(path: "package"), bin = root.appending(path: "bin"), home = root.appending(path: "home")
    for folder in [package, bin, home] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    func write(_ text: String, _ url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    func run(_ path: String, _ arguments: [String], _ environment: [String: String]? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: path); process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        return process.terminationStatus
    }
    try write("#!/bin/bash\nwhile [ $# -gt 0 ]; do if [ \"$1\" = -o ]; then cp '\(root.path)/package.tar.gz' \"$2\"; exit; fi; shift; done\necho ok\n", bin.appending(path: "curl"))
    try write("#!/bin/bash\necho $1 >> steps\n", package.appending(path: "service.sh"))
    try write("#!/bin/bash\necho install >> steps\n", package.appending(path: "install.sh"))
    try write("#!/bin/bash\necho tts:$1 >> steps\nexit \(works ? 0 : 1)\n", package.appending(path: "tts.sh"))
    try write("STTLMM_API_KEY=x\nSTTLMM_PORT=8848\n", package.appending(path: ".env.example"))
    let old = "STTLMM_API_KEY=old\nSTTLMM_PORT=18851\n" + before
    try write(old, home.appending(path: ".env"))
    #expect(try run("/usr/bin/tar", ["-czf", root.appending(path: "package.tar.gz").path, "-C", package.path, "."]) == 0)
    let sum = WorkerDeployCrypto.sha256Hex(of: try Data(contentsOf: root.appending(path: "package.tar.gz")))
    try write(STTServerInstallScript.unix(masterBaseURL: "http://m", token: "t", install: .init(id: "a", apiKey: "new"), sha256: sum, speech: asked),
              root.appending(path: "go.sh"))
    let code = try run("/bin/bash", [root.appending(path: "go.sh").path], ["PATH": bin.path + ":/usr/bin:/bin:/usr/sbin", "HOME": root.path, "VAUTOLANG_STT_DIR": home.path])
    #expect((code == 0) == works)
    let did = try String(contentsOf: home.appending(path: "steps"), encoding: .utf8).split(separator: "\n").joined(separator: " ")
    #expect(did == steps)
    let env = try String(contentsOf: home.appending(path: ".env"), encoding: .utf8)
    if works { #expect(env.split(separator: "\n").filter { $0.hasPrefix("VAUTOLANG_TTS") }.map(String.init) == after) } else { #expect(env == old) }
}

/// 그림 읽는 모델도 시험까지 마친 뒤에 서버를 바꾸고, 하나를 더해도 먼저 설치한 것이 남습니다.
@Test(arguments: [
    (asked: VisionModel.gemma, before: "", works: true, steps: "vision:gemma3-4b stop install start", after: ["VAUTOLANG_VISION_GEMMA=1"]),
    (asked: .qwen, before: "VAUTOLANG_VISION_GEMMA=1\n", works: true, steps: "vision:gemma3-4b vision:qwen3-vl-4b stop install start", after: ["VAUTOLANG_VISION_GEMMA=1", "VAUTOLANG_VISION_QWEN=1"]),
    (asked: nil, before: "VAUTOLANG_VISION_QWEN=1\n", works: true, steps: "vision:qwen3-vl-4b stop install start", after: ["VAUTOLANG_VISION_QWEN=1"]),
    (asked: .qwen, before: "", works: false, steps: "vision:qwen3-vl-4b", after: [])
] as [(asked: VisionModel?, before: String, works: Bool, steps: String, after: [String])])
func visionInstallKeepsTheServerUntilItReadsImages(asked: VisionModel?, before: String, works: Bool, steps: String, after: [String]) throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: "vision-install-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? fm.removeItem(at: root) }
    let package = root.appending(path: "package"), bin = root.appending(path: "bin"), home = root.appending(path: "home")
    for folder in [package, bin, home] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    func write(_ text: String, _ url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    func run(_ path: String, _ arguments: [String], _ environment: [String: String]? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: path); process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        return process.terminationStatus
    }
    try write("#!/bin/bash\nwhile [ $# -gt 0 ]; do if [ \"$1\" = -o ]; then cp '\(root.path)/package.tar.gz' \"$2\"; exit; fi; shift; done\necho ok\n", bin.appending(path: "curl"))
    try write("#!/bin/bash\necho $1 >> steps\n", package.appending(path: "service.sh"))
    try write("#!/bin/bash\necho install >> steps\n", package.appending(path: "install.sh"))
    try write("#!/bin/bash\necho vision:$1 >> steps\nexit \(works ? 0 : 1)\n", package.appending(path: "vision.sh"))
    try write("STTLMM_API_KEY=x\nSTTLMM_PORT=8848\n", package.appending(path: ".env.example"))
    let old = "STTLMM_API_KEY=old\nSTTLMM_PORT=18851\n" + before
    try write(old, home.appending(path: ".env"))
    #expect(try run("/usr/bin/tar", ["-czf", root.appending(path: "package.tar.gz").path, "-C", package.path, "."]) == 0)
    let sum = WorkerDeployCrypto.sha256Hex(of: try Data(contentsOf: root.appending(path: "package.tar.gz")))
    try write(STTServerInstallScript.unix(masterBaseURL: "http://m", token: "t", install: .init(id: "a", apiKey: "new"), sha256: sum, vision: asked),
              root.appending(path: "go.sh"))
    let code = try run("/bin/bash", [root.appending(path: "go.sh").path], ["PATH": bin.path + ":/usr/bin:/bin:/usr/sbin", "HOME": root.path, "VAUTOLANG_STT_DIR": home.path])
    #expect((code == 0) == works)
    let did = try String(contentsOf: home.appending(path: "steps"), encoding: .utf8).split(separator: "\n").joined(separator: " ")
    #expect(did == steps)
    let env = try String(contentsOf: home.appending(path: ".env"), encoding: .utf8)
    if works { #expect(env.split(separator: "\n").filter { $0.hasPrefix("VAUTOLANG_VISION_") }.map(String.init) == after) } else { #expect(env == old) }
}

@Test func speechRequestCarriesTheKeyOutsideTheJobOptions() throws {
    let worker = SpeechWorker(name: "a", baseURL: try #require(URL(string: "http://10.0.0.2:8848")), token: "k")
    let request = try worker.request(text: "안녕하세요", language: "ko", voice: .man)
    #expect(request.url?.absoluteString == "http://10.0.0.2:8848/v1/audio/speech" && request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer k")
    let body = try JSONDecoder().decode([String: String].self, from: try #require(request.httpBody))
    #expect(body == ["text": "안녕하세요", "language": "ko", "voice": "man", "model": "qwen3-tts-1.7b"])
    let vox = SpeechWorker(name: "a", baseURL: worker.baseURL, token: "k", engine: .vox)
    #expect(try JSONDecoder().decode([String: String].self, from: try #require(vox.request(text: "a", language: "ko", voice: .womanLow).httpBody))["model"] == "voxcpm2")
    let again = try #require(worker.request(text: "a", language: "ko", voice: .man, take: 2).httpBody)
    #expect(String(decoding: again, as: UTF8.self).contains("\"take\":2"))
    let url = URL(filePath: "/tmp/a"), options = ProcessingOptions(synthesizeSpeech: true, speechVoice: .man)
    let job = StartJobRequest(jobID: UUID(), mediaURL: url, securityScopedBookmark: nil, options: options, databaseURL: url, workspaceURL: url,
                              speechWorkers: [worker], speechOnly: true)
    let read = try WireCodec.decode(StartJobRequest.self, from: WireCodec.encode(job))
    #expect(read.speechWorkers == [worker] && read.speechOnly == true && read.options.speechVoice == .man)
    // 작업 설정은 DB에 저장되므로 키가 들어가면 안 됩니다.
    #expect(!String(decoding: try WireCodec.encode(options), as: UTF8.self).contains("speechWorkers"))
}

/// 성문 모델도 시험까지 마친 뒤에 켜지고, 다시 설치할 때 남습니다.
@Test func voiceprintInstallIsAskedOnceAndKept() {
    func script(_ wanted: Bool) -> String { STTServerInstallScript.unix(masterBaseURL: "http://m", token: "t", install: .init(id: "a", apiKey: "k"), sha256: "0", voiceprint: wanted) }
    #expect(script(true).contains("VOICEPRINT=\"1\"") && script(false).contains("VOICEPRINT=\"\""))
    let lines = script(true)
    let check = lines.range(of: "then ./voiceprint.sh; fi"), stop = lines.range(of: "./service.sh stop >/dev/null")
    #expect(check != nil && stop != nil && check!.lowerBound < stop!.lowerBound)
    #expect(lines.contains("sed -n 's/^VAUTOLANG_VOICEPRINT=//p' .env") && lines.contains("echo \"VAUTOLANG_VOICEPRINT=1\" >> .env.new"))
}
