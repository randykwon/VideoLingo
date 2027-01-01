import Foundation

/// 받아쓰기나 번역을 맡길 분산 워커입니다. 키가 들어 있어 작업 설정과 함께 저장하지 않습니다.
public struct AIWorker: Codable, Sendable, Equatable {
    public let name: String
    public let baseURL: URL
    public let token: String
    /// 한꺼번에 맡길 수 있는 일의 수입니다.
    public let slots: Int
    /// 서버가 지금 쓰는 모델입니다.
    public let model: String

    public init(name: String, baseURL: URL, token: String, slots: Int = 1, model: String = "") {
        self.name = name
        self.baseURL = baseURL
        self.token = token
        self.slots = max(1, slots)
        self.model = model
    }

    /// 꺼졌거나 절전에 든 컴퓨터에 큰 소리를 보내고 오래 기다리지 않게 먼저 봅니다.
    @Sendable public static func answers(_ worker: AIWorker) async -> Bool {
        let request = URLRequest(url: worker.baseURL.appending(path: "health"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    // MARK: 받아쓰기

    struct Refused: LocalizedError {
        let status: Int
        var errorDescription: String? { status == 401 || status == 403 ? "API 키가 맞지 않습니다." : "HTTP \(status)" }
    }

    func transcriptionRequest(wav: Data, language: String?, words: Bool) -> URLRequest {
        let boundary = "VideoLingo-" + UUID().uuidString
        var request = URLRequest(url: baseURL.appending(path: "v1/audio/transcriptions"), timeoutInterval: 600)
        request.httpMethod = "POST"
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var fields = [("response_format", "verbose_json"), ("timestamp_granularities", words ? "segment,word" : "segment")]
        if let language, !language.isEmpty { fields.append(("language", language)) }
        var body = Data()
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body
        return request
    }

    /// 한 구간의 소리를 받아씁니다. 서버가 다른 일로 바쁘면 자리가 날 때까지 기다립니다.
    public func transcribe(wav: Data, language: String?) async throws -> ManagedWhisperClient.TranscriptionOutput {
        var words = true
        let started = ContinuousClock.now
        while true {
            let (data, response) = try await URLSession.shared.data(for: transcriptionRequest(wav: wav, language: language, words: words))
            let http = response as? HTTPURLResponse, status = http?.statusCode ?? 0
            switch status {
            case 200:
                let heard = try ManagedWhisperClient.parse(data)
                // 긴 줄은 실제로 말한 때에 맞춰 나눕니다.
                let cues = heard.cues.flatMap { SpokenLines.lines($0.text, from: $0.startTime, to: $0.endTime, words: $0.words ?? []) }
                return .init(text: cues.isEmpty ? heard.text : cues.map(\.text).joined(separator: "\n"), language: heard.language, cues: cues, confidence: heard.confidence)
            case 400, 422, 500:
                // 낱말 시각을 못 만드는 모델도 받아쓰기는 할 수 있습니다.
                guard words else { throw Refused(status: status) }
                words = false
            case 429, 502, 503:
                guard ContinuousClock.now - started < .seconds(600) else { throw Refused(status: status) }
                let wait = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 2
                try await Task.sleep(for: .seconds(min(15, max(0.5, wait))))
            default:
                throw Refused(status: status)
            }
        }
    }

    // MARK: 번역

    /// 워커의 번역 모델에 말을 거는 주소입니다.
    public var chat: ExternalLLMClient.Configuration? {
        var found = ExternalLLMClient.Configuration(endpoint: baseURL.appending(path: "v1").absoluteString, model: model, apiKey: token)
        found?.skipsThinking = true
        return found
    }
}

/// 일을 워커들에 나눠 맡깁니다. 가장 한가한 워커를 고르고, 실패하면 다른 워커에 다시 맡깁니다.
public actor WorkerRota {
    /// 맡길 수 있는 워커가 하나도 없습니다.
    public struct Unavailable: LocalizedError {
        public let reason: String?
        public var errorDescription: String? { reason.map { "연결된 분산 워커가 모두 응답하지 않습니다(\($0))." } ?? "연결된 분산 워커가 없습니다." }
    }

    /// 한꺼번에 맡길 수 있는 일의 수입니다.
    public nonisolated let slots: Int
    private let workers: [AIWorker]
    private let check: @Sendable (AIWorker) async -> Bool
    private let pause: Duration
    private var busy: [Int]
    /// 마지막으로 답한 때입니다. 오래됐으면 일을 맡기기 전에 살아 있는지 봅니다.
    private var answered: [ContinuousClock.Instant?]
    private static let rounds = 3

    public init(_ workers: [AIWorker], pause: Duration = .seconds(5), check: @escaping @Sendable (AIWorker) async -> Bool = AIWorker.answers) {
        self.workers = workers
        self.check = check
        self.pause = pause
        slots = workers.reduce(0) { $0 + $1.slots }
        busy = Array(repeating: 0, count: workers.count)
        answered = Array(repeating: nil, count: workers.count)
    }

    /// 워커마다 한 번씩 맡겨 보고, 모두 실패하면 잠시 쉬었다가 몇 번 더 봅니다. 서버가 다시 켜지는 중일 수 있습니다.
    /// 살아 있는 워커가 있는데도 못 한 일은 그 워커의 오류를, 모두 꺼졌으면 `Unavailable`을 던집니다.
    public func run<Output: Sendable>(_ work: @Sendable (AIWorker) async throws -> Output) async throws -> Output {
        guard !workers.isEmpty else { throw Unavailable(reason: nil) }
        var problem: (any Error)?, offline: [String] = []
        for round in 0..<Self.rounds {
            if round > 0 { try await Task.sleep(for: pause) }
            var tried = Set<Int>()
            problem = nil
            offline = []
            while tried.count < workers.count {
                try Task.checkCancellation()
                let free = workers.indices.filter { !tried.contains($0) && busy[$0] < workers[$0].slots }
                guard let pick = free.min(by: { load($0) < load($1) }) else {
                    try await Task.sleep(for: .milliseconds(50))
                    continue
                }
                busy[pick] += 1
                defer { busy[pick] -= 1 }
                let worker = workers[pick]
                if answered[pick].map({ ContinuousClock.now - $0 > .seconds(60) }) ?? true {
                    guard await check(worker) else {
                        try Task.checkCancellation()
                        tried.insert(pick)
                        offline.append(worker.name)
                        continue
                    }
                }
                do {
                    let output = try await work(worker)
                    answered[pick] = .now
                    return output
                } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    answered[pick] = nil
                    tried.insert(pick)
                    if await check(worker) { problem = error } else { offline.append(worker.name) }
                }
            }
        }
        throw problem ?? Unavailable(reason: offline.formatted(.list(type: .and)))
    }

    private func load(_ index: Int) -> Double { Double(busy[index]) / Double(workers[index].slots) }
}
