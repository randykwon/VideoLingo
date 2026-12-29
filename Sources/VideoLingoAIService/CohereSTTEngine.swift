import Foundation
import MLX
import VideoLingoCore
import WhisperKit

/// Cohere Transcribe 2로 받아씁니다. 글과 낱말 시각은 Cohere가, 화자 구분은 Whisper와 같은 SpeakerKit이 맡습니다.
actor CohereSTTEngine {
    static let shared = CohereSTTEngine()

    private var model: CohereTranscribe2Model?
    private var loadedFolder: URL?
    private var loading: Task<Void, Error>?

    func releaseIdleModels() {
        model = nil
        loadedFolder = nil
    }

    func transcribe(audioURL: URL, language: String?, modelsURL: URL, labelsSpeakers: Bool = true,
                    onPartialText: @escaping @Sendable (String) -> Void) async throws -> WhisperSTTEngine.Output {
        guard let code = CohereSTTModel.language(language) else {
            throw VideoLingoError.modelUnavailable("Cohere 음성 인식은 이 언어(\(language ?? ""))를 지원하지 않습니다. 음성 인식 엔진을 WhisperKit으로 바꿔 주세요.")
        }
        let folder = CohereSTTModel.folder(models: modelsURL).resolvingSymlinksInPath()
        guard CohereSTTModel.isInstalled(at: folder) else {
            throw VideoLingoError.modelUnavailable("Cohere 음성 인식 모델이 없습니다. 모델 관리에서 먼저 받아 주세요. 외장 드라이브에 두었다면 연결돼 있는지 확인해 주세요.")
        }
        let samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: audioURL.path)
        // 말이 없는 소리에서도 글을 지어낼 수 있어, 소리가 전혀 없으면 묻지 않습니다.
        guard samples.contains(where: { abs($0) > 0.003 }) else { return Self.silence }
        // 여러 작업이 함께 시작해도 2.6GB 모델은 한 번만 엽니다.
        while model == nil || loadedFolder != folder {
            if let loading {
                try await loading.value
                continue
            }
            let task = Task { try await load(folder) }
            loading = task
            defer { loading = nil }
            try await task.value
        }
        guard let model else { throw VideoLingoError.modelUnavailable("Cohere 음성 인식 모델을 열지 못했습니다.") }

        let audio = MLXArray(samples)
        let parameters = STTGenerateParameters(maxTokens: 1024, language: code)
        var partial = ""
        func run(words: Bool) throws -> STTOutput {
            partial = ""
            return try model.transcribe(audio, parameters: parameters, options: .init(wordTimestamps: words)) { piece in
                partial += piece
                onPartialText(partial)
            }
        }
        var notes: [String] = ["Cohere Transcribe 2"]
        let output: STTOutput
        do {
            output = try run(words: true)
        } catch let error as STTError {
            // 낱말 시각을 맞추지 못해도 글은 버리지 않습니다.
            guard case .invalidInput = error else { throw error }
            output = try run(words: false)
            notes.append("낱말 시각 없음")
        }
        try Task.checkCancellation()

        let segments = output.segments.flatMap { part -> [TranscriptionSegment] in
            let words = (part["words"] as? [[String: Any]] ?? []).compactMap { word -> SpokenWord? in
                guard let text = word["word"] as? String, let start = word["start"] as? Double, let end = word["end"] as? Double else { return nil }
                return SpokenWord(text, start, end)
            }
            guard !words.isEmpty else {
                guard let text = part["text"] as? String, !text.isEmpty, let start = part["start"] as? Double, let end = part["end"] as? Double else { return [] }
                return [TranscriptionSegment(start: Float(start), end: Float(end), text: " " + text)]
            }
            let spaced = !["ja", "zh"].contains(code) && !CohereTranscribe2Model.usesNoSpaces(part["text"] as? String ?? "")
            return CohereSTTModel.sentences(words).map { group in
                TranscriptionSegment(
                    start: Float(group[0].start), end: Float(group[group.count - 1].end),
                    text: group.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: spaced ? " " : ""),
                    words: group.map {
                        WordTiming(word: (spaced ? " " : "") + $0.text.trimmingCharacters(in: .whitespaces), tokens: [], start: Float($0.start), end: Float($0.end), probability: 1)
                    })
            }
        }
        guard !segments.isEmpty else { return Self.silence }
        let detected = code == "auto" ? VideoLingoLanguageCatalog.detectLanguage(for: output.text)?.whisperCode : code
        return try await WhisperSTTEngine.shared.output(segments, language: detected, audioURL: audioURL, modelsURL: modelsURL, notes: notes, labelsSpeakers: labelsSpeakers)
    }

    private func load(_ folder: URL) async throws {
        model = nil
        MLXMemoryGuard.applyConservativeLimits()
        model = try await CohereTranscribe2Model.fromModelDirectory(folder)
        loadedFolder = folder
    }

    private static let silence = WhisperSTTEngine.Output(
        text: "", language: nil, confidence: nil, cues: [], retryCount: 0,
        qualityNotes: [TranscriptCoverage.verifiedSilenceNote, TranscriptCoverage.promptFreeVerificationNote])
}
