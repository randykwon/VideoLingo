import Foundation
import VideoLingoCore

enum RemoteWorkerClientError: LocalizedError {
    case invalidResponse
    case rejected(String)
    case failed(String)
    /// 서버가 표준 형식으로 돌려준 오류입니다. 분기는 code 로 합니다.
    case server(status: Int, code: String?, message: String, retryAfter: Double?)
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "STTLMMServer 응답 형식이 올바르지 않습니다."
        case let .rejected(message), let .failed(message): message
        case let .server(status, code, message, _):
            code.map { "STTLMMServer \(status) [\($0)]: \(message)" } ?? "STTLMMServer \(status): \(message)"
        case let .timedOut(message): message
        }
    }

    /// 요청은 닿았는데 서버가 처리하다 실패했습니다. 바쁘거나 인증이 틀린 것은 뺍니다.
    var mayBeAboutWords: Bool {
        switch self {
        case .failed: true
        case let .server(status, code, _, _): [400, 422, 500].contains(status) && code != "model_busy"
        default: false
        }
    }

    var serverCode: String? {
        if case let .server(_, code, _, _) = self { return code }
        return nil
    }

    var isTimeout: Bool {
        if case .timedOut = self { return true }
        return false
    }
}

/// https://github.com/randykwon/STTLMMServer 의 공개 API를 사용하는 클라이언트입니다.
struct RemoteWorkerClient: Sendable {
    struct STTSegment: Decodable, Sendable {
        let start: Double
        let end: Double
        let text: String
        let avgLogprob: Double?
        /// 낱말마다 말한 시각입니다. 낱말 시각을 모르는 서버면 비어 있습니다.
        let words: [SpokenWord]

        init(start: Double, end: Double, text: String, avgLogprob: Double?, words: [SpokenWord] = []) {
            self.start = start
            self.end = end
            self.text = text
            self.avgLogprob = avgLogprob
            self.words = words
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            start = try c.decode(Double.self, forKey: .start)
            end = try c.decode(Double.self, forKey: .end)
            text = try c.decode(String.self, forKey: .text)
            avgLogprob = try c.decodeIfPresent(Double.self, forKey: .avgLogprob)
            // 낱말 시각이 이상해도 받아쓴 글은 씁니다. 다른 Mac의 이 앱은 낱말을 짧은 이름으로 보냅니다.
            if let found = try? c.decodeIfPresent([Word].self, forKey: .words) {
                words = found.compactMap { word in
                    guard let start = word.start, let end = word.end, let text = word.word else { return nil }
                    return SpokenWord(text, start, end)
                }
            } else {
                words = (try? c.decodeIfPresent([SpokenWord].self, forKey: .words)) ?? []
            }
        }

        private struct Word: Decodable {
            let word: String?, start: Double?, end: Double?
            enum CodingKeys: String, CodingKey { case word, start, end }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                word = try c.decode(String.self, forKey: .word)
                start = try c.decodeIfPresent(Double.self, forKey: .start)
                end = try c.decodeIfPresent(Double.self, forKey: .end)
            }
        }

        enum CodingKeys: String, CodingKey {
            case start, end, text, words
            case avgLogprob = "avg_logprob"
        }

        func moved(by offset: Double) -> STTSegment {
            .init(start: start + offset, end: end + offset, text: text, avgLogprob: avgLogprob, words: words.map { $0.moved(by: offset) })
        }

