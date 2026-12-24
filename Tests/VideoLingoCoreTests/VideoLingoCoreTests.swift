import Foundation
import Testing
@testable import VideoLingoCore

@Test func subtitleExportUsesTranslationAndTimestamps() {
    let jobID = UUID()
    let segment = TranscriptSegment(jobID: jobID, chunkIndex: 0, startTime: 1.25, endTime: 3.5, text: "Hello")
    let translation = TranslationSegment(transcriptID: segment.id, jobID: jobID, targetLanguage: "ko", text: "안녕하세요")
    let result = SubtitleExporter.srt(transcript: [segment], translations: [segment.id: translation])
    #expect(result.contains("00:00:01,250 --> 00:00:03,500"))
    #expect(result.contains("안녕하세요"))
}

@Test func timedTranscriptCuesPersistInDatabase() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try JobStore(url: directory.appending(path: "timed-cues.sqlite"))
    let jobID = UUID()
    try store.createJob(id: jobID, mediaURL: directory.appending(path: "timed.mp4"), options: ProcessingOptions())
    let cue = TranscriptCue(startTime: 2.1, endTime: 3.8, text: "[화자 1] 안녕하세요")
    let segment = TranscriptSegment(
        jobID: jobID,
        chunkIndex: 0,
        startTime: cue.startTime,
        endTime: cue.endTime,
        text: cue.text,
        cues: [cue]
    )
    try store.saveTranscript(segment, snapshot: JobSnapshot(id: jobID))

    #expect(try store.transcript(jobID: jobID).first?.cues?.first == cue)
    let srt = SubtitleExporter.srt(transcript: [segment])
    #expect(srt.contains("00:00:02,100 --> 00:00:03,800"))
}

@Test func speakerLabelsAreRewrittenInTranscriptCuesAndTranslations() {
    let jobID = UUID()
    let transcript = TranscriptSegment(
        jobID: jobID,
        chunkIndex: 0,
        startTime: 0,
        endTime: 4,
        text: "[화자 1] 안녕하세요\n[화자 2] 반갑습니다",
        cues: [TranscriptCue(startTime: 0, endTime: 2, text: "[화자 1] 안녕하세요")]
    )
    let translation = TranslationSegment(
        transcriptID: transcript.id,
        jobID: jobID,
        targetLanguage: "en",
        text: "[화자 1] Hello\n[화자 2] Nice to meet you"
    )
    let mapping = ["화자 1": "김민수", "화자 2": "진행자 (추정)"]
    let rewrittenTranscript = SpeakerLabelRewriter.rewrite(transcript, using: mapping)
    let rewrittenTranslation = SpeakerLabelRewriter.rewrite(translation, using: mapping)

    #expect(SpeakerLabelRewriter.labels(in: [transcript]) == ["화자 1", "화자 2"])
    #expect(rewrittenTranscript.text.contains("[김민수]"))
    #expect(rewrittenTranscript.cues?.first?.text == "[김민수] 안녕하세요")
    #expect(rewrittenTranslation.text.contains("[진행자]"))
    #expect(!rewrittenTranslation.text.contains("추정"))
}

@Test func inferenceMarkersAreRemovedFromStoredSpeakerLabels() {
    let text = "[진행자 (추정)] 안녕하세요\n[Host (inferred)] Welcome\n[질문자 추정] 질문입니다"
    let cleaned = SpeakerLabelRewriter.removingInferenceMarkers(from: text)
    #expect(cleaned == "[진행자] 안녕하세요\n[Host] Welcome\n[질문자] 질문입니다")
    #expect(SpeakerLabelRewriter.sanitizedSpeakerName("참여자 [추정]") == "참여자")
}

@Test func serviceStatusRoundTripsAcrossXPCCodec() throws {
    let original = AIServiceStatus(
        processIdentifier: 1234,
        startedAt: Date(timeIntervalSince1970: 1_700_000_000),
        activeJobCount: 2,
        version: "1.0"
    )
    let decoded = try WireCodec.decode(AIServiceStatus.self, from: WireCodec.encode(original))
    #expect(decoded == original)
}

@Test func manualDemosaicRegionsRoundTripAcrossXPCCodec() throws {
    let original = DemosaicOptions(
        model: .classical,
        regionMode: .manual,
        fidelity: 0.82,
        temporalStabilization: true,
        watermarkSynthetic: true,
        manualRegions: [
            DemosaicRegion(x: 0.1, y: 0.2, width: 0.3, height: 0.4),
            DemosaicRegion(x: 0.65, y: 0.7, width: 0.2, height: 0.15)
        ]
    )

    let decoded = try WireCodec.decode(DemosaicOptions.self, from: WireCodec.encode(original))
    #expect(decoded == original)
}

@Test func embeddedAPIResponseUsesSTTLMMServerFieldNames() throws {
    let response = DirectSTTResponse(
        language: "ko",
        segments: [DirectSTTSegment(start: 0, end: 1.25, text: "안녕하세요", avgLogprob: -0.2)],
        duration: 1.25,
        processingSeconds: 0.75
    )
    let data = try WireCodec.encode(response)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let segments = try #require(json["segments"] as? [[String: Any]])

    #expect(json["processing_seconds"] as? Double == 0.75)
    #expect(json["processingSeconds"] == nil)
    #expect(segments.first?["avg_logprob"] as? Double == -0.2)
    #expect(segments.first?["avgLogprob"] == nil)

    let decoded = try WireCodec.decode(DirectSTTResponse.self, from: data)
    #expect(decoded.language == "ko")
    #expect(decoded.segments.first?.text == "안녕하세요")
}

@Test func liveSTTAndTranslationRoundTripAcrossXPCCodec() throws {
    let original = JobSnapshot(
        id: UUID(),
        status: .translating,
        liveTranscriptText: "This is being recognized",
        liveTranslationText: "실시간으로 번역 중",
        message: "실시간 생성 중"
    )
    let decoded = try WireCodec.decode(JobSnapshot.self, from: WireCodec.encode(original))
    #expect(decoded.liveTranscriptText == original.liveTranscriptText)
    #expect(decoded.liveTranslationText == original.liveTranslationText)
}

@Test func qualityOptionsAndGlossaryRoundTripAcrossXPCCodec() throws {
    let original = ProcessingOptions(
        sourceLanguage: "en",
        targetLanguages: ["ko", "ja"],
        sttModel: "large-v3-turbo",
        translationModel: "mlx-community/Qwen3-4B-4bit",
        qualityMode: .maximum,
        glossary: [
            GlossaryEntry(source: "Codex", target: "코덱스"),
            GlossaryEntry(source: "agent", target: "에이전트")
        ],
        continuousImprovement: true,
        maximumRefinementPasses: 4
    )
    let decoded = try WireCodec.decode(ProcessingOptions.self, from: WireCodec.encode(original))
    #expect(decoded.sourceLanguage == "en")
    #expect(decoded.qualityMode == ProcessingQualityMode.maximum)
    #expect(decoded.glossary == original.glossary)
    #expect(decoded.continuousImprovement == true)
    #expect(decoded.maximumRefinementPasses == 4)
}

@Test func processingOptionsUseOneMinuteChunksByDefault() {
    #expect(ProcessingOptions.defaultChunkDuration == 60)
    #expect(ProcessingOptions().chunkDuration == 60)
}

@Test func continuousRefinementCheckpointPersistsForRestart() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try JobStore(url: directory.appending(path: "refinement.sqlite"))
    let jobID = UUID()
    try store.createJob(id: jobID, mediaURL: directory.appending(path: "movie.mp4"), options: ProcessingOptions())
    let checkpoint = JobSnapshot(
        id: jobID,
        status: .refining,
        progress: 1,
        sttProgress: 1,
        translationProgress: 1,
        message: "백그라운드 품질 개선 중",
        refinementPass: 2,
        refinementProgress: 0.45,
        refinementRevision: 7,
        refinementImprovements: 5
    )
    try store.save(snapshot: checkpoint)

    let reopened = try JobStore(url: directory.appending(path: "refinement.sqlite"))
    let restored = try #require(try reopened.snapshot(jobID: jobID))
    #expect(restored.status == .refining)
    #expect(restored.progress == 1)
    #expect(restored.refinementPass == 2)
    #expect(restored.refinementProgress == 0.45)
    #expect(restored.refinementRevision == 7)
    #expect(restored.refinementImprovements == 5)
}

@Test func qualityMetadataPersistsAndIndividualResultsCanBeRegenerated() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try JobStore(url: directory.appending(path: "quality.sqlite"))
    let jobID = UUID()
    try store.createJob(id: jobID, mediaURL: directory.appending(path: "quality.mp4"), options: ProcessingOptions())
    let transcript = TranscriptSegment(
        jobID: jobID,
        chunkIndex: 3,
        startTime: 30,
        endTime: 40,
        text: "A number is 42.",
        qualityStatus: .reviewed,
        retryCount: 1,
        qualityNotes: ["낮은 신뢰도로 재시도"]
    )
    try store.saveTranscript(transcript, snapshot: JobSnapshot(id: jobID))
    let translation = TranslationSegment(
        transcriptID: transcript.id,
        jobID: jobID,
        targetLanguage: "ko",
        modelID: "test-model",
        text: "숫자는 42입니다.",
        qualityStatus: .warning,
        qualityNotes: ["용어집 항목 확인 필요"]
    )
    try store.saveTranslation(translation, snapshot: JobSnapshot(id: jobID))

    let storedTranscript = try #require(store.transcript(jobID: jobID).first)
    let storedTranslation = try #require(store.translations(jobID: jobID, language: "ko", modelID: "test-model")[transcript.id])
    #expect(storedTranscript.qualityStatus == .reviewed)
    #expect(storedTranscript.retryCount == 1)
    #expect(storedTranscript.qualityNotes == ["낮은 신뢰도로 재시도"])
    #expect(storedTranslation.qualityStatus == .warning)
    #expect(storedTranslation.qualityNotes == ["용어집 항목 확인 필요"])

    try store.deleteTranslation(transcriptID: transcript.id, language: "ko", modelID: "test-model")
    #expect(try store.translations(jobID: jobID, language: "ko", modelID: "test-model").isEmpty)
    try store.deleteTranscript(jobID: jobID, chunkIndex: 3)
    #expect(try store.transcript(jobID: jobID).isEmpty)
}

@Test func modelManagementRecordRoundTripsAcrossXPCCodec() throws {
    let record = ManagedModelRecord(
        kind: .stt,
        modelID: "small",
        state: .downloading,
        progress: 0.42,
        sizeInBytes: 123
    )
    let snapshot = ModelManagerSnapshot(models: [record])
    let decoded = try WireCodec.decode(ModelManagerSnapshot.self, from: WireCodec.encode(snapshot))
    #expect(decoded.models.first?.modelID == "small")
    #expect(decoded.models.first?.progress == 0.42)
}

@Test func databaseMaintenanceReportsAndDeletesAllRecords() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try JobStore(url: directory.appending(path: "maintenance.sqlite"))
    let jobID = UUID()
    try store.createJob(id: jobID, mediaURL: URL(filePath: "/tmp/settings.mp4"), options: ProcessingOptions())
    let transcript = TranscriptSegment(jobID: jobID, chunkIndex: 0, startTime: 0, endTime: 10, text: "text")
    try store.saveTranscript(transcript, snapshot: JobSnapshot(id: jobID))
    #expect(try store.statistics().jobCount == 1)
    #expect(try store.statistics().transcriptCount == 1)
    try store.deleteAllJobs()
    #expect(try store.statistics().jobCount == 0)
    #expect(try store.statistics().transcriptCount == 0)
}

@Test func translationRecordsTrackTheSelectedModel() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try JobStore(url: directory.appending(path: "translation-model.sqlite"))
    let jobID = UUID()
    try store.createJob(id: jobID, mediaURL: URL(filePath: "/tmp/model.mp4"), options: ProcessingOptions())
    let transcript = TranscriptSegment(jobID: jobID, chunkIndex: 0, startTime: 0, endTime: 10, text: "Hello")
    try store.saveTranscript(transcript, snapshot: JobSnapshot(id: jobID))

    let mlxModel = "mlx-community/Qwen3-0.6B-4bit"
    let translation = TranslationSegment(
        transcriptID: transcript.id,
        jobID: jobID,
        targetLanguage: "ko",
        modelID: mlxModel,
        text: "안녕하세요"
    )
    try store.saveTranslation(translation, snapshot: JobSnapshot(id: jobID))

    #expect(try store.translations(jobID: jobID, language: "ko", modelID: mlxModel)[transcript.id]?.text == "안녕하세요")
    #expect(try store.translations(jobID: jobID, language: "ko", modelID: "apple-foundation-models").isEmpty)
    try store.deleteTranslations(jobID: jobID, language: "ko", modelID: mlxModel)
    #expect(try store.translations(jobID: jobID, language: "ko", modelID: mlxModel).isEmpty)
    try store.deleteJob(jobID: jobID)
    #expect(try store.snapshot(jobID: jobID) == nil)
    #expect(try store.transcript(jobID: jobID).isEmpty)
}

@Test func mostRecentJobCanBeFoundByMediaURL() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try JobStore(url: directory.appending(path: "recent-job.sqlite"))
    let mediaURL = directory.appending(path: "movie.mp4")
    let olderJobID = UUID()
    let newerJobID = UUID()
    try store.createJob(id: olderJobID, mediaURL: mediaURL, options: ProcessingOptions())
    try store.save(snapshot: JobSnapshot(id: olderJobID, updatedAt: Date(timeIntervalSince1970: 1)))
    try store.createJob(id: newerJobID, mediaURL: mediaURL, options: ProcessingOptions(sttModel: "small"))
    try store.save(snapshot: JobSnapshot(id: newerJobID, updatedAt: Date(timeIntervalSince1970: 2)))

    #expect(try store.mostRecentJobID(for: mediaURL) == newerJobID)
}

@Test func sidecarFilesPersistBesideMediaAndRestoreResults() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let mediaURL = directory.appending(path: "sample.mp4")
    let jobID = UUID()
    let store = try MediaSidecarStore(mediaURL: mediaURL, jobID: jobID, sttModel: "small", sourceLanguage: "en")
    let transcript = TranscriptSegment(jobID: jobID, chunkIndex: 0, startTime: 1, endTime: 4, text: "Hello")
    let translation = TranslationSegment(
        transcriptID: transcript.id,
        jobID: jobID,
        targetLanguage: "ko",
        modelID: "mlx-community/Qwen3-0.6B-4bit",
        text: "안녕하세요"
    )

    try store.saveTranscripts([transcript])
    try store.saveTranslations(
        [translation],
        language: "ko",
        modelID: translation.modelID,
        transcripts: [transcript]
    )

    #expect(try store.loadTranscripts().first?.text == "Hello")
    #expect(try store.loadTranslations(language: "ko", modelID: translation.modelID).first?.text == "안녕하세요")
    let discovered = try MediaSidecarStore.discoverResults(
        for: mediaURL,
        preferredLanguage: "ko",
        preferredTranslationModel: translation.modelID
    )
    #expect(discovered?.jobID == jobID)
    #expect(discovered?.transcripts.first?.text == "Hello")
    #expect(discovered?.translations.first?.text == "안녕하세요")
    let files = try FileManager.default.contentsOfDirectory(at: store.directoryURL, includingPropertiesForKeys: nil)
    #expect(files.contains { $0.pathExtension == "json" })
    #expect(files.contains { $0.pathExtension == "txt" })
    #expect(files.contains { $0.pathExtension == "srt" })
    #expect(store.directoryURL.deletingLastPathComponent() == mediaURL.deletingLastPathComponent())

    try store.deleteTranslationResults(language: "ko", modelID: translation.modelID)
    #expect(try store.loadTranslations(language: "ko", modelID: translation.modelID).isEmpty)
    try MediaSidecarStore.deleteAllGeneratedResults(for: mediaURL)
    #expect(try MediaSidecarStore.discoverResults(
        for: mediaURL,
        preferredLanguage: "ko",
        preferredTranslationModel: translation.modelID
    ) == nil)

    let movedJobID = UUID()
    let reopened = try MediaSidecarStore(mediaURL: mediaURL, jobID: movedJobID, sttModel: "small", sourceLanguage: "en")
    #expect(try reopened.loadTranscripts().isEmpty)
    #expect(try reopened.loadTranslations(language: "ko", modelID: translation.modelID).isEmpty)
}

@Test func whisperSpecialTokensAreRemovedBeforePersistenceAndTranslation() {
    let raw = "<|startoftranscript|><|ja|><|transcribe|><|0.00|>こんにちは<|2.00|> 世界<|endoftext|>"
    #expect(TranscriptTextSanitizer.cleanWhisperText(raw) == "こんにちは 世界")
}

@Test func mediaLibrarySummaryFindsTranscriptAndAllTranslationLanguages() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let mediaURL = directory.appending(path: "library-sample.mp4")
    try Data().write(to: mediaURL)
    let jobID = UUID()
    let store = try MediaSidecarStore(mediaURL: mediaURL, jobID: jobID, sttModel: "small", sourceLanguage: "en")
    let transcript = TranscriptSegment(jobID: jobID, chunkIndex: 0, startTime: 0, endTime: 2, text: "Hello")
    try store.saveTranscripts([transcript])
    for language in ["ko", "ja"] {
        let translation = TranslationSegment(transcriptID: transcript.id, jobID: jobID, targetLanguage: language, modelID: "test-model", text: language)
        try store.saveTranslations([translation], language: language, modelID: "test-model", transcripts: [transcript])
    }

    let summary = MediaSidecarStore.resultSummary(for: mediaURL)
    #expect(summary.hasTranscript)
    #expect(summary.transcriptSegmentCount == 1)
    #expect(summary.translationLanguages == ["ja", "ko"])
    #expect(summary.translationFileCount == 2)
    #expect(summary.newestUpdate != nil)
}

@Test func storePersistsChunkAtomicallyForResume() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try JobStore(url: directory.appending(path: "test.sqlite"))
    let jobID = UUID()
    let options = ProcessingOptions(targetLanguages: ["ko"])
    try store.createJob(id: jobID, mediaURL: URL(filePath: "/tmp/sample.mp4"), options: options)
    let segment = TranscriptSegment(jobID: jobID, chunkIndex: 2, startTime: 60, endTime: 90, text: "Test")
    let translation = TranslationSegment(transcriptID: segment.id, jobID: jobID, targetLanguage: "ko", text: "시험")
    let snapshot = JobSnapshot(id: jobID, status: .translating, progress: 0.5, currentChunk: 3, totalChunks: 6, message: "saved")
    try store.saveChunk(transcript: segment, translations: [translation], snapshot: snapshot)
    #expect(try store.completedChunkIndices(jobID: jobID) == [2])
    #expect(try store.transcript(jobID: jobID).first?.text == "Test")
    #expect(try store.translations(jobID: jobID, language: "ko")[segment.id]?.text == "시험")
}

@Test func retryQualityComparisonNeverReplacesUsefulTranscriptWithEmptyCandidate() {
    let jobID = UUID()
    let existing = TranscriptSegment(
        jobID: jobID,
        chunkIndex: 1,
        startTime: 30,
        endTime: 60,
        text: "기존 전사",
        confidence: 0.4,
        qualityStatus: .reviewed
    )
    let emptyCandidate = TranscriptSegment(
        id: existing.id,
        jobID: jobID,
        chunkIndex: 1,
        startTime: 30,
        endTime: 60,
        text: "",
        confidence: nil,
        qualityStatus: .warning
    )
    #expect(!SegmentQualityComparator.prefersCandidate(emptyCandidate, over: existing))
}

@Test func retryQualityComparisonAcceptsMeaningfullyBetterTranscript() {
    let jobID = UUID()
    let existing = TranscriptSegment(
        jobID: jobID,
        chunkIndex: 2,
        startTime: 60,
        endTime: 90,
        text: "기존 전사",
        confidence: 0.41,
        qualityStatus: .reviewed
    )
    let candidate = TranscriptSegment(
        id: existing.id,
        jobID: jobID,
        chunkIndex: 2,
        startTime: 60,
        endTime: 90,
        text: "개선된 전사",
        confidence: 0.62,
        qualityStatus: .good
    )
    #expect(SegmentQualityComparator.prefersCandidate(candidate, over: existing))
}

@Test func transcriptCoverageRejectsLegacyEmptyCheckpointButAcceptsVerifiedSilence() {
    let jobID = UUID()
    let spoken = TranscriptSegment(jobID: jobID, chunkIndex: 0, startTime: 0, endTime: 30, text: "대사")
    let legacyEmpty = TranscriptSegment(jobID: jobID, chunkIndex: 1, startTime: 30, endTime: 60, text: "")
    let verifiedSilence = TranscriptSegment(
        jobID: jobID,
        chunkIndex: 2,
        startTime: 60,
        endTime: 90,
        text: "",
        qualityNotes: [
            TranscriptCoverage.verifiedSilenceNote,
            TranscriptCoverage.promptFreeVerificationNote
        ]
    )
    let legacyPromptedSilence = TranscriptSegment(
        jobID: jobID,
        chunkIndex: 3,
        startTime: 90,
        endTime: 120,
        text: "",
        qualityNotes: [TranscriptCoverage.verifiedSilenceNote]
    )

    #expect(TranscriptCoverage.missingChunkIndices(
        transcripts: [spoken, legacyEmpty, verifiedSilence, legacyPromptedSilence],
        totalChunks: 4
    ) == [1, 3])
    #expect(TranscriptCoverage.completedChunkCount(
        transcripts: [spoken, legacyEmpty, verifiedSilence, legacyPromptedSilence],
        totalChunks: 4
    ) == 2)
}

@Test func emptyVADResultAlwaysRequiresNonVADVerification() {
    #expect(TranscriptCoverage.requiresNonVADVerification(vadText: ""))
    #expect(TranscriptCoverage.requiresNonVADVerification(vadText: " \n\t"))
    #expect(!TranscriptCoverage.requiresNonVADVerification(vadText: "대사 있음"))
}

@Test func storeRestoresProcessingOptionsForServerRestart() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try JobStore(url: directory.appending(path: "restart.sqlite"))
    let jobID = UUID()
    let options = ProcessingOptions(
        sourceLanguage: "ja",
        targetLanguages: ["ko", "en"],
        chunkDuration: 30,
        sttModel: "large-v3-v20240930_626MB",
        translationModel: "mlx-community/Qwen3-4B-4bit",
        qualityMode: .maximum,
        continuousImprovement: true,
        maximumRefinementPasses: 4
    )
    try store.createJob(id: jobID, mediaURL: URL(filePath: "/tmp/restart.mp4"), options: options)

    let restored = try #require(try store.processingOptions(jobID: jobID))
    #expect(restored == options)
    #expect(restored.chunkDuration == 30)
}

@Test func storeRetriesConcurrentReadersAndWriters() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appending(path: "concurrent.sqlite")
    let jobID = UUID()
    let initialStore = try JobStore(url: databaseURL)
    try initialStore.createJob(
        id: jobID,
        mediaURL: URL(filePath: "/tmp/concurrent.mp4"),
        options: ProcessingOptions()
    )

    try await withThrowingTaskGroup(of: Void.self) { group in
        for worker in 0..<8 {
            group.addTask {
                let store = try JobStore(url: databaseURL)
                for iteration in 0..<12 {
                    let snapshot = JobSnapshot(
                        id: jobID,
                        status: .transcribing,
                        progress: Double(iteration) / 12,
                        currentChunk: iteration,
                        totalChunks: 12,
                        message: "worker-\(worker)"
                    )
                    try store.save(snapshot: snapshot)
                    #expect(try store.snapshot(jobID: jobID) != nil)
                }
            }
        }
        try await group.waitForAll()
    }
}

@Test func storePersistsSTTBeforeTranslationAndResumesEachStage() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let databaseURL = directory.appending(path: "resume.sqlite")
    let jobID = UUID()

    do {
        let store = try JobStore(url: databaseURL)
        try store.createJob(
            id: jobID,
            mediaURL: URL(filePath: "/tmp/resume.mp4"),
            options: ProcessingOptions(targetLanguages: ["ko"])
        )
        let transcript = TranscriptSegment(
            jobID: jobID,
            chunkIndex: 0,
            startTime: 0,
            endTime: 15,
            text: "Persist before translation"
        )
        let sttSnapshot = JobSnapshot(
            id: jobID,
            status: .transcribing,
            progress: 0.25,
            currentChunk: 0,
            totalChunks: 2,
            sttProgress: 0.5,
            translationProgress: 0,
            lastTranscriptText: transcript.text,
            message: "STT saved"
        )
        try store.saveTranscript(transcript, snapshot: sttSnapshot)
    }

    let resumedStore = try JobStore(url: databaseURL)
    let storedTranscripts = try resumedStore.transcript(jobID: jobID)
    let storedSnapshot = try resumedStore.snapshot(jobID: jobID)
    let resumedTranscript = try #require(storedTranscripts.first)
    let resumedSnapshot = try #require(storedSnapshot)
    #expect(resumedSnapshot.sttProgress == 0.5)
    #expect(resumedSnapshot.translationProgress == 0)
    #expect(resumedSnapshot.lastTranscriptText == "Persist before translation")
    #expect(try resumedStore.translations(jobID: jobID, language: "ko").isEmpty)

    let translation = TranslationSegment(
        transcriptID: resumedTranscript.id,
        jobID: jobID,
        targetLanguage: "ko",
        text: "번역 전에 저장"
    )
    var translatedSnapshot = resumedSnapshot
    translatedSnapshot.status = .translating
    translatedSnapshot.progress = 0.5
    translatedSnapshot.translationProgress = 0.5
    translatedSnapshot.lastTranslationText = translation.text
    try resumedStore.saveTranslation(translation, snapshot: translatedSnapshot)

    let verifiedStore = try JobStore(url: databaseURL)
    #expect(try verifiedStore.translations(jobID: jobID, language: "ko")[resumedTranscript.id]?.text == "번역 전에 저장")
    #expect(try verifiedStore.snapshot(jobID: jobID)?.translationProgress == 0.5)
    #expect(try verifiedStore.snapshot(jobID: jobID)?.lastTranslationText == "번역 전에 저장")
}

@Test func sidecarFallsBackToManagedFolderWhenMediaFolderIsReadOnly() throws {
    // 원본 영상 폴더에 쓸 수 없을 때도 결과가 저장되고, 나중에 다시 찾아낼 수 있어야 합니다.
    let fileManager = FileManager.default
    let readOnlyDirectory = fileManager.temporaryDirectory.appending(path: "vl-readonly-\(UUID().uuidString)")
    try fileManager.createDirectory(at: readOnlyDirectory, withIntermediateDirectories: true)
    let mediaURL = readOnlyDirectory.appending(path: "sample-\(UUID().uuidString.prefix(8)).mp4")
    try Data().write(to: mediaURL)
    try fileManager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnlyDirectory.path)
    defer {
        try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDirectory.path)
        try? fileManager.removeItem(at: readOnlyDirectory)
        try? MediaSidecarStore.deleteAllGeneratedResults(for: mediaURL)
    }

    let jobID = UUID()
    let sidecar = try MediaSidecarStore(mediaURL: mediaURL, jobID: jobID, sttModel: "tiny", sourceLanguage: "en")
    #expect(sidecar.usesManagedFallback)
    #expect(!sidecar.directoryURL.path.hasPrefix(readOnlyDirectory.path))

    let segment = TranscriptSegment(jobID: jobID, chunkIndex: 0, startTime: 0, endTime: 1, text: "Hello")
    try sidecar.saveTranscripts([segment])

    // 저장한 결과를 원본 경로만 알고도 다시 찾을 수 있어야 합니다.
    let discovered = try MediaSidecarStore.discoverResults(
        for: mediaURL,
        preferredLanguage: "ko",
        preferredTranslationModel: "apple-foundation-models"
    )
    #expect(discovered?.transcripts.first?.text == "Hello")
    #expect(MediaSidecarStore.existingResultsDirectoryURL(for: mediaURL) != nil)
}

@Test func rerunningAJobClearsPreviousFailure() throws {
    // 재실행할 때 이전 실패 상태가 남아 있으면, 배치가 곧바로 옛 오류를 다시 보고합니다.
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try JobStore(url: directory.appending(path: "rerun.sqlite"))
    let jobID = UUID()
    let mediaURL = directory.appending(path: "clip.mp4")
    try store.createJob(id: jobID, mediaURL: mediaURL, options: ProcessingOptions())

    var failed = try #require(try store.snapshot(jobID: jobID))
    failed.status = .failed
    failed.error = "번역이 연속 8회 실패했습니다."
    failed.progress = 0.42
    failed.sttProgress = 1
    try store.save(snapshot: failed)
    #expect(try store.snapshot(jobID: jobID)?.status == .failed)

    // 같은 작업을 다시 시작하면 깨끗한 상태에서 출발해야 합니다.
    try store.createJob(id: jobID, mediaURL: mediaURL, options: ProcessingOptions())
    let restarted = try #require(try store.snapshot(jobID: jobID))
    #expect(restarted.status == .queued)
    #expect(restarted.error == nil)
    #expect(restarted.progress == 0)
    #expect(restarted.sttProgress == 0)
}

@Test func externalServerURLIsNormalizedForCommonLocalServers() throws {
    // 사용자가 어떤 형태로 주소를 넣어도 같은 채팅 엔드포인트를 가리켜야 합니다.
    let inputs = [
        "http://localhost:11434",
        "http://localhost:11434/",
        "http://localhost:11434/v1",
        "http://localhost:11434/v1/chat/completions",
        "localhost:11434"
    ]
    for input in inputs {
        let config = try #require(
            ExternalLLMClient.Configuration(endpoint: input, model: "qwen2.5:7b", apiKey: nil),
            "정규화 실패: \(input)"
        )
        #expect(config.endpoint.absoluteString == "http://localhost:11434/v1/chat/completions")
    }

    // 키를 비워 두면 인증 헤더를 붙이지 않도록 nil로 정리합니다.
    let noKey = try #require(ExternalLLMClient.Configuration(endpoint: "localhost:1234", model: "m", apiKey: "   "))
    #expect(noKey.apiKey == nil)

    // 주소나 모델 이름이 비면 설정 자체가 만들어지지 않아야 합니다.
    #expect(ExternalLLMClient.Configuration(endpoint: "", model: "m", apiKey: nil) == nil)
    #expect(ExternalLLMClient.Configuration(endpoint: "localhost:1234", model: "", apiKey: nil) == nil)
}

@Test func playbackSubtitleIndexMatchesLinearLookupAcrossSeeksAndGaps() {
    let job = UUID()
    let segments = [
        TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 10, endTime: 20, text: "overlap"),
        TranscriptSegment(jobID: job, chunkIndex: 1, startTime: 0, endTime: 30, text: "cues", cues: [
            TranscriptCue(startTime: 0, endTime: 2, text: "first"),
            TranscriptCue(startTime: 12, endTime: 14, text: "overlapping"),
            TranscriptCue(startTime: 25, endTime: 30, text: "last")
        ]),
        TranscriptSegment(jobID: job, chunkIndex: 2, startTime: 40, endTime: 45, text: "tail")
    ]
    let index = PlaybackSubtitleIndex(segments)
    let times = [-1.0, 0, 1, 2, 9, 10, 12, 14, 20, 25, 30, 40, 45, .infinity, .nan]
    for time in times.reversed() {
        let expected = segments.firstIndex { segment in
            let cues = segment.cues ?? []
            return cues.isEmpty
                ? time >= segment.startTime && time < segment.endTime
                : cues.contains { time >= $0.startTime && time < $0.endTime }
        }
        #expect(index.segmentIndex(at: time) == expected)
    }
    #expect(PlaybackSubtitleIndex([]).segmentIndex(at: 1) == nil)
}

@Test func playbackSubtitleIndexHandlesLongLibrariesAndInvalidIntervals() {
    let job = UUID()
    var segments = (0..<10_000).map { i in
        TranscriptSegment(jobID: job, chunkIndex: i, startTime: Double(i * 3), endTime: Double(i * 3 + 1), text: "cue")
    }
    segments.append(TranscriptSegment(jobID: job, chunkIndex: 10_000, startTime: .nan, endTime: .infinity, text: "invalid"))
    let index = PlaybackSubtitleIndex(segments)
    for i in stride(from: 9_999, through: 0, by: -7) {
        #expect(index.segmentIndex(at: Double(i * 3)) == i)
        #expect(index.segmentIndex(at: Double(i * 3 + 2)) == nil)
    }
}

@Test func playerFilenameFilterPreservesDistinctFilesAndPreferredCopy() {
    let urls = ["/a/video.mp4", "/b/VIDEO.mp4", "/c/video.mov", "/a/cafe.mp4", "/b/café.mp4", "/c/cafe\u{301}.mp4"].map { URL(filePath: $0) }
    #expect(MediaFilenameDeduplicator.representativeIndices(for: urls) == [0, 2, 3, 4])
    #expect(MediaFilenameDeduplicator.representativeIndices(for: urls, preferredURL: urls[1]) == [1, 2, 3, 4])
    #expect(MediaFilenameDeduplicator.representativeIndices(for: []) == [])
    #expect(MediaFilenameDeduplicator.representativeIndices(for: urls, preferredURL: URL(filePath: "/missing/video.mp4")) == [0, 2, 3, 4])
}

@Test func whisperSanitizerCollapsesRepetitionLoopsAndFiltersHallucinationsSafely() {
    #expect(TranscriptTextSanitizer.cleanWhisperText("네 네 네 네 네 네") == "네")
    #expect(TranscriptTextSanitizer.cleanWhisperText("はい。はい。はい。はい。はい。") == "はい。")
    #expect(TranscriptTextSanitizer.cleanWhisperText("안녕하세요 반갑습니다") == "안녕하세요 반갑습니다")

    // 순수 기호·음악 태그는 신뢰도와 무관하게 필터링
    #expect(TranscriptTextSanitizer.isLikelyHallucination("[음악]", noSpeechProb: 0.1, avgLogprob: -0.1))
    #expect(TranscriptTextSanitizer.isLikelyHallucination("♪ ... ♪", noSpeechProb: 0.1, avgLogprob: -0.1))

    // 알려진 Whisper 환각 문구는 무음 확률이 높거나 로그 확률이 낮을 때만 차단
    #expect(TranscriptTextSanitizer.isLikelyHallucination("시청해주셔서 감사합니다.", noSpeechProb: 0.45, avgLogprob: -0.5))
    #expect(TranscriptTextSanitizer.isLikelyHallucination("Thanks for watching!", noSpeechProb: 0.2, avgLogprob: -0.9))
    // 실제 높은 신뢰도의 끝인사는 보존
    #expect(!TranscriptTextSanitizer.isLikelyHallucination("시청해주셔서 감사합니다.", noSpeechProb: 0.05, avgLogprob: -0.15))
    #expect(!TranscriptTextSanitizer.isLikelyHallucination("오늘 회의를 시작하겠습니다.", noSpeechProb: 0.5, avgLogprob: -0.8))
}

@Test func chunkBoundaryAssignmentEliminatesOverlapDuplicatesWithoutGaps() {
    // 청크 0: [0, 60] (추출 [0, 62]), 청크 1: [60, 120] (추출 [58, 120], 마지막 청크)
    // 경계(59.0~60.6, 중심 59.8) 발화는 청크 0에만, (59.6~61.2, 중심 60.4) 발화는 청크 1에만 귀속되어야 함
    let chunk0Cues = TranscriptTextSanitizer.assignChunkCues(
        [
            TranscriptCue(startTime: 59.0, endTime: 60.6, text: "경계 앞 문장"),
            TranscriptCue(startTime: 59.6, endTime: 61.2, text: "경계 뒤 문장")
        ],
        extractionStart: 0,
        chunkStart: 0,
        chunkEnd: 60,
        isLastChunk: false
    )
    let chunk1Cues = TranscriptTextSanitizer.assignChunkCues(
        [
            TranscriptCue(startTime: 1.0, endTime: 2.6, text: "경계 앞 문장"),
            TranscriptCue(startTime: 1.6, endTime: 3.2, text: "경계 뒤 문장")
        ],
        extractionStart: 58,
        chunkStart: 60,
        chunkEnd: 120,
        isLastChunk: true
    )

    #expect(chunk0Cues.map(\.text) == ["경계 앞 문장"])
    #expect(chunk0Cues.first?.startTime == 59.0)
    #expect(chunk0Cues.first?.endTime == 60.0)
    #expect(chunk1Cues.map(\.text) == ["경계 뒤 문장"])
    #expect(chunk1Cues.first?.startTime == 60.0)
    #expect(chunk1Cues.first?.endTime == 61.2)
}

@Test func languageLockRequiresConfidentSpeechOrConsecutiveAgreement() {
    // 짧은 감탄사나 낮은 신뢰도 1회만으로는 언어를 고정하지 않음
    #expect(TranscriptTextSanitizer.shouldLockDetectedLanguage(
        candidate: "en",
        text: "[화자 1] OK",
        confidence: 0.7,
        recentDetections: []
    ) == nil)
    #expect(TranscriptTextSanitizer.shouldLockDetectedLanguage(
        candidate: "ja",
        text: "[화자 1] 今日はとても良い天気ですね。",
        confidence: 0.4,
        recentDetections: []
    ) == nil)

    // 충분한 길이 + 높은 신뢰도면 즉시 고정
    #expect(TranscriptTextSanitizer.shouldLockDetectedLanguage(
        candidate: "JA",
        text: "[화자 1] 今日はとても良い天気ですね。",
        confidence: 0.65,
        recentDetections: []
    ) == "ja")

    // 보통 신뢰도라도 2개 청크가 같은 언어로 일치하면 고정
    #expect(TranscriptTextSanitizer.shouldLockDetectedLanguage(
        candidate: "ko",
        text: "[화자 1] 안녕하세요 반갑습니다",
        confidence: 0.42,
        recentDetections: ["ko"]
    ) == "ko")
}

@Test func translationSanitizerStripsThinkingFencesHeadersAndOuterQuotes() {
    #expect(TranslationTextSanitizer.cleanLLMOutput("<think>Let me translate this.</think>\n안녕하세요") == "안녕하세요")
    #expect(TranslationTextSanitizer.cleanLLMOutput("<think>아직 사고 중...") == "")
    #expect(TranslationTextSanitizer.cleanLLMOutput("```text\nCURRENT SUBTITLE:\n안녕하세요\n```") == "안녕하세요")
    #expect(TranslationTextSanitizer.cleanLLMOutput("\"안녕하세요\"", source: "Hello") == "안녕하세요")
    #expect(TranslationTextSanitizer.cleanLLMOutput("\"안녕하세요\"", source: "\"Hello\"") == "\"안녕하세요\"")
}

@Test func translationContextTrimsLongChunksFiltersGlossaryAndScalesTokenBudget() {
    let longPrev = (1...30).map { "이전 문장 \($0) 입니다." }.joined(separator: "\n")
    let trimmedPrev = TranslationContextBuilder.trimPreviousContext([longPrev], maxCharacters: 120)
    #expect(trimmedPrev.joined().count <= 120)
    #expect(trimmedPrev.last?.contains("30") == true)

    let longNext = (1...30).map { "다음 문장 \($0) 입니다." }.joined(separator: "\n")
    let trimmedNext = TranslationContextBuilder.trimNextContext([longNext], maxCharacters: 100)
    #expect(trimmedNext.joined().count <= 100)
    #expect(trimmedNext.first?.contains("1") == true)

    let largeGlossary = (1...20).map { GlossaryEntry(source: "Term\($0)", target: "용어\($0)") }
    let relevant = TranslationContextBuilder.relevantGlossary(largeGlossary, for: "Here we use Term7 and Term19.")
    #expect(relevant.map(\.source) == ["Term7", "Term19"])

    let denseChunk = String(repeating: "a", count: 900)
    #expect(TranslationContextBuilder.maxResponseTokens(for: denseChunk, backend: .mlx) > 1000)
    #expect(TranslationContextBuilder.maxResponseTokens(for: denseChunk, backend: .appleFoundation) > 1000)
    #expect(TranslationContextBuilder.maxResponseTokens(for: denseChunk, backend: .externalServer) >= 2700)
}

@Test func translationValidatorRepairsSpeakerLabelsChecksIssuesAndGuardsAgainstRegression() {
    let source = "[화자 1] Hello world, it costs 1,000 dollars.\n[화자 2] Nice to meet you."
    let mangledLabels = "[Speaker 1] 안녕하세요, 1000달러입니다.\n만나서 반갑습니다."
    let repaired = TranslationQualityValidator.repairSpeakerLabelsIfAligned(source: source, translation: mangledLabels)
    #expect(repaired == "[화자 1] 안녕하세요, 1000달러입니다.\n[화자 2] 만나서 반갑습니다.")

    // 천단위 쉼표 정규화(1,000 == 1000) 및 복원된 화자 라벨은 결함 없음
    let cleanIssues = TranslationQualityValidator.issues(
        source: source,
        translation: repaired,
        sourceLanguage: "en",
        targetLanguage: "ko",
        glossary: []
    )
    #expect(cleanIssues.isEmpty)

    // 원문 그대로 반환한 번역 누락 탐지
    let echoedIssues = TranslationQualityValidator.issues(
        source: "This sentence was never translated at all.",
        translation: "This sentence was never translated at all.",
        sourceLanguage: "en",
        targetLanguage: "ko",
        glossary: []
    )
    #expect(echoedIssues.contains("원문이 번역되지 않고 그대로 남음"))

    // 짧은 CJK -> 영어 번역에서 길이 오탐이 나지 않아야 함
    let shortCjkIssues = TranslationQualityValidator.issues(
        source: "はい",
        translation: "Yes, of course.",
        sourceLanguage: "ja",
        targetLanguage: "en",
        glossary: []
    )
    #expect(shortCjkIssues.isEmpty)

    // 검수 결과가 오히려 결함을 늘리면 채택하지 않음
    #expect(!TranslationQualityValidator.prefersRepaired(
        draft: "초안",
        repaired: "망가진 검수본",
        draftIssues: ["필수 용어 누락: Foo"],
        repairedIssues: ["화자 라벨 누락", "번역 길이 이상"],
        qualityMode: .enhanced
    ))
    #expect(TranslationQualityValidator.prefersRepaired(
        draft: "초안",
        repaired: "개선된 검수본",
        draftIssues: ["필수 용어 누락: Foo"],
        repairedIssues: [],
        qualityMode: .enhanced
    ))

    // 동일 언어 판별
    #expect(TranslationQualityValidator.isSameLanguage("ko-KR", "ko"))
    #expect(TranslationQualityValidator.isSameLanguage("en_US", "en"))
    #expect(!TranslationQualityValidator.isSameLanguage("zh-Hans", "zh-Hant"))
    #expect(!TranslationQualityValidator.isSameLanguage("en", "ko"))
}

@Test func managedRuntimeCatalogHas19VerifiedModelsAndIsolatedPorts() {
    let sttModels = ManagedRuntimeModelCatalog.all.filter { $0.role == .stt }
    let translationModels = ManagedRuntimeModelCatalog.all.filter { $0.role == .translation }
    #expect(sttModels.count == 9)
    #expect(translationModels.count == 10)
    #expect(Set(ManagedRuntimeModelCatalog.all.map(\.id)).count == 19)
    for model in ManagedRuntimeModelCatalog.all {
        #expect(model.sha256.count == 64)
        #expect(model.bytes > 0)
        #expect(model.url.scheme == "https")
    }
    // SpikDoum(18880/18881)과 포트 충돌이 없어야 함
    #expect(ManagedRuntimeRole.stt.port == 18882)
    #expect(ManagedRuntimeRole.translation.port == 18883)
}

@Test func managedRuntimeModelStoreVerifiesSizeAndSHA256() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "vl-model-store-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let store = ManagedRuntimeModelStore(root: directory)
    let payload = Data("mock-ggml-model-bytes".utf8)
    // SHA-256 of "mock-ggml-model-bytes"
    let expectedHash = "9c3f18c7d7c2b0e4c8557f1f8953359f3e7b6a15c9e1ef3b4a428ef6e0c7f2a1"
    let tempFile = directory.appending(path: "download.tmp")
    try payload.write(to: tempFile)

    let badHashModel = ManagedRuntimeModel(
        id: "test-bad-hash",
        name: "Test",
        role: .stt,
        repository: "org/repo",
        revision: "rev",
        filename: "test.bin",
        bytes: Int64(payload.count),
        sha256: expectedHash,
        note: "test"
    )
    #expect(throws: Error.self) {
        try store.finalize(tempFile, model: badHashModel)
    }
    #expect(!store.installed(badHashModel))

    let badSizeModel = ManagedRuntimeModel(
        id: "test-bad-size",
        name: "Test",
        role: .stt,
        repository: "org/repo",
        revision: "rev",
        filename: "test.bin",
        bytes: Int64(payload.count + 10),
        sha256: expectedHash,
        note: "test"
    )
    #expect(throws: Error.self) {
        try store.finalize(tempFile, model: badSizeModel)
    }
}

@Test func managedWhisperClientBuildsWavAndParsesVerboseJSONWithHallucinationFilter() throws {
    let wav = ManagedWhisperClient.wavData(pcm16Mono: Data(repeating: 0, count: 320))
    #expect(wav.prefix(4) == Data("RIFF".utf8))
    #expect(wav.count == 320 + 44)

    let client = ManagedWhisperClient(apiKey: "secret-token")
    let request = client.makeRequest(audioData: wav, language: "ja")
    #expect(request.url?.absoluteString == "http://127.0.0.1:18882/inference")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token")

    let sampleJSON = Data("""
    {
      "language": "ja",
      "text": "こんにちは [音楽]",
      "segments": [
        {"start": 0.0, "end": 1.8, "text": "こんにちは", "avg_logprob": -0.2, "no_speech_prob": 0.05},
        {"start": 1.8, "end": 3.0, "text": "[音楽]", "avg_logprob": -0.9, "no_speech_prob": 0.8}
      ]
    }
    """.utf8)
    let parsed = try ManagedWhisperClient.parse(sampleJSON)
    #expect(parsed.language == "ja")
    #expect(parsed.cues.count == 1)
    #expect(parsed.cues.first?.text == "こんにちは")
}

@Test func deepgramClientBuildsNova3RequestAndParsesDiarizedUtterances() throws {
    let client = DeepgramPreRecordedClient(apiKey: "dg-test-key")
    let autoRequest = try client.makeRequest(audioData: Data([1, 2, 3]), language: nil)
    #expect(autoRequest.value(forHTTPHeaderField: "Authorization") == "Token dg-test-key")
    #expect(autoRequest.url?.absoluteString.contains("model=nova-3") == true)
    #expect(autoRequest.url?.absoluteString.contains("diarize=true") == true)
    #expect(autoRequest.url?.absoluteString.contains("detect_language=true") == true)

    let fixedRequest = try client.makeRequest(audioData: Data([1, 2, 3]), language: "ko")
    #expect(fixedRequest.url?.absoluteString.contains("language=ko") == true)

    let payload = Data("""
    {
      "results": {
        "channels": [{"detected_language": "en", "alternatives": [{"transcript": "Hello Hi", "confidence": 0.96}]}],
        "utterances": [
          {"start": 0.2, "end": 1.4, "confidence": 0.95, "transcript": "Hello there.", "speaker": 0},
          {"start": 1.6, "end": 2.8, "confidence": 0.97, "transcript": "Hi!", "speaker": 1}
        ]
      }
    }
    """.utf8)
    let parsed = try DeepgramPreRecordedClient.parse(payload)
    #expect(parsed.language == "en")
    #expect(parsed.cues.count == 2)
    #expect(parsed.cues[0].text == "[화자 1] Hello there.")
    #expect(parsed.cues[1].text == "[화자 2] Hi!")
}

@Test func customLocalTranslatorSubstitutesPlaceholdersOnceAndParsesNestedPaths() throws {
    let settings = LocalTranslationAPISettings(
        endpoint: "http://127.0.0.1:8848/v1/translate",
        timeout: 25,
        requestJSON: #"{"text":"{{text}}","source":"{{source}}","target":"{{target}}"}"#,
        responsePath: ""
    )
    let client = CustomLocalTranslatorClient(settings: settings, apiKey: "local-secret")
    let request = try client.makeRequest(text: "Literal {{target}} inside text", source: "en", target: "ko")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer local-secret")
    let requestBody = try #require(request.httpBody)
    let sentBody = try #require(try JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
    // 원문 내부의 {{target}}은 재치환되지 않고 그대로 보존되어야 함
    #expect(sentBody["text"] as? String == "Literal {{target}} inside text")
    #expect(sentBody["source"] as? String == "en")
    #expect(sentBody["target"] as? String == "ko")

    #expect(try CustomLocalTranslatorClient.parse(Data(#"{"data":{"translation":"안녕하세요"}}"#.utf8)) == "안녕하세요")
    #expect(try CustomLocalTranslatorClient.parse(Data(#"{"translations":[{"text":"반갑습니다"}]}"#.utf8)) == "반갑습니다")
    #expect(try CustomLocalTranslatorClient.parse(Data(#"{"custom":{"out":"결과"}}"#.utf8), path: "custom.out") == "결과")
    #expect(throws: Error.self) {
        _ = try CustomLocalTranslatorClient.parse(Data(#"{"choices":[{"finish_reason":"length","message":{"content":"잘림"}}]}"#.utf8))
    }
}

@Test func azureTranslatorBatchParserAndLanguageCatalogWorkCorrectly() throws {
    let azureJSON = Data("""
    [
      {"translations": [{"text": "안녕하세요", "to": "ko"}]},
      {"translations": [{"text": "반갑습니다", "to": "ko"}]}
    ]
    """.utf8)
    #expect(try AzureTranslatorClient.parseBatch(azureJSON) == ["안녕하세요", "반갑습니다"])

    #expect(VideoLingoLanguageCatalog.azureCode(for: "zh") == "zh-Hans")
    #expect(VideoLingoLanguageCatalog.azureCode(for: "zh-Hant") == "zh-Hant")
    #expect(VideoLingoLanguageCatalog.whisperParameter(for: "zh-TW") == "zh")
    #expect(VideoLingoLanguageCatalog.detectLanguage(for: "[화자 1] 今日はとても良い天気ですね")?.code == "ja")
    #expect(VideoLingoLanguageCatalog.detectLanguage(for: "[화자 1] 오늘 회의 내용을 정리하겠습니다.")?.code == "ko")
}

@Test func processingOptionsInferLegacyEnginesAndRoundTripMultiEngineConfig() throws {
    let legacyApple = ProcessingOptions(translationModel: "apple-foundation-models")
    #expect(legacyApple.effectiveSTTEngine == .whisperKit)
    #expect(legacyApple.effectiveTranslationEngine == .appleFoundation)

    let multi = ProcessingOptions(
        sourceLanguage: "ja",
        targetLanguages: ["ko", "zh-Hant"],
        sttModel: "managed-whisper:whisper-large-v3-turbo-q5",
        translationModel: ProcessingOptions.appleTranslationModelID,
        sttEngine: .managedWhisper,
        translationEngine: .appleTranslation,
        managedSTTURL: "http://127.0.0.1:18882",
        azureRegion: "koreacentral",
        localTranslationAPI: LocalTranslationAPISettings(endpoint: "http://localhost:8848/v1/translate")
    )
    let decoded = try WireCodec.decode(ProcessingOptions.self, from: WireCodec.encode(multi))
    #expect(decoded.effectiveSTTEngine == .managedWhisper)
    #expect(decoded.effectiveTranslationEngine == .appleTranslation)
    #expect(decoded.managedSTTURL == "http://127.0.0.1:18882")
    #expect(decoded.azureRegion == "koreacentral")
    #expect(decoded.localTranslationAPI?.endpoint == "http://localhost:8848/v1/translate")
}

@Test func builtinModelCatalogAndServerModelDiscoveryWork() throws {
    #expect(ModelCatalog.whisperKitModels.count == 12)
    #expect(ModelCatalog.mlxTranslationModels.count == 13)
    #expect(ModelCatalog.deepgramModels.count == 5)
    #expect(Set(ModelCatalog.whisperKitModels.map(\.id)).count == 12)
    #expect(Set(ModelCatalog.mlxTranslationModels.map(\.id)).count == 13)

    let dgMeeting = try DeepgramPreRecordedClient(apiKey: "dg-key", model: "nova-2-meeting")
        .makeRequest(audioData: Data([1]), language: "ko")
    #expect(dgMeeting.url?.absoluteString.contains("model=nova-2-meeting") == true)

    #expect(ExternalLLMClient.modelsEndpointURL(from: "http://localhost:11434")?.absoluteString == "http://localhost:11434/v1/models")
    #expect(ExternalLLMClient.modelsEndpointURL(from: "http://localhost:11434/v1/chat/completions")?.absoluteString == "http://localhost:11434/v1/models")
    #expect(ExternalLLMClient.modelsEndpointURL(from: "https://api.openai.com/v1")?.absoluteString == "https://api.openai.com/v1/models")

    let openAIList = Data(#"{"data":[{"id":"qwen3:8b"},{"id":"gemma3:12b"}]}"#.utf8)
    #expect(try ExternalLLMClient.parseModelList(openAIList) == ["gemma3:12b", "qwen3:8b"])

    let ollamaList = Data(#"{"models":[{"name":"qwen2.5:7b"},{"name":"llama3.2:3b"}]}"#.utf8)
    #expect(try ExternalLLMClient.parseModelList(ollamaList) == ["llama3.2:3b", "qwen2.5:7b"])
}

@Test func videoRestorationThreeTracksAndComfyUIWorkflowBuilderWork() throws {
    // 1. 3가지 트랙 분류 및 카탈로그 확인
    #expect(DemosaicModel.lamaCoreML.track == .coreMLNative)
    #expect(DemosaicModel.realESRGAN.track == .coreMLNative)
    #expect(DemosaicModel.gfpganCoreML.track == .coreMLNative)
    #expect(DemosaicModel.flashVSRMLX.track == .mlxFlashVSR)
    #expect(DemosaicModel.wanVACE.track == .comfyOrUVMPS)
    #expect(DemosaicModel.seedVR2.track == .comfyOrUVMPS)

    let downloadablePresets = VideoRestorationCatalog.coreMLPresets.filter { $0.downloadURL != nil }
    #expect(downloadablePresets.count == 3)
    #expect(VideoRestorationCatalog.coreMLPreset(for: .lamaCoreML)?.id == "lama")

    // 2. 구버전 DemosaicOptions JSON 하위 호환 디코딩 + 신버전 라운드트립
    let legacyJSON = Data(#"{"model":"realESRGAN","regionMode":"face","fidelity":0.7,"temporalStabilization":true,"watermarkSynthetic":true,"manualRegions":[]}"#.utf8)
    let legacyDecoded = try WireCodec.decode(DemosaicOptions.self, from: legacyJSON)
    #expect(legacyDecoded.model == .realESRGAN)
    #expect(legacyDecoded.externalBackend == .comfyUI)
    #expect(legacyDecoded.flashVSRScale == 2)
    #expect(legacyDecoded.clipDurationSeconds == nil)

    let modern = DemosaicOptions(
        model: .wanVACE,
        regionMode: .manual,
        manualRegions: [DemosaicRegion(x: 0.2, y: 0.2, width: 0.3, height: 0.3)],
        clipStartSeconds: 12.5,
        clipDurationSeconds: 5.0,
        externalBackend: .localWorker,
        comfyUIBaseURL: "http://127.0.0.1:8188",
        flashVSRScale: 4,
        prompt: "clean background"
    )
    let modernDecoded = try WireCodec.decode(DemosaicOptions.self, from: WireCodec.encode(modern))
    #expect(modernDecoded == modern)

    // 3. ComfyUI 기본 워크플로 및 커스텀 템플릿 치환
    let params = ComfyUIWorkflowBuilder.TemplateParameters(
        inputVideoFilename: "clip.mp4",
        maskVideoFilename: "mask.mp4",
        promptText: "sharp restoration",
        outputPrefix: "test_out",
        frameRate: 30,
        width: 1280,
        height: 720
    )
    let seedData = try ComfyUIWorkflowBuilder.defaultSeedVR2Workflow(parameters: params)
    let seedObj = try #require(JSONSerialization.jsonObject(with: seedData) as? [String: Any])
    let seedPrompt = try #require(seedObj["prompt"] as? [String: Any])
    #expect(seedPrompt["4"] != nil)

    let vaceData = try ComfyUIWorkflowBuilder.defaultWanVACEWorkflow(parameters: params)
    let vaceObj = try #require(JSONSerialization.jsonObject(with: vaceData) as? [String: Any])
    let vacePrompt = try #require(vaceObj["prompt"] as? [String: Any])
    #expect(vacePrompt["7"] != nil)
    #expect(vacePrompt["11"] != nil)

    let custom = try ComfyUIWorkflowBuilder.renderCustomWorkflow(
        jsonString: #"{"1":{"class_type":"VHS_LoadVideo","inputs":{"video":"{{INPUT_VIDEO}}","mask":"{{MASK_VIDEO}}"}}}"#,
        model: .wanVACE,
        parameters: params
    )
    let customStr = try #require(String(data: custom, encoding: .utf8))
    #expect(customStr.contains("\"prompt\""))
    #expect(customStr.contains("clip.mp4"))
    #expect(customStr.contains("mask.mp4"))
}

@Test func sentenceAlignmentGrouperMergesFragmentsSplitsMultiSentenceAndTracksPlayback() throws {
    let jobID = UUID()
    let seg1ID = UUID()
    let seg1 = TranscriptSegment(
        id: seg1ID,
        jobID: jobID,
        chunkIndex: 0,
        startTime: 0,
        endTime: 18,
        text: "[화자 1] Hello everyone,\n[화자 1] welcome to the demo.\n[화자 2] Thanks for having me! How are you?",
        cues: [
            TranscriptCue(startTime: 0.0, endTime: 2.0, text: "[화자 1] Hello everyone,"),
            TranscriptCue(startTime: 2.2, endTime: 4.5, text: "[화자 1] welcome to the demo."),
            TranscriptCue(startTime: 5.0, endTime: 11.0, text: "[화자 2] Thanks for having me! How are you?")
        ]
    )
    let tr1 = TranslationSegment(
        transcriptID: seg1ID,
        jobID: jobID,
        targetLanguage: "ko",
        modelID: "mlx-community/Qwen3-8B-4bit",
        text: "[화자 1] 여러분 안녕하세요,\n[화자 1] 데모에 오신 것을 환영합니다.\n[화자 2] 초대해 주셔서 감사합니다! 잘 지내시나요?"
    )

    let items = SentenceAlignmentGrouper.group(transcript: [seg1], translations: [seg1ID: tr1])
    // 앞의 2개 조각은 1문장으로 병합되고, 마지막 2문장 큐는 2문장으로 분리되어 총 3문장이 됩니다.
    #expect(items.count == 3)

    #expect(items[0].startTime == 0.0)
    #expect(items[0].endTime == 4.5)
    #expect(items[0].originalText == "[화자 1] Hello everyone, welcome to the demo.")
    #expect(items[0].translatedText == "[화자 1] 여러분 안녕하세요, 데모에 오신 것을 환영합니다.")

    #expect(items[1].speaker == "[화자 2]")
    #expect(items[1].originalText.contains("Thanks for having me!"))
    #expect(items[1].translatedText?.contains("감사합니다!") == true)

    #expect(items[2].speaker == "[화자 2]")
    #expect(items[2].originalText.contains("How are you?"))
    #expect(items[2].translatedText?.contains("잘 지내시나요?") == true)

    // 재생 시각 이진 탐색 검증
    #expect(SentenceAlignmentGrouper.activeIndex(in: items, at: 3.0) == 0)
    #expect(SentenceAlignmentGrouper.activeIndex(in: items, at: 5.5) == 1)
    #expect(SentenceAlignmentGrouper.activeIndex(in: items, at: 10.5) == 2)
    #expect(SentenceAlignmentGrouper.activeIndex(in: items, at: 15.0) == nil)
}

@Test func multiViewLayoutEngineComputesValidBoundsFor1To16TilesAndClampsDragResize() {
    for count in 1...16 {
        for preset in MultiViewLayoutPreset.allCases {
            let rects = MultiViewLayoutEngine.rects(for: count, preset: preset)
            #expect(rects.count == count)
            for rect in rects {
                #expect(rect.x >= -0.0001 && rect.y >= -0.0001)
                #expect(rect.width > 0.05 && rect.height > 0.05)
                #expect(rect.x + rect.width <= 1.0001)
                #expect(rect.y + rect.height <= 1.0001)
            }
            guard preset != .cascade else { continue }
            for (i, a) in rects.enumerated() {
                for b in rects.dropFirst(i + 1) {
                    let overlaps = a.x + 0.0001 < b.x + b.width && b.x + 0.0001 < a.x + a.width
                        && a.y + 0.0001 < b.y + b.height && b.y + 0.0001 < a.y + a.height
                    #expect(!overlaps, "\(preset) \(count)개에서 화면이 겹침")
                }
            }
        }
    }

    // 16개 상한 초과 시 16개로 클램프
    #expect(MultiViewLayoutEngine.rects(for: 20, preset: .autoGrid).count == 16)
    #expect(Set(MultiViewLayoutEngine.rects(for: 16, preset: .autoGrid).map { ($0.width * 1000).rounded() }).count == 1)

    // 많이 열어 작아진 타일은 옮겨도 크기가 그대로여야 함
    let small = MultiViewLayoutEngine.rects(for: 16, preset: .dualSpotlight)[15]
    let movedSmall = small.moved(dx: -0.3, dy: -0.3)
    #expect(movedSmall.width == small.width && movedSmall.height == small.height)
    let grownSmall = small.resized(dw: 1, dh: 1)
    #expect(grownSmall.x + grownSmall.width <= 1.0001 && grownSmall.y + grownSmall.height <= 1.0001)

    // 메인 강조 모드에서 1번 타일이 보조 타일보다 넓어야 함
    let spotlight6 = MultiViewLayoutEngine.rects(for: 6, preset: .spotlight)
    #expect(spotlight6[0].width > spotlight6[1].width)
    #expect(spotlight6[0].height > spotlight6[1].height)

    // 2개 크게 보기 모드 검증: 2개일 때 좌우 100% 높이 균등 분할, 5개일 때 상단 2개가 하단 3개보다 훨씬 커야 함
    let dual2 = MultiViewLayoutEngine.rects(for: 2, preset: .dualSpotlight)
    #expect(dual2.count == 2)
    #expect(abs(dual2[0].width - dual2[1].width) < 0.001)
    #expect(dual2[0].height > 0.95 && dual2[1].height > 0.95)
    let dual5 = MultiViewLayoutEngine.rects(for: 5, preset: .dualSpotlight)
    #expect(dual5.count == 5)
    #expect(dual5[0].height > 0.65 && dual5[1].height > 0.65)
    #expect(dual5[0].height > dual5[2].height * 2.0)
    #expect(dual5[0].width > dual5[2].width)

    // 자유 이동·리사이즈 경계 클램핑 검증
    let base = MultiViewNormalizedRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
    let movedRight = base.moved(dx: 0.9, dy: -0.5)
    #expect(abs(movedRight.x - 0.6) < 0.0001)
    #expect(abs(movedRight.y - 0.0) < 0.0001)

    let shrunk = base.resized(dw: -0.9, dh: -0.9)
    #expect(shrunk.width >= 0.16)
    #expect(shrunk.height >= 0.16)

    let expanded = base.resized(dw: 2.0, dh: 2.0)
    #expect(expanded.x + expanded.width <= 1.0001)
    #expect(expanded.y + expanded.height <= 1.0001)
}

@Test func subtitleParserParsesSRTAndWebVTTCleanly() {
    let srt = """
    1
    00:00:01,500 --> 00:00:04,250
    <i>안녕하세요</i>
    두 번째 줄입니다.

    2
    00:00:05,000 --> 00:00:08,000
    반갑습니다.
    """
    let srtCues = SubtitleParser.parse(srt)
    #expect(srtCues.count == 2)
    #expect(abs(srtCues[0].startTime - 1.5) < 0.001)
    #expect(abs(srtCues[0].endTime - 4.25) < 0.001)
    #expect(srtCues[0].text == "안녕하세요\n두 번째 줄입니다.")
    #expect(srtCues[1].text == "반갑습니다.")

    let vtt = """
    WEBVTT

    00:10.500 --> 00:14.000 align:start
    Hello world!
    """
    let vttCues = SubtitleParser.parse(vtt)
    #expect(vttCues.count == 1)
    #expect(abs(vttCues[0].startTime - 10.5) < 0.001)
    #expect(vttCues[0].text == "Hello world!")
}

@Test func videoCodecCompatibilityAdvisorDetectsBrokenBFramesInterlacingAndBuildsVODPlaylist() {
    let healthy = VideoCodecCompatibilityAdvisor.assess(VideoStreamProbeInfo(
        fileExtension: "mp4",
        codecName: "h264",
        pixelFormat: "yuv420p",
        fieldOrder: "progressive",
        frameRate: 30000.0 / 1001.0,
        duration: 120,
        sampledFrames: 25,
        backwardsPTSCount: 0
    ))
    #expect(!healthy.needsCompatibilityProxy)

    let jittery = VideoCodecCompatibilityAdvisor.assess(VideoStreamProbeInfo(
        fileExtension: "mp4",
        codecName: "h264",
        pixelFormat: "yuv420p",
        fieldOrder: "progressive",
        frameRate: 30000.0 / 1001.0,
        duration: 3600,
        sampledFrames: 25,
        backwardsPTSCount: 14
    ))
    #expect(jittery.needsCompatibilityProxy)
    #expect(jittery.issues.contains(.brokenFrameOrder))
    #expect(jittery.badgeTitle == "떨림 보정")
    #expect(VideoCodecCompatibilityAdvisor.videoFilterChain(for: jittery).contains("setpts=N/"))

    let interlacedMKV = VideoCodecCompatibilityAdvisor.assess(VideoStreamProbeInfo(
        fileExtension: "mkv",
        codecName: "vp9",
        pixelFormat: "yuv420p",
        fieldOrder: "tt",
        duration: 10
    ))
    #expect(interlacedMKV.issues.contains(.unsupportedContainer))
    #expect(interlacedMKV.issues.contains(.unsupportedCodec))
    #expect(interlacedMKV.issues.contains(.interlaced))
    #expect(VideoCodecCompatibilityAdvisor.videoFilterChain(for: interlacedMKV).contains("yadif="))

    let playlist = VideoCodecCompatibilityAdvisor.buildVODPlaylist(duration: 10.0, segmentDuration: 4.0)
    #expect(playlist.contains("#EXT-X-PLAYLIST-TYPE:VOD"))
    #expect(playlist.contains("seg_0.ts"))
    #expect(playlist.contains("seg_2.ts"))
    #expect(playlist.contains("#EXT-X-ENDLIST"))

    let seg2 = VideoCodecCompatibilityAdvisor.segmentBounds(index: 2, duration: 10.0, segmentDuration: 4.0)
    #expect(seg2?.start == 8.0)
    #expect(seg2?.length == 2.0)
    #expect(VideoCodecCompatibilityAdvisor.segmentBounds(index: 3, duration: 10.0, segmentDuration: 4.0) == nil)
    #expect(playlist.contains("#EXT-X-INDEPENDENT-SEGMENTS"))
    #expect(playlist.contains("#EXT-X-DISCONTINUITY"))
}

@Test func mediaDuplicateDetectorFindsSameFilenameAndIdenticalContentGroups() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "vl-dup-\(UUID().uuidString)")
    let subA = dir.appending(path: "folderA")
    let subB = dir.appending(path: "folderB")
    try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let a1 = subA.appending(path: "Clip.mp4")
    let b1 = subB.appending(path: "clip.mp4")
    let b2 = subB.appending(path: "renamed_copy.mp4")
    let unique = subA.appending(path: "other.mp4")

    let samePayload = Data(repeating: 0x5A, count: 64 * 1024)
    let diffPayload = Data(repeating: 0x3C, count: 64 * 1024)
    try samePayload.write(to: a1)
    try diffPayload.write(to: b1)
    try samePayload.write(to: b2)
    try Data(repeating: 0x11, count: 12 * 1024).write(to: unique)

    let nameGroups = MediaFilenameDeduplicator.filenameDuplicateGroups(for: [a1, b1, b2, unique])
    #expect(nameGroups.count == 1)
    #expect(nameGroups[0].urls.count == 2)
    #expect(nameGroups[0].reason == .sameFilename)

    let contentGroups = try MediaFilenameDeduplicator.contentDuplicateGroups(for: [a1, b1, b2, unique], sampleLength: 8192)
    #expect(contentGroups.count == 1)
    #expect(contentGroups[0].urls.count == 2)
    #expect(Set(contentGroups[0].urls.map(\.lastPathComponent)) == Set(["Clip.mp4", "renamed_copy.mp4"]))
    #expect(contentGroups[0].reclaimableBytes == Int64(samePayload.count))
}

@Test func editTimelineEngineSplitsTrimsDeletesClipsAndRipplesSubtitles() throws {
    let clip = VideoClipSegment(
        sourcePath: "/tmp/sample.mp4",
        sourceDuration: 60,
        sourceStart: 0,
        sourceEnd: 60
    )
    let track = EditableSubtitleTrack(
        name: "한국어",
        language: "ko",
        cues: [
            EditableSubtitleCue(startTime: 2, endTime: 6, text: "첫 문장"),
            EditableSubtitleCue(startTime: 12, endTime: 18, text: "중간 문장"),
            EditableSubtitleCue(startTime: 25, endTime: 30, text: "뒷 문장")
        ]
    )
    let initial = VideoEditProject(title: "테스트", clips: [clip], subtitleTracks: [track])

    // 10초와 20초에서 2번 분할 -> [0..10], [10..20], [20..60]
    let split1 = EditTimelineEngine.splitClip(in: initial, at: 10)
    #expect(split1.project.clips.count == 2)
    let split2 = EditTimelineEngine.splitClip(in: split1.project, at: 20)
    #expect(split2.project.clips.count == 3)
    #expect(abs(split2.project.totalDuration - 60) < 0.001)

    // 가운데 클립(10..20) 리플 삭제 -> 총 길이 50초, 중간 자막 제거, 뒷 자막 15..20으로 당겨짐
    let middleID = split2.project.clips[1].id
    let afterDelete = EditTimelineEngine.deleteClip(in: split2.project, clipID: middleID, rippleSubtitles: true)
    #expect(afterDelete.clips.count == 2)
    #expect(abs(afterDelete.totalDuration - 50) < 0.001)
    let remainingCues = afterDelete.subtitleTracks[0].cues
    #expect(remainingCues.count == 2)
    #expect(remainingCues[0].text == "첫 문장")
    #expect(abs(remainingCues[1].startTime - 15) < 0.001)
    #expect(abs(remainingCues[1].endTime - 20) < 0.001)

    // 첫 클립 앞 2초 트림 -> 총 길이 48초, 첫 자막 0..4, 뒷 자막 13..18
    let trimmed = EditTimelineEngine.trimClip(
        in: afterDelete,
        clipID: afterDelete.clips[0].id,
        newSourceStart: 2,
        newSourceEnd: 10,
        rippleSubtitles: true
    )
    #expect(abs(trimmed.totalDuration - 48) < 0.001)
    #expect(abs(trimmed.subtitleTracks[0].cues[0].startTime - 0) < 0.001)
    #expect(abs(trimmed.subtitleTracks[0].cues[0].endTime - 4) < 0.001)
    #expect(abs(trimmed.subtitleTracks[0].cues[1].startTime - 13) < 0.001)

    // JSON 직렬화 라운드트립 검증
    let encoded = try JSONEncoder().encode(trimmed)
    let decoded = try JSONDecoder().decode(VideoEditProject.self, from: encoded)
    #expect(decoded == trimmed)
}

@Test func editTimelineEngineManagesSubtitlesAndASSSubtitleExporterFormatsOutput() {
    let track = EditableSubtitleTrack(
        name: "한국어",
        language: "ko",
        style: SubtitleRenderStyle(
            fontName: "Apple SD Gothic Neo",
            fontSize: 24,
            textColorHex: "#FFCC00",
            backgroundColorHex: "#000000",
            backgroundOpacity: 0.5,
            positionY: 0.88
        ),
        cues: []
    )
    let project = VideoEditProject(
        clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 30)],
        subtitleTracks: [track]
    )

    let added = EditTimelineEngine.addCue(in: project, trackID: track.id, startTime: 5, duration: 4, text: "안녕 {세계}\n둘째 줄")
    #expect(added.cueID != nil)
    let cueID = added.cueID!

    let split = EditTimelineEngine.splitCue(in: added.project, trackID: track.id, cueID: cueID, at: 7)
    #expect(split.project.subtitleTracks[0].cues.count == 2)
    #expect(split.project.subtitleTracks[0].cues[0].text == "안녕 {세계}")
    #expect(split.project.subtitleTracks[0].cues[1].text == "둘째 줄")

    let shifted = EditTimelineEngine.shiftTrackCues(in: split.project, trackID: track.id, by: 0.5)
    #expect(abs(shifted.subtitleTracks[0].cues[0].startTime - 5.5) < 0.001)
    let active = EditTimelineEngine.activeCues(in: shifted.subtitleTracks, at: 6.0)
    #expect(active.count == 1)
    #expect(active[0].cue.text == "안녕 {세계}")

    let merged = EditTimelineEngine.mergeCueWithNext(in: shifted, trackID: track.id, cueID: cueID)
    #expect(merged.subtitleTracks[0].cues.count == 1)
    #expect(abs(merged.subtitleTracks[0].cues[0].endTime - 9.5) < 0.001)

    let ass = ASSSubtitleExporter.ass(tracks: merged.subtitleTracks, playResX: 1920, playResY: 1080)
    #expect(ass.contains("[V4+ Styles]"))
    #expect(ass.contains("&H0000CCFF")) // #FFCC00 -> BGR 00CCFF, alpha 00
    #expect(ass.contains("안녕 \\{세계\\}"))
    #expect(ass.contains("0:00:05.50,0:00:09.50"))

    let srt = ASSSubtitleExporter.srt(tracks: merged.subtitleTracks)
    #expect(srt.contains("00:00:05,500 --> 00:00:09,500"))
    let vtt = ASSSubtitleExporter.webVTT(tracks: merged.subtitleTracks)
    #expect(vtt.hasPrefix("WEBVTT"))
}

@Test func editTimelineEngineComputesShortFormCropAndBGMDuckingIntervals() throws {
    // 1920x1080 -> 9:16 숏폼 크롭 (focusX = 0.5 중앙)
    let centerCrop = EditTimelineEngine.cropGeometry(
        sourceWidth: 1920,
        sourceHeight: 1080,
        aspectPreset: .shortForm9x16,
        focusX: 0.5,
        resolutionPreset: .p720
    )
    #expect(abs(centerCrop.cropWidth - 607.5) < 0.01)
    #expect(abs(centerCrop.cropHeight - 1080) < 0.01)
    #expect(abs(centerCrop.cropX - (1920 - 607.5) / 2) < 0.01)
    #expect(centerCrop.outputWidth % 2 == 0)
    #expect(centerCrop.outputHeight % 2 == 0)
    #expect(centerCrop.outputHeight <= 1280)

    // 왼쪽 정렬(focusX = 0) vs 오른쪽 정렬(focusX = 1)
    let leftCrop = EditTimelineEngine.cropGeometry(sourceWidth: 1920, sourceHeight: 1080, aspectPreset: .shortForm9x16, focusX: 0.0)
    let rightCrop = EditTimelineEngine.cropGeometry(sourceWidth: 1920, sourceHeight: 1080, aspectPreset: .shortForm9x16, focusX: 1.0)
    #expect(abs(leftCrop.cropX) < 0.01)
    #expect(abs(rightCrop.cropX - (1920 - 607.5)) < 0.01)

    // 인접 자막 구간 병합을 통한 BGM 덕킹 구간 계산
    let track = EditableSubtitleTrack(cues: [
        EditableSubtitleCue(startTime: 2.0, endTime: 4.0, text: "첫 대사"),
        EditableSubtitleCue(startTime: 4.2, endTime: 6.0, text: "이어지는 대사"),
        EditableSubtitleCue(startTime: 12.0, endTime: 14.0, text: "뒤 대사")
    ])
    let intervals = EditTimelineEngine.bgmDuckingIntervals(tracks: [track], totalDuration: 20.0)
    #expect(intervals.count == 2)
    #expect(intervals[0].lowerBound < 2.0 && intervals[0].upperBound > 6.0)
    #expect(intervals[1].lowerBound < 12.0 && intervals[1].upperBound > 14.0)

    // BGM + 색감 + 숏폼 크롭 포함 프로젝트 JSON 라운드트립
    let project = VideoEditProject(
        title: "숏폼",
        clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 20)],
        subtitleTracks: [track],
        bgmTrack: AudioBGMTrack(sourcePath: "/tmp/bgm.mp3", sourceDuration: 8, volume: 0.25, isLooping: true),
        colorEffect: .vivid,
        aspectPreset: .shortForm9x16,
        cropFocusX: 0.35,
        resolutionPreset: .p1080
    )
    #expect(project.hasActiveVideoFilters)
    let data = try JSONEncoder().encode(project)
    let restored = try JSONDecoder().decode(VideoEditProject.self, from: data)
    #expect(restored == project)
}

@Test func editTimelineEngineDetectsResolvesOverlapsAndSnapsToTargets() {
    let c1 = EditableSubtitleCue(startTime: 1.0, endTime: 4.5, text: "첫 자막")
    let c2 = EditableSubtitleCue(startTime: 3.0, endTime: 6.0, text: "겹친 자막")
    let c3 = EditableSubtitleCue(startTime: 8.0, endTime: 10.0, text: "정상 자막")
    let track = EditableSubtitleTrack(cues: [c1, c2, c3])

    let overlapping = EditTimelineEngine.overlappingCueIDs(in: track)
    #expect(overlapping == Set([c1.id, c2.id]))
    #expect(!overlapping.contains(c3.id))

    let project = VideoEditProject(
        clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 12)],
        subtitleTracks: [track]
    )
    let resolved = EditTimelineEngine.resolveOverlaps(in: project, trackID: track.id)
    #expect(EditTimelineEngine.overlappingCueIDs(in: resolved.subtitleTracks[0]).isEmpty)
    #expect(resolved.subtitleTracks[0].cues[0].endTime < resolved.subtitleTracks[0].cues[1].startTime)

    let snapped = EditTimelineEngine.snapTime(5.12, targets: [0, 5.0, 10.0], threshold: 0.2)
    #expect(snapped.snappedTo == 5.0)
    #expect(abs(snapped.time - 5.0) < 0.0001)

    let unsnapped = EditTimelineEngine.snapTime(7.4, targets: [0, 5.0, 10.0], threshold: 0.2)
    #expect(unsnapped.snappedTo == nil)
    #expect(abs(unsnapped.time - 7.4) < 0.0001)
}

@Test func videoCodecCompatibilityAdvisorFlagsHEV1TagAsIncompatibleAndAllowsHVC1() {
    let hev1 = VideoCodecCompatibilityAdvisor.assess(VideoStreamProbeInfo(
        fileExtension: "mp4",
        codecName: "hevc",
        codecTagString: "hev1",
        pixelFormat: "yuv420p10le",
        fieldOrder: "progressive",
        frameRate: 30000.0 / 1001.0,
        duration: 9028.0
    ))
    #expect(hev1.needsCompatibilityProxy)
    #expect(hev1.issues.contains(.unsupportedCodec))
    #expect(hev1.summary.contains("hev1"))

    let hvc1 = VideoCodecCompatibilityAdvisor.assess(VideoStreamProbeInfo(
        fileExtension: "mp4",
        codecName: "hevc",
        codecTagString: "hvc1",
        pixelFormat: "yuv420p10le",
        fieldOrder: "progressive",
        frameRate: 30000.0 / 1001.0,
        duration: 120.0
    ))
    #expect(!hvc1.needsCompatibilityProxy)
}

@Test func aiEditSignalParserParsesSilencesAndSceneCutsAndBuildsSafeRemovalPlan() {
    let stderr = """
    [silencedetect @ 0x1] silence_start: 2.000
    [silencedetect @ 0x1] silence_end: 4.500 | silence_duration: 2.500
    [silencedetect @ 0x1] silence_start: 10.000
    [silencedetect @ 0x1] silence_end: 10.400 | silence_duration: 0.400
    [silencedetect @ 0x1] silence_start: 28.000
    [Parsed_scdet_0 @ 0x2] lavfi.scd.score: 52.300, lavfi.scd.time: 12.400
    """
    let silences = VideoEditSignalParser.parseSilences(from: stderr, totalDuration: 30.0)
    #expect(silences.count == 3)
    #expect(abs(silences[0].start - 2.0) < 0.001)
    #expect(abs(silences[0].end - 4.5) < 0.001)
    #expect(abs(silences[2].end - 30.0) < 0.001)

    let cuts = VideoEditSignalParser.parseSceneCuts(from: stderr)
    #expect(cuts.count == 1)
    #expect(abs(cuts[0].time - 12.4) < 0.001)

    let clip = VideoClipSegment(sourcePath: "/tmp/sample.mp4", sourceDuration: 30.0)
    let project = VideoEditProject(title: "Sample", clips: [clip])
    let plan = AIEditPlanBuilder.buildSilenceRemovalPlan(
        project: project,
        silences: silences,
        minSilenceDuration: 0.7,
        keepPadding: 0.14
    )
    // 0.4s 무음은 무시되고, 2.5s 및 2.0s 무음 2건만 안전 패딩(±0.14s)을 적용해 포함되어야 합니다.
    #expect(plan.operations.count == 2)
    if case .cutRange(let s, let e) = plan.operations[0].kind {
        #expect(abs(s - 2.14) < 0.001)
        #expect(abs(e - 4.36) < 0.001)
    } else {
        Issue.record("Expected cutRange for first silence")
    }
}

@Test func aiEditPlanParserHandlesThinkTagsFencesTrailingCommasAndResolvesCues() throws {
    let cue1 = EditableSubtitleCue(startTime: 1.0, endTime: 4.0, text: "안뇽하세요 테스트입니다")
    let cue2 = EditableSubtitleCue(startTime: 6.0, endTime: 12.0, text: "핵심 설명 구간입니다")
    let track = EditableSubtitleTrack(name: "KO", language: "ko", isVisible: true, cues: [cue1, cue2])
    let clip = VideoClipSegment(sourcePath: "/tmp/demo.mp4", sourceDuration: 60.0)
    let project = VideoEditProject(title: "Demo", clips: [clip], subtitleTracks: [track])

    let rawLLM = """
    <think>분석 중... JSON만 출력하자.</think>
    ```json
    {
      "summary": "자막 교정 및 숏폼 하이라이트 추출",
      "operations": [
        { "type": "refineSubtitle", "cueIndex": 1, "newText": "안녕하세요, 테스트입니다.", "reason": "오타 교정" },
        { "type": "cutRange", "start": 4.2, "end": 5.8, "reason": "긴 공백 제거" },
        { "type": "setAspectAndCrop", "preset": "shortForm9x16", "reason": "쇼츠 세로 전환" },
        { "type": "setColorEffect", "preset": "cinema", "reason": "시네마 톤", },
      ],
      "highlights": [
        { "title": "두 번째 후보", "start": 20.0, "end": 45.0, "hookScore": 78, "reason": "보조 설명" },
        { "title": "최고 하이라이트", "start": 5.0, "end": 35.0, "hookScore": 94, "reason": "강력한 후킹", "hookIntro": { "start": 25.0, "end": 28.0 } },
      ],
    }
    ```
    """

    let plan = try AIEditPlanParser.parse(rawOutput: rawLLM, project: project, detectedFaceFocusX: 0.62, engineLabel: "TestLLM")
    #expect(plan.operations.count == 4)
    #expect(plan.highlights.count == 2)
    // hookScore 내림차순 정렬 확인
    #expect(plan.highlights[0].hookScore == 94)
    #expect(plan.highlights[0].hookIntroRange != nil)

    if case .refineSubtitle(let id, _, let newText) = plan.operations[0].kind {
        #expect(id == cue1.id)
        #expect(newText == "안녕하세요, 테스트입니다.")
    } else {
        Issue.record("Expected refineSubtitle resolved to cue1.id")
    }
    if case .setAspectAndCrop(let preset, let focusX) = plan.operations[2].kind {
        #expect(preset == .shortForm9x16)
        #expect(abs((focusX ?? 0) - 0.62) < 0.001)
    } else {
        Issue.record("Expected setAspectAndCrop with detectedFaceFocusX")
    }
}

@Test func aiEditPlanExecutorAppliesCutsKeepRangesHookIntroAndRipplesSubtitles() {
    let cue1 = EditableSubtitleCue(startTime: 1.0, endTime: 3.0, text: "첫 문장")
    let cue2 = EditableSubtitleCue(startTime: 10.0, endTime: 14.0, text: "중간 핵심 문장")
    let cue3 = EditableSubtitleCue(startTime: 22.0, endTime: 26.0, text: "마무리 문장")
    let track = EditableSubtitleTrack(name: "KO", language: "ko", isVisible: true, cues: [cue1, cue2, cue3])
    let bgm = AudioBGMTrack(sourcePath: "/tmp/bgm.mp3", sourceDuration: 60.0, volume: 0.5, duckDuringSubtitles: false)
    let clip = VideoClipSegment(sourcePath: "/tmp/video.mp4", sourceDuration: 30.0)
    let project = VideoEditProject(title: "Test", clips: [clip], subtitleTracks: [track], bgmTrack: bgm)

    // 1) cutRange + disabled op 스킵 + BGM/Color 적용 + 예상 길이 시뮬레이션
    let cutPlan = AIEditPlan(
        summary: "테스트 컷",
        operations: [
            AIEditOperation(isEnabled: true, kind: .cutRange(start: 4.0, end: 8.0), reason: "무음 삭제"),
            AIEditOperation(isEnabled: false, kind: .cutRange(start: 15.0, end: 20.0), reason: "비활성 테스트"),
            AIEditOperation(isEnabled: true, kind: .setColorEffect(presetName: "vivid"), reason: "선명하게"),
            AIEditOperation(isEnabled: true, kind: .configureBGM(ducking: true, volume: 0.25), reason: "BGM 덕킹")
        ]
    )
    let estimated = AIEditPlanExecutor.estimateResultDuration(for: cutPlan, on: project)
    #expect(abs(estimated - 26.0) < 0.05)

    let appliedCut = AIEditPlanExecutor.apply(cutPlan, to: project, rippleSubtitles: true)
    #expect(appliedCut.appliedCount == 3)
    #expect(abs(appliedCut.project.totalDuration - 26.0) < 0.05)
    #expect(appliedCut.project.colorEffect == .vivid)
    #expect(appliedCut.project.bgmTrack?.duckDuringSubtitles == true)
    #expect(abs((appliedCut.project.bgmTrack?.volume ?? 0) - 0.25) < 0.001)
    // 4~8초(4초) 제거 후 cue2(10~14초)는 6~10초로 앞당겨져야 합니다.
    let shiftedCue2 = appliedCut.project.subtitleTracks[0].cues.first { $0.text == "중간 핵심 문장" }
    #expect(shiftedCue2 != nil)
    #expect(abs((shiftedCue2?.startTime ?? 0) - 6.0) < 0.05)

    // 2) 하이라이트 + 후킹 오프닝(비순차 keepRanges) + 9:16 + 얼굴 중심 프레이밍
    let candidate = AIHighlightCandidate(
        title: "핵심 숏폼",
        start: 10.0,
        end: 20.0,
        hookScore: 95,
        reason: "최고 구간",
        hookIntroRange: AITimeRange(start: 22.0, end: 25.0)
    )
    let highlightPlan = AIEditPlanBuilder.buildHighlightPlan(
        candidate: candidate,
        aspectPreset: .shortForm9x16,
        faceFocusX: 0.35,
        includeHookIntro: true
    )
    let appliedShort = AIEditPlanExecutor.apply(highlightPlan, to: project, rippleSubtitles: true)
    // 후킹 3초(22~25) + 본편 10초(10~20) = 총 13초
    #expect(abs(appliedShort.project.totalDuration - 13.0) < 0.05)
    #expect(appliedShort.project.aspectPreset == .shortForm9x16)
    #expect(abs(appliedShort.project.cropFocusX - 0.35) < 0.001)
    #expect(appliedShort.project.clips.count == 2)
    // 후킹 오프닝의 자막("마무리 문장")이 0~3초에 리매핑되어야 합니다.
    let hookCue = appliedShort.project.subtitleTracks[0].cues.first { $0.text == "마무리 문장" }
    #expect(hookCue != nil)
    #expect(abs((hookCue?.startTime ?? -1) - 0.0) < 0.05)
}

@Test func videoFormatCommandBuilderGeneratesValidArgumentsForRemuxTranscodeAudioAndGIF() {
    // 1) Apple 무손실 리먹스: HEVC(hev1) -> MP4(hvc1) + faststart
    let remuxArgs = VideoFormatCommandBuilder.buildArguments(
        inputPath: "/tmp/in.mkv",
        outputPath: "/tmp/out.mp4",
        options: VideoFormatQuickPreset.appleLosslessRemux.options,
        sourceVideoCodec: "hevc",
        sourceAudioCodec: "aac"
    )
    #expect(remuxArgs.contains("-c:v"))
    #expect(remuxArgs.contains("copy"))
    #expect(remuxArgs.contains("-tag:v"))
    #expect(remuxArgs.contains("hvc1"))
    #expect(remuxArgs.contains("+faststart"))

    // 2) WebM 변환 시 컨테이너 호환 코덱(VP9 + libopus) 자동 강제
    var webmOpts = VideoFormatConversionOptions(container: .webm, codec: .h264VideoToolbox, quality: .balanced, resolution: .p720)
    webmOpts.normalizeForContainer()
    #expect(webmOpts.codec == .vp9)
    let webmArgs = VideoFormatCommandBuilder.buildArguments(inputPath: "/tmp/in.mp4", outputPath: "/tmp/out.webm", options: webmOpts)
    #expect(webmArgs.contains("libvpx-vp9"))
    #expect(webmArgs.contains("libopus"))
    #expect(webmArgs.contains("scale=-2:'min(ih,720)'"))

    // 3) 오디오 추출(M4A)
    let audioArgs = VideoFormatCommandBuilder.buildArguments(
        inputPath: "/tmp/in.mp4",
        outputPath: "/tmp/out.m4a",
        options: VideoFormatQuickPreset.extractM4A.options
    )
    #expect(audioArgs.contains("-vn"))
    #expect(audioArgs.contains("aac_at"))

    // 4) GIF 팔레트 필터
    let gifArgs = VideoFormatCommandBuilder.buildArguments(
        inputPath: "/tmp/in.mp4",
        outputPath: "/tmp/out.gif",
        options: VideoFormatQuickPreset.animatedGIF.options
    )
    #expect(gifArgs.contains("-an"))
    #expect(gifArgs.contains { $0.contains("palettegen") && $0.contains("paletteuse") })
}

@Test func videoFormatProgressParserExtractsProgressFractionSpeedAndCompletion() {
    let chunk = """
    frame=360
    fps=120.0
    out_time_us=15000000
    speed=4.25x
    progress=continue
    """
    let snap = VideoFormatProgressParser.parse(lines: chunk, totalDuration: 60.0)
    #expect(snap != nil)
    #expect(abs((snap?.fraction ?? 0) - 0.25) < 0.001)
    #expect(abs((snap?.speedMultiplier ?? 0) - 4.25) < 0.001)
    #expect(snap?.isFinished == false)

    let endSnap = VideoFormatProgressParser.parse(lines: "progress=end\n", totalDuration: 60.0)
    #expect(endSnap?.isFinished == true)
    #expect(endSnap?.fraction == 1.0)
}

@Test func assExporterAppliesKeywordHighlightsAndVisualSearchRanksMatches() {
    let cue = EditableSubtitleCue(
        startTime: 2.0,
        endTime: 5.0,
        text: "오늘 핵심 기능은 자동 편집입니다",
        highlightedKeywords: ["핵심 기능", "자동 편집"]
    )
    let track = EditableSubtitleTrack(name: "KO", language: "ko", isVisible: true, cues: [cue])
    let ass = ASSSubtitleExporter.ass(tracks: [track])
    #expect(ass.contains("{\\b1\\c&H000AD6FF&\\fscx108\\fscy108}핵심 기능{\\r}"))
    #expect(ass.contains("{\\b1\\c&H000AD6FF&\\fscx108\\fscy108}자동 편집{\\r}"))

    let scenes = [
        VisualSceneIndexEntry(time: 5.0, description: "실내 · 화자 1명", tags: ["indoor", "person"]),
        VisualSceneIndexEntry(time: 15.0, description: "야외 · 자연 · 하늘", tags: ["outdoor", "nature", "sky"]),
        VisualSceneIndexEntry(time: 25.0, description: "실내 · 컴퓨터/화면 · 텍스트", tags: ["indoor", "computer", "screen"])
    ]
    let computerMatches = AIEditVisualSearch.search("실내 컴퓨터", in: scenes)
    #expect(computerMatches.first?.time == 25.0)
    let outdoorMatches = AIEditVisualSearch.search("야외", in: scenes)
    #expect(outdoorMatches.count == 1)
    #expect(outdoorMatches[0].time == 15.0)
}

@Test func aiAudioAdvisorRecommendsLoudnormAndExecutorAppliesKeywordsAndAudio() throws {
    let cue = EditableSubtitleCue(startTime: 0.0, endTime: 24.0, text: "매우 빽빽한 대사 구간 핵심 포인트 설명")
    let track = EditableSubtitleTrack(name: "KO", language: "ko", isVisible: true, cues: [cue])
    let bgm = AudioBGMTrack(sourcePath: "/tmp/bgm.mp3", sourceDuration: 60.0, volume: 0.5, duckDuringSubtitles: false, duckingFactor: 0.5)
    let clip = VideoClipSegment(sourcePath: "/tmp/talk.mp4", sourceDuration: 30.0)
    let project = VideoEditProject(title: "Talk", clips: [clip], subtitleTracks: [track], bgmTrack: bgm)

    // 대사 밀도 80% -> BGM 22%, 덕킹 28%, -16 LUFS 정규화 권장
    let masteringPlan = AIEditAudioAdvisor.buildMasteringPlan(project: project, signals: nil)
    let appliedAudio = AIEditPlanExecutor.apply(masteringPlan, to: project)
    #expect(appliedAudio.appliedCount == 1)
    #expect(appliedAudio.project.exportOptions.normalizeLoudness == true)
    #expect(appliedAudio.project.bgmTrack?.duckDuringSubtitles == true)
    #expect(abs((appliedAudio.project.bgmTrack?.volume ?? 0) - 0.22) < 0.01)
    #expect(abs((appliedAudio.project.bgmTrack?.duckingFactor ?? 0) - 0.28) < 0.01)

    // LLM JSON highlightKeywords + configureAudio 파싱 & 실행 검증
    let rawJSON = """
    {
      "summary": "키워드 강조 및 오디오 마스터링",
      "operations": [
        { "type": "highlightKeywords", "cueIndex": 1, "keywords": ["핵심 포인트"], "reason": "시선 집중" },
        { "type": "configureAudio", "normalizeLoudness": true, "ducking": true, "volume": 0.24, "duckingFactor": 0.30, "reason": "음량 보정" }
      ]
    }
    """
    let parsed = try AIEditPlanParser.parse(rawOutput: rawJSON, project: project)
    let executed = AIEditPlanExecutor.apply(parsed, to: project)
    #expect(executed.appliedCount == 2)
    #expect(executed.project.subtitleTracks[0].cues[0].highlightedKeywords == ["핵심 포인트"])
    #expect(executed.project.exportOptions.normalizeLoudness == true)
}

@Test func aiEditStyleProfilePromptInjectionAndLegacyCueDecodingStayBackwardsCompatible() throws {
    // 기존 버전 JSON(highlightedKeywords·normalizeLoudness 필드 없음) 역직렬화 호환성 확인
    let legacyCueJSON = #"{"startTime":1.0,"endTime":3.5,"text":"구버전 자막"}"#
    let decodedCue = try JSONDecoder().decode(EditableSubtitleCue.self, from: Data(legacyCueJSON.utf8))
    #expect(decodedCue.text == "구버전 자막")
    #expect(decodedCue.highlightedKeywords.isEmpty)

    let legacyExportJSON = #"{"mode":"burnInMP4","codec":"h264","subtitleFileFormat":"srt","alsoSaveSRTSidecar":true}"#
    let decodedExport = try JSONDecoder().decode(VideoEditExportOptions.self, from: Data(legacyExportJSON.utf8))
    #expect(decodedExport.normalizeLoudness == false)

    // 스타일 프로필 + 비주얼 장면 인덱스가 프롬프트에 정상 주입되는지 확인
    let clip = VideoClipSegment(sourcePath: "/tmp/v.mp4", sourceDuration: 90.0)
    let project = VideoEditProject(title: "StyleTest", clips: [clip])
    let profile = VideoEditSignalProfile(
        sourcePath: "/tmp/v.mp4",
        duration: 90.0,
        visualScenes: [VisualSceneIndexEntry(time: 12.0, description: "야외 · 산책", tags: ["outdoor"])]
    )
    let style = AIEditStyleProfile.builtInProfiles[1] // 빠른 템포 쇼츠
    let prompt = AIEditPromptBuilder.buildPrompt(
        project: project,
        signals: profile,
        recipe: .shortFormHighlights,
        userInstruction: "야외 장면 위주로 뽑아줘",
        styleProfile: style
    )
    #expect(prompt.user.contains("EDITING STYLE PROFILE: 빠른 템포 쇼츠"))
    #expect(prompt.user.contains("VISUAL SCENE INDEX"))
    #expect(prompt.user.contains("야외 · 산책"))
}

@Test func textBasedCueCutWaveformDownsampleAndPrivacyBoxesWorkCorrectly() throws {
    // 1) 텍스트 기반 컷 편집: 대사 구간 삭제 및 후속 자막 리플 확인
    let cue1 = EditableSubtitleCue(startTime: 1.0, endTime: 4.0, text: "인트로")
    let cue2 = EditableSubtitleCue(startTime: 5.0, endTime: 10.0, text: "삭제할 NG 대사")
    let cue3 = EditableSubtitleCue(startTime: 12.0, endTime: 15.0, text: "본론 설명")
    let track = EditableSubtitleTrack(name: "KO", language: "ko", isVisible: true, cues: [cue1, cue2, cue3])
    let clip = VideoClipSegment(sourcePath: "/tmp/t.mp4", sourceDuration: 20.0)
    let project = VideoEditProject(title: "TextCut", clips: [clip], subtitleTracks: [track])

    let cut = EditTimelineEngine.cutVideoForCue(in: project, trackID: track.id, cueID: cue2.id, rippleSubtitles: true)
    #expect(abs(cut.totalDuration - 15.0) < 0.05)
    let shiftedCue3 = cut.subtitleTracks[0].cues.first { $0.text == "본론 설명" }
    #expect(shiftedCue3 != nil)
    #expect(abs((shiftedCue3?.startTime ?? 0) - 7.0) < 0.05)

    // 2) PCM16 오디오 파형 다운샘플링 (무음 구간 0, 피크 구간 ~1)
    var samples: [Int16] = Array(repeating: 0, count: 100) + Array(repeating: 16384, count: 100)
    let pcm = Data(bytes: &samples, count: samples.count * MemoryLayout<Int16>.size)
    let peaks = EditTimelineEngine.downsamplePCM16ToWaveform(pcm, bucketCount: 4)
    #expect(peaks.count == 4)
    #expect(peaks[0] == 0)
    #expect(peaks[2] > 0.8)

    // 3) 프라이버시 블러 활성 박스 필터링 + 레거시 프로젝트 JSON 하위 호환
    let box = TimedPrivacyBox(startTime: 2.0, endTime: 4.0, rect: NormalizedPrivacyRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3), kind: .face)
    let cfg = PrivacyBlurConfig(isEnabled: true, style: .mosaic, intensity: 0.7, boxes: [box])
    #expect(EditTimelineEngine.activePrivacyBoxes(in: cfg, at: 3.0).count == 1)
    #expect(EditTimelineEngine.activePrivacyBoxes(in: cfg, at: 5.0).isEmpty)

    let legacyProjectJSON = #"{"title":"Legacy","clips":[],"subtitleTracks":[]}"#
    let decodedProj = try JSONDecoder().decode(VideoEditProject.self, from: Data(legacyProjectJSON.utf8))
    #expect(decodedProj.dubbingTrack == nil)
    #expect(decodedProj.privacyBlur.isEnabled == false)
    #expect(decodedProj.mediaBin.isEmpty)
    #expect(decodedProj.overlayClips.isEmpty)
    #expect(decodedProj.useProxiesForPreview == true)
}

@Test func multiVideoPhaseABMediaBinOverlaysAndFilterGraphWorkCorrectly() throws {
    // Phase A: 4K 및 hev1 프록시 권장 판정 + 인/아웃 구간
    let fourK = MediaBinAsset(sourcePath: "/tmp/cam4k.mp4", role: .aRoll, duration: 40.0, width: 3840, height: 2160, codecName: "hevc (hvc1)", inPoint: 5.0, outPoint: 20.0)
    let hd = MediaBinAsset(sourcePath: "/tmp/broll.mp4", role: .bRoll, duration: 10.0, width: 1920, height: 1080, codecName: "h264")
    #expect(fourK.recommendsProxy)
    #expect(fourK.resolutionBadge == "4K")
    #expect(abs(fourK.selectedDuration - 15.0) < 0.001)
    #expect(!hd.recommendsProxy)

    // Phase B: V2 오버레이 활성 판정 · 배치 프레임 · FFmpeg filter_complex 생성
    let ov1 = VideoOverlayClip(
        sourcePath: "/tmp/broll.mp4",
        sourceDuration: 10.0,
        sourceStart: 1.0,
        sourceEnd: 5.0,
        timelineStart: 3.0,
        layout: .pipBottomRight,
        pipScale: 0.30,
        opacity: 0.9
    )
    let ov2 = VideoOverlayClip(
        sourcePath: "/tmp/logo.png",
        sourceDuration: 5.0,
        sourceStart: 0,
        sourceEnd: 5.0,
        timelineStart: 0.0,
        layout: .splitLeftRight
    )
    #expect(ov2.isImage)
    #expect(MultiVideoEngine.activeOverlays(in: [ov1, ov2], at: 4.0).count == 2)
    #expect(MultiVideoEngine.activeOverlays(in: [ov1, ov2], at: 6.5).count == 1)

    let pipFrame = MultiVideoEngine.normalizedFrame(for: ov1)
    #expect(pipFrame.x > 0.6 && pipFrame.y > 0.6 && abs(pipFrame.width - 0.30) < 0.001)

    let graph = MultiVideoEngine.buildOverlayFilterGraph(
        baseLabel: "vbase",
        overlays: [ov1, ov2],
        inputIndexStart: 1,
        outputWidth: 1920,
        outputHeight: 1080
    )
    #expect(graph.filters.count == 4)
    #expect(graph.outputLabel == "vcomp1")
    #expect(graph.filters.joined(separator: ";").contains("overlay="))
    #expect(graph.filters.joined(separator: ";").contains("between(t,3.000,7.000)"))
}

@Test func multiVideoPhaseCMulticamAudioSyncSmartSwitchAndMaterializationWork() {
    // 1) 오디오 교차 상관(Cross-Correlation): target이 reference보다 +1.2초 늦게 시작 (50Hz -> 60샘플 이동)
    var ref = [Float](repeating: 0.02, count: 400)
    for i in 120..<150 { ref[i] = Float(sin(Double(i - 120) * 0.4) * 0.5 + 0.5) }
    for i in 220..<245 { ref[i] = 0.85 }
    // target[k] == ref[k + 60] 이면 ref[i]와 tgt[i - 60]가 일치 -> lag = +60 (+1.2초)
    var tgt = [Float](repeating: 0.02, count: 400)
    for k in 0..<(400 - 60) {
        tgt[k] = ref[k + 60]
    }
    let sync = MultiVideoEngine.computeAudioOffset(referenceEnvelope: ref, targetEnvelope: tgt, sampleRate: 50.0, maxLagSeconds: 5.0)
    #expect(abs(sync.offsetSeconds - 1.2) <= 0.04)
    #expect(sync.confidence > 0.85)

    // 2) AI SmartSwitch: 0~5초 CAM1 발화, 5~10초 CAM2 발화 (4Hz = 40샘플)
    let env1: [Float] = Array(repeating: 0.8, count: 20) + Array(repeating: 0.05, count: 20)
    let env2: [Float] = Array(repeating: 0.05, count: 20) + Array(repeating: 0.85, count: 20)
    let cam1 = MulticamAngle(label: "CAM 1", sourcePath: "/tmp/c1.mp4", duration: 10.0, audioOffsetSeconds: 0.0, energyEnvelope: env1)
    let cam2 = MulticamAngle(label: "CAM 2", sourcePath: "/tmp/c2.mp4", duration: 10.0, audioOffsetSeconds: 0.0, energyEnvelope: env2)

    let cuts = MultiVideoEngine.generateSmartSwitchCuts(angles: [cam1, cam2], envelopeHz: 4.0, minHoldSeconds: 2.0)
    #expect(cuts.count == 2)
    #expect(cuts[0].angleIndex == 0)
    #expect(cuts[1].angleIndex == 1)
    #expect(cuts[1].timelineTime >= 4.5 && cuts[1].timelineTime <= 6.0)

    // 3) V1 타임라인 클립 실체화
    let session = MulticamSession(name: "Test", angles: [cam1, cam2], cuts: cuts, isAudioSynced: true)
    let materialized = MultiVideoEngine.materializeMulticamClips(session: session)
    #expect(materialized.count == 2)
    #expect(materialized[0].sourcePath == "/tmp/c1.mp4")
    #expect(materialized[1].sourcePath == "/tmp/c2.mp4")
    #expect(abs(materialized.reduce(0) { $0 + $1.effectiveDuration } - 10.0) < 0.2)
}

@Test func multiVideoPhaseDLLMMultiClipPlanParsingAndApplicationWork() throws {
    let aRoll = MediaBinAsset(sourcePath: "/tmp/a.mp4", role: .aRoll, duration: 30.0, transcriptSummary: "제품의 핵심 장점을 소개합니다")
    let bRoll = MediaBinAsset(sourcePath: "/tmp/b.mp4", role: .bRoll, duration: 12.0, visualTags: ["laptop", "desk"])

    let llmOutput = """
    <think>select best segment and overlay b-roll</think>
    ```json
    {
      "title": "제품 하이라이트",
      "summary": "메인 설명 위에 노트북 B-Roll을 얹었습니다.",
      "v1Clips": [
        { "assetId": "\(aRoll.id.uuidString)", "sourceStart": 2.0, "sourceEnd": 14.0, "reason": "핵심 설명" }
      ],
      "v2Overlays": [
        { "assetId": "\(bRoll.id.uuidString)", "sourceStart": 1.0, "sourceEnd": 5.0, "timelineStart": 3.0, "layout": "fullCutaway", "reason": "제품 클로즈업" }
      ]
    }
    ```
    """

    let plan = try MultiVideoEngine.parseMultiClipAssemblyPlan(rawText: llmOutput, assets: [aRoll, bRoll])
    #expect(plan.title == "제품 하이라이트")
    #expect(plan.v1Clips.count == 1)
    #expect(plan.v2Overlays.count == 1)
    #expect(abs(plan.estimatedDuration - 12.0) < 0.01)

    var project = VideoEditProject(title: "Demo", mediaBin: [aRoll, bRoll])
    MultiVideoEngine.applyMultiClipPlan(plan, to: &project)
    #expect(project.clips.count == 1)
    #expect(project.overlayClips.count == 1)
    #expect(project.overlayClips[0].layout == .fullCutaway)
    #expect(project.hasActiveVideoFilters)

    // 휴리스틱 폴백 테스트
    let heuristic = MultiVideoEngine.buildHeuristicMultiClipPlan(assets: [aRoll, bRoll], targetSeconds: 20)
    #expect(heuristic.v1Clips.count == 1)
    #expect(heuristic.v2Overlays.count == 1)
}

@Test func editorAssetBankEngineInfersCategoriesDeduplicatesFiltersAndRoundTripsJSON() throws {
    #expect(EditorAssetBankEngine.inferCategory(for: "channel_intro_4k.mp4", kind: .video) == VideoBankCategory.intro.rawValue)
    #expect(EditorAssetBankEngine.inferCategory(for: "subscribe_logo.png", kind: .video, isImage: true) == VideoBankCategory.overlay.rawValue)
    #expect(EditorAssetBankEngine.inferCategory(for: "warm_lofi_chill.mp3", kind: .bgm) == BGMBankCategory.chill.rawValue)
    #expect(EditorAssetBankEngine.inferCategory(for: "whoosh_sfx.wav", kind: .bgm) == BGMBankCategory.sfx.rawValue)

    let v1 = EditorBankItem(kind: .video, sourcePath: "/tmp/intro.mp4", categoryRaw: VideoBankCategory.intro.rawValue, isFavorite: false, duration: 4.0, width: 3840, height: 2160, useCount: 1)
    let v2 = EditorBankItem(kind: .video, sourcePath: "/tmp/broll.mp4", categoryRaw: VideoBankCategory.bRoll.rawValue, tags: ["cafe"], isFavorite: true, duration: 8.0, width: 1920, height: 1080, useCount: 5)
    let v2Dup = EditorBankItem(kind: .video, sourcePath: "/tmp/broll.mp4", duration: 8.0)
    let b1 = EditorBankItem(kind: .bgm, sourcePath: "/tmp/lofi.m4a", categoryRaw: BGMBankCategory.chill.rawValue, isFavorite: true, duration: 20.0)

    let merged = EditorAssetBankEngine.merge(existing: [v1, v2], incoming: [v2Dup, b1])
    #expect(merged.count == 3)

    let videos = EditorAssetBankEngine.filter(items: merged, kind: .video)
    #expect(videos.count == 2)
    #expect(videos[0].id == v2.id) // 즐겨찾기 + 사용 빈도 우선 정렬
    #expect(v1.resolutionBadge == "4K")

    let searchHit = EditorAssetBankEngine.filter(items: merged, kind: .video, searchQuery: "cafe")
    #expect(searchHit.count == 1 && searchHit[0].id == v2.id)

    let bgms = EditorAssetBankEngine.filter(items: merged, kind: .bgm, categoryRaw: BGMBankCategory.chill.rawValue, favoritesOnly: true)
    #expect(bgms.count == 1 && bgms[0].id == b1.id)

    let snapshot = EditorAssetBankSnapshot(items: merged)
    let encoded = try JSONEncoder().encode(snapshot)
    let decoded = try JSONDecoder().decode(EditorAssetBankSnapshot.self, from: encoded)
    #expect(decoded.items == merged)
}

@Test func subtitleEffectsEvaluatorPresetsASSTagsAndVideoTransitionsWorkCorrectly() throws {
    // 1) 자막 애니메이션 프레임 평가 (페이드 · 팝 · 타자기 · 노래방)
    let cue = EditableSubtitleCue(startTime: 2.0, endTime: 6.0, text: "안녕 멋진 세상")

    let fadeStyle = SubtitleRenderStyle(animation: .fade, animationDuration: 0.4)
    let fadeStart = SubtitleEffectEvaluator.evaluate(cue: cue, style: fadeStyle, at: 2.0)
    let fadeMid = SubtitleEffectEvaluator.evaluate(cue: cue, style: fadeStyle, at: 4.0)
    #expect(fadeStart.opacity < 0.05 && fadeMid.opacity > 0.99)

    let popStyle = SubtitleStylePreset.youtubeVariety.style
    let popMidIn = SubtitleEffectEvaluator.evaluate(cue: cue, style: popStyle, at: 2.13)
    #expect(popMidIn.scale > 1.0)

    let typeStyle = SubtitleStylePreset.typewriterNote.style
    let typeEarly = SubtitleEffectEvaluator.evaluate(cue: cue, style: typeStyle, at: 2.4)
    let typeLate = SubtitleEffectEvaluator.evaluate(cue: cue, style: typeStyle, at: 5.5)
    #expect(typeEarly.displayText.count < typeLate.displayText.count)
    #expect(typeLate.displayText == "안녕 멋진 세상")

    let karaokeStyle = SubtitleStylePreset.shortsKaraoke.style
    let k0 = SubtitleEffectEvaluator.evaluate(cue: cue, style: karaokeStyle, at: 2.2)
    let k2 = SubtitleEffectEvaluator.evaluate(cue: cue, style: karaokeStyle, at: 5.4)
    #expect(k0.activeWordIndex == 0 && k2.activeWordIndex == 2)

    // 2) ASS 오버라이드 태그 출력 검증 (노래방 \kf, 네온 \blur4, 슬라이드 \move)
    let neonTrack = EditableSubtitleTrack(name: "Neon", style: SubtitleStylePreset.cyberNeon.style, cues: [cue])
    let neonASS = ASSSubtitleExporter.ass(tracks: [neonTrack])
    #expect(neonASS.contains("\\blur4"))
    #expect(neonASS.contains("\\fad("))

    let karaokeTrack = EditableSubtitleTrack(name: "Karaoke", style: karaokeStyle, cues: [cue])
    let karaokeASS = ASSSubtitleExporter.ass(tracks: [karaokeTrack])
    #expect(karaokeASS.contains("\\kf"))

    // 3) 레거시 SubtitleRenderStyle JSON 하위 호환
    let legacyStyleJSON = ##"{"fontName":"Menlo","fontSize":20,"isBold":true,"isItalic":false,"textColorHex":"#FFFFFF","outlineColorHex":"#000000","outlineWidth":1,"backgroundColorHex":"#000000","backgroundOpacity":0.5,"positionY":0.85}"##
    let decodedStyle = try JSONDecoder().decode(SubtitleRenderStyle.self, from: Data(legacyStyleJSON.utf8))
    #expect(decodedStyle.animation == .none && decodedStyle.visualEffect == .classic)

    // 4) 영상 전환 효과 프리뷰 구간 판정 & FFmpeg xfade 그래프 생성
    let c1 = VideoClipSegment(sourcePath: "/tmp/c1.mp4", sourceDuration: 10.0)
    let c2 = VideoClipSegment(
        sourcePath: "/tmp/c2.mp4",
        sourceDuration: 10.0,
        transitionIn: VideoClipTransition(type: .wipeLeft, duration: 0.8)
    )
    let placements = EditTimelineEngine.clipPlacements(in: [c1, c2])
    let midTransition = VideoTransitionEngine.activePreviewState(placements: placements, at: 10.0)
    #expect(midTransition?.type == .wipeLeft)
    #expect(abs((midTransition?.progress ?? 0) - 0.5) < 0.02)
    #expect(VideoTransitionEngine.activePreviewState(placements: placements, at: 5.0) == nil)

    let graph = VideoTransitionEngine.buildFFmpegXfadeGraph(
        clipDurations: [10.0, 10.0],
        transitions: [c1.transitionIn, c2.transitionIn],
        hasAudio: true
    )
    #expect(graph != nil)
    #expect(graph!.filterComplex.contains("xfade=transition=wipeleft:duration=0.800:offset=9.200"))
    #expect(graph!.filterComplex.contains("acrossfade=d=0.800"))
}

@Test func editorLayerPersistenceAndLegacyMix() throws {
    let music = AudioBGMTrack(sourcePath: "/music.wav", sourceDuration: 12)
    let fx = AudioBGMTrack(sourcePath: "/fx.wav", sourceDuration: 3, timelineStart: 2, isLooping: false)
    let top = VideoOverlayClip(sourcePath: "/top.mov", sourceDuration: 6, layerOrder: 3)
    let bottom = VideoOverlayClip(sourcePath: "/bottom.mov", sourceDuration: 3, layerOrder: 1)
    var project = VideoEditProject(overlayClips: [top, bottom], audioTracks: [fx], bgmTrack: music)
    project.exportOptions.codec = .av1
    let data = try JSONEncoder().encode(project)
    let loaded = try JSONDecoder().decode(VideoEditProject.self, from: data)
    #expect(loaded.mixTracks == [music, fx])
    #expect(loaded.videoLayers == [bottom, top])
    #expect(loaded.exportOptions.codec.requiresFFmpeg)
    var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    legacy.removeValue(forKey: "audioTracks")
    let old = try JSONDecoder().decode(VideoEditProject.self, from: JSONSerialization.data(withJSONObject: legacy))
    #expect(old.mixTracks == [music])
}

@Test func modelCatalogOrdersDatedModelsAndDeduplicates() throws {
    let data = Data(#"{"data":[{"id":"old","created":10},{"id":"new","created":30},{"id":"new"},{"id":"other","created":"unknown"},{"id":""}]}"#.utf8)
    #expect(try ExternalLLMClient.parseModelList(data) == ["new", "old", "other"])
}

@Test func editingRuntimeUsesIndependentServerAndSharedModelFiles() {
    let editing = ManagedRuntimeRole.editing
    #expect(Set(ManagedRuntimeRole.allCases.map(\.port)).count == ManagedRuntimeRole.allCases.count)
    #expect(editing.port == 18884)
    #expect(editing.catalogRole == .translation)
    #expect(editing.executable == "llama-server")
    #expect(editing.customFileExtension == "gguf")
    #expect(ManagedRuntimeRole.translation.port == 18883)
}

@Test func editPromptReductionKeepsTaskAndTimelineCoverage() throws {
    let cues = (0..<2616).map { i in
        EditableSubtitleCue(startTime: Double(i), endTime: Double(i + 1), text: "테스트 문장 번호 \(i)")
    }
    let project = VideoEditProject(subtitleTracks: [EditableSubtitleTrack(name: "대본", cues: cues)])
    let prompt = AIEditPromptBuilder.buildPrompt(project: project, signals: nil, recipe: .summaryRoughCut,
        userInstruction: "마지막 장면을 꼭 포함해 주세요", targetDurationSeconds: 30)
    let shorter = try #require(AIEditPromptBuilder.reducedPrompt(prompt.user))
    #expect(shorter.count < prompt.user.count)
    #expect(shorter.contains("[1 0.0-1.0]"))
    #expect(shorter.contains("30 seconds"))
    #expect(shorter.hasSuffix("마지막 장면을 꼭 포함해 주세요"))
    let last = try #require(prompt.user.split(separator: "\n").last { $0.hasPrefix("[") })
    #expect(shorter.contains(last))
    #expect(AIEditPromptBuilder.reducedPrompt("=== EDIT TASK ===\n[사용자 요청]\n[그대로 유지]") == nil)
}

@Test func hubModelPageAndRepositoryInput() {
    #expect(HuggingFaceGGUF.repositoryID(" a-b/Chat_GGUF ") == "a-b/Chat_GGUF")
    #expect(HuggingFaceGGUF.repositoryID("https://huggingface.co/team/model/tree/main") == "team/model")
    #expect(HuggingFaceGGUF.repositoryID("https://huggingface.co.example/team/model") == nil)
    #expect(HuggingFaceGGUF.repositoryID("../test") == nil)
    #expect(HuggingFaceGGUF.repositoryID("Chat") == nil)
}

@Test func hubGGUFFilesArePinnedVerifiedAndStoredByDigest() throws {
    let sha = String(repeating: "a", count: 64)
    let rev = String(repeating: "b", count: 40)
    let names = ["../outside.gguf", "part-00001-of-00002.gguf", "mmproj-clip.gguf", "bad.txt",
                 "weights/my model #1.gguf", "same-hash.gguf"]
    var metadata: [String: Any] = [
        "id": "team/Model", "sha": rev, "gated": false,
        "siblings": names.map { ["rfilename": $0, "lfs": ["size": 123, "sha256": sha]] as [String: Any] }
    ]
    let files = try HuggingFaceGGUF.parseFiles(JSONSerialization.data(withJSONObject: metadata))
    #expect(files.count == 1)
    let file = try #require(files.first)
    #expect(file.path == "weights/my model #1.gguf")
    #expect(file.model.url.absoluteString == "https://huggingface.co/team/Model/resolve/\(rev)/weights/my%20model%20%231.gguf")
    #expect(file.model.filename == "hf-\(sha).gguf")
    #expect(file.model.role == .translation)
    #expect(file.model.sha256 == sha)
    #expect(try JSONDecoder().decode(HubGGUF.self, from: JSONEncoder().encode(file)) == file)
    metadata["gated"] = "manual"
    #expect(throws: (any Error).self) {
        try HuggingFaceGGUF.parseFiles(JSONSerialization.data(withJSONObject: metadata))
    }
}

@Test func hubDownloadRequiresGGUFHeaderEvenWhenDigestMatches() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let temporary = root.appending(path: "fixture")
    try Data("hello".utf8).write(to: temporary)
    let file = HubGGUF(repository: "org/weights", revision: String(repeating: "1", count: 40),
                       path: "model.gguf", bytes: 5,
                       sha256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    let store = ManagedRuntimeModelStore(root: root)
    #expect(file.isValid)
    #expect(throws: VideoLingoError.self) { try store.finalize(temporary, model: file.model) }
    #expect(!store.installed(file.model))
    #expect(!FileManager.default.fileExists(atPath: store.file(file.model).path))
}

@Test func detachedAudioPreservesSourceRangeAndRestoresSplitClips() throws {
    let lead = VideoClipSegment(sourcePath: "/lead.mp4", sourceDuration: 2)
    var clip = VideoClipSegment(sourcePath: "/main.mp4", sourceDuration: 12, sourceStart: 3, sourceEnd: 11)
    clip.playbackRate = 2
    clip.volume = 0.7
    typealias Engine = EditTimelineEngine
    let project = VideoEditProject(clips: [lead, clip])
    let result = Engine.detachAudio(in: project, clipID: clip.id)
    let track = try #require(result.audioTracks.first)
    #expect(result.clips[1].isMuted && !track.isMuted)
    #expect(track.timelineStart == 2 && track.timelineEnd == 6)
    #expect(track.sourceTime(at: 3) == 5 && track.sourceTime(at: 6) == nil)
    #expect(track.volume == 0.7 && !track.isLooping)
    #expect(Engine.detachAudio(in: result, clipID: clip.id) == result)
    #expect(Engine.cutAudio(in: result, trackID: track.id, at: 2, action: .split) == result)
    let split = Engine.cutAudio(in: result, trackID: track.id, at: 4, action: .split)
    #expect(split.audioTracks.map(\.sourceStart) == [3, 7])
    #expect(split.audioTracks.map(\.sourceEnd) == [7, 11])
    #expect(split.audioTracks.map(\.timelineStart) == [2, 4])
    let saved = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(split))
    let video = Engine.splitClip(in: saved, at: 3).project
    let restored = Engine.removeAudio(in: video, trackID: track.id, restoreOriginal: true)
    #expect(restored.clips.count == 3 && restored.audioTracks.isEmpty)
    #expect(restored.clips.allSatisfy { $0.detachedAudioID == nil && !$0.isMuted })
}

@Test func overlayAudioTrimsAndDeletesIndependently() throws {
    let image = VideoOverlayClip(sourcePath: "/still.png", sourceDuration: 3)
    let layer = VideoOverlayClip(sourcePath: "/movie.mov", sourceDuration: 6, sourceStart: 1, timelineStart: 2)
    typealias Engine = EditTimelineEngine
    let project = VideoEditProject(overlayClips: [image, layer])
    #expect(Engine.detachAudio(in: project, clipID: image.id) == project)
    let detached = Engine.detachAudio(in: project, clipID: layer.id)
    let track = try #require(detached.audioTracks.first)
    #expect(track.isMuted && track.volume == 1)
    let front = Engine.cutAudio(in: detached, trackID: track.id, at: 3, action: .trimStart)
    let back = Engine.cutAudio(in: front, trackID: track.id, at: 5, action: .trimEnd)
    #expect(back.audioTracks[0].sourceStart == 2 && back.audioTracks[0].sourceEnd == 4)
    #expect(back.overlayClips == detached.overlayClips)
    let deleted = Engine.removeAudio(in: back, trackID: track.id, restoreOriginal: false)
    #expect(deleted.overlayClips[1].detachedAudioID == nil && deleted.overlayClips[1].isMuted)
}

@Test func legacyFullAudioTrackLoopsWithoutSourceRange() throws {
    let track = AudioBGMTrack(sourcePath: "/old.wav", sourceDuration: 4, timelineStart: 1, isLooping: true)
    let data = try JSONEncoder().encode(track)
    #expect(!String(decoding: data, as: UTF8.self).contains("segment"))
    let old = try JSONDecoder().decode(AudioBGMTrack.self, from: data)
    #expect(old.sourceTime(at: 6) == 1 && !old.canCut(at: 2))
}

@Test func webPlaybackHandlesSeekingAndFolderPrivacy() {
    #expect(PlaybackRange.parse("bytes=0-1", length: 8000) == 0..<2)
    #expect(PlaybackRange.parse("bytes=2-", length: 8000) == 2..<8000)
    #expect(PlaybackRange.parse("bytes=-400", length: 8000) == 7600..<8000)
    #expect(PlaybackRange.parse("bytes=7-9999", length: 10) == 7..<10)
    for invalid in ["bytes=10-", "bytes=9-8", "bytes=0-3,4-5", "bytes=-", "bytes=-0", "bytes=+1-2"] {
        #expect(PlaybackRange.parse(invalid, length: 10) == nil)
    }
    let file = URL(fileURLWithPath: "/Users/private/Films/Seoul/Day 2/sample.mp4")
    #expect(PlaybackFolders.labels(for: file, root: URL(fileURLWithPath: "/Users/private/Films")) == ["Films", "Seoul", "Day 2"])
    #expect(PlaybackFolders.labels(for: file, root: nil) == ["Day 2"])
    #expect(PlaybackFolders.labels(for: file, root: URL(fileURLWithPath: "/Users/private/Film")) == ["Day 2"])
}

@Test func webPlaybackPairsTimedTranslationsAndFallsBackToOriginal() {
    let job = UUID()
    let source = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 0, endTime: 4, text: "Hi\nBye",
        cues: [TranscriptCue(startTime: 0, endTime: 1, text: "Hi"), TranscriptCue(startTime: 3, endTime: 4, text: "Bye")])
    let last = TranscriptSegment(jobID: job, chunkIndex: 1, startTime: 4, endTime: 6, text: "Last")
    let ko = TranslationSegment(transcriptID: source.id, jobID: job, targetLanguage: "ko", text: "안녕\n잘 가")
    let captions = PlaybackCaptions(transcript: [last, source], translations: [ko])
    #expect(captions.original.map(\.text) == ["Hi", "Bye", "Last"])
    #expect(captions.translations["ko"]?.map(\.text) == ["안녕", "잘 가", "Last"])
    #expect(captions.translations["ko"]?.map(\.startTime) == [0, 3, 4])
}

@Test func multichannelVideoCutsAndAudioSoloPersist() throws {
    let ov = VideoOverlayClip(sourcePath: "/overlay.mov", sourceDuration: 10, sourceStart: 1, sourceEnd: 9, timelineStart: 3)
    var other = VideoOverlayClip(sourcePath: "/hide.mov", sourceDuration: 10, layerOrder: 1)
    other.videoHidden = true
    var a = AudioBGMTrack(sourcePath: "/one.wav", sourceDuration: 5)
    a.isSolo = true
    let b = AudioBGMTrack(sourcePath: "/two.wav", sourceDuration: 5)
    let bgm = AudioBGMTrack(sourcePath: "/bgm.wav", sourceDuration: 5)
    let project = VideoEditProject(overlayClips: [ov, other], audioTracks: [a, b], bgmTrack: bgm)
    let split = EditTimelineEngine.cutOverlay(in: project, id: ov.id, at: 5, action: .split)
    let saved = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(split))
    #expect(saved.videoLayers.map(\.timelineStart) == [3, 5, 0])
    #expect(saved.videoLayers[1].sourceStart == 3)
    #expect(saved.videoLayers[0].sourceEnd == 3)
    #expect(saved.mixTracks.map(\.id) == [bgm.id, a.id])
    #expect(MultiVideoEngine.activeOverlays(in: saved.videoLayers, at: 4).map(\.id) == [ov.id])
    #expect(EditTimelineEngine.cutOverlay(in: project, id: ov.id, at: 3, action: .trimEnd) == project)
}

@Test func aiConformUsesOriginalCoordinatesForSpeedAudioCaptionsAndBlur() throws {
    let clip = VideoClipSegment(sourcePath: "/dialogue.mp4", sourceDuration: 20, sourceStart: 4, sourceEnd: 16)
    let cue = EditableSubtitleCue(startTime: 7, endTime: 9, text: "대사")
    let box = TimedPrivacyBox(startTime: 7, endTime: 9, rect: .init(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
    var source = VideoEditProject(clips: [clip], subtitleTracks: [EditableSubtitleTrack(cues: [cue])])
    source.privacyBlur.boxes = [box]
    let base = EditTimelineEngine.detachAudio(in: source, clipID: clip.id)
    let plan = AIEditPlan(summary: "원본 기준", operations: [
        .init(kind: .cutRange(start: 1, end: 3), reason: "삭제"),
        .init(kind: .setSpeed(start: 6, end: 10, rate: 2), reason: "배속")
    ])
    let conform = AIEditConform(plan, project: base)
    #expect(conform.issue == nil && conform.duration == 8)
    #expect(conform.outputTime(for: 8) == 5)
    let result = AIEditPlanExecutor.apply(plan, to: base).project
    #expect(result.totalDuration == conform.duration)
    #expect(result.clips.map(\.sourceStart) == [4, 7, 10, 14])
    #expect(result.audioTracks.map(\.sourceStart) == [4, 7, 10, 14])
    #expect(result.audioTracks.map(\.timelineStart) == [0, 1, 4, 6])
    #expect(result.audioTracks.map(\.playbackRate) == [1, 1, 2, 1])
    #expect(result.subtitleTracks[0].cues.first?.startTime == 4.5)
    #expect(result.privacyBlur.boxes.first?.endTime == 5.5)
    let restored = EditTimelineEngine.removeAudio(in: result, trackID: result.audioTracks[0].id, restoreOriginal: true)
    #expect(restored.audioTracks.isEmpty && restored.clips.allSatisfy { !$0.isMuted })
}

@Test func aiConformRespectsReorderedApprovalAndRejectsImpossibleEdits() {
    let clip = VideoClipSegment(sourcePath: "/=demo,cut.mp4", sourceDuration: 20)
    let layer = VideoOverlayClip(sourcePath: "/badge.mov", sourceDuration: 8, sourceStart: 2, sourceEnd: 7, timelineStart: 9)
    let project = VideoEditProject(clips: [clip], overlayClips: [layer])
    let ranges = [AITimeRange(start: 10, end: 15), AITimeRange(start: 1, end: 3), AITimeRange(start: 10, end: 12)]
    var plan = AIEditPlan(summary: "훅", operations: [.init(kind: .keepRanges(ranges), reason: "훅")]).reviewable
    #expect(plan.operations.count == 3)
    plan.operations[1].isEnabled = false
    let conform = AIEditConform(plan, project: project)
    #expect(conform.keepOffsets == [0, 5])
    #expect(!conform.warnings.isEmpty)
    #expect(conform.cutListCSV.contains("\"'=demo,cut.mp4\""))
    let result = AIEditPlanExecutor.apply(plan, to: project).project
    #expect(result.totalDuration == 7)
    #expect(result.overlayClips.map(\.timelineStart) == [0, 5])
    #expect(result.overlayClips.map(\.sourceStart) == [3, 3])
    #expect(Set(result.overlayClips.map(\.id)).count == 2)
    plan.operations.append(.init(kind: .cutRange(start: 3, end: 5), reason: "충돌"))
    #expect(AIEditConform(plan, project: project).issue != nil)
    #expect(AIEditPlanExecutor.apply(plan, to: project).project == project)
    let all = AIEditPlan(summary: "", operations: [.init(kind: .cutRange(start: 0, end: 20), reason: "")])
    #expect(AIEditConform(all, project: project).issue != nil)
    let overlap = AIEditPlan(summary: "", operations: [
        .init(kind: .setSpeed(start: 1, end: 4, rate: 1.5), reason: ""),
        .init(kind: .setSpeed(start: 3, end: 5, rate: 2), reason: "")])
    #expect(AIEditConform(overlap, project: project).issue != nil)
}

@Test func aiTimelineAnalysisMapsEachSourceAndProtectsDialogue() {
    let a = VideoClipSegment(sourcePath: "/a", sourceDuration: 8, sourceStart: 2, playbackRate: 2)
    let b = VideoClipSegment(sourcePath: "/b", sourceDuration: 6)
    let project = VideoEditProject(clips: [a, b])
    let signals = AIEditPlanBuilder.timelineSignals(for: project, profiles: [
        "/a": .init(sourcePath: "/a", duration: 8, silences: [.init(start: 4, end: 6)]),
        "/b": .init(sourcePath: "/b", duration: 6, silences: [.init(start: 3, end: 5)])
    ])
    #expect(signals.silences.map(\.start) == [1, 6])
    let plan = AIEditPlanBuilder.silencePlan(signals: signals, minimum: 0.5, padding: 0.1,
        protectedCues: [EditableSubtitleCue(startTime: 1, endTime: 1.3, text: "조용한 대화")])
    #expect(plan.operations.map(\.isEnabled) == [false, true])
    #expect(abs(AIEditPlanExecutor.estimateResultDuration(for: plan, on: project) - 7.2) < 0.001)
}

@Test func aiRoughCutShortensAtSpeechBoundariesWithoutChangingRejectedSegments() throws {
    var plan = AIEditPlan(summary: "", operations: [
        .init(kind: .keepRanges([.init(start: 0, end: 24), .init(start: 24, end: 48), .init(start: 50, end: 60)]), reason: "")
    ]).reviewable
    plan.operations[2].isEnabled = false
    let fitted = try #require(plan.shorteningKeeps(to: 30, cues: [.init(startTime: 14, endTime: 17, text: "경계")]))
    #expect(fitted.operations.compactMap(\.reviewRange).map(\.end) == [14, 40, 60])
    #expect(fitted.operations[2] == plan.operations[2])
    let project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/demo", sourceDuration: 60)])
    #expect(AIEditConform(fitted, project: project).duration == 30)
    #expect(plan.shorteningKeeps(to: 49, cues: []) == nil)
}

@Test func overlayLanesKeepSplitsTogetherAndAvoidOverlap() throws {
    typealias Engine = EditTimelineEngine
    let main = VideoClipSegment(sourcePath: "/main.mov", sourceDuration: 100, sourceStart: 0, sourceEnd: 100)
    let a = VideoOverlayClip(sourcePath: "/a.mov", sourceDuration: 20, sourceEnd: 10, timelineStart: 0)
    let b = VideoOverlayClip(sourcePath: "/b.mov", sourceDuration: 20, sourceEnd: 10, timelineStart: 5, layerOrder: 1)
    let project = VideoEditProject(clips: [main], overlayClips: [a, b])
    #expect(project.videoLanes.count == 2)

    // 분할한 조각은 같은 트랙과 합성 순서를 유지하고 저장 후에도 남습니다.
    let split = Engine.cutOverlay(in: project, id: a.id, at: 4, action: .split)
    let saved = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(split))
    #expect(saved.videoLanes.map(\.items.count) == [2, 1])
    #expect(saved.videoLanes[0].items.map(\.layerOrder) == [0, 0] && saved.videoLanes[1].items[0].layerOrder == 1)

    // 겹치는 위치는 가장 가까운 빈자리로, 자리가 있는 다른 트랙으로는 합쳐집니다.
    let joined = Engine.moveOverlay(in: split, id: b.id, to: 30, by: -1)
    #expect(joined.videoLanes.count == 1 && joined.videoLanes[0].items.map(\.timelineStart) == [0, 4, 30])
    let snapped = Engine.moveOverlay(in: joined, id: b.id, to: 8, by: 0)
    #expect(snapped.videoLanes[0].items.map(\.timelineStart) == [0, 4, 10])
    let clamped = Engine.updateOverlay(in: snapped, id: split.videoLanes[0].items[1].id) { $0.sourceEnd = 20 }
    #expect(clamped.videoLanes[0].items[1].timelineEnd == 10)

    // 원래 트랙을 만든 클립을 꺼내도 남은 클립과 섞이지 않습니다.
    let out = Engine.moveOverlay(in: joined, id: a.id, to: 0, by: 1)
    #expect(out.videoLanes.map(\.items.count) == [2, 1] && out.videoLanes[1].items[0].id == a.id)

    // 자리가 없는 트랙 쪽으로 옮기면 순서만 바뀝니다.
    var full = a, cover = b
    full.sourceDuration = 100; full.sourceEnd = 100
    cover.sourceDuration = 100; cover.sourceEnd = 100; cover.timelineStart = 0
    let reordered = Engine.moveOverlay(in: VideoEditProject(clips: [main], overlayClips: [full, cover]), id: a.id, to: 0, by: 1)
    #expect(reordered.videoLanes.map(\.items.first?.id) == [b.id, a.id])
    #expect(Engine.moveVideoLane(in: reordered, lane: reordered.videoLanes[0].id, by: 1).videoLanes.map(\.items.first?.id) == [a.id, b.id])
    // 이미 맨 위·맨 아래인 단독 트랙은 시각만 바뀝니다.
    let edge = Engine.moveOverlay(in: project, id: b.id, to: 20, by: 3)
    #expect(edge.videoLanes.map(\.items.first?.timelineStart) == [0, 20] && edge.videoLanes[1].id == b.id)
}

@Test func audioLanesHoldSeveralClipsAndMoveLoopsOut() {
    typealias Engine = EditTimelineEngine
    let main = VideoClipSegment(sourcePath: "/main.mov", sourceDuration: 100, sourceStart: 0, sourceEnd: 100)
    var one = AudioBGMTrack(sourcePath: "/1.wav", sourceDuration: 10, isLooping: false)
    one.isSolo = true
    let two = AudioBGMTrack(sourcePath: "/2.wav", sourceDuration: 10, timelineStart: 3, isLooping: false)
    var project = VideoEditProject(clips: [main], audioTracks: [one])
    project = Engine.addAudio(two, to: one.id, in: project)
    #expect(project.audioLanes.count == 1 && project.audioTracks.map(\.timelineStart) == [0, 10])
    #expect(project.mixTracks.count == 2)

    let cut = Engine.cutAudio(in: project, trackID: one.id, at: 5, action: .split)
    #expect(cut.audioLanes.count == 1 && cut.audioLanes[0].items.map(\.timelineStart) == [0, 5, 10])

    // 반복하면 다음 클립과 겹치므로 새 트랙으로 분리됩니다. 마지막 클립은 그대로 둡니다.
    let looped = Engine.updateAudio(in: project, id: one.id) { $0.isLooping = true }
    #expect(looped.audioLanes.map(\.items.count) == [1, 1])
    #expect(Engine.updateAudio(in: project, id: two.id) { $0.isLooping = true }.audioLanes.count == 1)

    let separate = Engine.addAudio(AudioBGMTrack(sourcePath: "/3.wav", sourceDuration: 5, isLooping: false), to: nil, in: project)
    #expect(separate.audioLanes.count == 2 && separate.audioLanes[1].items[0].timelineStart == 0)
    #expect(Engine.moveAudio(in: separate, id: two.id, to: 40, by: 1).audioLanes.map(\.items.count) == [1, 2])
}

@Test func detachedVoicesFromSeveralClipsShareOneLane() {
    let clips = (0..<3).map { VideoClipSegment(sourcePath: "/\($0).mov", sourceDuration: 5, sourceStart: 0, sourceEnd: 5) }
    let detached = clips.reduce(VideoEditProject(clips: clips)) { EditTimelineEngine.detachAudio(in: $0, clipID: $1.id) }
    #expect(detached.audioLanes.count == 1 && detached.audioTracks.map(\.timelineStart) == [0, 5, 10])
}

@Test func personStoryClusteringMergingAndTimelineApplicationWorkCorrectly() {
    let src = "/interview.mp4"
    let embA1: [Float] = [1.0, 0.05, 0.0, 0.0]
    let embA2: [Float] = [0.98, 0.08, 0.02, 0.0]
    let embB1: [Float] = [0.0, 0.02, 1.0, 0.04]
    let embB2: [Float] = [0.01, 0.0, 0.99, 0.06]

    let samples: [FaceSample] = [
        FaceSample(sourcePath: src, sourceDuration: 30, timestamp: 1.0, faceCenterX: 0.3, captureQuality: 0.9, embedding: embA1),
        FaceSample(sourcePath: src, sourceDuration: 30, timestamp: 2.5, faceCenterX: 0.32, captureQuality: 0.85, embedding: embA2),
        FaceSample(sourcePath: src, sourceDuration: 30, timestamp: 10.0, faceCenterX: 0.72, captureQuality: 0.88, embedding: embB1),
        FaceSample(sourcePath: src, sourceDuration: 30, timestamp: 11.5, faceCenterX: 0.70, captureQuality: 0.80, embedding: embB2),
        FaceSample(sourcePath: src, sourceDuration: 30, timestamp: 20.0, faceCenterX: 0.31, captureQuality: 0.92, embedding: embA1)
    ]
    let cues = [
        EditableSubtitleCue(startTime: 1.0, endTime: 3.0, text: "안녕하세요 첫 번째 인물입니다."),
        EditableSubtitleCue(startTime: 10.0, endTime: 12.0, text: "반갑습니다 두 번째 인물입니다.")
    ]

    let people = PersonStoryEngine.clusterFaces(samples, distanceThreshold: 0.2, transcriptsBySource: [src: cues])
    #expect(people.count == 2)
    #expect(people[0].appearances.count == 2)
    #expect(people[1].appearances.count == 1)
    #expect(people[0].appearances[0].transcriptSnippet.contains("첫 번째 인물"))

    // 교차 대화 스토리 생성 및 타임라인 적용(자막 리플 + 얼굴 프레이밍) 검증
    let allIDs = Set(people.map(\.id))
    let dialogueDraft = PersonStoryEngine.buildStoryDraft(
        from: people,
        selectedPersonIDs: allIDs,
        template: .dialogue,
        targetDuration: 30,
        transition: .crossDissolve
    )
    #expect(dialogueDraft.beats.count == 3)
    #expect(dialogueDraft.beats[0].personID != dialogueDraft.beats[1].personID)

    let baseProject = VideoEditProject(
        clips: [VideoClipSegment(sourcePath: src, sourceDuration: 30, sourceStart: 0, sourceEnd: 30)],
        subtitleTracks: [EditableSubtitleTrack(cues: cues)]
    )
    let applied = PersonStoryEngine.applyStoryDraft(dialogueDraft, to: baseProject, replaceTimeline: true, autoFrameFace: true)
    #expect(applied.clips.count == 3)
    #expect(applied.clips[0].transitionIn.type == .none)
    #expect(applied.clips[1].transitionIn.type == .crossDissolve)
    #expect(applied.subtitleTracks[0].cues.count == 2)
    #expect(applied.cropFocusX > 0.25 && applied.cropFocusX < 0.75)

    // AI 스토리 JSON 파싱 및 인물 병합 검증
    let aiRaw = """
    ```json
    {
      "title": "인터뷰 하이라이트",
      "summary": "두 인물의 핵심 인사",
      "beats": [
        { "refID": "P1-S1", "title": "오프닝 인사", "note": "첫 등장", "transition": "none" },
        { "refID": "P2-S1", "title": "게스트 답변", "note": "화답", "transition": "fadeToBlack" }
      ]
    }
    ```
    """
    let aiDraft = PersonStoryEngine.parseAIStoryResponse(aiRaw, people: people, selectedPersonIDs: allIDs, fallbackDraft: dialogueDraft)
    #expect(aiDraft.title == "인터뷰 하이라이트")
    #expect(aiDraft.beats.count == 2)
    #expect(aiDraft.beats[1].transition == .fadeToBlack)

    let merged = PersonStoryEngine.mergePeople(sourceID: people[1].id, into: people[0].id, in: people)
    #expect(merged.count == 1)
    #expect(merged[0].appearances.count == 3)
}

@Test func webPlaybackETagDualVTTAndProgressHelpersWorkCorrectly() throws {
    #expect(PlaybackETag.matches(ifNoneMatch: "\"abc123\"", etag: "\"abc123\""))
    #expect(PlaybackETag.matches(ifNoneMatch: "W/\"abc123\", \"other\"", etag: "\"abc123\""))
    #expect(PlaybackETag.matches(ifNoneMatch: "*", etag: "\"abc123\""))
    #expect(!PlaybackETag.matches(ifNoneMatch: "\"xyz\"", etag: "\"abc123\""))

    let job = UUID()
    let seg = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 1.5, endTime: 4.25, text: "Hello world")
    let tr = TranslationSegment(transcriptID: seg.id, jobID: job, targetLanguage: "ko", text: "안녕하세요")
    let captions = PlaybackCaptions(transcript: [seg], translations: [tr])

    let dualVTT = captions.webVTT(for: "dual:ko")
    #expect(dualVTT.hasPrefix("WEBVTT"))
    #expect(dualVTT.contains("00:00:01.500 --> 00:00:04.250"))
    #expect(dualVTT.contains("안녕하세요\nHello world"))

    #expect(captions.srt(for: "dual:ko") == "1\n00:00:01,500 --> 00:00:04,250\n안녕하세요\nHello world\n")
    #expect(captions.srt(for: "t:fr").isEmpty)

    let name = PlaybackDownload.disposition(filename: "\u{1112}\u{1161}\u{11AB} \"1\"\r\n.mp4")
    #expect(name == "attachment; filename=\"_ _1_.mp4\"; filename*=UTF-8''%ED%95%9C%20%221%22.mp4")
    #expect(PlaybackDownload.honorsRange(ifRange: nil, etag: "\"1\""))
    #expect(PlaybackDownload.honorsRange(ifRange: "\"1\"", etag: "\"1\""))
    #expect(!PlaybackDownload.honorsRange(ifRange: "\"2\"", etag: "\"1\""))

    let progress = PlaybackWatchProgress(time: 120, duration: 100, updatedAt: 1000)
    #expect(progress.time == 100)
    #expect(PlaybackTranscodeQuality.p1080.maxWidth == 1920)
    #expect(PlaybackTranscodeQuality.p720.videoBitrate == "3500k")
}

@Test func streamingLaunchAgentPlistAndDaemonModelsWorkCorrectly() throws {
    let plist = StreamingLaunchAgentPlist.render(
        executablePath: "/Applications/VAutoLang.app/Contents/MacOS/VAutoLang",
        logPath: "/Users/test/Library/Logs/VAutoLang-Streaming.log",
        throttleInterval: 3
    )
    #expect(plist.contains("<string>com.vvv.VideoLingo.streaming</string>"))
    #expect(plist.contains("<string>--streaming-daemon</string>"))
    #expect(plist.contains("<key>RunAtLoad</key>\n    <true/>"))
    #expect(plist.contains("<key>KeepAlive</key>\n    <true/>"))

    let cfg = StreamingDaemonConfig(mode: .selected, selectedPaths: ["/a.mp4"], preferredNetworkName: "en0")
    let decodedCfg = try JSONDecoder().decode(StreamingDaemonConfig.self, from: JSONEncoder().encode(cfg))
    #expect(decodedCfg == cfg)

    let status = StreamingDaemonStatus(pid: 1234, link: "http://vautolang.local:54917/tok/", ipLinks: ["http://192.168.0.2:54917/tok/"], movieCount: 5, moviePaths: ["/a.mp4"])
    let decodedStatus = try JSONDecoder().decode(StreamingDaemonStatus.self, from: JSONEncoder().encode(status))
    #expect(decodedStatus.pid == 1234 && decodedStatus.movieCount == 5)
}

@Test func youtubeURLValidatorAndProgressParserWorkCorrectly() {
    #expect(YouTubeURLValidator.normalize("https://www.youtube.com/watch?v=dQw4w9WgXcQ")?.host == "www.youtube.com")
    #expect(YouTubeURLValidator.normalize("youtu.be/dQw4w9WgXcQ")?.absoluteString == "https://youtu.be/dQw4w9WgXcQ")
    #expect(YouTubeURLValidator.normalize("dQw4w9WgXcQ")?.absoluteString == "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
    #expect(YouTubeURLValidator.normalize("https://example.com/video.mp4") == nil)
    #expect(YouTubeURLValidator.normalize("   ") == nil)

    let parsed = YouTubeProgressParser.parseProgressLine("VAUTOLANG_PROG| 45.5%|3.2MiB/s|00:12|42.1MiB")
    #expect(parsed != nil)
    #expect(abs((parsed?.fraction ?? 0) - 0.455) < 0.001)
    #expect(parsed?.speedText == "3.2MiB/s")
    #expect(parsed?.etaText == "00:12")
    #expect(parsed?.sizeText == "42.1MiB")

    let fallback = YouTubeProgressParser.parseProgressLine("[download]  82.0% of 10.00MiB at 2.00MiB/s ETA 00:01")
    #expect(abs((fallback?.fraction ?? 0) - 0.82) < 0.001)
    #expect(YouTubeProgressParser.isMergingLine("[Merger] Merging formats into \"out.mp4\""))
    #expect(YouTubeDownloadQuality.p1080.ytdlpFormatSelector.contains("height<=1080"))
    #expect(YouTubeURLValidator.extractVideoID("https://youtu.be/dQw4w9WgXcQ?t=12") == "dQw4w9WgXcQ")
    #expect(YouTubeURLValidator.extractVideoID("https://www.youtube.com/shorts/abcDEF12345") == "abcDEF12345")
    #expect(YouTubeURLValidator.extractVideoID("샘플 영상 [dQw4w9WgXcQ].mp4") == "dQw4w9WgXcQ")
}

@Test func youtubeDownloadHistoryStorePersistsScansAndFiltersCorrectly() throws {
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appending(path: "yt-history-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tempDir) }

    let historyFile = tempDir.appending(path: "youtube-downloads.json")
    let existingMedia = tempDir.appending(path: "Old Clip [abcDEF12345].mp4")
    try Data(repeating: 0x11, count: 2048).write(to: existingMedia)
    let companionSrt = tempDir.appending(path: "Old Clip [abcDEF12345].ko.srt")
    try Data("1\n00:00:00,000 --> 00:00:01,000\n안녕\n".utf8).write(to: companionSrt)

    let activeItem = YouTubeDownloadItem(
        sourceURL: "https://www.youtube.com/watch?v=11111111111",
        title: "진행 중이던 영상",
        outputDirectory: tempDir.path,
        status: .downloading,
        progress: 0.42
    )
    let pinnedItem = YouTubeDownloadItem(
        sourceURL: "https://www.youtube.com/watch?v=22222222222",
        title: "즐겨찾기 영상",
        outputDirectory: tempDir.path,
        outputFilePath: "/nonexistent/missing.mp4",
        status: .completed,
        progress: 1.0,
        fileSizeBytes: 500,
        isPinned: true,
        note: "핵심 인터뷰"
    )

    try YouTubeDownloadHistoryStore.save([activeItem, pinnedItem], to: historyFile, fileManager: fm)
    let loaded = YouTubeDownloadHistoryStore.load(from: historyFile, fileManager: fm)
    #expect(loaded.count == 2)
    // 앱 재시작 시 진행 중이던 항목은 취소 상태로 정규화됨
    #expect(loaded.first(where: { $0.id == activeItem.id })?.status == .cancelled)
    #expect(loaded.first(where: { $0.id == pinnedItem.id })?.isPinned == true)
    #expect(loaded.first(where: { $0.id == pinnedItem.id })?.note == "핵심 인터뷰")

    // 저장 폴더 내 미등록 파일 + 동반 자막 자동 발견
    let discovered = YouTubeDownloadHistoryStore.discoverUntrackedFiles(in: tempDir, existingItems: loaded, fileManager: fm)
    #expect(discovered.count == 1)
    #expect(discovered[0].title == "Old Clip")
    #expect(discovered[0].videoID == "abcDEF12345")
    #expect(discovered[0].fileSizeBytes == 2048)
    #expect(discovered[0].subtitleFilePaths.count == 1)

    // 이미 등록된 파일은 중복 발견되지 않음
    let allItems = loaded + discovered
    let discoveredAgain = YouTubeDownloadHistoryStore.discoverUntrackedFiles(in: tempDir, existingItems: allItems, fileManager: fm)
    #expect(discoveredAgain.isEmpty)

    // 필터 · 검색 · 핀 우선 정렬 검증
    let missingOnly = YouTubeDownloadHistoryStore.filteredAndSorted(
        items: allItems,
        filter: .missing,
        sort: .newest,
        searchText: "",
        fileExists: { $0.outputFilePath.map { fm.fileExists(atPath: $0) } ?? false }
    )
    #expect(missingOnly.count == 1)
    #expect(missingOnly[0].id == pinnedItem.id)

    let noteSearch = YouTubeDownloadHistoryStore.filteredAndSorted(
        items: allItems,
        filter: .all,
        sort: .sizeDesc,
        searchText: "인터뷰",
        fileExists: { _ in true }
    )
    #expect(noteSearch.count == 1)
    #expect(noteSearch[0].id == pinnedItem.id)

    let sortedBySize = YouTubeDownloadHistoryStore.filteredAndSorted(
        items: allItems,
        filter: .all,
        sort: .sizeDesc,
        searchText: "",
        fileExists: { _ in true }
    )
    // 즐겨찾기(pinned) 항목이 항상 최우선
    #expect(sortedBySize.first?.id == pinnedItem.id)
}

@Test func personStoryBatchMergeAndAutoMergeSimilarPeopleWorkCorrectly() {
    let p1 = RecognizedPerson(
        name: "인물 1",
        colorHex: "#3B82F6",
        appearances: [PersonAppearanceSegment(sourcePath: "/v.mp4", sourceDuration: 60, startTime: 0, endTime: 10)],
        centroidEmbedding: [1.0, 0.0, 0.0, 0.0]
    )
    let p2 = RecognizedPerson(
        name: "인물 2",
        colorHex: "#EC4899",
        appearances: [PersonAppearanceSegment(sourcePath: "/v.mp4", sourceDuration: 60, startTime: 20, endTime: 25)],
        centroidEmbedding: [0.92, 0.39, 0.0, 0.0] // cosine distance ≈ 0.08 (similar to p1)
    )
    let p3 = RecognizedPerson(
        name: "인물 3",
        colorHex: "#10B981",
        appearances: [PersonAppearanceSegment(sourcePath: "/v.mp4", sourceDuration: 60, startTime: 40, endTime: 44)],
        centroidEmbedding: [0.0, 0.0, 1.0, 0.0] // distinct person
    )

    let auto = PersonStoryEngine.autoMergeSimilarPeople([p1, p2, p3], maxDistance: 0.20)
    #expect(auto.mergedCount == 1)
    #expect(auto.people.count == 2)
    #expect(auto.people[0].appearances.count == 2)

    let batch = PersonStoryEngine.mergeMultiplePeople(ids: Set([p1.id, p2.id, p3.id]), in: [p1, p2, p3])
    #expect(batch.people.count == 1)
    #expect(batch.targetID == p1.id)
    #expect(batch.people[0].appearances.count == 3)
}

@Test func personStorySplitAndRelationshipGraphWorkCorrectly() {
    let src = "/scene.mp4"
    let mixed = RecognizedPerson(
        name: "인물 1",
        colorHex: "#3B82F6",
        appearances: [
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 60, startTime: 0, endTime: 10),
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 60, startTime: 20, endTime: 30)
        ],
        centroidEmbedding: [0.5, 0.5, 0.0, 0.0]
    )
    let samples = [
        FaceSample(sourcePath: src, sourceDuration: 60, timestamp: 2, embedding: [1, 0, 0, 0]),
        FaceSample(sourcePath: src, sourceDuration: 60, timestamp: 5, embedding: [0.98, 0.05, 0, 0]),
        FaceSample(sourcePath: src, sourceDuration: 60, timestamp: 22, embedding: [0, 1, 0, 0]),
        FaceSample(sourcePath: src, sourceDuration: 60, timestamp: 26, embedding: [0.04, 0.99, 0, 0])
    ]

    // 자동 K=2 분리 검증
    let autoSplit = PersonStoryEngine.autoSplitPerson(personID: mixed.id, in: [mixed], allSamples: samples)
    #expect(autoSplit.count == 2)
    #expect(autoSplit[0].name == "인물 1-A" && autoSplit[1].name == "인물 1-B")

    // 개별 구간 수동 분리 검증
    let manualSplit = PersonStoryEngine.splitAppearanceIntoNewPerson(
        personID: mixed.id,
        segmentID: mixed.appearances[1].id,
        in: [mixed]
    )
    #expect(manualSplit.count == 2)
    #expect(manualSplit[0].appearances.count == 1 && manualSplit[1].appearances.count == 1)

    // 관계도(공동 출연 + 교차 대화) 검증
    let alice = RecognizedPerson(
        name: "Alice",
        colorHex: "#3B82F6",
        appearances: [
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 60, startTime: 0, endTime: 10),
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 60, startTime: 15, endTime: 22)
        ]
    )
    let bob = RecognizedPerson(
        name: "Bob",
        colorHex: "#EC4899",
        appearances: [
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 60, startTime: 4, endTime: 12),   // 6초 공동 출연
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 60, startTime: 23, endTime: 30)   // 1초 간격 교차 대화
        ]
    )
    let graph = PersonStoryEngine.buildRelationshipGraph(from: [alice, bob])
    #expect(graph.nodes.count == 2)
    #expect(graph.edges.count == 1)
    #expect(graph.edges[0].coAppearanceCount == 1)
    #expect(abs(graph.edges[0].coAppearanceDuration - 6.0) < 0.01)
    #expect(graph.edges[0].dialogueTurnCount >= 1)
}

@Test func voiceClusteringAndFaceVoiceFusionWorkCorrectly() {
    let src = "/podcast.mp4"
    let v1a = VoiceSample(sourcePath: src, sourceDuration: 60, startTime: 1, endTime: 4, averageEnergy: 0.9, embedding: [1, 0.05, 0, 0])
    let v1b = VoiceSample(sourcePath: src, sourceDuration: 60, startTime: 10, endTime: 14, averageEnergy: 0.85, embedding: [0.98, 0.08, 0, 0])
    let v2a = VoiceSample(sourcePath: src, sourceDuration: 60, startTime: 20, endTime: 25, averageEnergy: 0.88, embedding: [0, 0, 1, 0.05])

    let voicePeople = PersonStoryEngine.clusterVoices([v1a, v1b, v2a], distanceThreshold: 0.20)
    #expect(voicePeople.count == 2)
    #expect(voicePeople.allSatisfy { $0.recognitionKind == .voice })

    // 얼굴 인물(1~5초 출연)과 목소리 화자 융합: v1은 얼굴과 겹쳐 .combined로 합쳐지고, 화면 밖 v2는 별도 .voice 인물로 유지
    let facePerson = RecognizedPerson(
        name: "인물 1",
        colorHex: "#3B82F6",
        recognitionKind: .face,
        appearances: [PersonAppearanceSegment(sourcePath: src, sourceDuration: 60, startTime: 0.5, endTime: 5.0)]
    )
    let fused = PersonStoryEngine.fuseFaceAndVoicePeople(facePeople: [facePerson], voicePeople: voicePeople)
    #expect(fused.count == 2)
    #expect(fused[0].recognitionKind == .combined)
    #expect(fused[0].appearances.count == 2)
    #expect(fused[1].recognitionKind == .voice)
}

@Test func faceVoiceIdentityEstimationPrioritizesSoloOverlapAndAppliesMappings() {
    let src = "/panel.mp4"
    // 얼굴 A: 0~10초 단독, 10~20초 B와 공동
    let faceA = RecognizedPerson(
        name: "얼굴 A",
        colorHex: "#3B82F6",
        recognitionKind: .face,
        appearances: [PersonAppearanceSegment(sourcePath: src, sourceDuration: 40, startTime: 0, endTime: 20)]
    )
    // 얼굴 B: 10~20초 A와 공동, 20~30초 단독
    let faceB = RecognizedPerson(
        name: "얼굴 B",
        colorHex: "#EC4899",
        recognitionKind: .face,
        appearances: [PersonAppearanceSegment(sourcePath: src, sourceDuration: 40, startTime: 10, endTime: 30)]
    )
    // 화자 1: 1~9초(A 단독) + 12~14초(공동) -> 얼굴 A로 고신뢰도 추정되어야 함
    let voice1 = RecognizedPerson(
        name: "화자 1",
        colorHex: "#10B981",
        recognitionKind: .voice,
        appearances: [
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 40, startTime: 1, endTime: 9),
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 40, startTime: 12, endTime: 14)
        ]
    )
    // 화자 2: 21~29초(B 단독) -> 얼굴 B로 추정되어야 함
    let voice2 = RecognizedPerson(
        name: "화자 2",
        colorHex: "#F59E0B",
        recognitionKind: .voice,
        appearances: [PersonAppearanceSegment(sourcePath: src, sourceDuration: 40, startTime: 21, endTime: 29)]
    )
    // 화자 3: 32~38초(화면 밖 내레이터) -> 매핑 없음(nil)
    let voice3 = RecognizedPerson(
        name: "화자 3",
        colorHex: "#8B5CF6",
        recognitionKind: .voice,
        appearances: [PersonAppearanceSegment(sourcePath: src, sourceDuration: 40, startTime: 32, endTime: 38)]
    )

    let mappings = PersonStoryEngine.estimateFaceVoiceMappings(
        facePeople: [faceA, faceB],
        voicePeople: [voice1, voice2, voice3]
    )
    #expect(mappings.count == 3)
    let m1 = mappings.first { $0.voicePersonID == voice1.id }
    let m2 = mappings.first { $0.voicePersonID == voice2.id }
    let m3 = mappings.first { $0.voicePersonID == voice3.id }

    #expect(m1?.facePersonID == faceA.id && (m1?.confidence ?? 0) >= 0.75 && m1?.isApproved == true)
    #expect(m2?.facePersonID == faceB.id && (m2?.confidence ?? 0) >= 0.75 && m2?.isApproved == true)
    #expect(m3?.facePersonID == nil && m3?.isApproved == false)

    let applied = PersonStoryEngine.applyFaceVoiceMappings(mappings, facePeople: [faceA, faceB], voicePeople: [voice1, voice2, voice3])
    #expect(applied.count == 3) // faceA(combined), faceB(combined), voice3(offscreen)
    #expect(applied.filter { $0.recognitionKind == .combined }.count == 2)
    #expect(applied.filter { $0.recognitionKind == .voice }.count == 1)
}

@Test func faceClusteringEnforcesCannotLinkCoOccurrenceAndTrackletHAC() {
    let src = "/twins.mp4"
    // 같은 프레임(t=5.0)에 나란히 등장한 두 사람: 임베딩이 매우 가까워도(Cannot-Link) 절대 같은 인물로 합쳐지면 안 됨!
    let leftPerson = FaceSample(
        sourcePath: src, sourceDuration: 30, timestamp: 5.0,
        faceCenterX: 0.25, faceCenterY: 0.5, faceArea: 0.06,
        captureQuality: 0.9, embedding: [1.0, 0.05, 0.0, 0.0]
    )
    let rightPerson = FaceSample(
        sourcePath: src, sourceDuration: 30, timestamp: 5.0,
        faceCenterX: 0.75, faceCenterY: 0.5, faceArea: 0.06,
        captureQuality: 0.9, embedding: [0.99, 0.08, 0.0, 0.0]
    )
    // t=6.0에 왼쪽 사람이 연속 이동(트랙릿 연결)
    let leftPersonNext = FaceSample(
        sourcePath: src, sourceDuration: 30, timestamp: 6.0,
        faceCenterX: 0.27, faceCenterY: 0.51, faceArea: 0.06,
        captureQuality: 0.88, embedding: [0.995, 0.06, 0.0, 0.0]
    )

    let people = PersonStoryEngine.clusterFaces(
        [leftPerson, rightPerson, leftPersonNext],
        distanceThreshold: 0.35
    )
    #expect(people.count == 2)
}

@Test func randomAIStoryRecipeAndDraftGenerationWorkCorrectly() {
    let src = "/clip.mp4"
    let p1 = RecognizedPerson(
        name: "인물 1",
        colorHex: "#3B82F6",
        appearances: [
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 90, startTime: 0, endTime: 10, peakQuality: 0.9, transcriptSnippet: "시작 대사"),
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 90, startTime: 30, endTime: 42, peakQuality: 0.85, transcriptSnippet: "핵심 대사")
        ]
    )
    let p2 = RecognizedPerson(
        name: "인물 2",
        colorHex: "#EC4899",
        appearances: [
            PersonAppearanceSegment(sourcePath: src, sourceDuration: 90, startTime: 15, endTime: 25, peakQuality: 0.88, transcriptSnippet: "리액션")
        ]
    )

    let recipe1 = PersonStoryEngine.pickRandomStoryRecipe(from: [p1, p2], excludingConceptID: nil)
    let recipe2 = PersonStoryEngine.pickRandomStoryRecipe(from: [p1, p2], excludingConceptID: recipe1.concept.id)
    #expect(recipe1.concept.id != recipe2.concept.id)
    #expect(!recipe1.selectedPersonIDs.isEmpty)

    let draft = PersonStoryEngine.buildRandomLocalStoryDraft(recipe: recipe1, people: [p1, p2])
    #expect(draft.template == .aiNarrative)
    #expect(!draft.beats.isEmpty)
    #expect(draft.beats[0].transition == .none)
}

@Test func dialogueSentenceBoundaryExtendsCaptureToEndOfSpeech() {
    let src = "/talk.mp4"
    // t=5.0에 짧은 얼굴 감지(시간 기준이면 4.6~5.4초), 하지만 자막 대사가 4.0~8.5초까지 이어짐
    let sample = FaceSample(
        sourcePath: src, sourceDuration: 30, timestamp: 5.0,
        captureQuality: 0.9, embedding: [1, 0, 0, 0]
    )
    let cues = [
        EditableSubtitleCue(startTime: 4.0, endTime: 8.5, text: "이 문장이 끝날 때까지 자연스럽게 잘라주세요.")
    ]

    let fixed = PersonStoryEngine.clusterFaces(
        [sample], padSeconds: 0.4, boundaryMode: .fixedTime, transcriptsBySource: [src: cues]
    )
    let dialogue = PersonStoryEngine.clusterFaces(
        [sample], padSeconds: 0.4, boundaryMode: .dialogueSentence, transcriptsBySource: [src: cues]
    )
    #expect(fixed[0].appearances[0].endTime < 6.0)
    #expect(dialogue[0].appearances[0].startTime <= 4.0)
    #expect(dialogue[0].appearances[0].endTime >= 8.5)
}

@Test func clipIntroSubtitleEngineParsesFencedJSONAndClampsTrackToClipBounds() throws {
    let c0 = ClipVisualContext(
        clipIndex: 0, clipID: UUID(), displayName: "IMG_001",
        timelineStart: 0, timelineEnd: 2.0,
        visualTags: ["카페", "커피"], faceCount: 1, brightnessLabel: "밝고 화사한 화면"
    )
    let c1 = ClipVisualContext(
        clipIndex: 1, clipID: UUID(), displayName: "IMG_002",
        timelineStart: 2.0, timelineEnd: 10.0,
        visualTags: ["바다", "노을"], faceCount: 2, brightnessLabel: "자연스러운 톤의 화면"
    )

    let prompt = ClipIntroSubtitleEngine.buildPrompt(contexts: [c0, c1], theme: .vlog, customInstruction: "잔잔하게")
    #expect(prompt.user.contains("카페"))
    #expect(prompt.user.contains("바다"))
    #expect(prompt.user.contains("잔잔하게"))

    let raw = """
    ```json
    {"intros":[
      {"clipIndex":0,"text":"따뜻한 라떼로 여는 아침","keywords":["아침"]},
      {"clipIndex":1,"text":"노을빛 바다를 걷는 둘","keywords":["바다","노을"]}
    ]}
    ```
    """
    let parsed = try ClipIntroSubtitleEngine.parse(rawOutput: raw, expectedCount: 2)
    #expect(parsed.count == 2)
    #expect(parsed[0].text == "따뜻한 라떼로 여는 아침")

    let track = ClipIntroSubtitleEngine.buildSubtitleTrack(
        contexts: [c0, c1],
        results: parsed,
        theme: .vlog,
        displayDuration: 3.5,
        positionZone: .top
    )
    #expect(track.cues.count == 2)
    #expect(track.style.positionY == ClipIntroPositionZone.top.positionY)
    // 첫 클립은 길이가 2초이므로 3.5초로 넘치지 않고 클립 끝(<= 2.0s) 안에 클램프되어야 함
    #expect(track.cues[0].endTime <= 2.0)
    // 두 번째 클립은 8초 길이이므로 3.5초 표시 (2.15 ~ 5.65)
    #expect(track.cues[1].startTime >= 2.0)
    #expect(track.cues[1].endTime <= 6.0)
}

@Test func allExpandedVideoTransitionsProvideValidXfadeNamesAndGraphs() {
    let activeTypes = VideoTransitionType.allCases.filter { $0 != .none }
    #expect(activeTypes.count >= 28)

    var seenNames: Set<String> = []
    for t in activeTypes {
        guard let name = t.ffmpegXfadeName else {
            Issue.record("Missing ffmpegXfadeName for \(t.rawValue)")
            continue
        }
        #expect(!name.isEmpty)
        #expect(seenNames.insert(name).inserted, "Duplicate xfade name: \(name)")

        let graph = VideoTransitionEngine.buildFFmpegXfadeGraph(
            clipDurations: [4.0, 4.0],
            transitions: [VideoClipTransition(type: .none), VideoClipTransition(type: t, duration: 0.6)],
            hasAudio: true
        )
        #expect(graph != nil)
        #expect(graph?.filterComplex.contains("transition=\(name)") == true)
    }
}

@Test func personScanVersionArchiveMonotonicVersioningRenameDeleteAndRoundTrip() throws {
    let p1 = RecognizedPerson(name: "인물 1", colorHex: "#38BDF8", appearances: [
        PersonAppearanceSegment(sourcePath: "/a.mp4", sourceDuration: 20, startTime: 1, endTime: 4)
    ])
    let p2 = RecognizedPerson(name: "인물 2", colorHex: "#F59E0B", appearances: [
        PersonAppearanceSegment(sourcePath: "/a.mp4", sourceDuration: 20, startTime: 6, endTime: 9)
    ])

    var archive = PersonScanVersionArchive()
    let v1 = archive.appendVersion(
        recognitionMode: .face, sensitivity: 0.24, capturePadSeconds: 0.4,
        captureMinDuration: 0.8, captureBoundaryMode: .fixedTime,
        people: [p1], isAutoSaved: true
    )
    let v2 = archive.appendVersion(
        label: "병합 후", note: "2명 정리",
        recognitionMode: .faceAndVoice, sensitivity: 0.28, capturePadSeconds: 0.5,
        captureMinDuration: 1.0, captureBoundaryMode: .dialogueSentence,
        people: [p1, p2], isAutoSaved: false
    )
    #expect(v1.versionTag == "v1")
    #expect(v2.versionTag == "v2")
    #expect(archive.activeVersion?.id == v2.id)
    #expect(archive.versions.map(\.versionNumber) == [2, 1])

    archive.renameVersion(id: v1.id, label: "초기 얼굴 스캔", note: "기본값")
    #expect(archive.version(id: v1.id)?.label == "초기 얼굴 스캔")

    archive.deleteVersion(id: v2.id)
    #expect(archive.activeVersion?.id == v1.id)

    // v2를 삭제해도 다음 버전은 v3으로 단조 증가해야 함
    let v3 = archive.appendVersion(
        recognitionMode: .voice, sensitivity: 0.24, capturePadSeconds: 0.4,
        captureMinDuration: 0.8, captureBoundaryMode: .fixedTime,
        people: [p2], isAutoSaved: false
    )
    #expect(v3.versionTag == "v3")

    let data = try PersonScanVersionArchive.encode(archive)
    let decoded = try PersonScanVersionArchive.decode(data)
    #expect(decoded.nextVersionNumber == 4)
    #expect(decoded.versions.count == 2)
    #expect(decoded.activeVersion?.versionTag == "v3")
}

@Test func speakerAudioSeparationEngineGatesConcatenatesComplementsAndEncodesWAV() {
    let sr = 1000 // 테스트용 1kHz
    let totalSamples = 4000 // 4.0초
    let constantWave = [Int16](repeating: 10000, count: totalSamples)

    // 화자 A: [1.0...2.0]
    let intervalsA = [SpeakerAudioSeparationEngine.TimeIntervalRange(start: 1.0, end: 2.0)]
    let gated = SpeakerAudioSeparationEngine.renderGatedPCM16Mono(
        samples: constantWave,
        sampleRate: sr,
        intervals: intervalsA,
        fadeSeconds: 0.02,
        backgroundAttenuation: 0.0
    )
    #expect(gated.count == totalSamples)
    // 화자 A 구간 밖(0.2초, 3.0초)은 완전 무음(0), 구간 중앙(1.5초)은 원본(10000) 유지
    #expect(gated[200] == 0)
    #expect(gated[1500] == 10000)
    #expect(gated[3000] == 0)

    // 발화 구간만 이어붙이기: 1.0초 분량(1000 샘플)
    let concat = SpeakerAudioSeparationEngine.renderConcatenatedPCM16Mono(
        samples: constantWave,
        sampleRate: sr,
        intervals: intervalsA,
        fadeSeconds: 0.01,
        gapSeconds: 0.1
    )
    #expect(concat.count == 1000)
    #expect(concat[500] == 10000)

    // 여집합(배경/기타 구간): [0...1.0], [2.0...4.0]
    let comp = SpeakerAudioSeparationEngine.complementIntervals(excluding: intervalsA, totalDuration: 4.0)
    #expect(comp.count == 2)
    #expect(abs(comp[0].end - 1.0) < 0.01)
    #expect(abs(comp[1].start - 2.0) < 0.01)

    // WAV 헤더 검증 (44 bytes + PCM)
    let wav = SpeakerAudioSeparationEngine.encodeWAV(samples: concat, sampleRate: UInt32(sr))
    #expect(wav.count == 44 + concat.count * 2)
    #expect(String(data: wav.prefix(4), encoding: .ascii) == "RIFF")
}

@Test func aiStoryDirectingOptionsInjectAllControlsIntoPrompt() {
    let p1 = RecognizedPerson(name: "민수", colorHex: "#38BDF8", appearances: [
        PersonAppearanceSegment(sourcePath: "/v.mp4", sourceDuration: 60, startTime: 2, endTime: 7, transcriptSnippet: "오늘 정말 재밌다")
    ])
    let opts = AIStoryDirectingOptions(
        genre: .trailer,
        pacing: .fast,
        arc: .hookFirst,
        leadPersonID: p1.id,
        preferDialogueCuts: true,
        includeOpeningHook: true,
        preferredBeatCount: 7,
        mustIncludeKeywords: "클라이맥스",
        excludeKeywords: "인사말"
    )
    let prompt = PersonStoryEngine.buildAIStoryPrompt(
        people: [p1],
        selectedPersonIDs: [p1.id],
        userInstruction: "긴장감 있게 편집해줘",
        targetDuration: 45,
        options: opts
    )
    #expect(prompt.contains("영화 예고편"))
    #expect(prompt.contains("빠른 컷"))
    #expect(prompt.contains("훅 선배치"))
    #expect(prompt.contains("민수"))
    #expect(prompt.contains("7개 컷"))
    #expect(prompt.contains("클라이맥스"))
    #expect(prompt.contains("인사말"))
}

@Test func savedClipStoryLibrarySavePinDuplicateRenameDeleteAndRoundTrip() throws {
    let beat = PersonStoryBeat(
        personID: UUID(), personName: "지영", colorHex: "#F43F5E",
        sourcePath: "/v.mp4", sourceDuration: 30,
        startTime: 1, endTime: 5, title: "오프닝", note: "환한 미소", transition: .crossDissolve
    )
    let draft = PersonStoryDraft(title: "브이로그 컷", template: .aiNarrative, summary: "1장면", beats: [beat])

    var lib = SavedClipStoryLibrary()
    let s1 = lib.save(draft: draft, name: "1차 편집", note: "초안")
    let s2 = lib.save(draft: draft, name: "2차 편집", note: "최종 후보")
    #expect(lib.stories.count == 2)
    #expect(s1.uniqueSpeakerNames == ["지영"])

    lib.togglePin(id: s1.id)
    #expect(lib.stories.first?.id == s1.id)

    let copy = lib.duplicate(id: s2.id)
    #expect(copy != nil)
    #expect(lib.stories.count == 3)

    lib.rename(id: s2.id, name: "최종본", note: "업로드용")
    #expect(lib.stories.first(where: { $0.id == s2.id })?.name == "최종본")

    if let copyID = copy?.id {
        lib.delete(id: copyID)
    }
    #expect(lib.stories.count == 2)

    let data = try SavedClipStoryLibrary.encode(lib)
    let decoded = try SavedClipStoryLibrary.decode(data)
    #expect(decoded.stories.count == 2)
    #expect(decoded.stories.first?.isPinned == true)
}

@Test func sceneCutDetectionEngineParsesMetadataDetectsHistogramsAndSplitsTimeline() {
    let sampleFFmpegOut = """
    frame:10 pts:3000 pts_time:3.200
    lavfi.scene_score=0.45
    frame:12 pts:3300 pts_time:3.500
    lavfi.scene_score=0.50
    frame:40 pts:12000 pts_time:12.400
    lavfi.scene_score=0.72
    """
    let cuts = SceneCutDetectionEngine.parseFFmpegSceneMetadata(
        output: sampleFFmpegOut,
        sourcePath: "/movie.mp4",
        clipSourceStart: 0,
        clipSourceEnd: 20,
        clipTimelineStart: 0,
        playbackRate: 1.0,
        minCutGap: 1.0
    )
    // 3.500은 3.200과 0.3초 차이(< minCutGap 1.0s)라 필터링되어 2개만 남아야 함
    #expect(cuts.count == 2)
    #expect(abs(cuts[0].timelineTime - 3.2) < 0.01)
    #expect(abs(cuts[1].timelineTime - 12.4) < 0.01)

    // 히스토그램 폴백 검증
    let histCuts = SceneCutDetectionEngine.detectCutsFromHistograms(
        timestamps: [1.0, 2.0, 3.0],
        histograms: [[1, 0, 0, 0], [1, 0, 0, 0], [0, 0, 0, 1]],
        sourcePath: "/movie.mp4",
        clipSourceStart: 0,
        clipTimelineStart: 0,
        threshold: 0.4,
        minCutGap: 0.5
    )
    #expect(histCuts.count == 1)
    #expect(abs(histCuts[0].timelineTime - 3.0) < 0.01)

    // 일괄 분할 + 전환 효과 자동 적용 검증
    let proj = VideoEditProject(
        title: "Test",
        clips: [VideoClipSegment(sourcePath: "/movie.mp4", sourceDuration: 20)]
    )
    let applied = SceneCutDetectionEngine.applyCuts(cuts, to: proj, autoTransition: .crossDissolve, transitionDuration: 0.5)
    #expect(applied.splitCount == 2)
    #expect(applied.project.clips.count == 3)
    #expect(applied.project.clips[1].transitionIn.type == .crossDissolve)
    #expect(applied.project.clips[2].transitionIn.type == .crossDissolve)
}

@Test func randomAIStoryDiverseTechniquesPalettesAndNoveltyHistoryWorkCorrectly() {
    let p1 = RecognizedPerson(
        name: "주인공 A",
        colorHex: "#3B82F6",
        appearances: [
            PersonAppearanceSegment(sourcePath: "/m.mp4", sourceDuration: 120, startTime: 2, endTime: 10, peakQuality: 0.7, transcriptSnippet: "안녕하세요"),
            PersonAppearanceSegment(sourcePath: "/m.mp4", sourceDuration: 120, startTime: 30, endTime: 39, peakQuality: 0.6, transcriptSnippet: ""),
            PersonAppearanceSegment(sourcePath: "/m.mp4", sourceDuration: 120, startTime: 65, endTime: 74, peakQuality: 0.9, transcriptSnippet: "진짜 반전이에요"),
            PersonAppearanceSegment(sourcePath: "/m.mp4", sourceDuration: 120, startTime: 95, endTime: 104, peakQuality: 0.95, transcriptSnippet: "결정적 순간")
        ]
    )
    let p2 = RecognizedPerson(
        name: "인물 B",
        colorHex: "#EC4899",
        appearances: [
            PersonAppearanceSegment(sourcePath: "/m.mp4", sourceDuration: 120, startTime: 14, endTime: 22, peakQuality: 0.8, transcriptSnippet: "정말요?"),
            PersonAppearanceSegment(sourcePath: "/m.mp4", sourceDuration: 120, startTime: 46, endTime: 54, peakQuality: 0.5, transcriptSnippet: ""),
            PersonAppearanceSegment(sourcePath: "/m.mp4", sourceDuration: 120, startTime: 80, endTime: 88, peakQuality: 0.85, transcriptSnippet: "믿기지 않네요")
        ]
    )

    // 16개 컨셉 및 8가지 편집 기법 모두 정상 동작 검증
    #expect(PersonStoryEngine.randomStoryConcepts.count >= 16)
    for technique in PersonStoryEngine.RandomEditingTechnique.allCases {
        let recipe = PersonStoryEngine.pickRandomStoryRecipe(
            from: [p1, p2],
            preferredTechnique: technique
        )
        #expect(recipe.technique == technique)
        let draft = PersonStoryEngine.buildRandomLocalStoryDraft(recipe: recipe, people: [p1, p2])
        #expect(!draft.beats.isEmpty)
        if technique == .reverseChronology && draft.beats.count >= 2 {
            #expect(draft.beats[0].startTime >= draft.beats[1].startTime)
        }
    }

    // 3종 다양성 레시피가 서로 다른 기법·컨셉·팔레트로 생성되는지 검증
    let diverse = PersonStoryEngine.pickDiverseRandomRecipes(from: [p1, p2], count: 3)
    #expect(diverse.count == 3)
    #expect(Set(diverse.map(\.technique)).count == 3)
    #expect(Set(diverse.map(\.concept.id)).count == 3)
    #expect(Set(diverse.map(\.transitionPalette)).count == 3)

    // 최근 이력 회피 검증
    var history = PersonStoryEngine.RandomStoryHistory()
    let r1 = PersonStoryEngine.pickRandomStoryRecipe(from: [p1, p2], history: history)
    let d1 = PersonStoryEngine.buildRandomLocalStoryDraft(recipe: r1, people: [p1, p2])
    history.record(recipe: r1, usedBeats: d1.beats)
    let r2 = PersonStoryEngine.pickRandomStoryRecipe(from: [p1, p2], history: history)
    #expect(r2.concept.id != r1.concept.id)
    #expect(r2.technique != r1.technique)
    #expect(r2.transitionPalette != r1.transitionPalette)
}

@Test func storySourceTimeRangeFiltersBalancesAndParsesTimecodesCorrectly() {
    #expect(StorySourceTimeRangeSpec.parseTimecode("02:30") == 150)
    #expect(StorySourceTimeRangeSpec.parseTimecode("1:05:10") == 3910)
    #expect(StorySourceTimeRangeSpec.parseTimecode("45") == 45)
    #expect(StorySourceTimeRangeSpec.formatTimecode(150) == "02:30")
    #expect(StorySourceTimeRangeSpec.formatTimecode(3910) == "1:05:10")

    // 40개 출연 구간(0s ~ 400s)을 가진 인물 생성
    let segments = (0..<40).map { i in
        PersonAppearanceSegment(
            sourcePath: "/long.mp4",
            sourceDuration: 400,
            startTime: Double(i * 10),
            endTime: Double(i * 10 + 5),
            peakQuality: 0.7,
            transcriptSnippet: "대사 \(i)"
        )
    }
    let person = RecognizedPerson(name: "주인공", colorHex: "#38BDF8", appearances: segments)

    // 1. indexedAppearances가 앞 24개만 자르지 않고 후반(350s 이후)까지 균등 포함해야 함
    let indexedFull = PersonStoryEngine.indexedAppearances(from: [person], selectedPersonIDs: [person.id])
    #expect(indexedFull.count == 24)
    #expect((indexedFull.last?.segment.startTime ?? 0) >= 350)

    // 2. 뒤부분(.back) 필터링 검증
    let backDraft = PersonStoryEngine.buildStoryDraft(
        from: [person],
        selectedPersonIDs: [person.id],
        template: .chronological,
        targetDuration: 30,
        sourceRange: StorySourceTimeRangeSpec(mode: .back)
    )
    #expect(!backDraft.beats.isEmpty)
    #expect(backDraft.beats.allSatisfy { $0.startTime >= 250 })

    // 3. 시각 지정(.customRange: 120s ~ 160s) 필터링 검증
    let customSpec = StorySourceTimeRangeSpec(mode: .customRange, customStartSeconds: 120, customEndSeconds: 160)
    let customDraft = PersonStoryEngine.buildStoryDraft(
        from: [person],
        selectedPersonIDs: [person.id],
        template: .chronological,
        targetDuration: 30,
        sourceRange: customSpec
    )
    #expect(!customDraft.beats.isEmpty)
    #expect(customDraft.beats.allSatisfy { $0.startTime >= 119.9 && $0.endTime <= 160.1 })

    // 4. 전체 균등(.fullBalanced)일 때 앞부분에만 몰리지 않고 200초 이후 장면도 포함되어야 함
    let balancedDraft = PersonStoryEngine.buildStoryDraft(
        from: [person],
        selectedPersonIDs: [person.id],
        template: .chronological,
        targetDuration: 30,
        sourceRange: StorySourceTimeRangeSpec(mode: .fullBalanced)
    )
    #expect(balancedDraft.beats.contains { $0.startTime >= 200 })
}

@Test func vlmVideoSearchEngineFindsBorderlinePairsParsesVerificationAndMergesSearchMatches() {
    let p1 = RecognizedPerson(
        name: "인물 1",
        colorHex: "#38BDF8",
        appearances: [PersonAppearanceSegment(sourcePath: "/v.mp4", sourceDuration: 100, startTime: 0, endTime: 10)],
        centroidEmbedding: [1.0, 0.0, 0.0, 0.0]
    )
    // p2는 p1과 경계선 거리(약 0.25), 동시 등장 없음 → 후보로 선정되어야 함
    let p2 = RecognizedPerson(
        name: "인물 2",
        colorHex: "#EC4899",
        appearances: [PersonAppearanceSegment(sourcePath: "/v.mp4", sourceDuration: 100, startTime: 30, endTime: 40)],
        centroidEmbedding: [0.75, 0.6614, 0.0, 0.0]
    )
    // p3는 p1과 같은 시간대(2~8초) 동시 등장 → cannot-link로 제외되어야 함
    let p3 = RecognizedPerson(
        name: "인물 3",
        colorHex: "#10B981",
        appearances: [PersonAppearanceSegment(sourcePath: "/v.mp4", sourceDuration: 100, startTime: 2, endTime: 8)],
        centroidEmbedding: [0.80, 0.60, 0.0, 0.0]
    )

    let pairs = VLMVideoSearchEngine.findBorderlinePersonPairs(people: [p1, p2, p3])
    #expect(pairs.count == 1)
    #expect(pairs[0].personAID == p1.id && pairs[0].personBID == p2.id)

    let verifyJSON = """
    ```json
    {"same_person": true, "confidence": 0.91, "reason": "눈매와 안경이 동일함", "visual_cues": ["안경", "헤어"]}
    ```
    """
    let parsedVerify = VLMVideoSearchEngine.parseFaceVerificationResponse(verifyJSON, candidate: pairs[0])
    #expect(parsedVerify.isSamePerson == true)
    #expect(parsedVerify.confidence > 0.9)
    #expect(parsedVerify.visualCues.count == 2)

    let searchJSON = """
    {"matches": [
      {"image_index": 1, "score": 0.85, "description": "빨간 재킷 인물 웃음", "reason": "의상 일치"},
      {"image_index": 2, "score": 0.92, "description": "빨간 재킷 클로즈업", "reason": "정면 클로즈업"},
      {"image_index": 3, "score": 0.20, "description": "무관한 배경", "reason": "낮음"}
    ]}
    """
    let rawMatches = VLMVideoSearchEngine.parseVideoSearchBatchResponse(
        searchJSON,
        frameTimestamps: [10.0, 14.0, 50.0],
        sourcePath: "/v.mp4",
        sourceDuration: 100.0,
        clipHalfPadding: 2.5
    )
    #expect(rawMatches.count == 2)
    // 10s(7.5~12.5)와 14s(11.5~16.5)가 겹치므로 1개 구간(7.5~16.5)으로 병합되어야 함
    let merged = VLMVideoSearchEngine.mergeAdjacentMatches(rawMatches, gapThreshold: 3.0)
    #expect(merged.count == 1)
    #expect(abs(merged[0].startTime - 7.5) < 0.01)
    #expect(abs(merged[0].endTime - 16.5) < 0.01)
    #expect(merged[0].score == 0.92)
}

@Test func phase1ProEditingModelsEvaluateKeyframesSpeedCurvesMasksFreezeAndStabilization() throws {
    // 1. 키프레임 이징 보간 검증
    let kfs = [
        ClipTransformKeyframe(normalizedTime: 0.0, scale: 1.0, offsetX: -0.1, rotationDegrees: 0, opacity: 0.0, easing: .linear),
        ClipTransformKeyframe(normalizedTime: 1.0, scale: 2.0, offsetX: 0.1, rotationDegrees: 20, opacity: 1.0, easing: .linear)
    ]
    let mid = ClipKeyframeEvaluator.evaluate(keyframes: kfs, at: 0.5)
    #expect(abs(mid.scale - 1.5) < 0.001)
    #expect(abs(mid.offsetX - 0.0) < 0.001)
    #expect(abs(mid.rotationDegrees - 10.0) < 0.01)
    #expect(abs(mid.opacity - 0.5) < 0.001)

    // 2. 속도 곡선 적분 길이 & atempo 체인 검증
    let curve = SpeedCurveConfig(preset: .montage)
    #expect(curve.isActive)
    let curveDur = curve.effectiveDuration(for: 10.0)
    #expect(curveDur > 1.0 && curveDur < 20.0)
    #expect(ProEditingFFmpegBuilder.atempoChain(for: 0.25).count == 2)
    #expect(ProEditingFFmpegBuilder.atempoChain(for: 4.0).count == 2)

    // 3. 마스크 · 블렌딩 · 흔들림 보정 FFmpeg 필터 검증
    #expect(ClipMaskConfig(shape: .vignette).visibility(x: 0.5, y: 0.5) == 1)
    #expect(ProEditingFFmpegBuilder.maskedGraph(chain: "", input: "", output: "", maskPath: "/m.png", width: 640, height: 360, fps: 30).contains("alphamerge"))
    #expect(ClipBlendMode.screen.ffmpegBlendMode == "screen")
    #expect(ProEditingFFmpegBuilder.stabilizationFilter(for: VideoStabilizationConfig(isEnabled: true, strength: .strong))?.contains("deshake=") == true)

    // 4. VideoClipSegment 프리즈 프레임 + Codable 라운드트립 검증
    var clip = VideoClipSegment(sourcePath: "/clip.mp4", sourceDuration: 20, sourceStart: 2, sourceEnd: 12)
    clip.keyframes = ClipKeyframePreset.slowZoomIn.keyframes
    clip.speedCurve = curve
    clip.mask = ClipMaskConfig(shape: .rectangle, width: 0.8, height: 0.8)
    clip.blendMode = .overlay
    clip.isReversed = true
    clip.stabilization = VideoStabilizationConfig(isEnabled: true, strength: .medium)
    #expect(clip.hasActiveProEffects)

    let encoded = try JSONEncoder().encode(clip)
    let decoded = try JSONDecoder().decode(VideoClipSegment.self, from: encoded)
    #expect(decoded.keyframes.count == 2)
    #expect(decoded.speedCurve?.preset == .montage)
    #expect(decoded.mask?.shape == .rectangle)
    #expect(decoded.blendMode == .overlay)
    #expect(decoded.isReversed == true)
    #expect(decoded.stabilization?.strength == .medium)

    clip.freezeFrame = FreezeFrameConfig(sourceTime: 5.0, duration: 4.5)
    #expect(abs(clip.effectiveDuration - 4.5) < 0.001)
}

@Test func proEnhancementModelsCover4K60ColorGradingVoiceAIDynamicReframeTrackingAndTemplates() throws {
    // 1. 4K + 60fps
    #expect(VideoEditResolutionPreset.p2160.maxLongEdge == 3840)
    #expect(VideoEditFrameRatePreset.fps60.numericValue == 60)

    // 2. 고급 색상 보정 (LUT + HSL + 3-Way 컬러 휠 + 톤 커브)
    let grading = AdvancedColorGradingConfig(
        lutPreset: .tealOrange,
        hueShiftDegrees: 15,
        hslSaturationDelta: 0.2,
        shadowsWheel: ColorWheelRGB(r: -0.1, g: 0, b: 0.1),
        toneCurve: ToneCurveConfig(shadows: 0.20, highlights: 0.80)
    )
    let colorFilters = grading.ffmpegFilters()
    #expect(colorFilters.contains { $0.contains("colorbalance=") })
    #expect(colorFilters.contains { $0.contains("hue=") })
    #expect(colorFilters.contains { $0.contains("curves=") })

    // 3. AI 대사 복원 · 잔향 제거 · 채널별 EQ
    let voice = VoiceEnhancementConfig(enableNoiseReduction: true, enableVoiceRestoration: true, enableDereverb: true, strength: 0.8)
    let voiceFilters = voice.ffmpegAudioFilters()
    #expect(voiceFilters.contains { $0.contains("afftdn=") })
    #expect(voiceFilters.contains { $0.contains("agate=") })
    #expect(voiceFilters.contains { $0.contains("acompressor=") })

    let eq = AudioChannelEQConfig.from(preset: .vocalClarity)
    #expect(eq.ffmpegAudioFilters().contains { $0.contains("equalizer=") })

    // 4. 동적 리프레임 스무딩 & FFmpeg 동적 크롭 표현식
    let smoothed = DynamicReframeTrack.smoothed([
        DynamicReframePoint(time: 0, focusX: 0.2),
        DynamicReframePoint(time: 2, focusX: 0.8),
        DynamicReframePoint(time: 4, focusX: 0.5)
    ])
    let track = DynamicReframeTrack(isEnabled: true, points: smoothed)
    #expect(track.focusX(at: 1.0) > 0.2)
    #expect(track.ffmpegDynamicCropFilter(targetAspectRatio: 9.0 / 16.0)?.contains("crop=") == true)

    // 5. 모션 트래킹 보간
    let attach = MotionTrackedAttachment(
        kind: .sticker,
        stickerEmoji: "🔥",
        startTime: 1.0,
        endTime: 5.0,
        points: [MotionTrackPoint(time: 1.0, x: 0.2, y: 0.3), MotionTrackPoint(time: 5.0, x: 0.8, y: 0.7)]
    )
    let midPos = attach.position(at: 3.0)
    #expect(abs((midPos?.x ?? 0) - 0.5) < 0.01)
    #expect(abs((midPos?.y ?? 0) - 0.5) < 0.01)
    #expect(attach.position(at: 0.5) == nil)

    // 6. 영상 전체 디자인 템플릿 적용 & 프로젝트 Codable 라운드트립
    var proj = VideoEditProject(
        title: "Test",
        clips: [
            VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 10),
            VideoClipSegment(sourcePath: "/b.mp4", sourceDuration: 10)
        ]
    )
    VideoDesignTemplate.techReview.apply(to: &proj)
    #expect(proj.resolutionPreset == .p2160)
    #expect(proj.exportOptions.frameRate == .fps60)
    #expect(proj.exportOptions.voiceEnhancement.enableDereverb == true)

    proj.dynamicReframe = track
    proj.trackedAttachments = [attach]
    let encoded = try JSONEncoder().encode(proj)
    let decoded = try JSONDecoder().decode(VideoEditProject.self, from: encoded)
    #expect(decoded.resolutionPreset == .p2160)
    #expect(decoded.exportOptions.frameRate == .fps60)
    #expect(decoded.dynamicReframe?.points.count == 3)
    #expect(decoded.trackedAttachments.count == 1)
}








@Test func multiViewMontageRespectsTrimAndUsesEverySource() throws {
    let inputs = [MediaBinAsset(sourcePath: "/a.mp4", duration: 30, inPoint: 4, outPoint: 24),
                  MediaBinAsset(sourcePath: "/b.mp4", duration: 50, inPoint: 10, outPoint: 13)]
    let options = MultiViewMontage.candidates(inputs, target: 15)
    let result = try MultiViewMontage.assemble(#"<think>ignore</think>{"order":[4,3,3,900,0,-1]}"#, candidates: options)
    #expect(result.supplemented == 1)
    #expect(result.clips.map(\.sourcePath) == ["/b.mp4", "/a.mp4", "/a.mp4"])
    #expect(result.clips[0].sourceStart == 10 && result.clips[0].sourceEnd == 13)
    #expect(result.clips.dropFirst().allSatisfy { $0.sourceStart >= 4 && $0.sourceEnd <= 24 })
    #expect(VideoEditProject(clips: result.clips).totalDuration == 15)
    #expect(throws: (any Error).self) { try MultiViewMontage.assemble(#"{"order":[42]}"#, candidates: options) }
    let long = MultiViewMontage.candidates(inputs, target: 80)
    let all = try MultiViewMontage.assemble(#"{"order":[1,2,3]}"#, candidates: long)
    #expect(VideoEditProject(clips: all.clips).totalDuration == 23)
}

@Test func mainChannelSelectionAndSwitch() throws {
    let a = VideoOverlayClip(sourcePath: "/a.mp4", sourceDuration: 20, sourceStart: 2, sourceEnd: 12, layout: .pipTopRight)
    let b = VideoOverlayClip(sourcePath: "/b.mp4", sourceDuration: 10, sourceEnd: 10, layerOrder: 1)
    let logo = VideoOverlayClip(sourcePath: "/logo.png", sourceDuration: 10)
    let p = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/c.mp4", sourceDuration: 10)], overlayClips: [a,b,logo])
    let clips = EditTimelineEngine.mainClips(from: p, orderedIDs: [b.id,logo.id,b.id,a.id], originalSound: true)
    #expect(clips.map(\.id) == [b.id,a.id])
    #expect(clips.last?.sourceStart == 2 && clips.last?.sourceEnd == 12 && clips.last?.isMuted == false)
    let switched = try #require(EditTimelineEngine.switchPicture(in: p, at: 4, to: a.id))
    let active = MultiVideoEngine.activeOverlays(in: switched.overlayClips, at: 6)
    #expect(active.count == 1 && active.first?.layout == .fullCutaway && active.first?.sourceStart == 6)
    #expect(switched.overlayClips.first(where: { $0.id == logo.id })?.timelineStart == 0)
    let back = try #require(EditTimelineEngine.switchPicture(in: switched, at: 7, to: nil))
    #expect(MultiVideoEngine.activeOverlays(in: back.overlayClips, at: 8).isEmpty)
    #expect(EditTimelineEngine.switchPicture(in: p, at: 0.1, to: a.id) == nil)
}

@Test func montageEightSourcesAndMissingPicks() throws {
    let assets = (1...8).map { MediaBinAsset(sourcePath: "/\($0).mp4", duration: 100, inPoint: 10, outPoint: 90) }
    let options = MultiViewMontage.candidates(assets, target: 64)
    #expect(options.count == 32)
    let draft = try MultiViewMontage.assemble(#"{"order":[32,31,30,29,2]}"#, candidates: options)
    #expect(draft.supplemented == 13)
    #expect(Set(draft.clips.map(\.sourcePath)).count == 8)
    #expect(abs(VideoEditProject(clips: draft.clips).totalDuration - 64) < 0.000001)
    #expect(MultiViewMontage.candidates([assets[0],assets[0]], target: 30).isEmpty)
}

// MARK: - 편집 문법 감독

/// 4Hz 발화 곡선을 만듭니다. `talks`의 구간에서 해당 카메라가 말합니다.
private func directorAngles(duration: Double, talks: [(Int, Double, Double)], framings: [MulticamFraming]) -> [MulticamAngle] {
    framings.enumerated().map { index, framing in
        let envelope = (0..<Int(duration * 4)).map { step -> Float in
            let t = Double(step) / 4
            return talks.contains { $0.0 == index && t >= $0.1 && t < $0.2 } ? 0.9 : 0.05
        }
        var angle = MulticamAngle(label: "CAM \(index + 1)", sourcePath: "/cam\(index).mov", duration: duration, energyEnvelope: envelope, isAudioMaster: index == 0)
        angle.framing = framing
        return angle
    }
}

@Test func directorFollowsSpeakersAndSplitsRapidExchanges() {
    // 0~10초 CAM1, 10~20초 CAM2, 20~28초 1초씩 주고받기, 28~40초 CAM1.
    var talks: [(Int, Double, Double)] = [(0, 0, 10), (1, 10, 20), (0, 28, 40)]
    for k in 0..<8 { talks.append((k % 2, 20 + Double(k), 21 + Double(k))) }
    let angles = directorAngles(duration: 40, talks: talks, framings: [.medium, .medium])

    let show = EditGrammarDirector.plan(angles: angles, style: EditGrammarPreset.talkShow.style)
    func shot(at t: Double, in shots: [EditGrammarShot]) -> EditGrammarShot? { shots.first { $0.start <= t && t < $0.end } }
    #expect(shot(at: 5, in: show)?.angle == 0)
    #expect(shot(at: 15, in: show)?.angle == 1)
    #expect(shot(at: 24, in: show)?.layout == .split)
    #expect(shot(at: 34, in: show).map { $0.angle == 0 || $0.layout != .single } == true)
    // 샷은 빈틈없이 이어지고 최소 길이를 지킵니다.
    #expect(show.first?.start == 0 && show.last?.end == 40)
    #expect(zip(show, show.dropFirst()).allSatisfy { abs($0.end - $1.start) < 1e-9 })
    #expect(show.allSatisfy { $0.duration >= 2 - 1e-9 })

    // 분할을 쓰지 않는 스타일에서는 분할이 나오지 않습니다.
    let calm = EditGrammarDirector.plan(angles: angles, style: EditGrammarPreset.documentary.style)
    #expect(!calm.contains { $0.layout == .split })
    #expect(calm.count < show.count)
}

@Test func directorOpensWideAndCutsToReactionsInLongLines() {
    let angles = directorAngles(duration: 40, talks: [(0, 0, 40)], framings: [.medium, .close, .wide])
    let shots = EditGrammarDirector.plan(angles: angles, style: EditGrammarPreset.talkShow.style)
    #expect(shots.first?.angle == 2 && shots.first?.reason.hasPrefix("넓은 샷") == true)
    // 듣는 사람의 반응은 전체 화면 또는 PiP로 들어갑니다.
    #expect(shots.contains { $0.reason.contains("반응") })
    // 한 샷이 가장 긴 샷 길이를 크게 넘지 않습니다.
    #expect(shots.allSatisfy { $0.duration <= EditGrammarPreset.talkShow.style.maxShotSeconds * 1.6 })
}

@Test func directorUsesCloseUpsForEmphasizedLines() {
    let angles = directorAngles(duration: 20, talks: [(0, 0, 20)], framings: [.medium, .medium, .close])
    // CAM3은 CAM1을 가까이 찍은 카메라라고 보고 말하는 사람 가중치를 같게 둡니다.
    var shared = angles
    shared[2].energyEnvelope = shared[0].energyEnvelope
    let lines = [
        EditGrammarLine(start: 0, end: 6, text: "안녕하세요"),
        EditGrammarLine(start: 6, end: 12, text: "정말 믿을 수 없어요!", emphasis: 1),
        EditGrammarLine(start: 12, end: 20, text: "감사합니다"),
    ]
    let shots = EditGrammarDirector.plan(angles: shared, lines: lines, style: EditGrammarPreset.tension.style)
    let emphasized = shots.first { $0.start <= 8 && 8 < $0.end }
    #expect(emphasized?.angle == 2)
    #expect(emphasized?.reason.contains("클로즈업") == true)
}

@Test func directorCutsMaterializeSplitAndPictureInPictureOverlays() throws {
    let angles = directorAngles(duration: 12, talks: [(0, 0, 12)], framings: [.medium, .medium])
    var session = MulticamSession(angles: angles, cuts: [
        MulticamCutEvent(timelineTime: 0, angleIndex: 0),
        MulticamCutEvent(timelineTime: 4, angleIndex: 0, reason: "분할", layout: .split, companionAngle: 1),
        MulticamCutEvent(timelineTime: 8, angleIndex: 1, reason: "PiP", layout: .pip, companionAngle: 0),
    ])
    session.angles[1].audioOffsetSeconds = 1
    let decoded = try JSONDecoder().decode(MulticamSession.self, from: JSONEncoder().encode(session))
    #expect(decoded.cuts.map(\.layout) == [nil, .split, .pip] && decoded.companionAngleIndex(at: 5) == 1)

    let result = MultiVideoEngine.materializeMulticam(session: decoded)
    #expect(result.clips.count == 3)
    #expect(result.overlays.map(\.layout) == [.splitLeftRight, .pipBottomRight])
    #expect(result.overlays.map(\.timelineStart) == [4, 8])
    #expect(result.overlays[0].sourceStart == 3 && result.overlays.allSatisfy { $0.laneID == session.id && $0.isMuted })

    // 예전 형식(배치 정보 없음)도 그대로 읽힙니다.
    let legacy = #"{"id":"6F1D2C1E-0000-4000-8000-000000000001","timelineTime":2,"angleIndex":1,"reason":"수동"}"#
    let cut = try JSONDecoder().decode(MulticamCutEvent.self, from: Data(legacy.utf8))
    #expect(cut.layout == nil && cut.companionAngle == nil)
}

@Test func directorPromptParsesStyleAndEmphasis() throws {
    let raw = """
    좋아요. ```json
    {"style":{"pace":1.4,"split":"0.9","minShotSeconds":0.2,"maxShotSeconds":3},
     "emphasisLines":[{"index":1,"strength":0.9},{"index":99,"strength":1}],
     "summary":"빠른 토크쇼"}
    ```
    """
    let direction = try EditGrammarPrompt.parse(raw, lineCount: 3, fallback: EditGrammarPreset.interview.style)
    #expect(direction.style.pace == 1 && direction.style.split == 0.9)
    #expect(direction.style.minShotSeconds == 1 && direction.style.maxShotSeconds == 3)
    #expect(direction.style.speakerFocus == EditGrammarPreset.interview.style.speakerFocus)
    #expect(direction.emphasis == [1: 0.9] && direction.summary == "빠른 토크쇼")
    #expect(throws: (any Error).self) { try EditGrammarPrompt.parse("모르겠어요", lineCount: 3, fallback: .init()) }
}

@Test func directorSplitsScreenForStrongListenerReactions() {
    var angles = directorAngles(duration: 24, talks: [(0, 0, 24)], framings: [.medium, .medium])
    // CAM2는 12~15초에 크게 웃습니다(얼굴 움직임).
    angles[0].motionEnvelope = Array(repeating: 0.02, count: 24)
    angles[1].motionEnvelope = (0..<24).map { $0 >= 12 && $0 < 15 ? 0.2 : 0.02 }
    let shots = EditGrammarDirector.plan(angles: angles, style: EditGrammarPreset.talkShow.style)
    let during = shots.first { $0.start <= 13 && 13 < $0.end }
    #expect(during?.visibleAngles.contains(1) == true)
    #expect(during?.reason.contains("반응") == true)
    // 반응이 없으면 같은 구간에서 분할하지 않습니다.
    angles[1].motionEnvelope = Array(repeating: 0.02, count: 24)
    let calm = EditGrammarDirector.plan(angles: angles, style: EditGrammarPreset.talkShow.style)
    #expect(!calm.contains { $0.reason.hasPrefix("리액션 분할") || $0.reason.hasPrefix("크게 반응") })
}

@Test func musicMontageFindsTempoAndGrowsTheGrid() {
    // 120 BPM(0.5초 간격) 킥, 앞 16초는 작게, 뒤 16초는 크게.
    let hz = 50.0
    let envelope = (0..<Int(32 * hz)).map { i -> Float in
        let t = Double(i) / hz
        let pulse = t.truncatingRemainder(dividingBy: 0.5) < 0.06 ? 1.0 : 0.15
        return Float(pulse * (t < 16 ? 0.3 : 1.0))
    }
    let beat = MusicBeatAnalyzer.beats(envelope: envelope, hz: hz)
    #expect(abs(beat.bpm - 120) < 3)
    #expect(beat.times.count >= 60)

    let angles = directorAngles(duration: 32, talks: [], framings: [.wide, .medium, .close, .medium])
    let shots = MusicGridDirector.plan(angles: angles, beats: beat.times, energy: envelope, hz: hz, duration: 32)
    #expect(shots.first?.start == 0 && shots.last?.end == 32)
    #expect(shots.filter { $0.end <= 16 }.allSatisfy { $0.layout == .single })
    #expect(shots.contains { $0.layout == .grid && $0.visibleAngles.count == 4 })
    // 컷은 마디(2초) 경계에 놓입니다.
    #expect(shots.dropFirst().allSatisfy { abs(($0.start / 2).rounded() * 2 - $0.start) < 0.1 })

    // 4분할은 V1 + 오버레이 세 칸이 됩니다.
    var session = MulticamSession(angles: angles, cuts: EditGrammarDirector.cuts(from: shots))
    session.isAudioSynced = true
    let materialized = MultiVideoEngine.materializeMulticam(session: session)
    #expect(Set(materialized.overlays.map(\.layout)).isSuperset(of: [.gridTopRight, .gridBottomLeft, .splitGridBottomRight]))
    let grid = materialized.overlays.filter { $0.layout == .gridTopRight }
    #expect(MultiVideoEngine.baseVideoFrame(for: grid) == NormalizedOverlayFrame(x: 0, y: 0, width: 0.5, height: 0.5))
}

@Test func criticFlagsMonotonyAndRecutsBetter() {
    let angles = directorAngles(duration: 60, talks: [(0, 0, 60)], framings: [.medium, .medium])
    // 같은 길이로 두 카메라를 번갈아 자른, 화자가 절반만 보이는 컷.
    let monotone = (0..<12).map { k in
        EditGrammarShot(start: Double(k) * 5, end: Double(k + 1) * 5, layout: .single, angle: k % 2, companion: nil, reason: "")
    }
    let critique = EditGrammarCritic.review(shots: monotone, angles: angles, style: EditGrammarPreset.interview.style)
    #expect(critique.notes.contains { $0.contains("단조") })
    #expect(critique.notes.contains { $0.contains("말하는 사람") })
    #expect(critique.revisedStyle.speakerFocus > EditGrammarPreset.interview.style.speakerFocus)

    let recut = EditGrammarDirector.plan(angles: angles, style: critique.revisedStyle)
    #expect(EditGrammarCritic.review(shots: recut, angles: angles, style: critique.revisedStyle).score > critique.score)

    let verdict = try? EditGrammarCritic.parseLLM(#"{"verdict":"revise","notes":["반응이 부족합니다"],"style":{"reaction":0.9}}"#, base: critique.revisedStyle)
    #expect(verdict?.accept == false && verdict?.style.reaction == 0.9 && verdict?.notes == ["반응이 부족합니다"])
    #expect(verdict?.style.speakerFocus == critique.revisedStyle.speakerFocus)
}

@Test func multiViewSubtitlesFollowTheSpeakerSide() throws {
    // CAM1이 0~6초, CAM2가 6~12초에 말합니다. 전체 구간 좌우 2분할(왼쪽 CAM1, 오른쪽 CAM2).
    let angles = directorAngles(duration: 12, talks: [(0, 0, 6), (1, 6, 12)], framings: [.medium, .medium])
    let session = MulticamSession(angles: angles, cuts: [MulticamCutEvent(timelineTime: 0, angleIndex: 0, layout: .split, companionAngle: 1)])
    let built = MultiVideoEngine.materializeMulticam(session: session)
    let original = EditableSubtitleTrack(name: "원문", language: "en", cues: [
        EditableSubtitleCue(startTime: 1, endTime: 4, text: "Hello"),
        EditableSubtitleCue(startTime: 7, endTime: 10, text: "Hi"),
    ])
    let translated = EditableSubtitleTrack(name: "번역", language: "ko", cues: [
        EditableSubtitleCue(startTime: 1, endTime: 4, text: "안녕하세요"),
    ])
    let project = VideoEditProject(clips: built.clips, overlayClips: built.overlays, multicamSession: session, subtitleTracks: [original, translated])

    let speaker = MultiViewSubtitlePlacement.apply(.speaker, to: project)
    #expect(speaker.project.subtitleTracks[0].cues.map(\.zone) == [.left, .right])
    #expect(speaker.project.subtitleTracks[1].cues.map(\.zone) == [.left])
    let language = MultiViewSubtitlePlacement.apply(.language, to: project)
    #expect(language.project.subtitleTracks.map { $0.cues.first?.zone } == [.left, .right])
    let reset = MultiViewSubtitlePlacement.apply(.center, to: speaker.project)
    #expect(reset.changed == 3 && reset.project.subtitleTracks.allSatisfy { $0.cues.allSatisfy { $0.zone == nil } })

    // 저장 후에도 남고, ASS 자막은 해당 쪽 절반에 여백을 둡니다.
    let saved = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(speaker.project))
    #expect(saved.subtitleTracks[0].cues.map(\.zone) == [.left, .right])
    let ass = ASSSubtitleExporter.ass(tracks: saved.subtitleTracks, playResX: 1920, playResY: 1080)
    #expect(ass.contains(",48,1008,0,,Hello") && ass.contains(",1008,48,0,,Hi"))
}

// MARK: - 방송 편집

@Test func smpteDropFrameTimecode() {
    let df = BroadcastFrameRate.fps2997
    #expect(df.isDropFrame && !BroadcastFrameRate.fps25.isDropFrame)
    #expect(SMPTETimecode.string(frame: 1799, rate: df) == "00:00:59;29")
    #expect(SMPTETimecode.string(frame: 1800, rate: df) == "00:01:00;02")
    #expect(SMPTETimecode.string(frame: 17982, rate: df) == "00:10:00;00")
    #expect(SMPTETimecode.string(seconds: 0, rate: df, start: 3600) == "01:00:00;00")
    #expect(SMPTETimecode.string(seconds: 3600, rate: .fps25) == "01:00:00:00")
    #expect(abs(df.snap(1.0) - 30 * 1001 / 30000.0) < 1e-9)
    #expect(BroadcastFrameRate.nearestStandard(to: 29.97) == .fps2997)
    #expect(BroadcastFrameRate.nearestStandard(to: 59.94) == .fps5994)
}

@Test func broadcastMasterUsesTwoPassLoudnessAndLegalRange() {
    let log = """
    [Parsed_loudnorm_0 @ 0x1] 
    {
    \t"input_i" : "-4.75",
    \t"input_tp" : "-0.62",
    \t"input_lra" : "4.80",
    \t"input_thresh" : "-14.78",
    \t"output_i" : "-24.04",
    \t"normalization_type" : "dynamic",
    \t"target_offset" : "0.04"
    }
    [out#0/null @ 0x2] video:0KiB audio:5250KiB
    """
    let m = LoudnormMeasurement.parse(log)
    #expect(m == LoudnormMeasurement(integrated: -4.75, truePeak: -0.62, range: 4.8, threshold: -14.78, targetOffset: 0.04))
    let options = BroadcastDeliveryOptions(isEnabled: true, spec: .koreanHD, format: .proRes422HQ)
    let args = BroadcastMasterCommand.arguments(input: "in.mp4", output: "out.mov", options: options, rate: .fps2997, measured: m, hasAudio: true)
    let joined = args.joined(separator: " ")
    #expect(joined.contains("loudnorm=I=-24.00:TP=-2.00:LRA=20:measured_I=-4.75"))
    #expect(joined.contains("linear=true,aresample=48000"))
    #expect(joined.contains("fps=30000/1001") && joined.contains("format=yuv422p10le"))
    #expect(joined.contains("limiter=min=64:max=940:planes=1"))
    #expect(joined.contains("prores_ks") && joined.contains("pcm_s24le"))
    #expect(args[args.firstIndex(of: "-timecode")! + 1] == "01:00:00;00")
    let mxf = BroadcastMasterCommand.arguments(input: "a", output: "b.mxf", options: BroadcastDeliveryOptions(format: .xdcamHD422), rate: .fps2997, measured: nil, hasAudio: false)
    #expect(mxf.contains("mpeg2video") && mxf.contains("mxf") && !mxf.contains("-af"))
    #expect(mxf.joined(separator: " ").contains("limiter=min=16:max=235:planes=1"))
    // 측정이 없으면 1패스(동적) 정규화로 내려갑니다.
    #expect(!BroadcastMasterCommand.normalizeFilter(spec: .ebuR128, measured: nil).contains("linear"))
}

@Test func broadcastQCParsesFFmpegAnalysis() {
    var log = """
    [blackdetect @ 0x1] black_start:0 black_end:1.001 black_duration:1.001
    [blackdetect @ 0x1] black_start:20 black_end:21.5 black_duration:1.5
    [freezedetect @ 0x2] lavfi.freezedetect.freeze_start: 30.03
    [freezedetect @ 0x2] lavfi.freezedetect.freeze_duration: 3.0
    [freezedetect @ 0x2] lavfi.freezedetect.freeze_end: 33.03
    [silencedetect @ 0x3] silence_start: 40
    [silencedetect @ 0x3] silence_end: 45.5 | silence_duration: 5.5

    """
    // 50~51초: 1초에 밝기가 8번 크게 오르내림(섬광). 55~56초: 밝기 초과(Y 255).
    for k in 0..<1800 {
        let t = Double(k) / 30
        let flash = t >= 50 && t < 51 && (k / 2) % 2 == 0
        let avg = flash ? 200.0 : 100.0
        let ymax = t >= 55 && t < 56 ? 255 : 230
        log += "[Parsed_metadata_3 @ 0x4] frame:\(k) pts:\(k) pts_time:\(t)\n"
        log += "[Parsed_metadata_3 @ 0x4] lavfi.signalstats.YAVG=\(avg)\n"
        log += "[Parsed_metadata_4 @ 0x5] frame:\(k) pts:\(k) pts_time:\(t)\n"
        log += "[Parsed_metadata_4 @ 0x5] lavfi.signalstats.YMAX=\(ymax)\n"
        log += "[Parsed_metadata_5 @ 0x6] frame:\(k) pts:\(k) pts_time:\(t)\n"
        log += "[Parsed_metadata_5 @ 0x6] lavfi.signalstats.YMIN=16\n"
    }
    log += """
    [Parsed_ebur128_8 @ 0x7] Summary:

      Integrated loudness:
        I:         -16.2 LUFS
        Threshold: -26.2 LUFS

      Loudness range:
        LRA:         6.1 LU
        LRA low:   -22.0 LUFS

      True peak:
        Peak:       -0.8 dBFS
    """
    let report = BroadcastQC.parse(log: log, duration: 60, spec: .koreanHD, hasAudio: true)
    #expect(report.integratedLoudness == -16.2 && report.truePeak == -0.8 && report.loudnessRange == 6.1)
    #expect(!report.passed)
    let kinds = report.issues.map(\.kind)
    #expect(kinds.contains(.loudness) && kinds.contains(.truePeak))
    #expect(report.issues.first { $0.kind == .black && $0.start == 0 }?.severity == .info) // 시작 블랙은 참고
    #expect(report.issues.first { $0.kind == .black && $0.start == 20 }?.severity == .warning)
    #expect(report.issues.contains { $0.kind == .freeze && $0.start == 30.03 && $0.end == 33.03 })
    #expect(report.issues.contains { $0.kind == .silence && $0.start == 40 })
    #expect(report.issues.contains { $0.kind == .flash && ($0.start ?? 0) >= 49.9 && ($0.start ?? 0) < 51 })
    #expect(report.issues.contains { $0.kind == .legalLevel && abs(($0.start ?? 0) - 55) < 0.1 })
    let text = report.text(title: "master.mov", rate: .fps2997, startTimecode: 3600)
    #expect(text.contains("불합격") && text.contains("01:00:20;00"))

    let good = BroadcastQC.parse(log: "  Integrated loudness:\nSummary:\n    I:   -23.8 LUFS\n    Peak:  -3.0 dBFS\n", duration: 10, spec: .koreanHD, hasAudio: true)
    #expect(good.passed && good.summary.hasPrefix("QC 합격"))
}

@Test func broadcastCaptionRulesConformKoreanSubtitles() throws {
    let long = "오늘 저희 프로그램에서는 인공지능이 방송 편집을 어떻게 바꾸고 있는지 현장의 목소리를 직접 들어 보겠습니다"
    var track = EditableSubtitleTrack(name: "번역", language: "ko", cues: [
        EditableSubtitleCue(startTime: 1, endTime: 9, text: long),
        EditableSubtitleCue(startTime: 9.01, endTime: 9.4, text: "네"),
        EditableSubtitleCue(startTime: 11, endTime: 13, text: "감사합니다"),
    ])
    track.style.positionY = 0.95
    let rate = BroadcastFrameRate.fps2997
    let before = BroadcastCaptionRules.review(track, rate: rate)
    #expect(before.contains { $0.kind == .safeArea })
    #expect(before.contains { $0.message.contains("최대 16자") })

    let (fixed, changed) = BroadcastCaptionRules.conform(track, rate: rate)
    #expect(changed > 0)
    #expect(fixed.style.positionY == 0.88)
    #expect(fixed.cues.count > 3) // 긴 자막을 두 줄씩 나눔
    for cue in fixed.cues {
        let lines = cue.text.split(separator: "\n")
        #expect(lines.count <= 2)
        #expect(lines.allSatisfy { $0.count <= 16 })
        #expect(cue.endTime - cue.startTime >= 5.0 / 6.0 - 1e-6)
        #expect(abs(rate.snap(cue.startTime) - cue.startTime) < 1e-9)
    }
    for (a, b) in zip(fixed.cues, fixed.cues.dropFirst()) {
        #expect(b.startTime - a.endTime >= rate.seconds(ofFrame: 2) - 1e-6)
    }
    #expect(fixed.cues.map(\.text).joined(separator: " ").replacingOccurrences(of: "\n", with: " ") == long + " 네 감사합니다")
    let after = BroadcastCaptionRules.review(fixed, rate: rate)
    #expect(!after.contains { $0.severity == .error })
    #expect(!after.contains { $0.kind == .safeArea || $0.message.contains("최대 16자") || $0.message.contains("간격") || $0.message.contains("최소") })
    // 두 줄은 길이를 고르게, 아래 줄이 같거나 깁니다.
    #expect(BroadcastCaptionRules.wrap("방송 편집 자동화 기능을 소개합니다", maxChars: 16) == ["방송 편집 자동화", "기능을 소개합니다"])
}

@Test func lowerThirdsIntroduceEachSpeakerOnce() {
    let rate = BroadcastFrameRate.fps2997
    let track = EditableSubtitleTrack(name: "원문", language: "ko", cues: [
        EditableSubtitleCue(startTime: 2, endTime: 5, text: "안녕하세요", speaker: "김하늘 | 앵커"),
        EditableSubtitleCue(startTime: 6, endTime: 9, text: "반갑습니다", speaker: "이도윤, 교수"),
        EditableSubtitleCue(startTime: 12, endTime: 14, text: "네", speaker: "김하늘 | 앵커"),
        EditableSubtitleCue(startTime: 400, endTime: 403, text: "다시 돌아왔습니다", speaker: "김하늘 | 앵커"),
    ])
    let lower = BroadcastLowerThirds.generate(from: [track], rate: rate)
    #expect(lower?.name == BroadcastLowerThirds.trackName)
    #expect(lower?.cues.map(\.text) == ["김하늘\n앵커", "이도윤\n교수", "김하늘\n앵커"])
    #expect(lower?.cues.allSatisfy { $0.zone == .left } == true)
    #expect(BroadcastLowerThirds.generate(from: [EditableSubtitleTrack(cues: [EditableSubtitleCue(startTime: 0, endTime: 1, text: "a")])], rate: rate) == nil)
}

private func finishingProject() -> VideoEditProject {
    let a = VideoClipSegment(sourcePath: "/m/cam1.mp4", sourceDuration: 60, sourceStart: 2, sourceEnd: 10.01)
    let b = VideoClipSegment(sourcePath: "/m/cam1.mp4", sourceDuration: 60, sourceStart: 14, sourceEnd: 20)   // 점프컷
    let c = VideoClipSegment(sourcePath: "/m/cam2.mp4", sourceDuration: 60, sourceStart: 5, sourceEnd: 11)    // 장면 전환 → J컷
    let d = VideoClipSegment(sourcePath: "/m/cam1.mp4", sourceDuration: 60, sourceStart: 30, sourceEnd: 36)   // 대사가 컷을 넘음 → L컷
    let e = VideoClipSegment(sourcePath: "/m/cam1.mp4", sourceDuration: 60, sourceStart: 36, sourceEnd: 40)   // 이어지는 분할 컷
    // 타임라인: a 0~8.01, b ~14.01, c ~20.01, d ~26.01, e ~30.01. c→d 컷(약 20초)을 넘는 대사.
    let speech = EditableSubtitleTrack(cues: [EditableSubtitleCue(startTime: 19, endTime: 20.4, text: "계속 이어지는 말")])
    return VideoEditProject(clips: [a, b, c, d, e], subtitleTracks: [speech])
}

@Test func broadcastFinishingAddsSplitEditsAndCoversJumpCuts() {
    let rate = BroadcastFrameRate.fps2997
    let result = BroadcastFinishing.apply(to: finishingProject(), rate: rate)
    let clips = result.project.clips
    // 모든 클립 길이가 정수 프레임이라 컷이 프레임 경계에 옵니다.
    for clip in clips {
        let frames = clip.effectiveDuration / rate.seconds(ofFrame: 1)
        #expect(abs(frames - frames.rounded()) < 1e-6)
    }
    #expect(result.snappedClips >= 1)
    #expect(clips[1].punchInScale == 1.12)            // 점프컷 확대
    #expect(clips[2].audioLeadIn > 0.3)               // J컷
    #expect(clips[2].audioTailOut > 0.3)              // c→d 컷에서 L컷 (대사가 넘어감)
    #expect(clips[3].punchInScale == nil)
    #expect(clips[4].audioLeadIn == 0 && clips[3].audioTailOut == 0) // 이어지는 컷은 그대로
    #expect(clips[0].audioTailOut > 0 && clips[1].audioLeadIn > 0)   // 점프컷에도 짧은 크로스페이드
    #expect(result.jCuts == 1 && result.lCuts == 1 && result.punchIns == 1)
    #expect(BroadcastFinishing.isJumpCut(clips[0], clips[1]) && !BroadcastFinishing.isJumpCut(clips[3], clips[4]))
    // 저장 후에도 남습니다.
    let saved = try? JSONDecoder().decode(VideoClipSegment.self, from: JSONEncoder().encode(clips[2]))
    #expect(saved?.audioLeadIn == clips[2].audioLeadIn && saved?.audioTailOut == clips[2].audioTailOut)
}

@Test func editDecisionListsDescribeCutsSplitEditsAndOverlays() throws {
    let rate = BroadcastFrameRate.fps2997
    var project = BroadcastFinishing.apply(to: finishingProject(), rate: rate).project
    project.title = "뉴스 & 인터뷰"
    var overlay = VideoOverlayClip(sourcePath: "/m/cam2.mp4", sourceDuration: 60, sourceStart: 0, sourceEnd: 4, timelineStart: 2, layout: .pipBottomRight)
    overlay.layerOrder = 3
    project.overlayClips = [overlay]

    let xml = EditDecisionListExporter.fcpxml(project: project, rate: rate)
    let doc = try XMLDocument(xmlString: xml, options: [])
    let clips = try doc.nodes(forXPath: "//spine/asset-clip")
    #expect(clips.count == 5)
    #expect(try doc.nodes(forXPath: "//resources/asset").count == 2)
    #expect(xml.contains("frameDuration=\"1001/30000s\"") && xml.contains("tcFormat=\"DF\"") && xml.contains("tcStart=\"107999892/30000s\""))
    #expect(xml.contains("audioStart=") && xml.contains("audioDuration="))
    #expect(xml.contains("<adjust-transform scale=\"1.120 1.120\"/>"))
    #expect(try doc.nodes(forXPath: "//spine/asset-clip[1]/asset-clip[@lane='1']").count == 1)
    #expect(xml.contains("뉴스 &amp; 인터뷰"))

    let edl = EditDecisionListExporter.cmx3600(project: project, rate: rate)
    #expect(edl.hasPrefix("TITLE: 뉴스 & 인터뷰\r\nFCM: DROP FRAME"))
    let events = edl.components(separatedBy: "\r\n").filter { $0.range(of: #"^\d{3}  "#, options: .regularExpression) != nil }
    #expect(events.filter { $0.contains(" V ") }.count == 5)
    #expect(events.filter { $0.contains(" AA ") }.count == 5)
    #expect(events.first?.hasSuffix("01:00:00;00 01:00:08;00") == true)
    #expect(edl.contains("* J-CUT:") && edl.contains("* L-CUT:") && edl.contains("* PUNCH-IN: 112%") && edl.contains("* OVERLAY PIPBOTTOMRIGHT"))
}

@Test func broadcastProjectReviewFlagsFlashFrames() {
    let rate = BroadcastFrameRate.fps2997
    let project = VideoEditProject(clips: [
        VideoClipSegment(sourcePath: "/m/a.mp4", sourceDuration: 10, sourceStart: 0, sourceEnd: 4),
        VideoClipSegment(sourcePath: "/m/b.mp4", sourceDuration: 10, sourceStart: 0, sourceEnd: 0.1),
        VideoClipSegment(sourcePath: "/m/a.mp4", sourceDuration: 10, sourceStart: 5, sourceEnd: 9),
    ])
    let issues = BroadcastQC.reviewProject(project, rate: rate)
    #expect(issues.filter { $0.kind == .flashFrame }.count == 1)
    #expect(issues.first?.start == 4)
    let options = try? JSONDecoder().decode(VideoEditExportOptions.self, from: Data(#"{"mode":"burnInMP4"}"#.utf8))
    #expect(options?.broadcast == BroadcastDeliveryOptions())
}

@Test func fullMontagePreservesEveryFrameRangeAndUsesRankings() throws {
    let inputs = [MediaBinAsset(sourcePath: "/one.mp4", duration: 36, inPoint: 3, outPoint: 33),
                  MediaBinAsset(sourcePath: "/two.mp4", duration: 18, inPoint: 4, outPoint: 17)]
    let ranks = MultiViewMontage.chapters(inputs).reversed().map(\.clip)
    for style in MultiViewMontage.Style.allCases {
        let clips = try MultiViewMontage.fullLength(inputs, synchronized: false, style: style, interval: 5,
            ranked: ranks, dialogueEnds: ["/one.mp4": [5, 7.5, 14, 20, 29]])
        #expect(clips.first?.sourcePath == "/two.mp4")
        #expect(abs(VideoEditProject(clips: clips).totalDuration - 43) < 0.000001)
        for asset in inputs {
            let parts = clips.filter { $0.sourcePath == asset.sourcePath }
            #expect(parts.first?.sourceStart == asset.inPoint && parts.last?.sourceEnd == asset.outPoint)
            for (a,b) in zip(parts,parts.dropFirst()) { #expect(a.sourceEnd == b.sourceStart) }
        }
        if style == .dialogue { #expect(clips.contains { $0.sourceEnd == 7.5 }) }
        if style == .rhythm { #expect(Set(clips.map(\.effectiveDuration)).count > 2) }
    }
}

@Test func concurrentMontageCoversLongestOnce() throws {
    for count in 2...8 {
        let assets = (0..<count).map { MediaBinAsset(sourcePath: "/\($0).mp4", duration: Double($0 + 2) * 7, inPoint: 1) }
        for style in MultiViewMontage.Style.allCases {
            let clips = try MultiViewMontage.fullLength(assets, synchronized: true, style: style, interval: 6)
            #expect(Set(clips.map(\.sourcePath)).count == count)
            var cursor = 0.0
            for clip in clips {
                #expect(abs(clip.sourceStart - 1 - cursor) < 0.000001)
                #expect(clip.sourceEnd <= clip.sourceDuration)
                cursor += clip.effectiveDuration
            }
            let audio = MultiViewMontage.continuousAudio(assets[count-1])
            #expect(!audio.isLooping && abs(cursor - audio.effectiveDuration) < 0.000001)
        }
    }
}

@Test func longMontageBoundsWorkAndRejectsImpossibleSync() throws {
    let assets = (0..<8).map { MediaBinAsset(sourcePath: "/\($0).mp4", duration: 7200) }
    let clips = try MultiViewMontage.fullLength(assets, synchronized: false, style: .even, interval: 1)
    #expect(clips.count <= 480 && VideoEditProject(clips: clips).totalDuration == 57600)
    #expect(MultiViewMontage.chapters(assets).count == 32)
    let short = (0..<4).map { MediaBinAsset(sourcePath: "/\($0).mp4", duration: 0.5) }
    #expect(throws: (any Error).self) { try MultiViewMontage.fullLength(short, synchronized: true, style: .even, interval: 1) }
}

@Test func synchronizedMontageReservesFinalCamera() throws {
    let assets = [2.58, 2.23, 1.71, 1.33, 2.56].enumerated().map {
        MediaBinAsset(sourcePath: "/\($0.offset).mp4", duration: $0.element)
    }
    for style in MultiViewMontage.Style.allCases {
        let clips = try MultiViewMontage.fullLength(assets, synchronized: true, style: style, interval: 6)
        #expect(clips.last?.sourcePath == "/0.mp4")
        #expect(clips.allSatisfy { $0.effectiveDuration >= 0.19999 })
        #expect(abs(VideoEditProject(clips: clips).totalDuration - 2.58) < 0.000001)
    }
}

@Test func bRollPlannerMatchesSpeechCoversJumpCutsAndRespectsRules() {
    let rate = BroadcastFrameRate.fps2997
    var project = BroadcastFinishing.apply(to: finishingProject(), rate: rate).project
    #expect(project.clips[1].punchInScale == 1.12)
    // 대사: 공장 이야기(10~13초) — factory 자료와 맞아야 합니다. 인사는 덮지 않습니다.
    project.subtitleTracks[0].cues += [
        EditableSubtitleCue(startTime: 0.5, endTime: 2.5, text: "안녕하세요"),
        EditableSubtitleCue(startTime: 10, endTime: 13.5, text: "이 공장에서는 하루에 만 대를 생산합니다"),
    ]
    let factory = MediaBinAsset(sourcePath: "/m/plant.mp4", role: .bRoll, duration: 30, visualTags: ["factory", "machine"])
    let city = MediaBinAsset(sourcePath: "/m/street.mp4", role: .bRoll, duration: 30, visualTags: ["city", "road"])
    let interview = MediaBinAsset(sourcePath: "/m/cam1.mp4", role: .aRoll, duration: 60)
    #expect(BRollPlanner.score(text: "이 공장에서는 생산합니다", asset: factory) >= 1)
    #expect(BRollPlanner.score(text: "이 공장에서는 생산합니다", asset: city) == 0)

    let result = BRollPlanner.plan(project: project, assets: [factory, city, interview], rate: rate)
    let p = result.placements
    #expect(!p.isEmpty)
    // A-Roll(인터뷰 원본)은 B-Roll로 쓰지 않습니다.
    #expect(!p.contains { $0.assetID == interview.id })
    // 점프컷(약 8.01초)을 덮습니다.
    #expect(result.coveredJumpCutClipIDs == [project.clips[1].id])
    #expect(p.contains { $0.start <= 8.0 && $0.end >= 8.1 })
    // 길이 규칙, 시작 3초 보호, 서로 겹치지 않고 2초 간격.
    for x in p {
        #expect(x.end - x.start >= 2 - 1e-6 && x.end - x.start <= 6 + 1e-6)
        #expect(x.start >= 3)
    }
    for (a, b) in zip(p, p.dropFirst()) { #expect(b.start >= a.end + 2 - 1e-6) }
    // 새 사람(cam2, 약 14초) 첫 2초는 덮지 않습니다.
    #expect(!p.contains { $0.start < 16 && $0.end > 14.1 })
    // 오버레이: 전체 덮기, 현장음 -18dB, 자동 레인.
    #expect(result.overlays.allSatisfy { $0.layout == .fullCutaway && abs($0.volume - 0.125) < 1e-9 && !$0.isMuted && $0.laneID == BRollPlanner.laneID })

    // 적용하면 B-Roll로 가린 점프컷은 확대를 풀고, 다시 적용해도 자동 B-Roll이 중복되지 않습니다.
    let applied = BRollPlanner.apply(result, to: project)
    #expect(applied.clips[1].punchInScale == nil)
    let again = BRollPlanner.apply(BRollPlanner.plan(project: applied, assets: [factory, city], rate: rate), to: applied)
    #expect(again.overlayClips.count == applied.overlayClips.count)
    #expect(BroadcastQC.reviewProject(again, rate: rate).filter { $0.kind == .bRoll && $0.severity != .info }.isEmpty)
}

@Test func bRollLLMMatchesParseAndQCFlagsRepeats() {
    let cues = [EditableSubtitleCue(startTime: 4, endTime: 8, text: "시장 상인들은"), EditableSubtitleCue(startTime: 9, endTime: 12, text: "가격이 올랐다고")]
    let market = MediaBinAsset(sourcePath: "/m/market.mp4", role: .bRoll, duration: 20)
    let raw = "```json\n{\"matches\":[{\"line\":1,\"asset\":\"\(market.id.uuidString)\",\"reason\":\"시장 풍경\"},{\"line\":9,\"asset\":\"\(market.id.uuidString)\"},{\"line\":2,\"asset\":\"bad\"}]}\n```"
    let matches = BRollPlanner.parseLLM(raw, cues: cues, assets: [market])
    #expect(matches == [BRollPlanner.Match(cueID: cues[0].id, assetID: market.id, reason: "시장 풍경")])
    let prompt = BRollPlanner.llmPrompt(cues: cues, assets: [market])
    #expect(prompt.user.contains(market.id.uuidString) && prompt.user.contains("1 [4.0-8.0s] 시장 상인들은"))

    // 같은 장면 반복, 너무 짧은 B-Roll.
    var project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/m/a.mp4", sourceDuration: 60)])
    project.overlayClips = [
        VideoOverlayClip(sourcePath: "/m/market.mp4", sourceDuration: 20, sourceStart: 0, sourceEnd: 3, timelineStart: 5),
        VideoOverlayClip(sourcePath: "/m/market.mp4", sourceDuration: 20, sourceStart: 1, sourceEnd: 4, timelineStart: 12),
        VideoOverlayClip(sourcePath: "/m/b.mp4", sourceDuration: 20, sourceStart: 0, sourceEnd: 0.8, timelineStart: 30),
    ]
    let issues = BroadcastQC.reviewProject(project, rate: .fps2997).filter { $0.kind == .bRoll }
    #expect(issues.contains { $0.message.contains("다시 나옵니다") && abs(($0.start ?? -1) - 12) < 0.01 })
    #expect(issues.contains { $0.message.contains("짧아") && abs(($0.start ?? -1) - 30) < 0.01 })
}

@Test func bRollPlannerSlidesAroundProtectedRangesInShortPieces() {
    // 22초짜리 짧은 인터뷰: 인물 자막이 컷 근처까지 있어도 빈자리로 비켜서 넣어야 합니다.
    let rate = BroadcastFrameRate.fps2997
    let clips = [
        VideoClipSegment(sourcePath: "/m/cam1.mp4", sourceDuration: 40, sourceStart: 2, sourceEnd: 8),
        VideoClipSegment(sourcePath: "/m/cam1.mp4", sourceDuration: 40, sourceStart: 10, sourceEnd: 15),
        VideoClipSegment(sourcePath: "/m/cam2.mp4", sourceDuration: 40, sourceStart: 9, sourceEnd: 14),
        VideoClipSegment(sourcePath: "/m/cam3.mp4", sourceDuration: 40, sourceStart: 20, sourceEnd: 26),
    ]
    let speech = EditableSubtitleTrack(cues: [
        EditableSubtitleCue(startTime: 1, endTime: 4.3, text: "인공지능이 방송 편집을 어떻게"),
        EditableSubtitleCue(startTime: 4.4, endTime: 7.4, text: "현장의 목소리를 직접 들어 보겠습니다"),
        EditableSubtitleCue(startTime: 16.5, endTime: 21, text: "건설 현장에서도 인공지능을 씁니다"),
    ])
    let supers = EditableSubtitleTrack(name: BroadcastLowerThirds.trackName, cues: [
        EditableSubtitleCue(startTime: 1.3, endTime: 5.3, text: "김하늘\n앵커"),
        EditableSubtitleCue(startTime: 7.8, endTime: 11.8, text: "이도윤\n교수"),
    ])
    let project = VideoEditProject(clips: clips, subtitleTracks: [speech, supers])
    let office = MediaBinAsset(sourcePath: "/m/office.mp4", role: .bRoll, duration: 20, visualTags: ["computer", "technology"])
    let street = MediaBinAsset(sourcePath: "/m/street.mp4", role: .bRoll, duration: 20, visualTags: ["city", "construction"])
    for rate in [rate, BroadcastFrameRate.fps30, .fps25] {
    let result = BRollPlanner.plan(project: project, assets: [office, street], rate: rate)
    #expect(result.coveredJumpCutClipIDs == [clips[1].id])     // 6초 점프컷: 5.5~7.6 빈자리
    #expect(result.placements.count >= 2)
    for p in result.placements {
        #expect(!supers.cues.contains { $0.startTime - 0.2 < p.end - 1e-6 && $0.endTime + 0.2 > p.start + 1e-6 })
        #expect(p.start >= 3)
    }
    }
}

// MARK: - 영상 색인 · 단계별 AI 편집 · 스키마 강제

private func storySourceProject() -> VideoEditProject {
    // 원본 60초 하나를 통째로 올린 타임라인. 0~12초 A가 말함, 12~25초 B, 25~50초 말 없음, 50~58초 A.
    let clip = VideoClipSegment(sourcePath: "/m/talk.mp4", sourceDuration: 60, sourceStart: 0, sourceEnd: 60)
    let cues = [
        EditableSubtitleCue(startTime: 1, endTime: 5, text: "오늘은 인공지능 편집을 이야기합니다", speaker: "A"),
        EditableSubtitleCue(startTime: 5.2, endTime: 11, text: "현장에서 직접 써 본 결과를 말씀드릴게요", speaker: "A"),
        EditableSubtitleCue(startTime: 12, endTime: 18, text: "저는 처음엔 반신반의했습니다", speaker: "B"),
        EditableSubtitleCue(startTime: 18.3, endTime: 24.5, text: "그런데 결과물이 꽤 놀라웠어요", speaker: "B"),
        EditableSubtitleCue(startTime: 50, endTime: 57.5, text: "결국 중요한 건 사람의 판단입니다", speaker: "A"),
    ]
    return VideoEditProject(clips: [clip], subtitleTracks: [EditableSubtitleTrack(cues: cues)])
}

@Test func footageIndexerSplitsBySpeakerAndCoversSource() {
    let project = storySourceProject()
    let cues = FootageIndexer.sourceCues(for: project)["/m/talk.mp4"] ?? []
    #expect(cues.count == 5)
    let cards = FootageIndexer.cards(sourcePath: "/m/talk.mp4", duration: 60, cues: cues, firstID: 1)
    // 빈틈 없이 원본 전체를 덮고, 번호가 1부터 이어집니다.
    #expect(cards.first?.start == 0 && abs((cards.last?.end ?? 0) - 60) < 1e-6)
    for (a, b) in zip(cards, cards.dropFirst()) { #expect(abs(a.end - b.start) < 1e-6) }
    #expect(cards.map(\.id) == Array(1...cards.count))
    // A와 B의 대사가 다른 카드에 들어가고, 말 없는 25~50초는 20초 이하로 잘립니다.
    let a = cards.first { $0.transcript.contains("현장에서") }
    let b = cards.first { $0.transcript.contains("반신반의") }
    #expect(a?.speaker == "A" && b?.speaker == "B" && a?.id != b?.id)
    #expect(b?.transcript.contains("놀라웠어요") == true)
    #expect(cards.allSatisfy { $0.duration <= 20 + 1e-6 && $0.duration >= 1.5 - 1e-6 })
    #expect(cards.contains { $0.transcript.isEmpty && $0.start >= 24 && $0.end <= 51 })
    let line = FootageIndexer.line(cards[0])
    #expect(line.hasPrefix("#1 talk 00:00.0-") && line.contains("화자 A"))
    #expect(FootageIndexer.chunks(cards, maxChars: 200).count > 1)
    #expect(FootageIndexer.chunks(cards, maxChars: 200).flatMap { $0 }.map(\.id) == cards.map(\.id))
}

@Test func footageIndexMapsCuesThroughSpeedAndTimeline() {
    // 두 클립: 원본 10~20초(2배속), 원본 0~5초. 타임라인 자막을 원본 시각으로 되돌립니다.
    let a = VideoClipSegment(sourcePath: "/m/x.mp4", sourceDuration: 30, sourceStart: 10, sourceEnd: 20, playbackRate: 2)
    let b = VideoClipSegment(sourcePath: "/m/x.mp4", sourceDuration: 30, sourceStart: 0, sourceEnd: 5)
    let track = EditableSubtitleTrack(cues: [EditableSubtitleCue(startTime: 1, endTime: 2, text: "빠른 말"),
                                             EditableSubtitleCue(startTime: 6, endTime: 7, text: "처음 말")])
    let project = VideoEditProject(clips: [a, b], subtitleTracks: [track])
    let cues = FootageIndexer.sourceCues(for: project)["/m/x.mp4"] ?? []
    #expect(cues.count == 2)
    #expect(abs(cues[0].start - 1) < 1e-6 && cues[0].text == "처음 말")
    #expect(abs(cues[1].start - 12) < 1e-6 && abs(cues[1].end - 14) < 1e-6)
    // 색인 카드를 타임라인 시각으로 되돌립니다(기존 AI 편집 프롬프트용).
    let index = FootageIndex(cards: [ShotCard(id: 1, sourcePath: "/m/x.mp4", start: 12, end: 16, visual: "공장"),
                                     ShotCard(id: 2, sourcePath: "/m/x.mp4", start: 0, end: 4)],
                             visionLabel: "test", sourceDurations: ["/m/x.mp4": 30])
    #expect(index.covers(project))
    let mapped = index.timelineCards(for: project)
    #expect(mapped.count == 2 && abs(mapped[0].start - 1) < 1e-6 && abs(mapped[0].end - 3) < 1e-6)
    #expect(abs(mapped[1].start - 5) < 1e-6)
    var withIndex = project
    withIndex.footageIndex = index
    let decoded = try? JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(withIndex))
    #expect(decoded?.footageIndex == index)
    let prompt = AIEditPromptBuilder.buildPrompt(project: withIndex, signals: VideoEditSignalProfile(sourcePath: "/m/x.mp4", duration: 30),
                                                 recipe: nil, userInstruction: "", targetDurationSeconds: nil, styleProfile: nil)
    #expect(prompt.user.contains("SHOT LOG") && prompt.user.contains("[1.0-3.0] 공장"))
}

@Test func stagedStoryEditorPicksStructuresPrunesAndAssembles() {
    var project = storySourceProject()
    project.overlayClips = [VideoOverlayClip(sourcePath: "/m/b.mp4", sourceDuration: 10, timelineStart: 3)]
    let cues = FootageIndexer.sourceCues(for: project)["/m/talk.mp4"] ?? []
    let cards = FootageIndexer.cards(sourcePath: "/m/talk.mp4", duration: 60, cues: cues, firstID: 1)
    let index = FootageIndex(cards: cards, visionLabel: "Apple Vision", sourceDurations: ["/m/talk.mp4": 60])
    let aID = cards.first { $0.transcript.contains("현장에서") }!.id
    let bID = cards.first { $0.transcript.contains("반신반의") }!.id
    let endID = cards.first { $0.transcript.contains("판단") }!.id
    let silentID = cards.first { $0.transcript.isEmpty }!.id

    // 1단계 응답: 잘못된 번호와 중복은 버립니다.
    let picksRaw = """
    {"picks":[{"shot":\(endID),"score":95,"role":"hook","reason":"결론이 강함"},{"shot":\(aID),"score":80,"role":"key","reason":"주제 소개"},
    {"shot":\(bID),"score":70,"role":"key","reason":"반전"},{"shot":\(silentID),"score":20,"role":"visual","reason":"빈 화면"},
    {"shot":999,"score":90,"role":"key","reason":"없음"},{"shot":\(aID),"score":10,"role":"key","reason":"중복"}]}
    """
    let picks = StagedStoryEditor.parsePicks(picksRaw, valid: Set(cards.map(\.id)))
    #expect(picks.map(\.shot) == [endID, aID, bID, silentID])
    let prompt = StagedStoryEditor.structurePrompt(index: index, picks: picks, brief: "결론 먼저", targetSeconds: 30)
    #expect(prompt.user.contains("#\(endID) talk") && prompt.user.contains("95 · hook"))

    // 2단계 응답: 결론을 앞에, B는 일부만(원본 18~24.5초), 빈 화면을 본문에.
    let bCard = index.card(bID)!
    let structureRaw = """
    ```json
    {"summary":"결론부터 보여 주고 경험담으로 뒷받침","sequence":[
    {"shot":\(endID),"part":"opening","reason":"결론으로 시작"},
    {"shot":\(aID),"part":"body","reason":"주제"},
    {"shot":\(bID),"part":"body","keepFrom":18.0,"keepTo":\(bCard.end + 5),"reason":"반전만"},
    {"shot":\(silentID),"part":"body","reason":"쉼"},
    {"shot":12345,"part":"body","reason":"없음"}]}
    ```
    """
    let structure = StagedStoryEditor.parseStructure(structureRaw, index: index, allowed: Set(picks.map(\.shot)))
    #expect(structure.steps.map(\.shot) == [endID, aID, bID, silentID])
    #expect(structure.steps[2].keepFrom == 18 && structure.steps[2].keepTo == bCard.end)   // 샷 범위 안으로 잘림
    #expect(structure.summary.hasPrefix("결론부터"))

    // 3단계: 목표 30초 → 점수 낮은 빈 화면(본문)을 뺍니다. 시작은 지킵니다.
    let pruned = StagedStoryEditor.prune(structure.steps, index: index, picks: picks, targetSeconds: 30)
    #expect(pruned.dropped == [silentID])
    #expect(pruned.steps.first?.shot == endID)

    // 조립: 순서대로 원본 구간을 잇고 자막을 새 시각으로 옮깁니다. V2 오버레이는 뺍니다.
    let result = StagedStoryEditor.assemble(project: project, index: index, steps: pruned.steps, picks: picks,
                                            summary: structure.summary, dropped: pruned.dropped)
    let clips = result.project.clips
    #expect(clips.count == 3)
    #expect(clips[0].sourceStart == index.card(endID)!.start && clips[2].sourceStart == 18)
    #expect(result.project.overlayClips.isEmpty && result.removedOverlays == 1)
    let out = result.project.subtitleTracks[0].cues
    #expect(out.first?.text == "결국 중요한 건 사람의 판단입니다")
    #expect(abs((out.first?.startTime ?? -1) - (50 - index.card(endID)!.start)) < 1e-6)
    #expect(out.contains { $0.text.contains("놀라웠어요") } && !out.contains { $0.text.contains("반신반의") })
    #expect(out.contains { $0.speaker == "A" })
    #expect(result.decisions.map(\.part) == ["opening", "body", "body"] && result.decisions[0].score == 95)
    #expect(abs(result.decisions[2].timelineEnd - result.project.totalDuration) < 1e-6)
}

@Test func visionAndSchemaParsing() {
    let raw = """
    {"shots":[{"n":1,"visual":"공장 생산 라인에서 로봇 팔이 부품을 옮김","shot":"wide","people":0,"quality":"ok","tags":["공장","로봇"]},
    {"n":2,"visual":"","shot":"close","people":1,"quality":"ok","tags":[]},
    {"n":3,"visual":"어두운 복도","shot":"weird","people":0,"quality":"foggy","tags":["복도"]}]}
    """
    let parsed = FootageIndexer.parseVision(raw, count: 3)
    #expect(parsed.count == 2 && parsed[1]?.shot == "wide" && parsed[3]?.shot == "" && parsed[3]?.quality == "ok")
    let prompt = FootageIndexer.visionPrompt(cards: [ShotCard(id: 7, sourcePath: "/m/a.mp4", start: 0, end: 5, transcript: "안녕")])
    #expect(prompt.user.contains("n=1: 안녕") && prompt.system.contains("Korean"))
    // 스키마는 모두 올바른 JSON이어야 서버가 받아 줍니다.
    for schema in [AIEditPlanParser.schema, FootageIndexer.visionSchema, StagedStoryEditor.pickSchema, StagedStoryEditor.structureSchema, BRollPlanner.schema] {
        let object = try? JSONSerialization.jsonObject(with: Data(schema.schemaJSON.utf8)) as? [String: Any]
        #expect(object?["type"] as? String == "object", "\(schema.name)")
    }
    #expect(ExternalLLMClient.looksLikeSchemaRejection(Data(#"{"error":"Unsupported response_format type"}"#.utf8)))
    #expect(!ExternalLLMClient.looksLikeSchemaRejection(Data(#"{"error":"model not found"}"#.utf8)))
    // B-Roll: 비전 설명의 한국어 낱말이 대사와 맞으면 점수가 오릅니다.
    var asset = MediaBinAsset(sourcePath: "/m/clip007.mp4", role: .bRoll, duration: 10)
    #expect(BRollPlanner.score(text: "공장에서 로봇이 일합니다", asset: asset) == 0)
    asset.visualDescription = "공장 생산 라인 · 로봇 팔 · 부품"
    #expect(BRollPlanner.score(text: "공장에서 로봇이 일합니다", asset: asset) >= 2)
}


@Test func randomTimelineUsesNonOverlappingSections() throws {
    let project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 128)])
    for target: Double? in [nil, 15, 30, 60] {
        let plan = try AIEditPlanBuilder.randomPlan(project: project, target: target)
        let conform = AIEditConform(plan, project: project)
        #expect(conform.issue == nil)
        #expect(abs(conform.duration - (target ?? 128)) < 0.000001)
        let ordered = conform.spans.sorted { $0.start < $1.start }
        #expect(zip(ordered, ordered.dropFirst()).allSatisfy { $0.end <= $1.start + 0.000001 })
        #expect(conform.spans.first?.start != ordered.first?.start)
    }
}

@Test func randomMontageRespectsRangesAndTiming() throws {
    let inputs = (0..<4).map { MediaBinAsset(sourcePath: "/\($0).mp4", duration: Double(23 + $0), inPoint: 3, outPoint: Double(20 + $0)) }
    for _ in 0..<10 {
        let highlights = MultiViewMontage.randomHighlights(inputs, target: 30)
        #expect(abs(VideoEditProject(clips: highlights).totalDuration - 30) < 0.000001)
        #expect(Set(highlights.map(\.sourcePath)).count == 4)
        for style in MultiViewMontage.Style.allCases {
            let full = try MultiViewMontage.fullLength(inputs, synchronized: false, style: style, interval: 3, randomized: true)
            #expect(abs(VideoEditProject(clips: full).totalDuration - 74) < 0.000001)
            for input in inputs {
                let parts = full.filter { $0.sourcePath == input.sourcePath }
                #expect(parts.first?.sourceStart == 3 && parts.last?.sourceEnd == input.outPoint)
                #expect(zip(parts, parts.dropFirst()).allSatisfy { $0.sourceEnd == $1.sourceStart })
            }
            let sync = try MultiViewMontage.fullLength(inputs, synchronized: true, style: style, interval: 3, randomized: true)
            #expect(abs(VideoEditProject(clips: sync).totalDuration - 20) < 0.000001)
            #expect(Set(sync.map(\.sourcePath)).count == 4)
        }
    }
}

@Test func storyProposalReviewCriticAndChat() {
    let project = storySourceProject()
    let sourceCues = FootageIndexer.sourceCues(for: project)
    let cues = sourceCues["/m/talk.mp4"] ?? []
    let cards = FootageIndexer.cards(sourcePath: "/m/talk.mp4", duration: 60, cues: cues, firstID: 1)
    let index = FootageIndex(cards: cards, visionLabel: "Apple Vision", sourceDurations: ["/m/talk.mp4": 60])
    let aID = cards.first { $0.transcript.contains("현장에서") }!.id
    let bID = cards.first { $0.transcript.contains("반신반의") }!.id
    let endID = cards.first { $0.transcript.contains("판단") }!.id
    let silentID = cards.first { $0.transcript.isEmpty }!.id
    let picks = [
        StagedStoryEditor.Pick(shot: endID, score: 95, role: "hook", reason: "결론"),
        StagedStoryEditor.Pick(shot: aID, score: 80, role: "key", reason: "주제"),
        StagedStoryEditor.Pick(shot: bID, score: 70, role: "key", reason: "반전"),
        StagedStoryEditor.Pick(shot: silentID, score: 20, role: "visual", reason: "빈 화면"),
    ]
    var proposal = StoryProposal(index: index, picks: picks,
                                 steps: [StagedStoryEditor.Step(shot: endID, part: "opening", reason: "결론"),
                                         StagedStoryEditor.Step(shot: aID, part: "body", reason: "주제")],
                                 summary: "s", targetSeconds: 30, source: project)

    // 4. 검토·승인: 후보 넣기, 끄기, 순서 바꾸기 → 꺼진 샷은 조립하지 않습니다.
    #expect(proposal.alternates.map(\.shot) == [bID, silentID])
    proposal.add(bID)
    proposal.add(silentID)
    #expect(proposal.steps.map(\.shot) == [endID, aID, bID, silentID])
    proposal.toggle(silentID)
    proposal.move(bID, by: -1)
    #expect(proposal.steps.map(\.shot) == [endID, bID, aID, silentID] && proposal.enabledCount == 3)
    let assembled = proposal.assemble()
    #expect(assembled.project.clips.count == 3 && assembled.project.clips[1].sourceStart == index.card(bID)!.start)

    // 5. 규칙 검사: 문장 중간에서 끊긴 샷과 같은 원본 점프컷을 잡습니다.
    var cutMid = proposal
    let bCard = index.card(bID)!
    let bCue = cues.first { $0.text.contains("반신반의") }!
    cutMid.steps[1].keepTo = (bCue.start + bCue.end) / 2
    let notes = StoryCritic.lint(cutMid, sourceCues: sourceCues)
    #expect(notes.contains { $0.shot == bID && $0.kind == "midSentenceOut" })
    #expect(notes.contains { $0.kind == "jumpCut" })
    let prompt = StoryCritic.prompt(cutMid, notes: notes, brief: "", sourceCues: sourceCues, withImages: true)
    #expect(prompt.user.contains("RULE CHECK") && prompt.user.contains("UNUSED CANDIDATES") == false)
    #expect(prompt.system.contains("outgoing shot"))

    // 비평 응답 적용: 다듬기(샷 범위로 자름), 옮기기, 바꾸기, 없는 샷·마지막 한 개 빼기는 무시.
    let raw = """
    {"score":62,"verdict":"반전이 잘림","fixes":[
    {"action":"trim","shot":\(bID),"keepFrom":\(bCard.start - 5),"keepTo":\(bCue.end + 0.1),"reason":"문장 끝까지"},
    {"action":"move","shot":\(aID),"position":2,"reason":"주제를 먼저"},
    {"action":"replace","shot":\(endID),"replacement":\(silentID),"reason":"조용히 시작"},
    {"action":"drop","shot":777,"reason":"없음"}]}
    """
    let parsed = StoryCritic.parse(raw)!
    #expect(parsed.score == 62 && parsed.fixes.count == 4)
    let applied = StoryCritic.apply(parsed.fixes, to: &cutMid)
    #expect(applied.count == 3)
    #expect(cutMid.steps.filter(\.isEnabled).map(\.shot) == [silentID, aID, bID])
    let bStep = cutMid.steps.first { $0.shot == bID }!
    #expect(bStep.keepFrom == nil && abs((bStep.keepTo ?? 0) - min(bCard.end, bCue.end + 0.1)) < 1e-9)
    #expect(cutMid.steps.first?.part == "opening")
    var single = StoryProposal(index: index, picks: picks, steps: [StagedStoryEditor.Step(shot: aID, part: "body", reason: "")],
                               summary: "", targetSeconds: nil, source: project)
    #expect(StoryCritic.apply([StoryCritic.Fix(action: "drop", shot: aID, reason: "")], to: &single).isEmpty)

    // 6. 대화: 재생 위치·선택 자막 표시와 이전 대화를 넣습니다.
    let cueID = project.subtitleTracks[0].cues[1].id
    let chat = EditChat.prompt(project: project, context: EditChat.Context(playhead: project.subtitleTracks[0].cues[1].startTime + 0.1, selectedCueID: cueID),
                               history: [EditChat.Turn(user: "앞부분 잘라", reply: "잘랐습니다")], message: "이 자막 짧게")
    #expect(chat.user.contains("← SELECTED") && chat.user.contains("← PLAYHEAD"))
    #expect(chat.user.contains("user: 앞부분 잘라") && chat.user.hasSuffix("USER MESSAGE: 이 자막 짧게"))
    #expect(chat.system.contains("refineSubtitle"))
}

@Test func aiMixedFullKeepCutAndSpeedMatchesPreview() throws {
    let project = VideoEditProject(clips: [
        VideoClipSegment(sourcePath: "/first.mp4", sourceDuration: 60),
        VideoClipSegment(sourcePath: "/last.mp4", sourceDuration: 43.1)
    ], subtitleTracks: [.init(name: "자막", language: "ko", cues: [
        .init(startTime: 92, endTime: 92.6, text: "삭제"),
        .init(startTime: 94, endTime: 97, text: "유지")
    ])])
    let raw = """
    {"summary":"뮤직비디오","operations":[
        {"type":"cutRange","start":91.7,"end":93},
        {"type":"keepRanges","ranges":[{"start":0,"end":103.1}]},
        {"type":"setSpeed","start":0,"end":103.1,"rate":1.5},
        {"type":"setAspectAndCrop","preset":"original"},
        {"type":"setColorEffect","preset":"cinema"},
        {"type":"configureAudio","normalizeLoudness":true}
    ]}
    """
    var plan = try AIEditPlanParser.parse(rawOutput: raw, project: project, detectedFaceFocusX: nil, engineLabel: "test").reviewable
    let preview = AIEditConform(plan, project: project)
    #expect(preview.issue == nil)
    #expect(preview.keepOffsets == [0])
    let result = AIEditPlanExecutor.apply(plan, to: project)
    #expect(result.appliedCount == 6)
    #expect(abs(result.project.totalDuration - (103.1 - 1.3) / 1.5) < 0.000001)
    #expect(preview.duration == result.project.totalDuration)
    #expect(result.project.clips.count == 3)
    #expect(result.project.clips.allSatisfy { $0.playbackRate == 1.5 })
    #expect(result.project.colorEffect == .cinema && result.project.exportOptions.normalizeLoudness)
    #expect(result.project.subtitleTracks.first?.cues.map(\.text) == ["유지"])
    plan.operations[0].isEnabled = false
    #expect(abs(AIEditConform(plan, project: project).duration - 103.1 / 1.5) < 0.000001)
}

@Test func aiMixedKeepOffsetsRespectOrderRepeatsAndMergedCuts() {
    let project = VideoEditProject(clips: [.init(sourcePath: "/video.mp4", sourceDuration: 20)])
    var plan = AIEditPlan(summary: "", operations: [
        .init(kind: .keepRanges([.init(start: 10, end: 16), .init(start: 0, end: 5), .init(start: 10, end: 16)]), reason: ""),
        .init(kind: .cutRange(start: 11, end: 13), reason: ""),
        .init(kind: .cutRange(start: 12, end: 14), reason: ""),
        .init(kind: .cutRange(start: 4, end: 6), reason: "")
    ]).reviewable
    let mapping = AIEditConform(plan, project: project)
    #expect(mapping.issue == nil)
    #expect(mapping.keepOffsets == [0, 3, 7])
    #expect(mapping.clips.map(\.sourceStart) == [10,14,0,10,14])
    #expect(mapping.clips.map(\.sourceEnd) == [11,16,4,11,16])
    plan.operations.append(.init(kind: .cutRange(start: 0, end: 5), reason: ""))
    #expect(AIEditConform(plan, project: project).issue != nil)
    #expect(AIEditPlanExecutor.apply(plan, to: project).appliedCount == 0)
}

@Test func audioJoinsPreserveOtherEdgesAndRoundTrip() throws {
    var clips = ["a", "b", "c"].map { VideoClipSegment(sourcePath: "/\($0).mp4", sourceDuration: 10, sourceStart: 2, sourceEnd: 8, volume: 0.8) }
    clips[0].fadeInDuration = 1
    clips[2].fadeOutDuration = 1
    ClipAudioTransition.dip.apply(to: &clips, at: 1, duration: 2)
    #expect(clips[0].monitorGain(at: 6) == 0.24)
    #expect(clips[1].monitorGain(at: 0) == 0.24)
    #expect(abs(clips[1].monitorGain(at: 0.5) - 0.52) < 0.00001)
    #expect(!ClipAudioTransition.cross.apply(to: &clips, at: 2, duration: 1))
    #expect(clips[1].audioTailOut == 0.5 && clips[2].audioLeadIn == 0.5)
    #expect(ClipAudioTransition.current(clips[0], clips[1]).type == .dip)
    let restored = try JSONDecoder().decode([VideoClipSegment].self, from: JSONEncoder().encode(clips))
    #expect(restored == clips)
    let split = EditTimelineEngine.splitClip(in: VideoEditProject(clips: clips), at: 9).project.clips
    #expect(split[1].audioTailOut == 0 && split[2].audioTailOut == 0.5)
    #expect(split[1].fadeInFloor == 0.3 && split[2].fadeInFloor == nil)
    for i in 1..<clips.count { ClipAudioTransition.off.apply(to: &clips, at: i, duration: 0) }
    #expect(clips[0].fadeInDuration == 1 && clips[2].fadeOutDuration == 1)
    #expect(!clips[1].hasAudioEnvelope)
}

@Test func audioJoinsClampAndUseFadesWhenNoHandles() {
    var clips = [VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 2),
                 VideoClipSegment(sourcePath: "/b.mp4", sourceDuration: 1)]
    #expect(ClipAudioTransition.cross.apply(to: &clips, at: 1, duration: 4))
    #expect(clips[0].fadeOutDuration == 0.9 && clips[1].fadeInDuration == 0.45)
    clips[1].sourceStart = 0.3
    #expect(!ClipAudioTransition.lead.apply(to: &clips, at: 1, duration: 2))
    #expect(clips[1].audioLeadIn == 0.3 && clips[0].fadeOutDuration == 0)
    clips[0].sourceEnd = 1
    #expect(!ClipAudioTransition.tail.apply(to: &clips, at: 1, duration: 1))
    #expect(abs(clips[0].audioTailOut - 0.28) < 0.00001 && clips[1].audioLeadIn == 0)
    clips[0].playbackRate = 2
    #expect(ClipAudioTransition.cross.apply(to: &clips, at: 1, duration: 1))
    #expect(clips[0].audioTailOut == 0 && clips[1].audioLeadIn == 0)
    clips[1].detachedAudioID = UUID()
    #expect(clips[1].monitorGain(at: 0.4) == 0)
}

@Test func automaticRejoinPreservesManualCutAndOriginalSettings() throws {
    var source = VideoClipSegment(sourcePath: "/join.mov", sourceDuration: 30, sourceStart: 2, sourceEnd: 26,
                                  playbackRate: 1.5, volume: 0.8, fadeInDuration: 0.2, fadeOutDuration: 0.4)
    source.punchInScale = 1.12
    source.fadeOutFloor = 0.3
    source.detachedAudioID = UUID()
    let original = VideoEditProject(clips: [source])
    let manual = EditTimelineEngine.splitClip(in: original, at: 8).project
    let cuts = [14.0, 1.234, 1.234, 6.75, 8.0].map {
        AutoDetectedSceneCut(sourcePath: source.sourcePath, sourceTime: 2 + $0 * 1.5, timelineTime: $0)
    }
    let split = SceneCutDetectionEngine.applyCuts(cuts, to: manual, autoTransition: .crossDissolve)
    #expect(split.splitCount == 3)
    let saved = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(split.project))
    #expect(abs(saved.totalDuration - original.totalDuration) < 0.000001)
    for (a,b) in zip(saved.clips, saved.clips.dropFirst()) { #expect(a.sourceEnd == b.sourceStart) }
    let joined = EditTimelineEngine.joining(saved.clips, scope: .automatic)
    #expect(joined == manual.clips)
    #expect(EditTimelineEngine.joining(joined, scope: .continuous) == original.clips)
    #expect(EditTimelineEngine.joining(saved.clips, scope: .before(saved.clips[1].id)).count == 4)
}

@Test func rejoinProtectsEditedBoundariesAndRendersContinuousCuts() {
    let source = VideoClipSegment(sourcePath: "/join.mov", sourceDuration: 10)
    let raw = VideoEditProject(clips: [source])
    let split = SceneCutDetectionEngine.applyCuts([.init(sourcePath: source.sourcePath, sourceTime: 4, timelineTime: 4)], to: raw).project
    #expect(EditTimelineEngine.joining(split.clips, scope: .continuous) == raw.clips)
    for edit in 0..<6 {
        var clips = split.clips
        switch edit {
        case 0: clips[1].sourceStart += 0.01
        case 1: clips[1].playbackRate = 2
        case 2: clips[1].isMuted = true
        case 3: clips[1].transitionIn = .init(type: .wipeLeft)
        case 4: clips[0].fadeOutDuration = 0.2
        default: clips[1].sourcePath = "/other.mov"
        }
        #expect(EditTimelineEngine.joining(clips, scope: .automatic) == clips)
        #expect(EditTimelineEngine.joining(clips, scope: .continuous) == clips)
    }
}

@Test func selectedCutRangeIsAtomic() throws {
    var clips = (0..<5).map { i in
        VideoClipSegment(sourcePath: "/source.mov", sourceDuration: 5, sourceStart: Double(i), sourceEnd: Double(i+1))
    }
    let ids = Set(clips[1...3].map(\.id))
    let range = try #require(EditTimelineEngine.selectedRange(in: clips, ids: ids))
    #expect(range == 1..<4)
    #expect(EditTimelineEngine.selectedRange(in: clips, ids: [clips[0].id, clips[2].id]) == nil)
    #expect(EditTimelineEngine.selectedRange(in: clips, ids: [clips[0].id, UUID()]) == nil)
    clips[2].transitionIn = .init(type: .wipeLeft)
    #expect(EditTimelineEngine.mergedSegment(clips[range]) == nil)
    clips[2].autoCutTransition = clips[2].transitionIn
    let merged = try #require(EditTimelineEngine.mergedSegment(clips[range]))
    #expect(merged.id == clips[1].id)
    #expect(merged.sourceStart == 1 && merged.sourceEnd == 4)
    clips[3].volume = 0.2
    #expect(EditTimelineEngine.mergedSegment(clips[range]) == nil)
}

@Test func precisionEditsKeepTimelineDuration() throws {
    let clips = [2.0, 1.0, 0.5].map {
        VideoClipSegment(sourcePath: "/source.mov", sourceDuration: 10, sourceStart: 2, sourceEnd: 8, playbackRate: $0)
    }
    for tool in EditTimelineEngine.PrecisionEdit.allCases {
        let result = try #require(EditTimelineEngine.adjusting(clips, at: 1, tool: tool, delta: 0.5))
        #expect(VideoEditProject(clips: result).totalDuration == 21)
        #expect(EditTimelineEngine.adjusting(result, at: 1, tool: tool, delta: -0.5) == clips)
        #expect(EditTimelineEngine.adjusting(clips, at: 1, tool: tool, delta: 20) == nil)
        switch tool {
        case .rollIn: #expect(result[0].sourceEnd == 9 && result[1].sourceStart == 2.5)
        case .rollOut: #expect(result[1].sourceEnd == 8.5 && result[2].sourceStart == 2.25)
        case .slide: #expect(result[1] == clips[1] && result[0].sourceEnd == 9 && result[2].sourceStart == 2.25)
        case .slip: #expect(result[1].sourceStart == 2.5 && result[1].sourceEnd == 8.5)
        }
    }
    #expect(EditTimelineEngine.adjusting(clips, at: 0, tool: .slide, delta: 0.1) == nil)
}

@Test func llmJoinsAreValidatedAndConstrained() throws {
    let raw = #"{"joins":[{"cut":1,"video":"wipeLeft","videoMS":9000,"audio":"cross","audioMS":250}]}"#
    let choices = try AITransitionPlanner.decode(raw, expecting: [1])
    #expect(throws: (any Error).self) { try AITransitionPlanner.decode(raw, expecting: [1,2]) }
    #expect(throws: (any Error).self) { try AITransitionPlanner.decode(raw.replacingOccurrences(of: "wipeLeft", with: "fake"), expecting: [1]) }
    var clips = ["a","b"].map { VideoClipSegment(sourcePath:$0, sourceDuration:1) }
    let result = AITransitionPlanner.apply(choices, to: clips, options: .init())
    #expect(result.clips[1].transitionIn.duration == 0.45)
    #expect(result.fallbackCount == 1)
    #expect(result.clips[0].fadeOutDuration == 0.125)
    #expect(AITransitionPlanner.apply(choices, to: result.clips, options: .init()).clips == result.clips)
    clips[1].detachedAudioID = UUID()
    #expect(AITransitionPlanner.apply(choices, to: clips, options: .init()).audioCount == 0)
    var options = AITransitionPlanner.Options()
    options.video = false
    #expect(AITransitionPlanner.apply(choices, to: clips, options: options).clips == clips)
}

@Test func linkedSoundFollowsClipAndCanBeUnlinked() throws {
    let a = VideoClipSegment(sourcePath:"a", sourceDuration:10, sourceStart:1, sourceEnd:9, playbackRate:2)
    let b = VideoClipSegment(sourcePath:"b", sourceDuration:2)
    let detached = EditTimelineEngine.detachAudio(in: VideoEditProject(clips:[a,b]), clipID:a.id)
    let audio = detached.audioTracks[0]
    let linked = try #require(EditTimelineEngine.settingLink(in:detached, videoID:a.id, audioID:audio.id, linked:true))
    let split = EditTimelineEngine.splitClip(in:linked, at:1.5)
    let result = try #require(EditTimelineEngine.syncingLinkedAudio(from:linked, to:split.project))
    #expect(result.audioTracks.count == 2)
    #expect(result.audioTracks[0].sourceEnd == 4 && result.audioTracks[1].sourceStart == 4)
    #expect(result.audioTracks[1].linkedVideoID == split.rightClipID)
    #expect(result.audioTracks[0].lane == result.audioTracks[1].lane)
    let moved = EditTimelineEngine.moveClip(in:result, clipID:a.id, by:2)
    let reordered = try #require(EditTimelineEngine.syncingLinkedAudio(from:result, to:moved))
    #expect(reordered.audioTracks.first { $0.id == audio.id }?.timelineStart == 4.5)
    let deleted = EditTimelineEngine.deleteClip(in:reordered, clipID:a.id)
    let final = try #require(EditTimelineEngine.syncingLinkedAudio(from:reordered, to:deleted))
    #expect(final.audioTracks.count == 1)
    let independent = try #require(EditTimelineEngine.settingLink(in:linked, videoID:a.id, audioID:audio.id, linked:false))
    #expect(independent.audioTracks == detached.audioTracks)
    let json = try JSONEncoder().encode(result)
    #expect(try JSONDecoder().decode(VideoEditProject.self, from:json).audioTracks == result.audioTracks)
}

@Test func masterEffectsAreOptionalAndRoundTrip() throws {
    var options = try JSONDecoder().decode(VideoEditExportOptions.self, from: Data("{}".utf8))
    #expect(options.masterFilters.isEmpty)
    options.masterAudio = MasterAudioEffects(.podcast)
    options.normalizeLoudness = true
    #expect(options.masterFilters.last?.hasPrefix("loudnorm") == true)
    let data = try JSONEncoder().encode(options)
    #expect(try JSONDecoder().decode(VideoEditExportOptions.self, from:data) == options)
}

@Test func overlayLinkFollowsOnlyItsOwnVideo() throws {
    let base = VideoClipSegment(sourcePath:"main.mov", sourceDuration:30)
    let layer = VideoOverlayClip(sourcePath:"camera.mov", sourceDuration:12, sourceStart:2, sourceEnd:8, timelineStart:1)
    var project = VideoEditProject(clips:[base])
    project.overlayClips = [layer]
    project.audioTracks = [AudioBGMTrack(sourcePath:"music.wav", sourceDuration:30)]
    let detached = EditTimelineEngine.detachAudio(in:project, clipID:layer.id)
    let audio = try #require(detached.audioTracks.last)
    let linked = try #require(EditTimelineEngine.settingLink(in:detached, videoID:layer.id, audioID:audio.id, linked:true))
    let shifted = EditTimelineEngine.moveOverlay(in:linked, id:layer.id, to:8, by:0)
    let synced = try #require(EditTimelineEngine.syncingLinkedAudio(from:linked, to:shifted))
    #expect(synced.audioTracks[1].timelineStart == 8)
    #expect(synced.audioTracks[0] == project.audioTracks[0])
    let cut = EditTimelineEngine.cutOverlay(in:synced, id:layer.id, at:10, action:.split)
    let pair = try #require(EditTimelineEngine.syncingLinkedAudio(from:synced, to:cut))
    #expect(pair.audioTracks.count == 3)
    #expect(pair.audioTracks[1].sourceEnd == 4 && pair.audioTracks[2].sourceStart == 4)
    #expect(pair.audioTracks[2].timelineStart == 10)
    let free = try #require(EditTimelineEngine.settingLink(in:synced, videoID:layer.id, audioID:audio.id, linked:false))
    let shiftedAgain = EditTimelineEngine.moveOverlay(in:free, id:layer.id, to:2, by:0)
    #expect(EditTimelineEngine.syncingLinkedAudio(from:free, to:shiftedAgain)?.audioTracks == free.audioTracks)
}

@Test func streamingMediaAcceptsIndividualVideosAndRetainsYouTubeIDs() {
    let reel = "https://www.instagram.com/reel/ABC12345678/?igsh=demo"
    #expect(StreamingMediaURL.normalize(reel)?.absoluteString == reel)
    #expect(StreamingMediaURL.site(reel) == "instagram.com")
    #expect(StreamingMediaURL.normalize("instagram.com/p/ABC12345678/")?.host == "instagram.com")
    #expect(YouTubeURLValidator.extractVideoID(reel) == nil)
    #expect(StreamingMediaURL.normalize("vimeo.com/123456")?.absoluteString == "https://vimeo.com/123456")
    #expect(StreamingMediaURL.normalize("dQw4w9WgXcQ") == YouTubeURLValidator.normalize("dQw4w9WgXcQ"))
    #expect(StreamingMediaURL.site("youtu.be/dQw4w9WgXcQ") == "YouTube")
    let stream = "https://cdn.example.org/movie.m3u8?token=abc%2Bdef&expires=123"
    #expect(StreamingMediaURL.normalize(stream)?.absoluteString == stream)
    for invalid in ["", "not a url", "file:///tmp/a.mp4", "ftp://example.org/video", "https://user:pw@example.org/media", "https://example.org/a\n--output", "--exec", "https://example.org:99999/x"] {
        #expect(StreamingMediaURL.normalize(invalid) == nil)
    }
}

@Test func sourceMarksFollowOriginalAfterCutsAndChangesOfSpeed() throws {
    let a = VideoClipSegment(sourcePath: "a.mov", sourceDuration: 20, sourceStart: 2, sourceEnd: 12, playbackRate: 2)
    let b = VideoClipSegment(sourcePath: "b.mov", sourceDuration: 4)
    var project = VideoEditProject(clips: [a, b])
    let placements = EditTimelineEngine.clipPlacements(in: project.clips)
    let marks = SourceMark.updating([], in: placements, range: 1..<6, rating: .favorite, keywords: "Dance, #dance,  야외")
    #expect(marks.count == 2)
    #expect(marks[0].start == 4 && marks[0].end == 12)
    #expect(marks[1].start == 0 && marks[1].end == 1)
    #expect(marks[0].tags == ["Dance", "야외"])
    project.sourceMarks = marks
    let split = EditTimelineEngine.splitClip(in: project, at: 3).project
    let moved = EditTimelineEngine.moveClip(in: split, clipID: b.id, by: -2)
    let updated = EditTimelineEngine.clipPlacements(in: moved.clips)
    #expect(marks[0].interval(in: updated[0]) == nil)
    #expect(marks[0].interval(in: updated[1]) == 5..<7)
    #expect(marks[0].interval(in: updated[2]) == 7..<9)
    let saved = try JSONEncoder().encode(moved)
    #expect(try JSONDecoder().decode(VideoEditProject.self, from: saved).sourceMarks == marks)
    #expect(try JSONDecoder().decode(VideoEditProject.self, from: Data("{}".utf8)).sourceMarks.isEmpty)
}

@Test func replacingMiddleOfMarkedRangeKeepsBothSides() {
    let clip = VideoClipSegment(sourcePath: "test.mov", sourceDuration: 10)
    let p = EditTimelineEngine.clipPlacements(in: [clip])
    let marks = SourceMark.updating([], in: p, range: nil, rating: .favorite, keywords: "A")
    let replaced = SourceMark.updating(marks, in: p, range: 3..<5, rating: .rejected, keywords: "B")
    #expect(Set(replaced.map(\.id)).count == 3)
    let cleared = SourceMark.updating(replaced, in: p, range: 3..<5, rating: nil, keywords: "")
    #expect(cleared.count == 2)
    #expect(cleared[0].end == 3 && cleared[1].start == 5)
    #expect(cleared.allSatisfy { $0.rating == .favorite && $0.tags == ["A"] })
}

@Test func proEditingPreviewAndExportShareMath() throws {
    // 속도 곡선: 타임라인 길이 = 구간별 길이/배속의 합(미리보기·내보내기와 같은 분할).
    let curve = SpeedCurveConfig(preset: .montage)
    let segments = curve.segments(for: 12)
    #expect(segments.count == SpeedCurveConfig.segmentCount)
    let sum = segments.reduce(0.0) { $0 + ($1.end - $1.start) / $1.rate }
    #expect(abs(curve.effectiveDuration(for: 12) - sum) < 1e-9)

    // 마스크: 가운데는 보이고 모서리는 가려지며, 경계는 절반입니다.
    let ellipse = ClipMaskConfig(shape: .ellipse, width: 0.6, height: 0.6, feather: 0.1)
    #expect(ellipse.visibility(x: 0.5, y: 0.5) == 1)
    #expect(ellipse.visibility(x: 0.02, y: 0.02) == 0)
    #expect(abs(ellipse.visibility(x: 0.8, y: 0.5) - 0.5) < 1e-9)
    var inverted = ellipse; inverted.inverted = true
    #expect(inverted.visibility(x: 0.5, y: 0.5) == 0)
    let split = ClipMaskConfig(shape: .splitVertical, centerX: 0.4, feather: 0)
    #expect(split.visibility(x: 0.3, y: 0.9) == 1 && split.visibility(x: 0.5, y: 0.1) == 0)
    let rect = ClipMaskConfig(shape: .rectangle, centerX: 0.5, centerY: 0.5, width: 0.5, height: 0.5, feather: 0)
    #expect(rect.visibility(x: 0.74, y: 0.74) == 1 && rect.visibility(x: 0.76, y: 0.5) == 0)
    let raster = ellipse.alphaRaster(width: 20, height: 10)
    #expect(raster.count == 200 && raster[5 * 20 + 10] == 255 && raster[0] == 0)
    #expect(ellipse.ffmpegAlphaExpression.contains("hypot") && rect.ffmpegAlphaExpression.contains("max("))

    // 키프레임 변환: 창 이동은 화면 밖으로 나가지 않고, 그림은 반대로 움직입니다.
    let moved = ProEditingMath.frameTransform(EvaluatedClipTransform(scale: 1.2, offsetX: 0.5, offsetY: 0, rotationDegrees: 0, opacity: 1),
                                              width: 1000, height: 500)
    let limit = (1000 - 1000 / 1.2) / 2
    #expect(abs(moved.translateX + limit * 1.2) < 1e-6 && moved.translateY == 0)
    #expect(ProEditingFFmpegBuilder.padFactor(for: [ClipTransformKeyframe(normalizedTime: 0, scale: 0.5)]) == 2)

    // 내보내기 필터: 모든 키프레임과 완급을 쓰고, 크기·프레임레이트를 원본대로 둡니다.
    let kfs = [ClipTransformKeyframe(normalizedTime: 0, scale: 1),
               ClipTransformKeyframe(normalizedTime: 0.5, scale: 1.5, rotationDegrees: 10, easing: .easeIn),
               ClipTransformKeyframe(normalizedTime: 1, scale: 1.1, opacity: 0.5, easing: .linear)]
    let filters = ProEditingFFmpegBuilder.keyframeVideoFilters(keyframes: kfs, clipDuration: 4, width: 1280, height: 720, fps: 29.97)
    #expect(filters.first?.hasPrefix("zoompan=") == true && filters[0].contains("s=1280x720") && filters[0].contains("fps=29.9700"))
    #expect(filters[0].contains("if(lt(it,2.00000)") && filters.contains { $0.hasPrefix("rotate=") })
    #expect(filters.last?.hasPrefix("geq=") == true)   // 0.5 같은 중간 불투명도는 프레임별 식
    let fades = ProEditingFFmpegBuilder.keyframeVideoFilters(keyframes: ClipKeyframePreset.fadeInOut.keyframes, clipDuration: 10, width: 640, height: 360, fps: 30)
    #expect(fades == ["fade=t=in:st=0.0000:d=1.5000", "fade=t=out:st=8.5000:d=1.5000"])

    // 효과가 있는 클립은 이어진 원본이라도 합치지 않습니다.
    var a = VideoClipSegment(sourcePath: "/m/a.mp4", sourceDuration: 20, sourceStart: 0, sourceEnd: 5)
    var b = a; b.id = UUID(); b.sourceStart = 5; b.sourceEnd = 10
    #expect(EditTimelineEngine.isContinuous(a, b))
    b.keyframes = kfs
    #expect(!EditTimelineEngine.isContinuous(a, b))
    a.isReversed = true
    #expect(!EditTimelineEngine.isContinuous(a, b))

    // 수동 확인용: 실제 FFmpeg에 넣어 볼 필터를 남깁니다.
    let graph = ProEditingFFmpegBuilder.maskedGraph(chain: filters.joined(separator: ","), input: "", output: "",
                                                    maskPath: "/private/tmp/claude-501/s/283413457133/scratchpad/ffx/mask.png", width: 1280, height: 720, fps: 29.97)
    let overlay = MultiVideoEngine.buildOverlayFilterGraph(
        baseLabel: "0:v", overlays: [{
            var o = VideoOverlayClip(sourcePath: "/m/b.mp4", sourceDuration: 4, timelineStart: 1)
            o.mask = ellipse; o.blendMode = .screen; return o
        }()], inputIndexStart: 1, outputWidth: 1280, outputHeight: 720, fps: 30)
    let dump = ["VF=" + graph, "OV=" + overlay.filters.joined(separator: ";"), "OVOUT=" + overlay.outputLabel]
    try? dump.joined(separator: "\n").write(toFile: "/private/tmp/claude-501/s/283413457133/scratchpad/ffx/filters.txt", atomically: true, encoding: .utf8)
}

@Test func viewportAndSeekingMatchContiguousCuts() {
    let clips = (0..<10000).map { VideoClipSegment(sourcePath:"/\($0).mp4",sourceDuration:2) }
    let p = EditTimelineEngine.clipPlacements(in:clips)
    #expect(EditTimelineEngine.visiblePlacements(p,in:5000...5004).map(\.clipIndex) == [2499,2500,2501,2502])
    #expect(EditTimelineEngine.visiblePlacements(p,in:21000...22000).isEmpty)
    #expect(EditTimelineEngine.visiblePlacements([],in:0...1).isEmpty)
    #expect(EditTimelineEngine.locate(timelineTime:5000,placements:p)?.placement.clipIndex == 2500)
    #expect(EditTimelineEngine.locate(timelineTime:25000,placements:p)?.sourceTime == 2)
}

@Test func channelTrimRoundTrip() throws {
    var eq = AudioChannelEQConfig()
    #expect(eq.isIdentity)
    eq.trimDB = -18
    #expect(!eq.isIdentity)
    let data = try JSONEncoder().encode(eq)
    #expect(try JSONDecoder().decode(AudioChannelEQConfig.self,from:data) == eq)
}

@Test func scopedPlanLeavesOutsideClipsAndGlobalSettingsAlone() {
    let clips=(0..<3).map{VideoClipSegment(sourcePath:"/\($0).mov",sourceDuration:10)}
    let p=VideoEditProject(clips:clips)
    let plan=AIEditPlan(summary:"trim",operations:[
        .init(kind:.keepRanges([.init(start:12,end:17)]),reason:"speech"),
        .init(kind:.setColorEffect(presetName:"warm"),reason:"style")])
    let scoped=plan.restrictingTimeline(to:[clips[1].id],in:p)
    #expect(scoped.operations.count==2)
    let output=AIEditPlanExecutor.apply(scoped,to:p,rippleSubtitles:true).project
    #expect(output.totalDuration==25)
    #expect(output.clips.first?.sourcePath==clips[0].sourcePath)
    #expect(output.clips.last?.sourcePath==clips[2].sourcePath)
    #expect(output.colorEffect==p.colorEffect)
}

@Test func scopedCutsAndSpeedDoNotEscapeSelectedClip() {
    let clips=(0..<3).map{VideoClipSegment(sourcePath:"/\($0).mov",sourceDuration:10)}
    let p=VideoEditProject(clips:clips)
    let plan=AIEditPlan(summary:"cut",operations:[
        .init(kind:.cutRange(start:0,end:12),reason:"a"),
        .init(kind:.setSpeed(start:16,end:29,rate:2),reason:"b")])
    let scoped=plan.restrictingTimeline(to:[clips[1].id],in:p)
    #expect(scoped.operations.map(\.kind)==[.cutRange(start:10,end:12),.setSpeed(start:16,end:20,rate:2)])
    #expect(plan.restrictingTimeline(to:[],in:p).operations.isEmpty)
}

@Test func clipLabelIsOptionalAndPersistent() throws {
    var c=VideoClipSegment(sourcePath:"/c.mov",sourceDuration:10)
    let old=try JSONEncoder().encode(c)
    #expect(try JSONDecoder().decode(VideoClipSegment.self,from:old).timelineLabel==nil)
    c.timelineLabel="주황"
    let data=try JSONEncoder().encode(c)
    #expect(try JSONDecoder().decode(VideoClipSegment.self,from:data).timelineLabel=="주황")
}

@Test func editAgentLocalParserHandlesSingleAndCompoundKoreanCommands() {
    // 1) 복합 한국어 명령 ("9:16 숏폼으로 바꾸고 시네마 틸앤오렌지 색감 넣고 잡음 제거해 줘")
    let compound = EditAgentLocalParser.parse(
        "9:16 숏폼으로 바꾸고 시네마 틸앤오렌지 색감 넣고 잡음 제거해 줘",
        duration: 60,
        playhead: 10
    )
    #expect(compound != nil)
    #expect(compound?.actions.count == 3)
    #expect(compound?.actions[0].kind == .setAspectRatio(.shortForm9x16))
    #expect(compound?.actions[1].kind == .applyLUTPreset(.tealOrange))
    if case .configureVoiceEnhancement(let nr, _, _, _, let reset) = compound?.actions[2].kind {
        #expect(nr == true)
        #expect(reset == false)
    } else {
        Issue.record("Expected configureVoiceEnhancement action")
    }

    // 2) 효과음 · 디자인 템플릿 · 4K 60fps · 프리즈 프레임 · 전환 효과
    let sfx = EditAgentLocalParser.parse("여기에 우쉬 효과음 넣어 줘", duration: 30, playhead: 5)
    #expect(sfx?.actions.first?.kind == .insertSFX(sfxID: "sfx-whoosh", title: "시네마 우쉬 (Whoosh)"))

    let tpl = EditAgentLocalParser.parse("예능 템플릿 적용해 줘", duration: 30, playhead: 5)
    #expect(tpl?.actions.first?.kind == .applyDesignTemplate(.varietyPop))

    let export4k = EditAgentLocalParser.parse("4K 60fps로 출력 설정 바꿔 줘", duration: 30, playhead: 5)
    #expect(export4k?.actions.first?.kind == .setExportPreset(resolution: .p2160, frameRate: .fps60))

    let freeze = EditAgentLocalParser.parse("여기서 3초 프리즈 프레임 넣어 줘", duration: 30, playhead: 5)
    #expect(freeze?.actions.first?.kind == .insertFreezeFrame(duration: 3.0))

    let tr = EditAgentLocalParser.parse("모든 클립에 줌인 전환 넣어 줘", duration: 30, playhead: 5)
    #expect(tr?.actions.first?.kind == .applyTransitionToAllClips(type: .zoomIn, duration: 0.4))

    // 3) 창의적 복합 요청은 nil을 반환해 LLM 에이전트로 라우팅
    let creative = EditAgentLocalParser.parse("재미있는 대사만 골라서 감동적인 예고편으로 편집해 줘", duration: 60, playhead: 0)
    #expect(creative == nil)
}

@Test func editAgentPromptBuilderParsesStructuredLLMToolCalls() {
    let raw = """
    ```json
    {
      "reply": "쇼츠용으로 세로 변환하고 시네마 색감과 줌인 전환을 적용했습니다.",
      "actions": [
        {"tool": "set_aspect_ratio", "args": {"preset": "shortForm9x16"}},
        {"tool": "apply_lut", "args": {"preset": "tealOrange"}},
        {"tool": "apply_transitions", "args": {"type": "zoomIn", "duration": 0.4}},
        {"tool": "set_export_preset", "args": {"resolution": "p2160", "frameRate": "fps60"}}
      ]
    }
    ```
    """
    let parsed = EditAgentPromptBuilder.parseLLMResponse(
        raw,
        engineLabel: "테스트 LLM",
        duration: 45,
        playhead: 12
    )
    #expect(parsed != nil)
    #expect(parsed?.reply.contains("세로 변환") == true)
    #expect(parsed?.actions.count == 4)
    #expect(parsed?.actions[0].kind == .setAspectRatio(.shortForm9x16))
    #expect(parsed?.actions[1].kind == .applyLUTPreset(.tealOrange))
    #expect(parsed?.actions[2].kind == .applyTransitionToAllClips(type: .zoomIn, duration: 0.4))
    #expect(parsed?.actions[3].kind == .setExportPreset(resolution: .p2160, frameRate: .fps60))
}

@Test func multimodalFiveAxisReportSuggestionsAndMultiThemeGeneration() {
    let clip = VideoClipSegment(sourcePath: "/tmp/sample.mp4", sourceDuration: 90)
    let cues = [
        EditableSubtitleCue(startTime: 2, endTime: 6, text: "오늘 가장 중요한 핵심 비밀을 공개합니다!"),
        EditableSubtitleCue(startTime: 18, endTime: 24, text: "이 방법을 쓰면 편집 시간이 절반으로 줄어듭니다?"),
        EditableSubtitleCue(startTime: 45, endTime: 52, text: "실제 야간 촬영에서도 선명하게 보입니다.")
    ]
    let project = VideoEditProject(
        clips: [clip],
        subtitleTracks: [EditableSubtitleTrack(name: "ko", language: "ko", isVisible: true, cues: cues)]
    )
    let signals = VideoEditSignalProfile(
        sourcePath: "/tmp/sample.mp4",
        duration: 90,
        silences: [
            DetectedSilenceRange(start: 6.5, end: 11.5),
            DetectedSilenceRange(start: 25.0, end: 32.0)
        ],
        sceneCuts: [DetectedSceneCut(time: 15, score: 0.6), DetectedSceneCut(time: 40, score: 0.7)],
        detectedFaceFocusX: 0.38,
        audioBeats: [3.0, 12.0, 22.0, 35.0, 50.0]
    )
    let cards = [
        ShotCard(id: 1, sourcePath: "/tmp/sample.mp4", start: 0, end: 30, visual: "night city neon street", shot: "medium", people: 2, quality: "dark", tags: ["night", "city", "neon"]),
        ShotCard(id: 2, sourcePath: "/tmp/sample.mp4", start: 30, end: 90, visual: "dark night street", shot: "closeup", people: 1, quality: "ok", tags: ["night", "street"])
    ]
    let footage = FootageIndex(cards: cards, visionLabel: "Apple Vision", sourceDurations: ["/tmp/sample.mp4": 90])

    let personA = RecognizedPerson(
        name: "민수",
        colorHex: "#3B82F6",
        appearances: [
            PersonAppearanceSegment(sourcePath: "/tmp/sample.mp4", sourceDuration: 90, startTime: 0, endTime: 40, averageFaceFocusX: 0.35, peakQuality: 0.9),
            PersonAppearanceSegment(sourcePath: "/tmp/sample.mp4", sourceDuration: 90, startTime: 50, endTime: 75, averageFaceFocusX: 0.40, peakQuality: 0.85)
        ]
    )
    let personB = RecognizedPerson(
        name: "지은",
        colorHex: "#EC4899",
        appearances: [
            PersonAppearanceSegment(sourcePath: "/tmp/sample.mp4", sourceDuration: 90, startTime: 10, endTime: 28, averageFaceFocusX: 0.65, peakQuality: 0.88)
        ]
    )
    let bgmItem = EditorBankItem(
        kind: .bgm,
        sourcePath: "/tmp/bgm_cinema.mp3",
        displayName: "시네마 감성 피아노",
        categoryRaw: "cinematic",
        tags: ["cinema", "upbeat", "lofi"],
        duration: 120
    )

    let report = MultimodalReportBuilder.build(
        project: project,
        signals: signals,
        footageIndex: footage,
        recognizedPeople: [personA, personB],
        bgmBankItems: [bgmItem]
    )
    #expect(report.participants.uniqueCount == 2)
    #expect(report.participants.composition == .duoDialogue)
    #expect(report.participants.leadParticipant?.name == "민수")
    #expect(!report.participants.multiPersonRanges.isEmpty)
    #expect(report.background.primaryCategory == .nightLowLight)
    #expect(report.background.lightingMood == .lowLight)
    #expect(report.audio.matchedBGMBankName == "시네마 감성 피아노")
    #expect(!report.text.hookCandidates.isEmpty)

    let suggestions = MultimodalSuggestionEngine.generateSuggestions(from: report, project: project)
    #expect(suggestions.count >= 5)
    #expect(suggestions.contains { $0.category == .peopleAndFraming })
    #expect(suggestions.contains { $0.category == .backgroundAndColor })
    #expect(suggestions.contains { $0.attachBGMPath == "/tmp/bgm_cinema.mp3" })

    let options = ThemedGenerationOptions(
        selectedThemes: [.viralShorts, .varietyHighlight, .cinematicVlog],
        targetDuration: 35,
        focusParticipantID: personA.id,
        autoMatchBGM: true
    )
    let shorts = MultimodalThemeBuilder.buildVariant(
        theme: .viralShorts, report: report, baseProject: project, options: options, bgmBankItems: [bgmItem]
    )
    let vlog = MultimodalThemeBuilder.buildVariant(
        theme: .cinematicVlog, report: report, baseProject: project, options: options, bgmBankItems: [bgmItem]
    )
    #expect(shorts.project.aspectPreset == .shortForm9x16)
    #expect(shorts.project.bgmTrack?.sourcePath == "/tmp/bgm_cinema.mp3")
    #expect(shorts.focusParticipantName == "민수")
    #expect(vlog.project.colorEffect.advanced?.lutPreset == .tealOrange)

    let llmJSON = """
    {"themes":[{"theme":"viralShorts","title":"야간 핵심 쇼츠","rationale":"훅 오프닝 배치","ranges":[{"start":2.0,"end":12.0},{"start":18.0,"end":28.0}]}]}
    """
    let parsedLLM = MultimodalThemePromptBuilder.parseLLMResponse(llmJSON, totalDuration: 90)
    #expect(parsedLLM[.viralShorts]?.title == "야간 핵심 쇼츠")
    #expect(parsedLLM[.viralShorts]?.keepRanges.count == 2)
}

@Test func workerDeployCryptoTokensManifestAndInstallerScriptsWorkEndToEnd() throws {
    let payload = Data("vautolang-worker-release-binary".utf8)
    let sha = WorkerDeployCrypto.sha256Hex(of: payload)
    #expect(sha.count == 64)

    let sig = WorkerDeployCrypto.signArtifact(version: "1.2.0", platform: .macosArm64, sha256: sha, signingKey: "master-secret")
    #expect(WorkerDeployCrypto.verifyArtifact(version: "1.2.0", platform: .macosArm64, sha256: sha, signature: sig, signingKey: "master-secret"))
    #expect(!WorkerDeployCrypto.verifyArtifact(version: "1.2.1", platform: .macosArm64, sha256: sha, signature: sig, signingKey: "master-secret"))

    let now = Date()
    let tokenFile = URL.temporaryDirectory.appending(path: "token-\(UUID())/install-token")
    defer { try? FileManager.default.removeItem(at: tokenFile.deletingLastPathComponent()) }
    let tok = WorkerBootstrapToken.load(from: tokenFile)
    #expect(tok.isValid(matching: tok.token) && !tok.isValid(matching: "wrong") && !tok.isValid(matching: ""))
    #expect(WorkerBootstrapToken.load(from: tokenFile) == tok)
    #expect(try FileManager.default.attributesOfItem(atPath: tokenFile.path)[.posixPermissions] as? Int == 0o600)
    let replaced = WorkerBootstrapToken.create(at: tokenFile)
    #expect(replaced != tok && WorkerBootstrapToken.load(from: tokenFile) == replaced)
    try Data("broken".utf8).write(to: tokenFile)
    #expect(WorkerBootstrapToken.load(from: tokenFile).token.count == 32)

    let manifest = WorkerReleaseManifest(
        releaseVersion: "1.2.0",
        buildNumber: 5,
        artifacts: [WorkerDeployPlatform.macosArm64.rawValue: WorkerArtifactDescriptor(url: "/releases/1.2.0/a.zip", sha256: sha, sizeBytes: 1024, signature: sig)]
    )
    let worker = PairedWorkerNode(name: "SubMac", platform: .macosArm64, address: "192.168.0.22", workerToken: "wtok", installedVersion: "1.1.0", installedBuild: 4, lastSeenAt: now)
    #expect(worker.isOnline(at: now))
    #expect(worker.needsUpdate(comparedTo: manifest))

    let unixScript = WorkerInstallerScriptBuilder.buildUnixInstallScript(masterBaseURL: "http://192.168.0.10:8890", bootstrapToken: "abc12345")
    #expect(unixScript.contains("http://192.168.0.10:8890"))
    #expect(unixScript.contains("/v1/deploy/pair"))
    #expect(unixScript.contains("watchdog.py"))
    #expect(unixScript.contains("com.vvv.VideoLingo.worker"))

    let winScript = WorkerInstallerScriptBuilder.buildWindowsInstallScript(masterBaseURL: "http://192.168.0.10:8890", bootstrapToken: "abc12345")
    #expect(winScript.contains("windows-x64"))
    #expect(winScript.contains("/v1/deploy/pair"))
}

@Test func graphicLayerVoiceEditAndLock() throws {
    var p = VideoEditProject(clips: [.init(sourcePath: "/clip", sourceDuration: 8)])
    var selected: UUID?
    func run(_ line: String) throws -> String? {
        let response = EditAgentLocalParser.parse(line, duration: 8, playhead: 2)
        guard case let .graphic(command) = response?.actions.first?.kind else {
            Issue.record("그래픽 명령 인식 실패 \(line)")
            return "parse"
        }
        return command.apply(to: &p, at: 2, selected: &selected, profile: nil)
    }
    #expect(try run("여기에 빨간 동그라미 추가해 줘") == nil)
    #expect(p.graphicLayers.first?.kind == .circle)
    #expect(try run("방금 효과를 파란색으로 바꿔 줘") == nil)
    #expect(p.graphicLayers.count == 1 && p.graphicLayers.first?.ink == .blue)
    #expect(try run("효과를 오른쪽으로 이동해 줘") == nil)
    #expect(p.graphicLayers.first?.x == 0.77)
    if !p.graphicLayers.isEmpty { p.graphicLayers[0].locked = true }
    #expect(try run("방금 효과 삭제") != nil)
    #expect(p.graphicLayers.count == 1)
    let roundTrip = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(p))
    #expect(roundTrip == p)
}

@Test func graphicCueTimingAndSpeakers() throws {
    var a = EditableSubtitleCue(startTime: 0, endTime: 4, text: "안녕 좋은 아침", speaker: "가")
    a.wordStarts = [0, 0.1, 0.8]
    #expect(a.wordIndex(0.2, count: 3) == 1)
    #expect(a.wordIndex(0.75, count: 3) == 1)
    #expect(a.wordIndex(0.9, count: 2) == nil)
    var p = VideoEditProject(clips: [.init(sourcePath: "/clip", sourceDuration: 8)])
    p.subtitleTracks = [.init(cues: [a, .init(startTime: 4, endTime: 7, text: "하하", speaker: "나")])]
    var id: UUID?
    let issue = GraphicCommand(.speakers).apply(to: &p, at: 0, selected: &id, profile: nil)
    #expect(issue == nil)
    #expect(p.subtitleTracks[0].cues[0].ink != p.subtitleTracks[0].cues[1].ink)
    #expect(p.recommendations(profile: nil, laughsOnly: true).first?.kind == .pop)
    let reply = EditAgentLocalParser.parse("현재 자막을 오늘의 이야기로 바꿔 줘", duration: 8, playhead: 2)
    #expect(reply?.actions.first?.kind == .editSubtitle(time: 2, text: "오늘의 이야기"))
}

@Test func graphicVoiceNaturalCaptionsAndBeatMapping() throws {
    func parse(_ text: String) -> EditAgentAction.Kind? {
        EditAgentLocalParser.parse(text, duration: 10, playhead: 1)?.actions.first?.kind
    }
    #expect(parse("여기에 자막으로 ‘오늘의 이야기’ 넣어줘") == .addSubtitleAtPlayhead(text: "오늘의 이야기"))
    guard case let .graphic(bubble) = parse("말풍선에 반가워요 넣어줘") else {
        Issue.record("말풍선 추가 인식 실패")
        return
    }
    #expect(bubble.kind == .bubble && bubble.text == "반가워요")
    guard case let .graphic(title) = parse("인물 뒤에 ‘여행 이야기’라는 제목을 크게 넣어줘") else {
        Issue.record("인물 뒤 제목 인식 실패")
        return
    }
    #expect(title.kind == .behind && title.scale == 1.5 && title.text == "여행 이야기")
    var clip = VideoClipSegment(sourcePath: "/clip", sourceDuration: 12, sourceStart: 2, sourceEnd: 10)
    clip.playbackRate = 2
    var p = VideoEditProject(clips: [clip])
    let profile = VideoEditSignalProfile(sourcePath: "/clip", duration: 12, audioBeats: [1, 2, 4, 5, 10.5])
    #expect(p.graphicSignals(profile, beats: true) == [0, 1, 1.5])
    p.subtitleTracks = [.init(cues: [.init(startTime: 0, endTime: 3, text: "[화자 1] 안녕하세요", highlightedKeywords: ["안녕하세요"])])]
    var selected: UUID?
    #expect(GraphicCommand(.keywords).apply(to: &p, at: 1, selected: &selected, profile: nil) == nil)
    #expect(p.graphicLayers.first?.text == "안녕하세요")
    #expect(p.subtitleTracks.first?.cues.first?.graphicSpeaker == "화자 1")
}

@Test func graphicBeatLoopAndLegacyDecode() throws {
    var project = VideoEditProject(clips: [.init(sourcePath: "/main", sourceDuration: 5)])
    project.bgmTrack = .init(sourcePath: "/music", sourceDuration: 2, timelineStart: 0.5, isLooping: true)
    let profile = VideoEditSignalProfile(sourcePath: "/music", duration: 2, audioBeats: [0.25, 1.25])
    #expect(project.graphicSignals(profile, beats: true) == [0.75, 1.75, 2.75, 3.75, 4.75])
    var selected: UUID?
    let command = GraphicCommand(.add, kind: .pulse)
    let error = command.apply(to: &project, at: 2.5, selected: &selected, profile: profile)
    #expect(error == nil)
    #expect(project.graphicLayers.first?.beats == [0.25, 1.25, 2.25])
    let data = try JSONEncoder().encode(project)
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    json.removeValue(forKey: "graphicLayers")
    let legacy = try JSONDecoder().decode(VideoEditProject.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(legacy.graphicLayers.isEmpty)
    #expect(legacy.clips == project.clips)
}

@Test func graphicVoiceEditFilterAndRotation() throws {
    func command(_ line: String) -> GraphicCommand? {
        let action = EditAgentLocalParser.parse(line, duration: 5, playhead: 1)?.actions.first
        if case .graphic(let cmd) = action?.kind { return cmd }
        return nil
    }
    #expect(command("빨간 동그라미를 파란색으로 바꿔줘")?.ink == .blue)
    #expect(command("방금 화살표를 45도 회전해줘")?.angle == 45)
    #expect(command("방금 효과 불투명도를 40퍼센트로 바꿔줘")?.opacity == 0.4)
    let cmd = try #require(command("조정 레이어 밝기를 20으로 바꿔줘"))
    var p = VideoEditProject(clips: [.init(sourcePath: "/clip", sourceDuration: 5)])
    p.graphicLayers = [.init(.adjust, start: 0, duration: 3)]
    var selected = p.graphicLayers.first?.id
    #expect(cmd.apply(to: &p, at: 1, selected: &selected, profile: nil) == nil)
    #expect(p.graphicLayers.first?.brightness == 0.2)
}

@Test func productionAssistantRecognizesKoreanThemes() {
    #expect(ProductionTheme.detect("뮤직비디오를 만들어줘") == .music)
    #expect(ProductionTheme.detect("'CF처럼 영상'를 만들어줘") == .ad)
    #expect(ProductionTheme.detect("영화처림") == .film)
    #expect(ProductionTheme.detect("시트콤 처럼") == .sitcom)
    #expect(ProductionTheme.detect("브이로그로 편집") == .vlog)
    #expect(ProductionTheme.detect("다큐처럼 만들어줘") == .documentary)
    #expect(ProductionTheme.detect("자막 추가 영화처럼") == nil)
    var brief = ProductionBrief(.ad)
    let configured = brief.configure("세로 30초 빠르게")
    #expect(configured)
    #expect(brief.aspect == .shortForm9x16 && brief.length == 30 && brief.rhythm < 1)
}

@Test func productionMontageFollowsMusicAndTrims() throws {
    let p = VideoEditProject(clips: [
        .init(sourcePath: "a", sourceDuration: 20, sourceStart: 3, sourceEnd: 9),
        .init(sourcePath: "b", sourceDuration: 20, sourceStart: 2, sourceEnd: 8)
    ])
    let song = AudioBGMTrack(sourcePath: "song.wav", sourceDuration: 19.25)
    let b = ProductionBrief(.music)
    #expect(throws: ProductionCut.Failure.self) { try ProductionCut.make(source: p, brief: b, music: nil, beats: []) }
    let cut = try ProductionCut.make(source: p, brief: b, music: song, beats: [3.5, 6, 9, 12, 16])
    let result = cut.output
    #expect(abs(result.totalDuration - 19.25) < 0.001)
    #expect(result.clips.first?.effectiveDuration == 3.5)
    #expect(result.clips.allSatisfy { $0.isMuted })
    #expect(Set(result.clips.map(\.id)).count == result.clips.count)
    #expect(Set(result.clips.map(\.sourcePath)).count == 2)
    for shot in result.clips {
        let origin = try #require(p.clips.first { $0.sourcePath == shot.sourcePath })
        #expect(shot.sourceStart >= origin.sourceStart && shot.sourceEnd <= origin.sourceEnd)
    }
    #expect(result.bgmTrack?.isLooping == false)
    #expect(result.graphicLayers.contains { $0.kind == .pulse })
    #expect(result.id == p.id && p.clips.count == 2)
}

@Test func productionDialogueAndAdvertisingAreDistinct() throws {
    let p = VideoEditProject(clips: [.init(sourcePath: "a", sourceDuration: 5)], subtitleTracks: [
        .init(cues: [.init(startTime: 1, endTime: 3, text: "하하", speaker: "진행자")])
    ])
    let sitcom = try ProductionCut.make(source: p, brief: .init(.sitcom), music: nil, beats: []).output
    #expect(sitcom.clips == p.clips)
    #expect(sitcom.graphicLayers.first?.kind == .pop)
    #expect(sitcom.subtitleTracks.first?.cues.first?.ink != nil)
    let film = try ProductionCut.make(source: p, brief: .init(.film), music: nil, beats: []).output
    #expect(film.colorEffect.saturation < 1 && film.clips == p.clips)
    let doc = try ProductionCut.make(source: p, brief: .init(.documentary), music: nil, beats: []).output
    #expect(doc.graphicLayers.first?.text == "진행자")
    var b = ProductionBrief(.ad)
    b.title = "라임"
    b.ending = "오늘 만나보세요"
    let ad = try ProductionCut.make(source: p, brief: b, music: nil, beats: []).output
    #expect(abs(ad.totalDuration - 15) < 0.001)
    #expect(ad.graphicLayers.contains { $0.text == b.ending && abs($0.end - 15) < 0.001 })
    #expect(ad.subtitleTracks.isEmpty && ad.clips.allSatisfy { !$0.isMuted })
}

@Test func productionShortClipRotation() throws {
    let p = VideoEditProject(clips: [
        .init(sourcePath: "a", sourceDuration: 10), .init(sourcePath: "b", sourceDuration: 0.8)
    ])
    let audio = AudioBGMTrack(sourcePath: "song", sourceDuration: 4)
    let draft = try ProductionCut.make(source: p, brief: .init(.music), music: audio, beats: []).output
    #expect(draft.clips.contains { $0.sourcePath == "b" })
    #expect(abs(draft.totalDuration - 4) < 0.001)
}

private final class CloudFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let claude = url.host == "api.anthropic.com"
        let gemini = url.host == "generativelanguage.googleapis.com"
        let base = gemini ? "/v1beta/openai" : "/v1"
        let auth = request.value(forHTTPHeaderField: "Authorization")
        if claude {
            #expect(auth == nil)
            #expect(request.value(forHTTPHeaderField: "x-api-key") == "fixture")
            #expect(request.value(forHTTPHeaderField: "anthropic-version") != nil)
        } else {
            #expect(auth == "Bearer fixture")
            #expect(request.value(forHTTPHeaderField: "x-api-key") == nil)
        }
        var reply = #"{"data":[{"id":"model-test"}]}"#
        if request.httpMethod == "GET" {
            #expect(url.path == base + "/models")
        } else {
            #expect(url.path == base + (claude ? "/messages":"/chat/completions"))
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = stream.read(&bytes, maxLength: 4096)
                    if n <= 0 { break }
                    data.append(contentsOf: bytes.prefix(n))
                }
            }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            #expect(obj?["model"] as? String == "model-test")
            if claude {
                #expect(obj?["system"] != nil && obj?["response_format"] == nil)
                let messages = obj?["messages"] as? [[String: Any]]
                #expect(messages?.count == 1)
                if let blocks = messages?.first?["content"] as? [[String: Any]] {
                    #expect(blocks.last?["type"] as? String == "image")
                    #expect((blocks.last?["source"] as? [String: String])?["media_type"] == "image/jpeg")
                }
                reply = #"{"content":[{"type":"thinking","thinking":"not returned"},{"type":"text","text":"OK"}]}"#
            } else {
                if !gemini {
                    #expect(obj?["max_completion_tokens"] != nil)
                    #expect(obj?["temperature"] == nil && obj?["max_tokens"] == nil)
                }
                reply = #"{"choices":[{"message":{"content":"OK"}}]}"#
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test func cloudModelProvidersUseIsolatedAuthAndMessages() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CloudFixture.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    for endpoint in ["https://api.openai.com/v1", "https://api.anthropic.com/v1", "https://generativelanguage.googleapis.com/v1beta/openai"] {
        let ids = try await ExternalLLMClient.fetchAvailableModels(endpoint: endpoint, apiKey: "fixture", session: session)
        #expect(ids == ["model-test"])
        let settings = try #require(ExternalLLMClient.Configuration(endpoint: endpoint, model: "model-test", apiKey: "fixture"))
        let client = ExternalLLMClient(configuration: settings, session: session)
        let response = try await client.probe()
        #expect(response == "OK")
        let image = try await client.completeWithImages(instructions: "test", prompt: "test", jpegImages: [Data([1,2])], schema: .init(name: "demo", schemaJSON: #"{"type":"object"}"#))
        #expect(image == "OK")
    }
}

@Test func jobHistoryDoesNotPersistCloudCredentials() throws {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try JobStore(url: url)
    let id = UUID()
    let options = ProcessingOptions(externalServerEndpoint: "https://api.anthropic.com/v1", externalServerModel: "test", externalServerAPIKey: "test-only", translationEngine: .externalOpenAI)
    try store.createJob(id: id, mediaURL: URL(fileURLWithPath: "/tmp/movie"), options: options)
    let saved = try #require(try store.processingOptions(jobID: id))
    #expect(saved.externalServerAPIKey == nil)
    #expect(saved.externalServerModel == "test")
    #expect(options.externalServerAPIKey == "test-only")
}

@Test func transitionBoundaryUsesTheSameSnapshotAfterTimelineChanges() throws {
    let clips = ["a", "b", "c"].map { VideoClipSegment(sourcePath: "/\($0).mov", sourceDuration: 10) }
    let snapshot = EditTimelineEngine.clipPlacements(in: clips)
    let visible = EditTimelineEngine.visiblePlacements(snapshot, in: 24...26)
    let row = try #require(visible.first)
    #expect(visible.count == 1)
    #expect(EditTimelineEngine.precedingClip(for: snapshot[0], in: snapshot) == nil)
    #expect(EditTimelineEngine.precedingClip(for: row, in: []) == nil)
    let shortened = EditTimelineEngine.clipPlacements(in: [clips[0]])
    #expect(EditTimelineEngine.precedingClip(for: row, in: shortened) == nil)
    let reordered = EditTimelineEngine.clipPlacements(in: clips.reversed())
    #expect(EditTimelineEngine.precedingClip(for: row, in: reordered) == nil)
    #expect(EditTimelineEngine.precedingClip(for: row, in: snapshot)?.id == clips[1].id)
}
