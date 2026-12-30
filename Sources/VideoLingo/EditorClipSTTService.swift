import AVFoundation
import Foundation
import VideoLingoCore

enum EditorClipSTTScope: String, CaseIterable, Identifiable, Sendable {
    case allClips = "전체 클립"
    case selectedClip = "선택 클립만"

    var id: Self { self }
}

/// 편집 모드에서 만들어진 클립(선택 클립 또는 전체 타임라인)의 오디오를 추출해
/// 새로운 STT 원문 자막과 선택적 번역 자막을 생성하는 서비스입니다.
actor EditorClipSTTService {
    static let shared = EditorClipSTTService()

    struct Outcome: Sendable {
        let originalCues: [EditableSubtitleCue]
        let translatedCues: [EditableSubtitleCue]
        let detectedLanguage: String
        let sttEngineLabel: String
        let translationEngineLabel: String?
        let translationWarning: String?
        let coveredRanges: [ClosedRange<TimeInterval>]
    }

    func generate(
        placements: [TimelineClipPlacement],
        sourceLanguage: String,
        includeTranslation: Bool,
        targetLanguage: String,
        whisperModelID: String,
        modelsURL: URL,
        managedSTTAPIKey: String?,
        translationLLM: ResolvedAIEditLLM?,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> Outcome {
        guard !placements.isEmpty else {
            throw VideoLingoError.modelUnavailable("STT를 생성할 클립이 없습니다.")
        }

        let langParam: String? = (sourceLanguage.isEmpty || sourceLanguage == "auto") ? nil : sourceLanguage
        let useManagedWhisper = managedSTTAPIKey != nil
        let sttEngineLabel = useManagedWhisper ? "자체 whisper.cpp (GPU)" : "내장 WhisperKit (XPC)"

        let chunkLength: TimeInterval = 90.0
        var allOriginalCues: [EditableSubtitleCue] = []
        var detectedLang = langParam ?? "auto"
        var coveredRanges: [ClosedRange<TimeInterval>] = []

        // 총 청크 수 계산 (진행률 표시용)
        let totalChunks = max(1, placements.reduce(0) { acc, p in
            acc + max(1, Int(ceil(p.clip.trimmedSourceDuration / chunkLength)))
        })
        var completedChunks = 0
        let sttWeight = includeTranslation ? 0.72 : 0.96

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("VideoLingoClipSTT-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        for placement in placements {
            try Task.checkCancellation()
            let clip = placement.clip
            let clipSourceDur = clip.trimmedSourceDuration
            guard clipSourceDur >= 0.25 else { continue }
            coveredRanges.append(placement.timelineStart...placement.timelineEnd)

            let rate = max(0.25, clip.playbackRate)
            var offset: TimeInterval = 0

            while offset < clipSourceDur - 0.05 {
                try Task.checkCancellation()
                let sliceStart = clip.sourceStart + offset
                let sliceDuration = min(chunkLength, clipSourceDur - offset)
                let sliceEnd = sliceStart + sliceDuration

                let progress = min(sttWeight, (Double(completedChunks) / Double(totalChunks)) * sttWeight)
                onProgress(
                    progress,
                    "클립 \(placement.clipIndex + 1)/\(placements.count) 음성 인식 중 (\(sttEngineLabel))…"
                )

                let wavURL = tempRoot.appendingPathComponent("clip_\(placement.clipIndex)_\(completedChunks).wav")
                let extracted = await extractMono16kWAV(
                    from: clip.sourceURL,
                    start: sliceStart,
                    end: sliceEnd,
                    to: wavURL
                )

                if extracted {
                    let result = try await transcribeWAV(
                        url: wavURL,
                        language: langParam,
                        managedAPIKey: managedSTTAPIKey,
                        whisperModelID: whisperModelID,
                        modelsURL: modelsURL
                    )
                    if let lang = result.language, !lang.isEmpty, detectedLang == "auto" {
                        detectedLang = lang
                    }
                    for cue in result.cues {
                        let cleaned = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty else { continue }
                        let localStart = max(0, min(sliceDuration, cue.startTime))
                        let localEnd = max(localStart + 0.15, min(sliceDuration, cue.endTime))
                        let tlStart = placement.timelineStart + (offset + localStart) / rate
                        let tlEnd = min(
                            placement.timelineEnd,
                            max(tlStart + 0.2, placement.timelineStart + (offset + localEnd) / rate)
                        )
                        allOriginalCues.append(EditableSubtitleCue(
                            startTime: tlStart,
                            endTime: tlEnd,
                            text: cleaned
                        ).speaking(cue.words?.map { $0.moved(by: placement.timelineStart + offset / rate, scale: 1 / rate) }))
                    }
                }
                try? FileManager.default.removeItem(at: wavURL)
                completedChunks += 1
                offset += chunkLength
            }
        }

        allOriginalCues.sort { lhs, rhs in
            if abs(lhs.startTime - rhs.startTime) > 0.001 { return lhs.startTime < rhs.startTime }
            return lhs.endTime < rhs.endTime
        }

        guard !allOriginalCues.isEmpty else {
            throw VideoLingoError.modelUnavailable("선택한 클립에서 인식된 음성이 없습니다. 오디오 트랙이 있는지 확인해주세요.")
        }

        // 선택적 번역 자막 생성
        var translatedCues: [EditableSubtitleCue] = []
        var translationEngineLabel: String?
        var translationWarning: String?

        if includeTranslation {
            let cleanTarget = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTarget.isEmpty, let llm = translationLLM {
                translationEngineLabel = llm.displayLabel
                onProgress(0.76, "AI(\(llm.displayLabel))로 자막 \(allOriginalCues.count)줄 번역 중…")
                do {
                    translatedCues = try await batchTranslateCues(
                        allOriginalCues,
                        targetLanguage: cleanTarget,
                        llm: llm,
                        onBatchProgress: { fraction in
                            onProgress(0.76 + fraction * 0.22, "AI 자막 번역 중 (\(Int((fraction * 100).rounded()))%)…")
                        }
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    translationWarning = "번역 단계 실패(원문 STT 자막은 정상 생성됨): \(error.localizedDescription)"
                }
            } else if includeTranslation {
                translationWarning = "연결된 LLM이 없어 원문 STT 자막만 생성했습니다."
            }
        }

        onProgress(1.0, "새 STT 자막 생성 완료!")
        return Outcome(
            originalCues: allOriginalCues,
            translatedCues: translatedCues,
            detectedLanguage: detectedLang,
            sttEngineLabel: sttEngineLabel,
            translationEngineLabel: translationEngineLabel,
            translationWarning: translationWarning,
            coveredRanges: coveredRanges
        )
    }

    // MARK: - 16kHz Mono PCM WAV 구간 추출 (AVAssetReader 우선, 비표준 코덱 시 FFmpeg 폴백)

    private func extractMono16kWAV(from url: URL, start: TimeInterval, end: TimeInterval, to destination: URL) async -> Bool {
        if await extractWithAVAssetReader(from: url, start: start, end: end, to: destination) {
            return true
        }
        return await extractWithFFmpeg(from: url, start: start, end: end, to: destination)
    }

    private func extractWithAVAssetReader(from url: URL, start: TimeInterval, end: TimeInterval, to destination: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else {
            return false
        }

        let startCM = CMTime(seconds: max(0, start), preferredTimescale: 600)
        let durCM = CMTime(seconds: max(0.1, end - start), preferredTimescale: 600)
        reader.timeRange = CMTimeRange(start: startCM, duration: durCM)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }

        var pcm = Data()
        while reader.status == .reading {
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            if let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                var length = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPointer) == noErr,
                   let dataPointer, length > 0 {
                    pcm.append(UnsafeBufferPointer(start: dataPointer, count: length))
                }
            }
        }
        guard reader.status == .completed, pcm.count >= 1600 else { return false }
        let wav = ManagedWhisperClient.wavData(pcm16Mono: pcm, sampleRate: 16_000)
        do {
            try wav.write(to: destination, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func extractWithFFmpeg(from url: URL, start: TimeInterval, end: TimeInterval, to destination: URL) async -> Bool {
        guard let ffmpegURL = FFmpegToolLocator.executable(named: "ffmpeg") else { return false }
        let duration = max(0.2, end - start)
        let args = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-ss", String(format: "%.3f", max(0, start)),
            "-t", String(format: "%.3f", duration),
            "-i", url.path(percentEncoded: false),
            "-vn", "-ac", "1", "-ar", "16000", "-sample_fmt", "s16",
            destination.path(percentEncoded: false)
        ]
        return await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = ffmpegURL
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.terminationHandler = { p in
                let ok = p.terminationStatus == 0 && FileManager.default.fileExists(atPath: destination.path)
                continuation.resume(returning: ok)
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(returning: false)
            }
        }
    }

    // MARK: - STT 호출 (ManagedWhisperClient 우선, WhisperKit XPC 폴백)

    private func transcribeWAV(
        url: URL,
        language: String?,
        managedAPIKey: String?,
        whisperModelID: String,
        modelsURL: URL
    ) async throws -> (cues: [TranscriptCue], language: String?) {
        if let apiKey = managedAPIKey {
            let client = ManagedWhisperClient(apiKey: apiKey)
            let wavData = try Data(contentsOf: url)
            let out = try await client.transcribe(audioData: wavData, filename: url.lastPathComponent, language: language)
            return (out.cues, out.language)
        }

        // 폴백: 내장 XPC WhisperKit
        let req = DirectSTTRequest(
            audioURL: url,
            language: language,
            modelID: whisperModelID,
            modelsURL: modelsURL
        )
        let payload = try WireCodec.encode(req)
        let connection = NSXPCConnection(serviceName: "com.vvv.VideoLingo.AIService")
        connection.remoteObjectInterface = NSXPCInterface(with: VideoLingoAIServiceProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        let resp: DirectSTTResponse = try await withCheckedThrowingContinuation { continuation in
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ @Sendable error in
                continuation.resume(throwing: error)
            }) as? VideoLingoAIServiceProtocol else {
                continuation.resume(throwing: VideoLingoError.modelUnavailable("내장 STT 서비스에 연결할 수 없습니다."))
                return
            }
            proxy.transcribeDirect(payload) { data, errStr in
                if let errStr {
                    continuation.resume(throwing: VideoLingoError.modelUnavailable(errStr))
                    return
                }
                guard let data else {
                    continuation.resume(throwing: VideoLingoError.modelUnavailable("STT 서비스 응답이 비어 있습니다."))
                    return
                }
                do {
                    let decoded = try WireCodec.decode(DirectSTTResponse.self, from: data)
                    continuation.resume(returning: decoded)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        let cues = resp.segments.map { TranscriptCue(startTime: $0.start, endTime: $0.end, text: $0.text, words: $0.words) }
        return (cues, resp.language)
    }

    // MARK: - LLM 배치 번역

    func batchTranslateCues(
        _ cues: [EditableSubtitleCue],
        targetLanguage: String,
        llm: ResolvedAIEditLLM,
        note: String = "",
        onBatchProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> [EditableSubtitleCue] {
        struct BatchPayload: Decodable {
            struct Item: Decodable { let i: Int; let t: String }
            let translations: [Item]
        }

        let batchSize = 25
        let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 2)
        let system = """
        You are a professional subtitle translator.
        Translate every numbered subtitle line naturally and concisely into \(targetLanguage).
        Keep each line crisp for on-screen reading. Do not merge or skip indices.
        Return ONLY valid raw JSON (no markdown fences, no commentary):
        {"translations":[{"i":0,"t":"..."}]}
        """ + (note.isEmpty ? "" : "\n" + note)

        let batches = stride(from: 0, to: cues.count, by: batchSize).map { Array(cues[$0..<min(cues.count, $0 + batchSize)]) }
        let parts = try await EditLLMPool.shared.map(batches, client: client, onProgress: { done, total in
            onBatchProgress(Double(done) / Double(total))
        }) { slice, client, remote in
            let userPrompt = slice.enumerated()
                .map { "\($0.offset): \($0.element.text)" }
                .joined(separator: "\n")

            let fitted = try await llm.fittedPrompt(system: system, user: userPrompt)
            let raw = try await client.complete(
                instructions: system,
                prompt: fitted,
                maximumTokens: min(llm.maxOutputTokens, 2048)
            )

            let cleaned = Self.extractJSONObject(from: raw)
            var map: [Int: String] = [:]
            if let data = cleaned.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(BatchPayload.self, from: data) {
                for item in decoded.translations {
                    let trimmed = item.t.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { map[item.i] = trimmed }
                }
            }
            // 다른 컴퓨터가 빠뜨린 줄이 있으면 이 Mac이 그 묶음을 다시 합니다.
            if remote, !slice.indices.allSatisfy({ map[$0] != nil }) { throw EditLLMPool.BadAnswer() }

            return slice.enumerated().map { offset, cue in
                EditableSubtitleCue(startTime: cue.startTime, endTime: cue.endTime, text: map[offset] ?? cue.text, speaker: cue.speaker)
            }
        }
        return try parts.flatMap { try $0.get() }
    }

    private nonisolated static func extractJSONObject(from raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close {
            text = String(text[open...close])
        }
        return text
    }
}
