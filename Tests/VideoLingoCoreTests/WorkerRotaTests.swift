import Foundation
import Synchronization
import Testing
@testable import VideoLingoCore

@Suite struct WorkerRotaTests {
    private struct Broken: Error {}
    private final class Log: Sendable {
        let names = Mutex<[String]>([]), now = Mutex(0), most = Mutex(0)
        func enter(_ name: String) {
            names.withLock { $0.append(name) }
            let count = now.withLock { $0 += 1; return $0 }
            most.withLock { $0 = max($0, count) }
        }
        func leave() { now.withLock { $0 -= 1 } }
    }
    private func worker(_ name: String, slots: Int = 1) -> AIWorker {
        AIWorker(name: name, baseURL: URL(string: "http://\(name).test:1")!, token: "", slots: slots, model: "Qwen3-8B")
    }

    @Test func sharesWorkWithoutOverfillingAnyWorker() async throws {
        let rota = WorkerRota([worker("a"), worker("b", slots: 2)]) { _ in true }, log = Log()
        #expect(rota.slots == 3)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await rota.run { worker in
                        log.enter(worker.name)
                        try await Task.sleep(for: .milliseconds(20))
                        log.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(log.most.withLock { $0 } <= 3)
        #expect(Set(log.names.withLock { $0 }) == ["a", "b"])
    }

    @Test func failedWorkMovesToAnotherWorker() async throws {
        let rota = WorkerRota([worker("a"), worker("b")], pause: .zero) { _ in true }
        #expect(try await rota.run { if $0.name == "a" { throw Broken() }; return $0.name } == "b")
    }

    @Test func sleepingWorkersAreNeverSentWork() async throws {
        let rota = WorkerRota([worker("a"), worker("b")], pause: .zero) { $0.name == "b" }, log = Log()
        for _ in 0..<3 { try await rota.run { log.enter($0.name); log.leave() } }
        #expect(log.names.withLock { $0 } == ["b", "b", "b"])
    }

    @Test func tellsOfflineWorkersFromWorkTheyCouldNotDo() async {
        await #expect(throws: WorkerRota.Unavailable.self) { try await WorkerRota([]).run { _ in } }
        await #expect(throws: WorkerRota.Unavailable.self) { try await WorkerRota([worker("a")], pause: .zero) { _ in false }.run { _ in } }
        await #expect(throws: Broken.self) { try await WorkerRota([worker("a")], pause: .zero) { _ in true }.run { _ in throw Broken() } }
    }

    @Test func cancellingStopsWaiting() async {
        let rota = WorkerRota([worker("a")]) { _ in true }
        let task = Task { try await rota.run { _ in try await Task.sleep(for: .seconds(30)) } }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func requestCarriesTheSoundAndKey() throws {
        let worker = AIWorker(name: "a", baseURL: URL(string: "http://a.test:8848")!, token: "k", model: "Qwen3-8B")
        let request = worker.transcriptionRequest(wav: Data("RIFF".utf8), language: "ja", words: true)
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(request.url?.path == "/v1/audio/transcriptions" && request.value(forHTTPHeaderField: "Authorization") == "Bearer k")
        #expect(body.contains("segment,word") && body.contains("RIFF") && body.contains("name=\"language\"\r\n\r\nja"))
        #expect(worker.chat?.endpoint.path == "/v1/chat/completions" && worker.chat?.skipsThinking == true)
        #expect(AIWorker(name: "a", baseURL: worker.baseURL, token: "").chat == nil)
    }

    @Test func readsShortWordNamesFromAnotherMac() throws {
        let data = Data(#"{"language":"en","segments":[{"start":0,"end":1,"text":"Hello there","words":[{"t":"Hello","s":0,"e":0.4},{"t":"there","s":0.5,"e":1}]}]}"#.utf8)
        #expect(try ManagedWhisperClient.parse(data).cues.first?.words?.count == 2)
    }
}
