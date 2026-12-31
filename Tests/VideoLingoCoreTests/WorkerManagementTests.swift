import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct WorkerManagementTests {
    @Test func historyKeepsOneHourAndNoticesChanges() {
        var history = WorkerHistory()
        let start = Date(timeIntervalSince1970: 1_000_000)
        #expect(history.uptimeFraction == nil)
        let changes = [(0.0, false), (60, true), (120, true)].map { history.add(.init(at: start + $0.0, online: $0.1)) }
        #expect(changes == [false, true, false])
        #expect(history.uptimeFraction == 2.0 / 3)
        history.add(.init(at: start + 3_661, online: true))
        #expect(history.samples.count == 2 && history.uptimeFraction == 1)
    }

    @Test func serverReportReadsTheRealShape() throws {
        let json = #"{"version":"0.1.0","uptime_seconds":48999.0,"effective_performance":{"stt_concurrency":4,"llm_concurrency":2,"profile":"balanced"},"defaults":{"stt_model":"a","llm_model":"b"},"runtime":{"loaded_models":[{"model_id":"a","kind":"stt","estimated_gb":1.6,"busy":true},{"model_id":"c","busy":true}],"resident_gb":1.6,"in_flight":{"stt_waiting":2,"llm_waiting":1}},"storage":{"models_size_gb":5.1,"disk_free_gb":4.0,"disk_total_gb":900.0}}"#
        let report = try STTServerReport.decoder.decode(STTServerReport.self, from: Data(json.utf8))
        #expect(report.activeJobs == 3 && report.isLoaded("a") && !report.isLoaded("b") && report.effectivePerformance?.sttConcurrency == 4)
        func model(_ id: String) -> STTServerModelEntry {
            .init(id: id, kind: "stt", displayName: id, sizeGb: 1, minRamGb: 1, installed: true, fitsMemory: nil, backendAvailable: nil)
        }
        #expect(WorkerManagementRules.deletionProblem(model("b"), in: report) != nil)
        #expect(WorkerManagementRules.deletionProblem(model("c"), in: report) != nil)
        #expect(WorkerManagementRules.deletionProblem(model("d"), in: report) == nil)
        #expect(WorkerManagementRules.problems(machine: nil, server: report).count == 1)
        // 음성 합성을 설치한 서버만 tts를 알려 주고, 음성을 만드는 중이면 하던 일로 셉니다.
        #expect(report.runtime?.tts == nil)
        let speaking = try STTServerReport.decoder.decode(STTServerReport.self, from: Data(#"{"runtime":{"tts":{"model":"qwen3-tts-1.7b","voices":["woman"],"waiting":2,"loaded":true},"in_flight":{"stt_waiting":1}}}"#.utf8))
        #expect(speaking.runtime?.tts?.loaded == true && speaking.activeJobs == 3)
        // 엔진이 하나뿐이던 때의 서버는 Qwen3-TTS로 봅니다.
        #expect(speaking.runtime?.tts?.engines == [.qwen] && speaking.runtime?.tts?.isLoaded(.qwen) == true)
        let both = try STTServerReport.decoder.decode(STTServerReport.self, from: Data(#"{"runtime":{"tts":{"models":["qwen3-tts-1.7b","voxcpm2","later"],"loaded":true,"loaded_model":"voxcpm2"}}}"#.utf8))
        #expect(both.runtime?.tts?.engines == [.qwen, .vox] && both.runtime?.tts?.isLoaded(.vox) == true && both.runtime?.tts?.isLoaded(.qwen) == false)
        // 예전 서버처럼 항목이 빠져도 읽습니다.
        #expect(try STTServerReport.decoder.decode(STTServerReport.self, from: Data("{}".utf8)).activeJobs == 0)
    }

    @Test func workersSavedBeforePinningStillLoad() throws {
        var node = PairedWorkerNode(name: "Mac", platform: .macosArm64, address: "10.0.0.2", workerToken: "t")
        let old = try JSONEncoder().encode(node)
        #expect(!String(decoding: old, as: UTF8.self).contains("pinnedRelease"))
        #expect(try JSONDecoder().decode(PairedWorkerNode.self, from: old).pinnedRelease == nil)
        node.pinnedRelease = "1.0.0-b4"
        #expect(try JSONDecoder().decode(PairedWorkerNode.self, from: JSONEncoder().encode(node)).pinnedRelease == "1.0.0-b4")
    }

    @Test func installScriptRecordsOnlyASafeRevision() {
        let script = STTServerInstallScript.unix(masterBaseURL: "http://10.0.0.1:8890", token: "t", install: .init(), sha256: "ff", revision: "ab12\"; rm -rf ~")
        #expect(script.contains("echo \"ab12rmrf\" > package-revision"))
    }

    /// Qwen 4를 쓰는 동안 저장된 설정이 기본 모델로 되돌릴 때 남지 않아야 합니다.
    @Test(arguments: ["", "qwen4"]) func goingBackFromQwen4ClearsTheSavedDefault(llm: String) throws {
        let source = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../tools/RemoteWorker/install.sh").standardized
        let text = try String(contentsOf: source, encoding: .utf8)
        let part = try #require(text.range(of: "if [[ \"${VAUTOLANG_LLM:-}\" != qwen4 ]]").flatMap { start in
            text.range(of: "\nfi\n", range: start.lowerBound..<text.endIndex).map { String(text[start.lowerBound..<$0.upperBound]) }
        })
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appending(path: "config"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let yaml = folder.appending(path: "config/server.yaml")
        let saved = "performance:\n  model_memory_budget_gb: 24.0\nmodels:\n  default_stt_model: whisper\n  default_llm_model: qwen4-35b-a3b\n"
        try saved.write(to: yaml, atomically: true, encoding: .utf8)
        let bash = Process()
        bash.executableURL = URL(filePath: "/bin/bash")
        bash.arguments = ["-c", "set -euo pipefail\n" + part]
        bash.currentDirectoryURL = folder
        bash.environment = ["PATH": "/usr/bin:/bin", "VAUTOLANG_LLM": llm]
        try bash.run()
        bash.waitUntilExit()
        #expect(bash.terminationStatus == 0)
        #expect(try String(contentsOf: yaml, encoding: .utf8) == (llm == "qwen4" ? saved : "performance:\nmodels:\n  default_stt_model: whisper\n"))
    }
}