        /// 말한 때에 맞춰 나눈 줄입니다.
        var lines: [TranscriptCue] { SpokenLines.lines(text, from: start, to: end, words: words) }
    }

    struct STTResponse: Decodable, Sendable {
        let language: String?
        let segments: [STTSegment]?
        /// 아래 세 값은 성능 모니터링용입니다. 서버가 함께 돌려줍니다.
        let duration: Double?
        let processingSeconds: Double?
        let realtimeFactor: Double?

        enum CodingKeys: String, CodingKey {
            case language, segments, duration
            case processingSeconds = "processing_seconds"
            case realtimeFactor = "realtime_factor"
        }
    }

    private struct TranslateItem: Decodable, Sendable { let text: String }
    private struct TranslateResponse: Decodable, Sendable {
        let translations: [TranslateItem]
        let processingSeconds: Double?

        enum CodingKeys: String, CodingKey {
            case translations
            case processingSeconds = "processing_seconds"
        }
    }

    let worker: RemoteWorkerConfiguration

    func run(
        mediaURL: URL,
        manifest: RemoteJobManifest,
        onProgress: @escaping @Sendable (RemoteJobProgress) async -> Void
    ) async throws -> RemoteJobResult {
        await onProgress(RemoteJobProgress(
            jobID: manifest.jobID, status: .transcribing,
            sttProgress: 0.05, translationProgress: 0,
            message: "STTLMMServer에 영상을 전송하고 있습니다."
        ))
        let stt = try await transcribe(mediaURL: mediaURL, options: manifest.options)
        let sourceSegments = stt.segments ?? []
        guard !sourceSegments.isEmpty else {
            throw RemoteWorkerClientError.failed("STTLMMServer가 자막 세그먼트를 반환하지 않았습니다.")
        }
        let transcripts = sourceSegments.flatMap { segment in segment.lines.map { (segment, $0) } }.enumerated().map { index, item in
            TranscriptSegment(
                jobID: manifest.jobID,
                chunkIndex: index,
                startTime: item.1.startTime,
                endTime: item.1.endTime,
                text: item.1.text,
                language: stt.language,
                confidence: item.0.avgLogprob.map { min(1, max(0, exp($0))) },
                cues: [item.1],
                qualityStatus: .good,
                retryCount: 0,
                qualityNotes: []
            )
        }
        await onProgress(RemoteJobProgress(
            jobID: manifest.jobID, status: .translating,
            sttProgress: 1, translationProgress: 0,
            message: "STT 완료 · LLM 번역을 시작합니다."
        ))

        var translations: [TranslationSegment] = []
        let targets = manifest.options.targetLanguages
        for (languageIndex, language) in targets.enumerated() {
            try Task.checkCancellation()
            let translatedTexts = try await translate(
                texts: transcripts.map(\.text),
                sourceLanguage: manifest.options.sourceLanguage ?? stt.language,
                targetLanguage: language,
                options: manifest.options
            )
            guard translatedTexts.count == transcripts.count else {
                throw RemoteWorkerClientError.invalidResponse
            }
            translations += zip(transcripts, translatedTexts).map { transcript, text in
                TranslationSegment(
                    transcriptID: transcript.id,
                    jobID: manifest.jobID,
                    targetLanguage: language,
                    modelID: manifest.options.translationModel,
                    text: text,
                    qualityStatus: .good,
                    qualityNotes: []
                )
            }
            await onProgress(RemoteJobProgress(
                jobID: manifest.jobID, status: .translating,
                sttProgress: 1,
                translationProgress: Double(languageIndex + 1) / Double(max(1, targets.count)),
                message: "\(language.uppercased()) 번역 완료"
            ))
        }
        return RemoteJobResult(transcripts: transcripts, translations: translations)
    }

    func cancel(jobID: UUID) async throws {
        // STTLMMServer는 별도 job DELETE API가 없어서 URLSession 작업 취소로 연결을 닫습니다.
    }

    /// 줄뿐 아니라 낱말마다 말한 시각도 받습니다. 긴 줄을 말한 때에 맞춰 나누고 화자를 가르는 데 씁니다.
    private static let granularities = "segment,word"

    private func transcribe(mediaURL: URL, options: ProcessingOptions) async throws -> STTResponse {
        var fields = ["response_format": "verbose_json", "timestamp_granularities": Self.granularities]
        if let language = options.sourceLanguage, !language.isEmpty { fields["language"] = language }
        let (bodyURL, boundary) = try multipartBody(fileURL: mediaURL, fields: fields)
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        var request = authenticatedRequest(path: "/v1/audio/transcriptions")
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: bodyURL)
        try validate(response, data: data)
        return try JSONDecoder().decode(STTResponse.self, from: data)
    }

    /// 오디오 트랙 전체를 한 번에 인식합니다.
    /// 서버가 파일 하나를 통으로 처리하는 편이 훨씬 빠르므로(실측 65배속) 구간을 쪼개 보내지 않습니다.
    /// 단일 요청 한도(기본 200MB)를 넘으면 자동으로 청크 업로드 세션으로 넘어갑니다.
    func transcribeAudio(
        audioURL: URL,
        language: String?,
        usesChunkedUpload: Bool = true,
        splitThresholdBytes: Int = 100 * 1024 * 1024,
        onProgress: @Sendable (String) -> Void = { _ in }
    ) async throws -> STTResponse {
        let size = (try? FileManager.default.attributesOfItem(atPath: audioURL.path)[.size] as? NSNumber)??.intValue ?? 0
        // 서버가 꺼져 있으면 TCP 연결만으로 수십 초~수 분이 걸립니다(실측).
        // 큰 파일을 올리기 전에 가볍게 확인해, 죽은 서버는 몇 초 안에 건너뛰도록 합니다.
        try await preflight()
        // 성능 모니터링: 왕복 시간과 전송량을 여기서 재고, 서버가 보고한 처리 시간과 비교합니다.
        let started = Date.now
        let worker = self.worker
        await RemoteServerMetrics.shared.requestStarted(worker: worker, kind: .stt)
        do {
            // 사용자가 분할을 끄더라도 서버의 단일 요청 안전 한도를 넘으면 자동 분할합니다.
            let requestedThreshold = min(Self.singleRequestLimit, max(25 * 1024 * 1024, splitThresholdBytes))
            let effectiveThreshold = usesChunkedUpload ? requestedThreshold : Self.singleRequestLimit
            func send(_ granularities: String) async throws -> STTResponse {
                size > effectiveThreshold
                    ? try await transcribeViaUploadSession(audioURL: audioURL, size: size, language: language, granularities: granularities, onProgress: onProgress)
                    : try await transcribeSingleRequest(audioURL: audioURL, language: language, granularities: granularities)
            }
            let response: STTResponse
            do {
                response = try await send(Self.granularities)
            } catch let error as RemoteWorkerClientError where error.mayBeAboutWords {
                // 낱말 시각을 못 만드는 모델도 받아쓰기는 할 수 있습니다.
                response = try await send("segment")
            }
            await RemoteServerMetrics.shared.requestFinished(
                worker: worker,
                kind: .stt,
                roundTrip: Date.now.timeIntervalSince(started),
                serverSeconds: response.processingSeconds,
                uploadedBytes: Int64(size),
                audioSeconds: response.duration,
                realtimeFactor: response.realtimeFactor
            )
            return response
        } catch {
            try await rethrowIfStopped(kind: .stt)
            await RemoteServerMetrics.shared.requestFinished(
                worker: worker,
                kind: .stt,
                roundTrip: Date.now.timeIntervalSince(started),
                serverSeconds: nil,
                uploadedBytes: Int64(size),
                failure: error.localizedDescription
            )
            throw error
        }
    }

    private func transcribeSingleRequest(audioURL: URL, language: String?, granularities: String) async throws -> STTResponse {
        try await withRetry {
            var fields = ["response_format": "verbose_json", "timestamp_granularities": granularities]
            if let language, !language.isEmpty { fields["language"] = language }
            let (bodyURL, boundary) = try multipartBody(fileURL: audioURL, fields: fields)
            defer { try? FileManager.default.removeItem(at: bodyURL) }
            var request = authenticatedRequest(path: "/v1/audio/transcriptions")
            request.httpMethod = "POST"
            // 장시간 무응답이면 호출자가 다른 원격 서버나 내장 서버로 자동 전환합니다.
            request.timeoutInterval = 600
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let finalizedRequest = request
            let (data, response) = try await withTimeout(seconds: 600, operation: "원격 STT") {
                try await URLSession.shared.upload(for: finalizedRequest, fromFile: bodyURL)
            }
            try validate(response, data: data)
            return try JSONDecoder().decode(STTResponse.self, from: data)
        }
    }

    /// 단일 요청 한도를 넘는 오디오용 경로입니다.
    /// 세션을 열고 서버가 정해 준 크기로 잘라 올린 뒤, 작업 id로 결과를 폴링합니다.
    private func transcribeViaUploadSession(
        audioURL: URL,
        size: Int,
        language: String?,
        granularities: String,
        onProgress: @Sendable (String) -> Void
    ) async throws -> STTResponse {
        var body: [String: Any] = [
            "filename": audioURL.lastPathComponent,
            "size": size,
            "response_format": "verbose_json",
            "timestamp_granularities": granularities
        ]
        if let language, !language.isEmpty { body["language"] = language }
        let session = try await postJSON(path: "/v1/audio/uploads", body: body)
        guard let uploadID = session["upload_id"] as? String else { throw RemoteWorkerClientError.invalidResponse }
        // 청크 크기는 서버가 정합니다. 값을 코드에 박아 두면 서버 설정 변경과 어긋납니다.
        let chunkSize = (session["chunk_size"] as? NSNumber)?.intValue ?? 100 * 1024 * 1024
        let offset = (session["next_offset"] as? NSNumber)?.intValue ?? 0
        do {
            return try await transcribeUpload(
                uploadID, audioURL: audioURL, size: size, offset: offset, chunkSize: chunkSize, onProgress: onProgress
            )
        } catch {
            // 올리다 만 오디오가 서버에 남지 않게 지웁니다. 중지가 늦어지지 않도록 답은 기다리지 않습니다.
            if Task.isCancelled { Task { await deleteUpload(uploadID) } }
            throw error
        }
    }

    private func transcribeUpload(
        _ uploadID: String,
        audioURL: URL,
        size: Int,
        offset: Int,
        chunkSize: Int,
        onProgress: @Sendable (String) -> Void
    ) async throws -> STTResponse {
        let handle = try FileHandle(forReadingFrom: audioURL)
        defer { try? handle.close() }
        var offset = offset
        let totalParts = max(1, Int(ceil(Double(size) / Double(chunkSize))))
        while offset < size {
            try handle.seek(toOffset: UInt64(offset))
            guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { break }
            let state = try await uploadChunk(uploadID: uploadID, offset: offset, data: data)
            offset = (state["next_offset"] as? NSNumber)?.intValue ?? (offset + data.count)
            let progress = (state["progress"] as? NSNumber)?.doubleValue ?? 0
            let completedParts = min(totalParts, Int(ceil(Double(offset) / Double(chunkSize))))
            onProgress(String(localized: "분할 전송 \(completedParts)/\(totalParts) · \(Int(progress * 100))%"))
        }

        let job = try await postJSON(path: "/v1/audio/uploads/\(uploadID)/transcribe", body: nil)
        guard let jobID = job["job_id"] as? String else { throw RemoteWorkerClientError.invalidResponse }

        let pollingClock = ContinuousClock()
        let pollingDeadline = pollingClock.now.advanced(by: .seconds(600))
        var warnedAboutDelay = false
        while true {
            try Task.checkCancellation()
            guard pollingClock.now < pollingDeadline else {
                await cancelRemoteSTTJob(jobID)
                throw RemoteWorkerClientError.timedOut(
                    String(localized: "원격 STT 진행이 10분 동안 완료되지 않아 다른 서버로 전환합니다.")
                )
            }
            try await Task.sleep(for: .seconds(5))
            var request = authenticatedRequest(path: "/v1/audio/jobs/\(jobID)")
            request.timeoutInterval = 60
            let (data, response) = try await URLSession.shared.data(for: request)
            try validate(response, data: data)
            guard let status = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let state = status["state"] as? String else { throw RemoteWorkerClientError.invalidResponse }
            switch state {
            case "completed":
                guard let result = status["result"],
                      let resultData = try? JSONSerialization.data(withJSONObject: result) else {
                    throw RemoteWorkerClientError.invalidResponse
                }
                return try JSONDecoder().decode(STTResponse.self, from: resultData)
            case "failed", "cancelled":
                throw RemoteWorkerClientError.failed(
                    (status["error"] as? String) ?? String(localized: "원격 전사가 실패했습니다.")
                )
            default:
                let elapsed = (status["elapsed_seconds"] as? NSNumber)?.doubleValue ?? 0
                if elapsed >= 180, !warnedAboutDelay {
                    warnedAboutDelay = true
                    onProgress(String(localized: "원격 전사가 느림 · 자동 전환 감시 중"))
                } else {
                    onProgress(String(localized: "원격 전사 중 \(Int(elapsed))초"))
                }
            }
        }
    }

    private func postJSON(path: String, body: [String: Any]?) async throws -> [String: Any] {
        // Swift 6에서 [String: Any]는 Sendable이 아니라 재시도 클로저 밖에서 직렬화합니다.
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let data: Data = try await withRetry {
            var request = authenticatedRequest(path: path)
            request.httpMethod = "POST"
            request.timeoutInterval = 120
            if let payload {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = payload
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            try validate(response, data: data)
            return data
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RemoteWorkerClientError.invalidResponse
        }
        return object
    }

    private func uploadChunk(uploadID: String, offset: Int, data: Data) async throws -> [String: Any] {
        let responseData: Data = try await withRetry {
            let boundary = "videolingo-\(UUID().uuidString)"
            var payload = Data()
            func append(_ text: String) { payload.append(Data(text.utf8)) }
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"offset\"\r\n\r\n\(offset)\r\n")
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"chunk\"; filename=\"part\"\r\n")
            append("Content-Type: application/octet-stream\r\n\r\n")
            payload.append(data)
            append("\r\n--\(boundary)--\r\n")
            var request = authenticatedRequest(path: "/v1/audio/uploads/\(uploadID)/chunk")
            request.httpMethod = "POST"
            // 번역 요청이 멈추면 현재 서버를 실패 처리하고 다음 서버로 넘깁니다.
            request.timeoutInterval = 600
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let (responseData, response) = try await URLSession.shared.upload(for: request, from: payload)
            try validate(response, data: responseData)
            return responseData
        }
        guard let object = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw RemoteWorkerClientError.invalidResponse
        }
        return object
    }

    /// 단일 요청 업로드 한도입니다. 서버 기본값과 같은 200MB에 여유를 둡니다.
    private static let singleRequestLimit = 190 * 1024 * 1024

    /// 이미 만들어 둔 STT 결과만 원격 서버에서 번역합니다.
    /// 영상 원본을 올리지 않으므로 서버의 업로드 용량 한도와 무관합니다.
    func translateOnly(
        texts: [String], sourceLanguage: String?, targetLanguage: String, options: ProcessingOptions,
        onProgress: @escaping @MainActor @Sendable (Int) -> Void = { _ in }
    ) async throws -> [String] {
        // 서버의 번역 모델이 `[화자 2]` 같은 라벨을 번역해 버립니다(실측).
        // 보내기 전에 치환해 보호하고 받은 뒤 되돌립니다.
        var labels: [String: String] = [:]
        let masked = texts.map { Self.maskSpeakerLabels(in: $0, into: &labels) }
        let translated = try await translate(
            texts: masked,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            options: options,
            onProgress: onProgress
        )
        return translated.map { Self.restoreSpeakerLabels(in: $0, using: labels) }
    }

    /// 화자 라벨을 번역되지 않는 자리표시자로 바꿉니다.
    private static func maskSpeakerLabels(in text: String, into labels: inout [String: String]) -> String {
        let pattern = #"\[([^\[\]\n]{1,40})\]"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let matches = expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var output = ""
        var cursor = text.startIndex
        for match in matches {
            guard let full = Range(match.range, in: text),
                  let inner = Range(match.range(at: 1), in: text) else { continue }
            output += text[cursor..<full.lowerBound]
            let original = String(text[inner])
            let token = labels.first(where: { $0.value == original })?.key ?? "⟦S\(labels.count)⟧"
            labels[token] = original
            output += token
            cursor = full.upperBound
        }
        output += text[cursor...]
        return output
    }

    private static func restoreSpeakerLabels(in text: String, using labels: [String: String]) -> String {
        SpeakerMarkers.restore(in: text, using: labels)
    }

    /// 서버는 묶음 하나가 끝나야 답하므로, 진행률이 움직이고 시간 초과에 걸리지 않게 작게 나눕니다.
    static let translationBatchSize = 40

    private func translate(
        texts: [String], sourceLanguage: String?, targetLanguage: String, options: ProcessingOptions,
        onProgress: @escaping @MainActor @Sendable (Int) -> Void = { _ in }
    ) async throws -> [String] {
        var results: [String] = []
        for batchStart in stride(from: 0, to: texts.count, by: Self.translationBatchSize) {
            try Task.checkCancellation()
            let batch = Array(texts[batchStart..<min(texts.count, batchStart + Self.translationBatchSize)])
            let glossary = Dictionary(uniqueKeysWithValues: (options.glossary ?? []).map { ($0.source, $0.target) })
            var body: [String: Any] = [
                "text": batch,
                "target_lang": targetLanguage,
                "glossary": glossary,
                "preserve_formatting": true,
                "use_context": true,
                "enforce_glossary": !glossary.isEmpty
            ]
            if let sourceLanguage, !sourceLanguage.isEmpty { body["source_lang"] = sourceLanguage }
            var request = authenticatedRequest(path: "/v1/translate")
            request.httpMethod = "POST"
            request.timeoutInterval = 600
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let finalizedRequest = request
            // 배치 단위로 왕복 시간과 서버 처리 시간을 기록합니다.
            let started = Date.now
            await RemoteServerMetrics.shared.requestStarted(worker: worker, kind: .translation)
            do {
                let (data, response) = try await withTimeout(seconds: 300, operation: "원격 번역") {
                    try await URLSession.shared.data(for: finalizedRequest)
                }
                try validate(response, data: data)
                let decoded = try JSONDecoder().decode(TranslateResponse.self, from: data)
                await RemoteServerMetrics.shared.requestFinished(
                    worker: worker,
                    kind: .translation,
                    roundTrip: Date.now.timeIntervalSince(started),
                    serverSeconds: decoded.processingSeconds,
                    uploadedBytes: Int64(finalizedRequest.httpBody?.count ?? 0),
                    translatedTexts: decoded.translations.count
                )
                // 짧은 묶음은 준비 시간이 대부분이라 속도로 치지 않습니다.
                let letters = batch.reduce(0) { $0 + $1.count }
                if letters >= 200 {
                    await RemoteWorkerPool.shared.recordSpeed(
                        worker.id, kind: LLMSpeedBoard.bulk, units: Double(letters), seconds: Date.now.timeIntervalSince(started)
                    )
                }
                results += decoded.translations.map(\.text)
                await onProgress(results.count)
            } catch {
                try await rethrowIfStopped(kind: .translation)
                await RemoteServerMetrics.shared.requestFinished(
                    worker: worker,
                    kind: .translation,
                    roundTrip: Date.now.timeIntervalSince(started),
                    serverSeconds: nil,
                    failure: error.localizedDescription
                )
                throw error
            }
        }
        return results
    }

    /// 사용자가 중지해서 끊긴 요청은 URLError로 돌아옵니다. 서버 실패로 세거나 다른 서버로 넘기지 않도록 취소로 바꿉니다.
    private func rethrowIfStopped(kind: RemoteServerMetrics.Kind) async throws {
        guard Task.isCancelled else { return }
        await RemoteServerMetrics.shared.requestCancelled(worker: worker, kind: kind)
        throw CancellationError()
    }

    /// 무거운 요청 전에 서버가 실제로 살아 있는지 짧게 확인합니다. `/health`는 인증이 필요 없습니다.
    private func preflight() async throws {
        var request = URLRequest(url: worker.baseURL.appending(path: "/health"))
        request.timeoutInterval = 6
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw RemoteWorkerClientError.failed(
                    String(localized: "\(worker.name) 서버가 정상 응답하지 않습니다.")
                )
            }
        } catch let error as RemoteWorkerClientError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw RemoteWorkerClientError.failed(
                String(localized: "\(worker.name) 서버에 연결할 수 없습니다: \(error.localizedDescription)")
            )
        }
    }

    /// URLSession의 유휴 타임아웃과 별도로 전체 요청 시간을 제한합니다.
    /// 서버가 연결만 유지한 채 응답하지 않는 경우에도 작업을 취소할 수 있습니다.
    private func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation name: String,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw RemoteWorkerClientError.timedOut(
                    String(localized: "\(name) 요청이 \(Int(seconds / 60))분 제한 시간을 초과했습니다.")
                )
            }
            guard let result = try await group.next() else { throw CancellationError() }
            group.cancelAll()
            return result
        }
    }

    /// 분할 업로드 STT는 서버 작업 ID가 있으므로 시간 초과 시 서버 큐에서도 제거를 시도합니다.
    private func cancelRemoteSTTJob(_ jobID: String) async {
        var request = authenticatedRequest(path: "/v1/audio/jobs/\(jobID)")
        request.httpMethod = "DELETE"
        request.timeoutInterval = 5
        _ = try? await URLSession.shared.data(for: request)
    }

    private func deleteUpload(_ uploadID: String) async {
        var request = authenticatedRequest(path: "/v1/audio/uploads/\(uploadID)")
        request.httpMethod = "DELETE"
        request.timeoutInterval = 5
        _ = try? await URLSession.shared.data(for: request)
    }

    private func authenticatedRequest(path: String) -> URLRequest {
        var request = URLRequest(url: worker.baseURL.appending(path: path))
        if !worker.authenticationToken.isEmpty {
            request.setValue("Bearer \(worker.authenticationToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func validate(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw RemoteWorkerClientError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
            let error = detail?["error"] as? [String: Any]
            let message = detail?["message"] as? String
                ?? error?["message"] as? String
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            // 서버 가이드: 메시지가 아니라 code 로 분기하고, 503/502만 Retry-After 만큼 기다려 재시도합니다.
            let code = error?["code"] as? String
            let retryAfter = (http.value(forHTTPHeaderField: "Retry-After")).flatMap(Double.init)
            throw RemoteWorkerClientError.server(
                status: http.statusCode,
                code: code,
                message: message,
                retryAfter: retryAfter
            )
        }
    }

    /// 재시도할 가치가 있는 오류만 지정한 지연만큼 기다렸다가 다시 시도합니다.
    /// 4xx는 요청 자체가 잘못된 것이라 재시도하지 않습니다(가이드 권장).
    private func withRetry<T: Sendable>(
        attempts: Int = 3,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        var lastError: Error?
        for attempt in 0..<attempts {
            do {
                return try await operation()
            } catch let error as RemoteWorkerClientError {
                guard case let .server(status, code, _, retryAfter) = error else { throw error }
                let retryable = status == 503 || status == 502 || code == "model_busy"
                guard retryable, attempt < attempts - 1 else { throw error }
                let delay = retryAfter ?? min(30, pow(2, Double(attempt)))
                lastError = error
                try await Task.sleep(for: .seconds(delay))
            }
        }
        throw lastError ?? RemoteWorkerClientError.invalidResponse
    }

    private func multipartBody(fileURL: URL, fields: [String: String]) throws -> (URL, String) {
        let boundary = "VideoLingo-\(UUID().uuidString)"
        let outputURL = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).upload")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        for (name, value) in fields {
            output.write(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        output.write(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        let input = try FileHandle(forReadingFrom: fileURL)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty { output.write(chunk) }
        output.write(Data("\r\n--\(boundary)--\r\n".utf8))
        return (outputURL, boundary)
    }
}
