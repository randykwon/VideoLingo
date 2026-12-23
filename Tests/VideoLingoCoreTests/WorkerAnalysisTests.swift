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
