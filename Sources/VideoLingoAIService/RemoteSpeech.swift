import Foundation
import VideoLingoCore

/// 분산 워커에 번역 음성을 맡깁니다. 워커마다 한 줄씩 보내고, 못 만든 줄은 다른 워커에 다시 맡깁니다.
enum RemoteSpeech {
    struct Line: Sendable {
        let text: String
        let language: String
        let voice: SpeechVoice
        let url: URL
        var take = 0
    }

    private struct Rejected: LocalizedError {
        let errorDescription: String?
    }

    private actor Queue {
        private var waiting: [Int]
        private var refused: [Int: Set<Int>] = [:]
        private(set) var done = 0
        private(set) var lastProblem: String?

        init(_ lines: [Line], _ workers: [SpeechWorker]) {
            waiting = Array(lines.indices)
            // 그 목소리가 없는 워커에는 처음부터 맡기지 않습니다.
            for (number, line) in lines.enumerated() where line.voice.isMade {
                refused[number] = Set(workers.indices.filter { !workers[$0].speaks(line.voice) })
            }
        }

        var left: Int { waiting.count }
        func next(for worker: Int) -> Int? {
            guard let at = waiting.firstIndex(where: { refused[$0]?.contains(worker) != true }) else { return nil }
            return waiting.remove(at: at)
        }
        func finish() -> Int { done += 1; return done }
        /// `refusedBy`가 있으면 그 워커에는 이 줄을 다시 맡기지 않습니다.
        func putBack(_ line: Int, refusedBy worker: Int?, _ problem: String) {
            waiting.insert(line, at: 0)
            if let worker { refused[line, default: []].insert(worker) }
            lastProblem = problem
        }
    }

    /// 끝까지 못 만든 줄은 파일이 없는 채로 남습니다. 맡길 수 있는 워커가 모두 사라졌을 때만 오류를 던지고, 만든 줄은 남아 다음에 이어서 합니다.
    static func make(_ lines: [Line], on workers: [SpeechWorker],
                     progress: @escaping @Sendable (_ done: Int, _ worker: String) -> Void) async throws {
        guard !lines.isEmpty else { return }
        // 몇 시간 만든 뒤에 그 화자만 빠진 것을 알게 하지 않습니다.
        guard lines.allSatisfy({ line in workers.contains { $0.speaks(line.voice) } }) else {
            throw Rejected(errorDescription: "고른 목소리가 연결된 워커에 없습니다. 워커 관리에서 워커를 업데이트하거나 다른 목소리를 고르세요.")
        }
        let queue = Queue(lines, workers)
        var alive = Set(workers.indices)
        while !alive.isEmpty {
            let before = await queue.left
            let lost = try await withThrowingTaskGroup(of: Int?.self) { group in
                for index in alive {
                    group.addTask {
                        try await work(index, workers[index], lines, queue, progress) ? nil : index
                    }
                }
                return try await group.reduce(into: Set<Int>()) { if let index = $1 { $0.insert(index) } }
            }
            alive.subtract(lost)
            let left = await queue.left
            if left == 0 { return }
            // 남은 워커가 모두 거절한 줄은 비워 둡니다.
            if !alive.isEmpty, left == before { return }
        }
        throw Rejected(errorDescription: "음성 합성 서버를 쓸 수 없습니다: \(await queue.lastProblem ?? "")")
    }

    /// 엔진은 같은 목소리도 줄마다 다른 높이로 냅니다. 크게 벗어난 줄은 두 번까지 다시 말하게 해 가장 가까운 것을 고릅니다.
    /// 다시 만들지 못해도 처음 받은 음성이 있으므로 실패로 치지 않습니다.
    private static func steadiest(_ first: Data, _ line: Line, _ worker: SpeechWorker) async throws -> (data: Data, drift: Double?) {
        var best = (data: first, drift: VoiceMatch.drift(VoiceShift.pitch(first), from: line.voice))
        for retry in 1...2 {
            guard let drift = best.drift, abs(drift) > VoiceMatch.farDrift else { break }
            try Task.checkCancellation()
            guard let (data, response) = try? await URLSession.shared.data(for: worker.request(text: line.text, language: line.language, voice: line.voice, take: SpeechTake.seed(take: line.take, retry: retry))),
                  (response as? HTTPURLResponse)?.statusCode == 200, data.starts(with: Data("RIFF".utf8)), data != first else { break }
            if let other = VoiceMatch.drift(VoiceShift.pitch(data), from: line.voice), abs(other) < abs(drift) { best = (data, other) }
        }
        try Task.checkCancellation()
        return best
    }

    /// 이 워커가 맡을 수 있는 줄이 없으면 true, 워커를 더 쓸 수 없으면 false입니다.
    private static func work(_ index: Int, _ worker: SpeechWorker, _ lines: [Line], _ queue: Queue,
                             _ progress: @Sendable (Int, String) -> Void) async throws -> Bool {
        var unreachable = 0, busySince: ContinuousClock.Instant?
        while let number = await queue.next(for: index) {
            try Task.checkCancellation()
            let line = lines[number]
            do {
                let (data, response) = try await URLSession.shared.data(for: worker.request(text: line.text, language: line.language, voice: line.voice, take: SpeechTake.seed(take: line.take)))
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                unreachable = 0
                switch status {
                case 200 where data.starts(with: Data("RIFF".utf8)):
                    let best = try await steadiest(data, line, worker)
                    let cents = VoiceMatch.shift(drift: best.drift, to: line.voice)
                    if abs(cents) < 1 { try best.data.write(to: line.url, options: .atomic) }
                    else { try VoiceShift.write(best.data, cents: cents, to: line.url) }
                    busySince = nil
                    progress(await queue.finish(), worker.name)
                case 503:
                    // 다른 작업의 음성을 만드는 중입니다.
                    await queue.putBack(number, refusedBy: nil, "\(worker.name) 바쁨")
                    let since = busySince ?? .now
                    busySince = since
                    guard ContinuousClock.now - since < .seconds(600) else { return false }
                    try await Task.sleep(for: .seconds(3))
                case 400, 422, 500:
                    await queue.putBack(number, refusedBy: index, "\(worker.name) HTTP \(status)")
                default:
                    await queue.putBack(number, refusedBy: nil, "\(worker.name) HTTP \(status)")
                    return false
                }
            } catch let error as URLError where error.code != .cancelled {
                await queue.putBack(number, refusedBy: nil, "\(worker.name): \(error.localizedDescription)")
                unreachable += 1
                // 서버가 다시 시작하는 중일 수 있어 조금 기다렸다가 다시 봅니다.
                guard unreachable < 4 else { return false }
                try await Task.sleep(for: .seconds(5))
            } catch {
                if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                throw error
            }
        }
        return true
    }
}
