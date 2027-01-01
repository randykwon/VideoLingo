import AVFoundation
import CryptoKit
import Foundation
import Synchronization
import VideoLingoCore

/// 이 서비스에서 도는 모든 작업이 함께 보는 차례입니다.
private let refinementQueue = Mutex(RefinementQueue())
private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

final class MediaPipeline: @unchecked Sendable {
    private let stt = WhisperSTTEngine.shared
    private let translator = FoundationTranslationEngine.shared
    private let tts = LocalTTSEngine.shared
    /// 사용자가 "여기까지만"을 눌렀는지와, 받아쓰기가 이미 끝나 더 끊을 것이 없는지입니다.
    private let stopping = Mutex((asked: false, closed: false))
    /// 원격을 골랐을 때만 있습니다. 작업마다 이 객체를 새로 만들므로 작업 하나의 것입니다.
    private let remote = Mutex<(stt: RemoteTranscriber?, llm: RemoteTranslator?)>((nil, nil))
    private var remoteSTT: RemoteTranscriber? { remote.withLock { $0.stt } }
    private var remoteLLM: RemoteTranslator? { remote.withLock { $0.llm } }
    private let onSnapshot: @Sendable (JobSnapshot) -> Void
    private let onLiveTranscript: @Sendable (UUID, Int, Int, String) -> Void
    private let onLiveTranslation: @Sendable (UUID, Int, Int, String, String) -> Void

    init(
        onSnapshot: @escaping @Sendable (JobSnapshot) -> Void,
        onLiveTranscript: @escaping @Sendable (UUID, Int, Int, String) -> Void,
        onLiveTranslation: @escaping @Sendable (UUID, Int, Int, String, String) -> Void
    ) {
        self.onSnapshot = onSnapshot
        self.onLiveTranscript = onLiveTranscript
        self.onLiveTranslation = onLiveTranslation
    }

    /// 받아쓰던 구간까지만 받아쓰고 거기까지 번역한 뒤 끝냅니다. 받아쓰기가 이미 끝났으면 false입니다.
    func finishHere() -> Bool {
        stopping.withLock {
            guard !$0.closed else { return false }
            $0.asked = true
            return true
        }
    }

    func run(_ request: StartJobRequest) async {
        refinementQueue.withLock { $0.beginWork(request.jobID) }
        defer { refinementQueue.withLock { $0.endWork(request.jobID, now: uptime) } }
        remote.withLock { $0 = (request.sttWorkers.map(RemoteTranscriber.init), request.translationWorkers.map(RemoteTranslator.init)) }
        if let lines = request.speechLines { return await speak(lines, request: request) }
        var snapshot = JobSnapshot(id: request.jobID)
        var accessedURL: URL?
        var accessedResultDirectoryURL: URL?
        do {
            let mediaURL = try resolveMediaURL(request, accessedURL: &accessedURL)
            defer { accessedURL?.stopAccessingSecurityScopedResource() }
            let alternateResultDirectoryURL = try resolveAlternateResultDirectoryURL(
                request,
                accessedURL: &accessedResultDirectoryURL
            )
            defer { accessedResultDirectoryURL?.stopAccessingSecurityScopedResource() }

            try FileManager.default.createDirectory(at: request.workspaceURL, withIntermediateDirectories: true)
            let chunksFolder = request.workspaceURL.appending(path: "AudioChunks", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: chunksFolder, withIntermediateDirectories: true)
            defer { discardAudioChunks(at: chunksFolder) }
            let speechFolder = request.workspaceURL.appending(path: "TranslatedSpeech", directoryHint: .isDirectory)
            if request.options.synthesizeSpeech || request.speechOnly == true {
                try FileManager.default.createDirectory(at: speechFolder, withIntermediateDirectories: true)
            }
            let modelsURL = request.databaseURL.deletingLastPathComponent().appending(path: "Models", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: modelsURL, withIntermediateDirectories: true)

            // 디스크가 가득 차면 macOS가 Apple Intelligence 모델 자산을 회수해 번역이 통째로 불가능해집니다.
            // 그 상태로 수백 건을 실패시키지 않도록 시작 전에 막습니다.
            if let free = try? request.workspaceURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage, free < 3_000_000_000 {
                throw VideoLingoError.modelUnavailable(
                    "디스크 여유 공간이 부족합니다(약 \(free / 1_000_000_000)GB). 공간을 확보한 뒤 다시 시작하세요."
                )
            }

            let store = try JobStore(url: request.databaseURL)
            // 더빙은 끝난 번역에 덧붙이는 일이라 저장된 작업 상태와 설정을 바꾸지 않습니다. 도중에 꺼져도 번역은 끝난 그대로입니다.
            if try request.speechOnly != true || store.snapshot(jobID: request.jobID) == nil {
                try store.createJob(id: request.jobID, mediaURL: mediaURL, options: request.options)
            }
            snapshot = try store.snapshot(jobID: request.jobID) ?? snapshot
            snapshot.error = nil
            // 이전 실행의 종료 상태를 물려받으면 배치가 첫 폴링에서 곧바로 실패로 판단합니다.
            if [.failed, .cancelled, .completed].contains(snapshot.status) {
                snapshot.status = .queued
                snapshot.message = ""
            }
            let sidecar = try MediaSidecarStore(
                mediaURL: mediaURL,
                jobID: request.jobID,
                sttModel: request.options.sttModel,
                sourceLanguage: request.options.sourceLanguage,
                alternateRootURL: alternateResultDirectoryURL
            )
            var existingByChunk = Dictionary(uniqueKeysWithValues: try store.transcript(jobID: request.jobID).map { ($0.chunkIndex, $0) })
            for transcript in try sidecar.loadTranscripts() where existingByChunk[transcript.chunkIndex] == nil {
                try store.saveTranscript(transcript, snapshot: snapshot)
                existingByChunk[transcript.chunkIndex] = transcript
            }
            if !existingByChunk.isEmpty {
                try sidecar.saveTranscripts(Array(existingByChunk.values))
            }
            var existingTranslations: [String: [UUID: TranslationSegment]] = [:]
            for language in request.options.targetLanguages {
                var stored = try store.translations(jobID: request.jobID, language: language, modelID: request.options.translationModel)
                for translation in try sidecar.loadTranslations(language: language, modelID: request.options.translationModel)
                    where stored[translation.transcriptID] == nil
                        && existingByChunk.values.contains(where: { $0.id == translation.transcriptID })
                {
                    try store.saveTranslation(translation, snapshot: snapshot)
                    stored[translation.transcriptID] = translation
                }
                existingTranslations[language] = stored
                if !stored.isEmpty {
                    try sidecar.saveTranslations(
                        Array(stored.values),
                        language: language,
                        modelID: request.options.translationModel,
                        transcripts: Array(existingByChunk.values)
                    )
                }
            }

            let asset = AVURLAsset(url: mediaURL)
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0 else { throw VideoLingoError.mediaHasNoAudio }
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            if audioTracks.isEmpty {
                // MP4 안의 MP3처럼 macOS만 못 읽는 소리일 수 있습니다.
                guard try await AudioRescue.hasAudio(mediaURL) else { throw VideoLingoError.mediaHasNoAudio }
            }

            if request.speechOnly == true {
                // 영상 옆 파일에서만 찾은 번역이라 방금 만든 기록이면 '대기 중'으로 남지 않게 끝난 것으로 적습니다.
                let saved = try store.snapshot(jobID: request.jobID)
                if let saved, ![.completed, .failed, .cancelled].contains(saved.status) {
                    var translated = snapshot
                    translated.status = .completed
                    translated.progress = 1
                    translated.message = "STT와 번역 완료"
                    try store.save(snapshot: translated)
                }
                // 번역을 끝낸 뒤의 100%를 물려받지 않고 더빙만 0부터 셉니다.
                snapshot.progress = 0
                // 앞부분만 받아쓴 영상은 거기까지만 만듭니다. 나머지를 원래 소리로 채우느라 기다리지 않습니다.
                let end = saved?.status == .completed ? nil : PartialWork.transcribedEnd(
                    existingByChunk.values, chunkDuration: max(10, request.options.chunkDuration), duration: duration)
                let note = try await makeSpeech(request: request, asset: asset, duration: end ?? duration, speechFolder: speechFolder, modelsURL: modelsURL,
                                                transcripts: Array(existingByChunk.values), translations: existingTranslations, snapshot: &snapshot)
                snapshot.status = .completed
                snapshot.progress = 1
                snapshot.message = [note ?? "번역 음성 MP4 완료", end.map { "받아쓴 \(PersonIndex.clock($0))까지" }].compactMap(\.self).joined(separator: " · ")
                snapshot.updatedAt = .now
                publish(snapshot)
                return
            }

            // 다듬기를 켰으면 받아쓰기를 마친 뒤 목소리를 분석하고, 다듬은 글을 번역합니다.
            let retranslating = request.speakerTask == .retranslate
            let refinesAfterSTT = (request.retryChunkIndices ?? []).isEmpty
                && (request.speakerTask == .refine || (request.speakerTask == nil && request.options.refinesByVoice))
            var refinedCount = 0
            var timeline = refinesAfterSTT || retranslating ? nil : try await prepareSpeakers(
                request: request, mediaURL: mediaURL, duration: duration, modelsURL: modelsURL, store: store, sidecar: sidecar,
                snapshot: &snapshot, transcripts: &existingByChunk, translations: &existingTranslations
            )
            if let task = request.speakerTask, task != .refine, task != .retranslate {
                // 다른 컴퓨터가 받아쓴 글입니다. 이 Mac에 받아쓰기 모델이 있을 때만 다시 듣습니다.
                if task == .label, request.options.refinesByVoice, let timeline, remoteSTT != nil || hasLocalSTT(request.options, modelsURL: modelsURL) {
                    refinedCount = try await refineByVoice(
                        request: request, asset: asset, duration: duration, chunksFolder: chunksFolder, modelsURL: modelsURL, timeline: timeline,
                        store: store, sidecar: sidecar, snapshot: &snapshot, transcripts: &existingByChunk, translations: &existingTranslations)
                }
                snapshot.status = .completed
                snapshot.message = snapshot.speakerNote ?? "화자를 나눴습니다"
                if refinedCount > 0 { snapshot.message += " · 받아쓰기 \(refinedCount)곳 다듬음" }
                snapshot.liveTranscriptText = nil
                snapshot.updatedAt = .now
                try store.save(snapshot: snapshot)
                publish(snapshot)
                return
            }

            let chunkDuration = max(10, request.options.chunkDuration)
            let qualityMode = request.options.qualityMode ?? .fast
            let glossary = request.options.glossary ?? []
            var detectedLanguage = request.options.sourceLanguage
                ?? existingByChunk.values.sorted(by: { $0.chunkIndex < $1.chunkIndex }).compactMap(\.language).first
            let total = max(1, Int(ceil(duration / chunkDuration)))
            snapshot.totalChunks = total
            // 앞부분만 하기로 했으면 그만큼만 받아쓰고 번역합니다.
            // 다시 번역할 때는 받아쓴 데까지만 합니다.
            let limit = retranslating ? min(total, (existingByChunk.keys.max() ?? -1) + 1)
                : PartialWork.chunks(until: request.untilTime, chunkDuration: chunkDuration, total: total)
            let targetCount = request.options.targetLanguages.count
            let transcriptIDs = Set(existingByChunk.values.map(\.id))
            var completedTranslations = existingTranslations.values.reduce(into: 0) { count, translations in
                count += translations.keys.filter(transcriptIDs.contains).count
            }
            snapshot.sttProgress = stageProgress(
                completed: TranscriptCoverage.completedChunkCount(
                    transcripts: existingByChunk.values,
                    totalChunks: total
                ),
                total: total
            )
            snapshot.translationProgress = targetCount == 0
                ? 1
                : stageProgress(completed: completedTranslations, total: total * targetCount)
            snapshot.status = .queued
            snapshot.lastTranscriptText = existingByChunk.values.max(by: { $0.chunkIndex < $1.chunkIndex })?.text
            snapshot.lastTranslationText = existingByChunk.values
                .sorted(by: { $0.chunkIndex > $1.chunkIndex })
                .compactMap { transcript in
                    request.options.targetLanguages.lazy.compactMap { existingTranslations[$0]?[transcript.id]?.text }.first
                }
                .first
            snapshot.progress = combinedProgress(snapshot)
            snapshot.message = existingByChunk.isEmpty ? "STT 준비 중" : "저장된 작업에서 이어서 시작합니다"
            snapshot.updatedAt = .now
            try store.save(snapshot: snapshot)
            publish(snapshot)

            // STT와 번역을 동시에 실행합니다. 번역 태스크는 STT가 5% 진행된 뒤부터
            // 준비된 청크를 순서대로 번역해, STT 완료를 기다리지 않고 곧바로 시작합니다.
            let coordinator = PipelineCoordinator(
                snapshot: snapshot,
                transcripts: existingByChunk,
                translations: existingTranslations,
                completedTranslations: completedTranslations,
                detectedLanguage: detectedLanguage,
                total: total,
                targetCount: targetCount,
                translationModelID: request.options.translationModel,
                store: store,
                sidecar: sidecar,
                publish: onSnapshot,
                goal: limit
            )

            let retryChunkIndices = Set(request.retryChunkIndices ?? [])
            var finished = coordinator
            if refinesAfterSTT {
                try await runSTTStage(
                    coordinator: coordinator, request: request, mediaURL: mediaURL, duration: duration, chunkDuration: chunkDuration,
                    total: total, chunksFolder: chunksFolder, modelsURL: modelsURL, qualityMode: qualityMode, timeline: nil)
                snapshot = await coordinator.currentSnapshot()
                existingByChunk = await coordinator.currentTranscripts()
                timeline = try await prepareSpeakers(
                    request: request, mediaURL: mediaURL, duration: duration, modelsURL: modelsURL, store: store, sidecar: sidecar,
                    snapshot: &snapshot, transcripts: &existingByChunk, translations: &existingTranslations)
                if let timeline {
                    refinedCount = try await refineByVoice(
                        request: request, asset: asset, duration: duration, chunksFolder: chunksFolder, modelsURL: modelsURL, timeline: timeline,
                        store: store, sidecar: sidecar, snapshot: &snapshot, transcripts: &existingByChunk, translations: &existingTranslations)
                }
                let ids = Set(existingByChunk.values.map(\.id))
                completedTranslations = existingTranslations.values.reduce(into: 0) { $0 += $1.keys.filter(ids.contains).count }
                if targetCount > 0 { snapshot.translationProgress = stageProgress(completed: completedTranslations, total: total * targetCount) }
                finished = PipelineCoordinator(
                    snapshot: snapshot, transcripts: existingByChunk, translations: existingTranslations, completedTranslations: completedTranslations,
                    detectedLanguage: await coordinator.currentDetectedLanguage(), total: total, targetCount: targetCount,
                    translationModelID: request.options.translationModel, store: store, sidecar: sidecar, publish: onSnapshot,
                    goal: await coordinator.currentGoal())
                await finished.markSTTFinished()
                try await runTranslationStage(
                    coordinator: finished, request: request, total: total, modelsURL: modelsURL, glossary: glossary, qualityMode: qualityMode, targetCount: targetCount)
            } else if retranslating {
                await coordinator.markSTTFinished()
                try await runTranslationStage(
                    coordinator: coordinator, request: request, total: total, modelsURL: modelsURL, glossary: glossary, qualityMode: qualityMode, targetCount: targetCount)
            } else if retryChunkIndices.isEmpty {
                let timeline = timeline
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await self.runSTTStage(
                            coordinator: coordinator,
                            request: request,
                            mediaURL: mediaURL,
                            duration: duration,
                            chunkDuration: chunkDuration,
                            total: total,
                            chunksFolder: chunksFolder,
                            modelsURL: modelsURL,
                            qualityMode: qualityMode,
                            timeline: timeline
                        )
                    }
                    group.addTask {
                        try await self.runTranslationStage(
                            coordinator: coordinator,
                            request: request,
                            total: total,
                            modelsURL: modelsURL,
                            glossary: glossary,
                            qualityMode: qualityMode,
                            targetCount: targetCount
                        )
                    }
                    try await group.waitForAll()
                }
            } else {
                // 비교 재시도에서는 번역이 오래된 STT를 먼저 읽지 않도록 STT 후보 비교를 끝낸 뒤 번역합니다.
                try await runSTTStage(
                    coordinator: coordinator,
                    request: request,
                    mediaURL: mediaURL,
                    duration: duration,
                    chunkDuration: chunkDuration,
                    total: total,
                    chunksFolder: chunksFolder,
                    modelsURL: modelsURL,
                    qualityMode: qualityMode,
                    timeline: timeline
                )
                try await runTranslationStage(
                    coordinator: coordinator,
                    request: request,
                    total: total,
                    modelsURL: modelsURL,
                    glossary: glossary,
                    qualityMode: qualityMode,
                    targetCount: targetCount
                )
            }

            snapshot = await finished.currentSnapshot()
            existingByChunk = await finished.currentTranscripts()
            existingTranslations = await finished.currentTranslations()
            completedTranslations = await finished.currentCompletedTranslations()
            detectedLanguage = await finished.currentDetectedLanguage()

            let goal = await finished.currentGoal()
            if goal < total {
                try await finishPart(
                    request: request, goal: goal, total: total, chunkDuration: chunkDuration, asset: asset, duration: duration,
                    speechFolder: speechFolder, modelsURL: modelsURL, store: store, snapshot: &snapshot,
                    transcripts: existingByChunk, translations: existingTranslations)
                return
            }
            if retranslating {
                snapshot.status = .completed
                snapshot.progress = 1
                snapshot.message = "번역을 다시 마쳤습니다"
                snapshot.liveTranslationText = nil
                snapshot.updatedAt = .now
                try store.save(snapshot: snapshot)
                publish(snapshot)
                return
            }

            // 번역 대상이 없는 STT 전용 작업(대량 번역의 STT 레인)은 화자 분석까지 하지 않고 바로 끝냅니다.
            // 여기서 LLM 작업을 계속하면 같은 jobID의 번역 요청이 '이미 실행 중'으로 무시됩니다.
            let sttOnly = request.options.targetLanguages.isEmpty
            // 화자 다시 분석을 요청하면 이미 이름이 적용된 라벨까지 대상으로 삼습니다.
            let forceSpeakerReanalysis = request.options.forceSpeakerReanalysis ?? false
            let genericSpeakerLabels = forceSpeakerReanalysis
                ? SpeakerLabelRewriter.allSpeakerLabels(in: Array(existingByChunk.values))
                : SpeakerLabelRewriter.labels(in: Array(existingByChunk.values))
            // 영상 전체로 나눈 화자는 번호를 그대로 두고, 이름은 사용자가 붙이거나 이름 분석을 요청했을 때만 바꿉니다.
            let keepsNumbers = request.options.speakerDiarization == true && !forceSpeakerReanalysis
            if !sttOnly, !keepsNumbers, !genericSpeakerLabels.isEmpty {
                snapshot.status = .transcribing
                snapshot.message = "전체 문서에서 화자 이름과 역할 분석 중"
                snapshot.liveTranscriptText = "화자 문맥 분석 준비 중"
                snapshot.updatedAt = .now
                try store.save(snapshot: snapshot)
                publish(snapshot)
                do {
                    let speaking = Array(existingByChunk.values), options = request.options
                    let names = { @Sendable [translator, onLiveTranscript] (server: ExternalLLMClient.Configuration?, engine: TranslationEngineKind) in
                        try await translator.resolveSpeakerNames(
                            in: speaking,
                            labels: genericSpeakerLabels,
                            sourceLanguage: options.sourceLanguage,
                            modelID: options.translationModel,
                            modelsURL: modelsURL,
                            externalServer: server,
                            translationEngine: engine,
                            managedTranslationURL: options.managedTranslationURL,
                            managedTranslationAPIKey: options.managedTranslationAPIKey,
                            onPartialText: { onLiveTranscript(request.jobID, total, total, $0) }
                        )
                    }
                    let mapping = if let remoteLLM {
                        try await remoteLLM.run { server, _ in try await names(server, .externalOpenAI) }
                    } else {
                        try await names(externalServerConfiguration(options), options.effectiveTranslationEngine)
                    }
                    if !mapping.isEmpty {
                        if var saved = SpeakerTimeline.load(from: request.workspaceURL) {
                            for (old, new) in mapping { saved.rename(old, to: SpeakerLabelRewriter.sanitizedSpeakerName(new)) }
                            try? saved.save(to: request.workspaceURL)
                        }
                        existingByChunk = existingByChunk.mapValues { SpeakerLabelRewriter.rewrite($0, using: mapping) }
                        for language in request.options.targetLanguages {
                            existingTranslations[language] = existingTranslations[language, default: [:]].mapValues {
                                SpeakerLabelRewriter.rewrite($0, using: mapping)
                            }
                        }
                        snapshot.lastTranscriptText = existingByChunk.values.max(by: { $0.chunkIndex < $1.chunkIndex })?.text
                        snapshot.lastTranslationText = existingByChunk.values
                            .sorted(by: { $0.chunkIndex > $1.chunkIndex })
                            .compactMap { transcript in
                                request.options.targetLanguages.lazy.compactMap { existingTranslations[$0]?[transcript.id]?.text }.first
                            }
                            .first
                        snapshot.liveTranscriptText = nil
                        snapshot.message = "화자 이름·역할 분석 결과 저장 완료"
                        snapshot.updatedAt = .now
                        try store.saveSpeakerResolvedResults(
                            transcripts: Array(existingByChunk.values),
                            translations: existingTranslations.values.flatMap { Array($0.values) },
                            snapshot: snapshot
                        )
                        try sidecar.saveTranscripts(Array(existingByChunk.values))
                        for language in request.options.targetLanguages {
                            try sidecar.saveTranslations(
                                Array(existingTranslations[language, default: [:]].values),
                                language: language,
                                modelID: request.options.translationModel,
                                transcripts: Array(existingByChunk.values)
                            )
                        }
                        publish(snapshot)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    snapshot.liveTranscriptText = nil
                    snapshot.message = "화자 이름 분석 실패 · 기존 화자 번호를 유지합니다"
                    snapshot.updatedAt = .now
                    try store.save(snapshot: snapshot)
                    publish(snapshot)
                }
            }

            // 번역과 번역 음성은 위 STT·번역 동시 파이프라인에서 이미 처리되었습니다.

            do {
                try await runContinuousRefinement(
                    request: request,
                    asset: asset,
                    duration: duration,
                    chunkDuration: chunkDuration,
                    total: total,
                    chunksFolder: chunksFolder,
                    modelsURL: modelsURL,
                    glossary: glossary,
                    timeline: SpeakerTimeline.load(from: request.workspaceURL).flatMap { timeline == nil ? nil : $0 },
                    store: store,
                    sidecar: sidecar,
                    snapshot: &snapshot,
                    transcripts: &existingByChunk,
                    translations: &existingTranslations
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                snapshot.status = .refining
                snapshot.progress = 1
                snapshot.message = "기존 완료 결과 유지 · 백그라운드 품질 개선은 다음 실행에서 재개"
                snapshot.error = nil
                snapshot.updatedAt = .now
                try store.save(snapshot: snapshot)
                publish(snapshot)
            }

            var speechNote: String?
            if request.options.synthesizeSpeech {
                // 번역이 다 다듬어진 뒤에 한 번만 읽습니다.
                speechNote = try await makeSpeech(
                    request: request, asset: asset, duration: duration, speechFolder: speechFolder, modelsURL: modelsURL,
                    transcripts: Array(existingByChunk.values), translations: existingTranslations, snapshot: &snapshot)
            }

            // 중간 산출물인 오디오 청크는 완료 후 필요 없습니다. 남겨 두면 디스크를 계속 채워
            // macOS가 Apple Intelligence 모델 자산을 퍼지해 번역 자체가 불가능해집니다.
            discardAudioChunks(at: chunksFolder)

            snapshot.status = .completed
            snapshot.progress = 1
            snapshot.sttProgress = 1
            snapshot.translationProgress = 1
            snapshot.currentChunk = snapshot.totalChunks
            let improved = snapshot.refinementImprovements ?? 0
            let refinementPending = (request.options.continuousImprovement ?? false)
                && snapshot.refinementProgress.map { $0 < 1 } == true
            snapshot.message = refinementPending
                ? "STT와 번역 완료 · 품질 개선은 다음 실행에서 재개"
                : (improved > 0
                    ? "STT와 번역 완료 · 백그라운드에서 \(improved)건 품질 개선"
                    : "STT와 번역 완료")
            let refinedNote = refinedCount > 0 ? "목소리 분석으로 받아쓰기 \(refinedCount)곳 다듬음" : nil
            for note in [snapshot.speakerNote, refinedNote, speechNote].compactMap(\.self) { snapshot.message += " · \(note)" }
            snapshot.updatedAt = .now
            try store.save(snapshot: snapshot)
            publish(snapshot)
        } catch is CancellationError {
            if request.speechOnly == true {
                // 받아쓰기와 번역은 이미 끝난 영상입니다. 만든 음성은 남아 있어 다음 더빙에서 다시 씁니다.
                snapshot.status = .completed
                snapshot.progress = 1
                snapshot.message = "더빙을 중단했습니다. 다시 누르면 이어서 만듭니다."
            } else if snapshot.status == .refining, snapshot.progress >= 1 {
                snapshot.status = .completed
                snapshot.message = "STT와 번역 결과 유지 · 백그라운드 품질 개선 중지"
            } else {
                snapshot.status = .cancelled
                snapshot.message = "작업이 취소되었습니다. 저장된 청크부터 다시 시작할 수 있습니다."
            }
            snapshot.updatedAt = .now
            if request.speechOnly != true { try? JobStore(url: request.databaseURL).save(snapshot: snapshot) }
            publish(snapshot)
        } catch {
            snapshot.status = .failed
            snapshot.message = "처리 실패"
            snapshot.error = error.localizedDescription
            snapshot.updatedAt = .now
            if request.speechOnly != true { try? JobStore(url: request.databaseURL).save(snapshot: snapshot) }
            publish(snapshot)
        }
    }

    /// 화자 분리를 켰으면 받아쓰기 전에 영상 전체를 한 번 듣습니다. 이미 받아쓴 구간에는 여기서 화자를 붙입니다.
    /// 실패해도 받아쓰기와 번역은 그대로 하고, 까닭만 `speakerNote`에 남깁니다.
    private func prepareSpeakers(
        request: StartJobRequest,
        mediaURL: URL,
        duration: TimeInterval,
        modelsURL: URL,
        store: JobStore,
        sidecar: MediaSidecarStore,
        snapshot: inout JobSnapshot,
        transcripts: inout [Int: TranscriptSegment],
        translations: inout [String: [UUID: TranslationSegment]]
    ) async throws -> SpeakerTimeline? {
        snapshot.speakerNote = nil
        guard request.options.speakerDiarization == true || request.speakerTask != nil else { return nil }
        let redo = request.speakerTask == .redo
        do {
            let timeline: SpeakerTimeline
            if !redo, let saved = SpeakerTimeline.load(from: request.workspaceURL) {
                timeline = saved
            } else {
                snapshot.status = .transcribing
                snapshot.message = "화자 나누는 중 · 영상 전체 듣기"
                snapshot.updatedAt = .now
                publish(snapshot)
                let started = snapshot
                let shown = SpeakerProgress()
                timeline = try await SpeakerTimelineEngine.shared.timeline(
                    mediaURL: mediaURL, duration: duration, speakerCount: request.options.speakerCount,
                    workspace: request.workspaceURL, modelsURL: modelsURL
                ) { [onSnapshot] fraction in
                    guard let percent = shown.advance(to: Int(fraction * 100)) else { return }
                    var current = started
                    current.message = "화자 나누는 중 \(percent)%"
                    current.updatedAt = .now
                    onSnapshot(current)
                }
                try timeline.save(to: request.workspaceURL)
            }
            guard !timeline.turns.isEmpty else {
                snapshot.speakerNote = "사람 목소리를 찾지 못해 화자를 나누지 않았습니다"
                return timeline
            }
            let pending = transcripts.values.filter { redo || $0.qualityNotes?.contains(SpeakerTimeline.note) != true }
            guard !pending.isEmpty else { return timeline }
            let labels = SpeakerLines.labels(in: Array(transcripts.values))
            let saved = Dictionary(grouping: try store.allTranslations(jobID: request.jobID), by: \.transcriptID)
            var changed: [TranslationSegment] = []
            for segment in pending {
                let translated = saved[segment.id] ?? []
                let labeled = timeline.labeled(segment, removing: labels, splits: translated.isEmpty)
                transcripts[segment.chunkIndex] = labeled
                changed += translated.map { $0.replacing(text: SpeakerLines.matching($0.text, to: labeled, removing: labels, renumbered: true)) }
            }
            try store.saveSpeakerResolvedResults(
                transcripts: pending.compactMap { transcripts[$0.chunkIndex] }, translations: changed, snapshot: snapshot)
            try sidecar.saveTranscripts(Array(transcripts.values))
            for translation in changed
            where translations[translation.targetLanguage]?[translation.transcriptID]?.modelID == translation.modelID {
                translations[translation.targetLanguage]?[translation.transcriptID] = translation
            }
            let ordered = transcripts.values.sorted { $0.chunkIndex < $1.chunkIndex }
            struct Kind: Hashable { let language: String, model: String }
            for (kind, values) in Dictionary(grouping: try store.allTranslations(jobID: request.jobID), by: { Kind(language: $0.targetLanguage, model: $0.modelID) }) {
                try sidecar.saveTranslations(values, language: kind.language, modelID: kind.model, transcripts: ordered)
            }
            return timeline
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            snapshot.speakerNote = "화자를 나누지 못했습니다(\(error.localizedDescription))"
            return nil
        }
    }

    /// 받아쓴 글을 목소리 분석과 견줘 놓친 말과 두 사람이 섞인 줄만 다시 듣습니다.
    /// 확실할 때만 고치고 바꾼 곳의 수를 돌려줍니다. 실패해도 받아쓴 글은 그대로 둡니다.
    private func refineByVoice(
        request: StartJobRequest,
        asset: AVURLAsset,
        duration: TimeInterval,
        chunksFolder: URL,
        modelsURL: URL,
        timeline: SpeakerTimeline,
        store: JobStore,
        sidecar: MediaSidecarStore,
        snapshot: inout JobSnapshot,
        transcripts: inout [Int: TranscriptSegment],
        translations: inout [String: [UUID: TranslationSegment]]
    ) async throws -> Int {
        // Deepgram은 다시 들을 때마다 요금이 듭니다.
        guard !timeline.turns.isEmpty, remoteSTT != nil || request.options.effectiveSTTEngine != .deepgram else { return 0 }
        let chunkDuration = max(10, request.options.chunkDuration), again = request.speakerTask == .refine
        var changes = 0
        do {
            let translated = Dictionary(grouping: try store.allTranslations(jobID: request.jobID), by: \.transcriptID)
            let work = transcripts.values.sorted { $0.chunkIndex < $1.chunkIndex }.compactMap { segment -> (TranscriptSegment, [VoiceRefinement.Listen])? in
                // 번역까지 끝난 구간은 사용자가 다듬기를 부탁했을 때만 다시 봅니다.
                guard again || (translated[segment.id] == nil && segment.qualityNotes?.contains(VoiceRefinement.note) != true) else { return nil }
                let start = Double(segment.chunkIndex) * chunkDuration
                let plan = VoiceRefinement.plan(segment, timeline: timeline, from: start, to: min(duration, start + chunkDuration))
                return plan.isEmpty ? nil : (segment, plan)
            }
            let places = work.reduce(0) { $0 + $1.1.count }
            var done = 0
            for (segment, plan) in work {
                var heard: [VoiceRefinement.Heard?] = []
                for listen in plan {
                    try Task.checkCancellation()
                    done += 1
                    snapshot.status = .transcribing
                    snapshot.message = "목소리와 견줘 받아쓰기 다듬는 중 \(done)/\(places)" + (changes > 0 ? " · \(changes)곳 고침" : "")
                    snapshot.updatedAt = .now
                    publish(snapshot)
                    heard.append(try await listenAgain(listen, segment: segment, request: request, asset: asset, duration: duration, chunksFolder: chunksFolder, modelsURL: modelsURL))
                }
                guard let better = VoiceRefinement.apply(heard, for: plan, to: segment, timeline: timeline) else { continue }
                changes += better.changes
                transcripts[segment.chunkIndex] = better.segment
                snapshot.lastTranscriptText = better.segment.text
                // 줄이 달라져 옛 번역과 맞지 않습니다. 지워 두면 이 구간만 다시 번역합니다.
                for old in translated[segment.id] ?? [] {
                    try store.deleteTranslation(transcriptID: old.transcriptID, language: old.targetLanguage, modelID: old.modelID)
                    translations[old.targetLanguage]?[old.transcriptID] = nil
                }
                try store.saveTranscript(better.segment, snapshot: snapshot)
                try sidecar.saveTranscripts(Array(transcripts.values))
                publish(snapshot)
            }
            if changes > 0, again {
                let ordered = transcripts.values.sorted { $0.chunkIndex < $1.chunkIndex }
                struct Kind: Hashable { let language: String, model: String }
                let left = Dictionary(grouping: try store.allTranslations(jobID: request.jobID)) { Kind(language: $0.targetLanguage, model: $0.modelID) }
                for kind in Set(translated.values.joined().map { Kind(language: $0.targetLanguage, model: $0.modelID) }) {
                    try sidecar.saveTranslations(left[kind] ?? [], language: kind.language, modelID: kind.model, transcripts: ordered)
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            snapshot.speakerNote = "받아쓰기를 더 다듬지 못했습니다(\(error.localizedDescription))"
        }
        return changes
    }

    private func listenAgain(
        _ listen: VoiceRefinement.Listen, segment: TranscriptSegment, request: StartJobRequest,
        asset: AVURLAsset, duration: TimeInterval, chunksFolder: URL, modelsURL: URL
    ) async throws -> VoiceRefinement.Heard? {
        // 말의 첫소리와 끝소리가 잘리지 않게 앞뒤를 조금 더 듣습니다.
        let from = max(0, listen.start - 0.25), to = min(duration, listen.end + 0.25)
        let audio = chunksFolder.appending(path: "refine-voice-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: audio) }
        try await exportAudio(asset: asset, start: from, duration: to - from, to: audio)
        let output = try await transcribeAudioChunk(
            audioURL: audio, options: request.options, language: segment.language ?? request.options.sourceLanguage,
            modelsURL: modelsURL, qualityMode: .maximum, onPartialText: { _ in })
        // 말은 들렸는데 글로 확정하지 못했거나 시각이 없으면 비어 있다고 보지 않습니다.
        if output.cues.isEmpty, !output.text.isEmpty || output.qualityNotes.contains(where: { $0.contains("검토 권장") }) { return nil }
        let cues = TranscriptTextSanitizer.assignChunkCues(output.cues, extractionStart: from, chunkStart: from, chunkEnd: to, isLastChunk: true)
        return .init(cues: cues, confidence: output.confidence)
    }

    /// 다시 듣느라 큰 모델을 새로 내려받지 않습니다.
    /// 앞부분만 한 작업을 마무리합니다. 나머지가 남았으면 '중지됨'으로 두어 다음 시작에서 이어집니다.
    /// 화자 이름 분석과 품질 개선은 전체를 봐야 하므로 다 받아쓴 뒤로 미룹니다.
    private func finishPart(
        request: StartJobRequest, goal: Int, total: Int, chunkDuration: TimeInterval, asset: AVURLAsset, duration: TimeInterval,
        speechFolder: URL, modelsURL: URL, store: JobStore, snapshot: inout JobSnapshot,
        transcripts: [Int: TranscriptSegment], translations: [String: [UUID: TranslationSegment]]
    ) async throws {
        let done = transcripts.values.filter { $0.chunkIndex < goal }, languages = request.options.targetLanguages
        func missing(_ segments: some Sequence<TranscriptSegment>) -> Int {
            segments.reduce(0) { count, segment in count + languages.count { translations[$0]?[segment.id] == nil } }
        }
        let whole = TranscriptCoverage.missingChunkIndices(transcripts: transcripts.values, totalChunks: total).isEmpty && missing(transcripts.values) == 0
        let end = min(duration, Double(goal) * chunkDuration), failed = missing(done)
        var speechNote: String?
        if request.options.synthesizeSpeech, request.speakerTask != .retranslate {
            speechNote = try await makeSpeech(
                request: request, asset: asset, duration: end, speechFolder: speechFolder, modelsURL: modelsURL,
                transcripts: Array(done), translations: translations, snapshot: &snapshot)
        }
        snapshot.status = whole ? .completed : .cancelled
        snapshot.progress = whole ? 1 : combinedProgress(snapshot)
        snapshot.currentChunk = goal
        let work = languages.isEmpty ? "받아쓰기" : "받아쓰기·번역"
        snapshot.message = request.speakerTask == .retranslate ? "번역을 다시 마쳤습니다" : whole ? "STT와 번역 완료" : "\(PersonIndex.clock(end))까지 \(work) 완료 · 나머지는 시작/재개로 이어집니다"
        if failed > 0 { snapshot.message += " · 번역 못 한 구간 \(failed)개" }
        for note in [snapshot.speakerNote, speechNote].compactMap(\.self) { snapshot.message += " · \(note)" }
        snapshot.liveTranscriptText = nil
        snapshot.liveTranslationText = nil
        snapshot.updatedAt = .now
        try store.save(snapshot: snapshot)
        publish(snapshot)
    }

    private func hasLocalSTT(_ options: ProcessingOptions, modelsURL: URL) -> Bool {
        switch options.effectiveSTTEngine {
        case .appleSpeech: true
        case .whisperKit:
            ((try? FileManager.default.contentsOfDirectory(atPath: modelsURL.appending(path: "models/argmaxinc/whisperkit-coreml").path)) ?? [])
                .contains { $0.hasSuffix(options.sttModel) }
        default: false
        }
    }

    private func runSTTStage(
        coordinator: PipelineCoordinator,
        request: StartJobRequest,
        mediaURL: URL,
        duration: TimeInterval,
        chunkDuration: TimeInterval,
        total: Int,
        chunksFolder: URL,
        modelsURL: URL,
        qualityMode: ProcessingQualityMode,
        timeline: SpeakerTimeline?
    ) async throws {
        let asset = AVURLAsset(url: mediaURL)
        var producedTranscripts = await coordinator.currentTranscripts()
        var detectedLanguage = await coordinator.currentDetectedLanguage()
        var recentDetectedLanguages: [String] = []
        let retryChunkIndices = Set(request.retryChunkIndices ?? [])
        let overlap: TimeInterval = qualityMode == .fast ? 0 : (qualityMode == .maximum ? 2 : 1.25)
        func range(_ index: Int) -> (start: TimeInterval, length: TimeInterval) {
            let start = Double(index) * chunkDuration
            let from = max(0, start - overlap)
            return (from, min(duration, min(duration, start + chunkDuration) + overlap) - from)
        }
        func needsWork(_ index: Int) -> Bool {
            retryChunkIndices.contains(index) || producedTranscripts[index].map { !TranscriptCoverage.hasCompleteCheckpoint($0) } ?? true
        }
        let limit = await coordinator.currentGoal()
        var reached = limit
        // 한 조각을 받아쓰는 동안 다음 조각의 소리를 미리 뽑아 둡니다.
        var ahead: (index: Int, url: URL, task: Task<Void, Error>)?
        // 원격이면 여러 구간을 한꺼번에 맡겨 둡니다.
        var sent: [Int: Task<WhisperSTTEngine.Output, Error>] = [:]
        do {
            defer {
                ahead?.task.cancel()
                sent.values.forEach { $0.cancel() }
            }
            for index in 0..<limit {
                try Task.checkCancellation()
                guard needsWork(index) else { continue }
                // 받아쓴 것이 하나도 없으면 멈출 곳이 없으므로 한 구간은 받아씁니다.
                if index > 0, stopping.withLock({ $0.asked }) {
                    reached = index
                    break
                }
                let existingTranscript = producedTranscripts[index]

                let start = Double(index) * chunkDuration
                let end = min(duration, start + chunkDuration)

                let (extractionStart, extractionLength) = range(index)
                let sttOutput: WhisperSTTEngine.Output
                if let remoteSTT {
                    try await coordinator.markStatus(.transcribing, index: index, message: "STT \(index + 1)/\(total) 분산 워커에서 처리 중")
                    // 워커 수만큼 다음 구간도 미리 맡기고, 저장은 순서대로 합니다.
                    let next = stopping.withLock({ $0.asked }) ? [] : (index + 1..<max(index + 1, limit)).filter(needsWork).prefix(remoteSTT.ahead - 1)
                    for number in [index] + next where sent[number] == nil {
                        let (from, length) = range(number), language = detectedLanguage
                        sent[number] = Task {
                            let url = chunksFolder.appending(path: "remote-\(UUID().uuidString).m4a")
                            defer { try? FileManager.default.removeItem(at: url) }
                            try await self.exportAudio(asset: asset, start: from, duration: length, to: url)
                            return try await remoteSTT.transcribe(audioURL: url, language: language)
                        }
                    }
                    guard let task = sent.removeValue(forKey: index) else { continue }
                    sttOutput = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                    if !sttOutput.text.isEmpty { onLiveTranscript(request.jobID, index, total, sttOutput.text) }
                } else {
                    try await coordinator.markStatus(.extracting, index: index, message: "오디오 청크 \(index + 1)/\(total) 추출 중")

                    let audioURL = chunksFolder.appending(path: String(format: "chunk-%@-%05d.m4a", qualityMode.rawValue, index))
                    if let ready = ahead, ready.index == index {
                        ahead = nil
                        // 미리 뽑지 못했으면 아래에서 다시 뽑습니다.
                        if case .success = await withTaskCancellationHandler(operation: { await ready.task.result }, onCancel: { ready.task.cancel() }),
                           !FileManager.default.fileExists(atPath: audioURL.path) {
                            try? FileManager.default.moveItem(at: ready.url, to: audioURL)
                        }
                        try? FileManager.default.removeItem(at: ready.url)
                        try Task.checkCancellation()
                    }
                    if !FileManager.default.fileExists(atPath: audioURL.path) {
                        try await exportAudio(asset: asset, start: extractionStart, duration: extractionLength, to: audioURL)
                    }
                    defer { try? FileManager.default.removeItem(at: audioURL) }

                    if let next = (index + 1..<max(index + 1, limit)).first(where: needsWork), !stopping.withLock({ $0.asked }) {
                        let url = chunksFolder.appending(path: "ahead-\(UUID().uuidString).m4a"), (from, length) = range(next)
                        ahead = (next, url, Task {
                            do {
                                try await self.exportAudio(asset: asset, start: from, duration: length, to: url)
                                try Task.checkCancellation()
                            } catch {
                                try? FileManager.default.removeItem(at: url)
                                throw error
                            }
                        })
                    }

                    try await coordinator.markStatus(.transcribing, index: index, message: "STT \(index + 1)/\(total) 처리 중")
                    sttOutput = try await transcribeAudioChunk(
                        audioURL: audioURL,
                        options: request.options,
                        language: detectedLanguage,
                        modelsURL: modelsURL,
                        qualityMode: qualityMode,
                        onPartialText: { [onLiveTranscript] text in
                            onLiveTranscript(request.jobID, index, total, text)
                        }
                    )
                }
                let timedCues = TranscriptTextSanitizer.assignChunkCues(
                    sttOutput.cues,
                    extractionStart: extractionStart,
                    chunkStart: start,
                    chunkEnd: end,
                    isLastChunk: index == total - 1
                )
                // 겹침 구간에만 있던 큐가 인접 청크로 귀속되어 timedCues가 비었다면,
                // 인접 청크의 발화를 중복 저장하지 않고 이 구간은 검증된 빈 구간으로 처리합니다.
                let allCuesOwnedByNeighbors = !sttOutput.cues.isEmpty && timedCues.isEmpty
                let resolvedText = sttOutput.cues.isEmpty
                    ? sttOutput.text
                    : timedCues.map(\.text).joined(separator: "\n")
                var candidateNotes = sttOutput.qualityNotes
                if allCuesOwnedByNeighbors {
                    if !candidateNotes.contains(TranscriptCoverage.verifiedSilenceNote) {
                        candidateNotes.append(TranscriptCoverage.verifiedSilenceNote)
                    }
                    if !candidateNotes.contains(TranscriptCoverage.promptFreeVerificationNote) {
                        candidateNotes.append(TranscriptCoverage.promptFreeVerificationNote)
                    }
                }
                if existingTranscript != nil {
                    candidateNotes.append("기존 결과와 재시도 후보 비교")
                }
                var candidate = TranscriptSegment(
                    id: existingTranscript?.id ?? UUID(),
                    jobID: request.jobID,
                    chunkIndex: index,
                    startTime: timedCues.first?.startTime ?? start,
                    endTime: timedCues.last?.endTime ?? end,
                    text: resolvedText,
                    language: request.options.sourceLanguage ?? sttOutput.language,
                    confidence: allCuesOwnedByNeighbors ? nil : sttOutput.confidence,
                    cues: timedCues,
                    qualityStatus: candidateNotes.contains(where: { $0.contains("검토 권장") }) ? .warning : (sttOutput.retryCount > 0 ? .reviewed : .good),
                    retryCount: (existingTranscript?.retryCount ?? 0) + sttOutput.retryCount + (existingTranscript == nil ? 0 : 1),
                    qualityNotes: candidateNotes
                )
                if let timeline { candidate = timeline.labeled(candidate, splits: true) }
                let transcript = existingTranscript.map { existing in
                    if !TranscriptCoverage.hasCompleteCheckpoint(existing),
                       TranscriptCoverage.hasCompleteCheckpoint(candidate) {
                        return candidate
                    }
                    return SegmentQualityComparator.prefersCandidate(candidate, over: existing) ? candidate : existing
                } ?? candidate
                if detectedLanguage == nil {
                    if let locked = TranscriptTextSanitizer.shouldLockDetectedLanguage(
                        candidate: transcript.language,
                        text: transcript.text,
                        confidence: transcript.confidence,
                        recentDetections: recentDetectedLanguages
                    ) {
                        detectedLanguage = locked
                        await coordinator.setDetectedLanguage(detectedLanguage)
                    } else if let candidateLang = transcript.language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                              !candidateLang.isEmpty,
                              (transcript.confidence ?? 0) >= 0.35,
                              !transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        recentDetectedLanguages.append(candidateLang)
                    }
                }
                producedTranscripts[index] = transcript
                if existingTranscript == nil || transcript != existingTranscript {
                    try await coordinator.commitTranscript(transcript)
                } else {
                    try await coordinator.markRetryKeptExisting(index: index)
                }
            }
            // 여기부터는 더 끊을 받아쓰기가 없습니다.
            stopping.withLock { $0.closed = true }
            await coordinator.setGoal(reached)
            try await coordinator.markStatus(
                .transcribing,
                index: reached,
                message: "STT \(reached)개 청크 누락 검증 중"
            )
            let missing = TranscriptCoverage.missingChunkIndices(
                transcripts: producedTranscripts.values,
                totalChunks: reached
            )
            guard missing.isEmpty else { throw VideoLingoError.sttIncomplete(missing) }
            await coordinator.markSTTFinished()
        } catch {
            // 실패·취소 시에도 완료 신호를 보내 번역 태스크가 무한 대기하지 않도록 합니다.
            await coordinator.markSTTFinished()
            throw error
        }
    }

    private func runTranslationStage(
        coordinator: PipelineCoordinator,
        request: StartJobRequest,
        total: Int,
        modelsURL: URL,
        glossary: [GlossaryEntry],
        qualityMode: ProcessingQualityMode,
        targetCount: Int
    ) async throws {
        guard targetCount > 0 else { return }
        let retryChunkIndices = Set(request.retryChunkIndices ?? [])
        let retranslating = request.speakerTask == .retranslate
        // 목소리 높이는 이 작업에서 화자를 나눴을 때와 예전에 나눠 둔 것을 모두 씁니다.
        let timeline = SpeakerTimeline.load(from: request.workspaceURL)

        let work = { @Sendable (transcript: TranscriptSegment, index: Int, language: String, onPartialText: @escaping @Sendable (String) -> Void) in
            try await self.translateLine(
                transcript.text,
                jobID: request.jobID,
                sourceLanguage: transcript.language ?? request.options.sourceLanguage,
                targetLanguage: language,
                modelID: request.options.translationModel,
                modelsURL: modelsURL,
                previousContext: await coordinator.translationContextBefore(index: index),
                previousTranslations: await coordinator.previousTranslations(before: index, language: language),
                nextContext: await coordinator.translationContextAfter(index: index),
                glossary: glossary,
                brief: await coordinator.brief(for: transcript, language: language, options: request.options, timeline: timeline),
                qualityMode: qualityMode,
                options: request.options,
                onPartialText: onPartialText
            )
        }
        var sent = SentTranslations()
        defer { sent.tasks.values.forEach { $0.cancel() } }

        // STT가 5% 진행될 때까지 대기한 뒤 번역을 시작합니다.
        while await coordinator.sttGoalProgress() < 0.05, await coordinator.isSTTFinished() == false {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        for index in 0..<total {
            try Task.checkCancellation()
            guard await index < coordinator.currentGoal() else { break }

            // 해당 청크의 STT 결과가 준비될 때까지 대기합니다.
            var transcript = await coordinator.transcript(at: index)
            while transcript == nil, await coordinator.isSTTFinished() == false {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 100_000_000)
                transcript = await coordinator.transcript(at: index)
            }
            guard let transcript else { continue }
            let isSilentTranscript = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            // 다음 문맥(다음 청크)이 준비될 때까지만 잠시 대기해 번역 품질을 유지합니다.
            if !isSilentTranscript, index + 1 < total {
                while await coordinator.transcript(at: index + 1) == nil, await coordinator.isSTTFinished() == false {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }

            for language in request.options.targetLanguages {
                try Task.checkCancellation()
                let translation: TranslationSegment
                let existing = await coordinator.existingTranslation(language: language, transcriptID: transcript.id)
                if isSilentTranscript {
                    if let existing {
                        translation = existing
                    } else {
                        let emptyTranslation = TranslationSegment(
                            transcriptID: transcript.id,
                            jobID: request.jobID,
                            targetLanguage: language,
                            modelID: request.options.translationModel,
                            text: "",
                            qualityStatus: .good,
                            qualityNotes: []
                        )
                        try await coordinator.commitTranslation(emptyTranslation, index: index, language: language)
                        translation = emptyTranslation
                    }
                } else if let existing,
                   !existing.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !retranslating, !retryChunkIndices.contains(index) {
                    translation = existing
                } else {
                    try await coordinator.markTranslating(index: index, language: language, message: "\(language) 번역 \(index + 1)/\(total)" + (remoteLLM == nil ? "" : " · 분산 워커"))
                    // 한 청크의 번역 실패가 작업 전체를 중단시키지 않도록 격리합니다.
                    // 취소와 모델 자체를 쓸 수 없는 systemic 실패만 위로 전파합니다.
                    let translated: FoundationTranslationEngine.TranslationOutput
                    do {
                        if let remoteLLM {
                            // 워커의 빈자리만큼 다음 구간도 미리 맡기고, 저장은 순서대로 합니다.
                            if sent.begin(index, language) { sent.tasks[.init(index, language)] = Task { try await work(transcript, index, language) { _ in } } }
                            search: for number in await index..<max(index, coordinator.currentGoal()) {
                                guard sent.tasks.count < remoteLLM.ahead, let next = await coordinator.transcript(at: number) else { break }
                                if number + 1 < total, await coordinator.transcript(at: number + 1) == nil, await !coordinator.isSTTFinished() { break }
                                if next.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                                for language in request.options.targetLanguages {
                                    guard sent.tasks.count < remoteLLM.ahead else { break search }
                                    let old = await coordinator.existingTranslation(language: language, transcriptID: next.id)?.text ?? ""
                                    guard retranslating || retryChunkIndices.contains(number) || old.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                          sent.begin(number, language) else { continue }
                                    sent.tasks[.init(number, language)] = Task { try await work(next, number, language) { _ in } }
                                }
                            }
                            guard let task = sent.tasks[.init(index, language)] else { continue }
                            defer { sent.tasks[.init(index, language)] = nil }
                            translated = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                        } else {
                            translated = try await work(transcript, index, language) { [onLiveTranslation] text in
                                onLiveTranslation(request.jobID, index, total, language, text)
                            }
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let error as VideoLingoError {
                        throw error
                    } catch {
                        // 이 구간은 미번역으로 남겨 두고 계속 진행합니다. 나중에 미번역 재시도로 처리됩니다.
                        onLiveTranslation(request.jobID, index, total, language, "번역 실패 · 이 구간은 건너뜁니다")
                        continue
                    }
                    let candidate = TranslationSegment(
                        id: existing?.id ?? UUID(),
                        transcriptID: transcript.id,
                        jobID: request.jobID,
                        targetLanguage: language,
                        modelID: request.options.translationModel,
                        text: request.options.speakerDiarization == true
                            ? SpeakerLines.matching(translated.text, to: transcript) : translated.text,
                        qualityStatus: translated.qualityStatus,
                        qualityNotes: translated.qualityNotes
                    )
                    translation = existing.map {
                        (retranslating ? SegmentQualityComparator.keepsQuality(candidate, comparedTo: $0)
                            : SegmentQualityComparator.prefersCandidate(candidate, over: $0)) ? candidate : $0
                    } ?? candidate
                    if existing == nil || translation != existing {
                        try await coordinator.commitTranslation(translation, index: index, language: language)
                    } else {
                        try await coordinator.markRetryKeptExisting(index: index, language: language)
                    }
                }
            }
        }
    }

    /// 편집 모드가 맡긴 줄들의 음성만 만듭니다. 못 만든 줄은 파일이 없는 채로 두고 앱이 셉니다.
    private func speak(_ lines: [SpeechLine], request: StartJobRequest) async {
        var snapshot = JobSnapshot(id: request.jobID)
        do {
            let fm = FileManager.default, workers = request.speechWorkers ?? []
            var asked = Set<URL>()
            let missing = lines.filter { !fm.fileExists(atPath: $0.file.path) && asked.insert($0.file).inserted }
            for folder in Set(missing.map { $0.file.deletingLastPathComponent() }) { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
            snapshot.status = .synthesizing
            snapshot.message = "더빙 음성 준비 중"
            publish(snapshot)
            if !workers.isEmpty {
                let started = snapshot
                try await RemoteSpeech.make(missing.map { .init(text: $0.text, language: $0.language, voice: $0.voice, url: $0.file, take: $0.take ?? 0) }, on: workers) { [onSnapshot] done, name in
                    var current = started
                    current.message = "더빙 음성 \(done)/\(missing.count) · \(name)"
                    current.progress = Double(done) / Double(max(1, missing.count))
                    current.updatedAt = .now
                    onSnapshot(current)
                }
            } else {
                let modelsURL = request.databaseURL.deletingLastPathComponent().appending(path: "Models", directoryHint: .isDirectory)
                var made = 0, failed = 0
                for (index, line) in missing.enumerated() {
                    try Task.checkCancellation()
                    snapshot.message = "더빙 음성 \(index + 1)/\(missing.count) 만드는 중"
                    snapshot.progress = Double(index) / Double(missing.count)
                    snapshot.updatedAt = .now
                    publish(snapshot)
                    do {
                        try await tts.synthesize(line.text, languageCode: line.language, voice: line.voice, outputURL: line.file, modelsURL: modelsURL)
                        made += 1
                    } catch {
                        try? fm.removeItem(at: line.file)
                        if error is CancellationError || Task.isCancelled { throw CancellationError() }
                        failed += 1
                        if made == 0, failed >= 2 { throw error }
                    }
                }
            }
            try Task.checkCancellation()
            snapshot.status = .completed
            snapshot.progress = 1
            snapshot.message = "더빙 음성 완료"
        } catch is CancellationError {
            snapshot.status = .cancelled
            snapshot.message = "더빙을 중단했습니다. 다시 누르면 이어서 만듭니다."
        } catch {
            snapshot.status = .failed
            snapshot.message = "더빙 실패"
            snapshot.error = error.localizedDescription
        }
        snapshot.updatedAt = .now
        publish(snapshot)
    }

    /// 자막 줄마다 음성을 만들어 말하는 때에 맞춰 넣은 영상을 만듭니다. 빠진 줄이 있으면 알릴 말을 돌려줍니다.
    private func makeSpeech(
        request: StartJobRequest, asset: AVURLAsset, duration: TimeInterval, speechFolder: URL, modelsURL: URL,
        transcripts: [TranscriptSegment], translations: [String: [UUID: TranslationSegment]], snapshot: inout JobSnapshot
    ) async throws -> String? {
        do {
            let note = try await makeDubbedVideos(
                request: request, asset: asset, duration: duration, speechFolder: speechFolder, modelsURL: modelsURL,
                transcripts: transcripts, translations: translations, snapshot: &snapshot)
            guard let folder = request.dubbingFolderURL else { return note }
            // 큰 영상이 내장 디스크에 쌓이지 않게 원본 옆이나 고른 폴더로 옮깁니다.
            do {
                var shown = -1
                for language in request.options.targetLanguages {
                    _ = try DubbedFile.deliver(language: language, video: request.mediaURL, workspace: request.workspaceURL, to: folder) { fraction in
                        guard Int(fraction * 100) > shown else { return }
                        shown = Int(fraction * 100)
                        snapshot.message = "\(language) 더빙 영상을 \(folder.lastPathComponent) 폴더로 옮기는 중 \(shown)%"
                        snapshot.updatedAt = .now
                        publish(snapshot)
                    }
                    shown = -1
                }
                return note
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                return [note, "더빙 영상을 \(folder.lastPathComponent) 폴더로 옮기지 못해 앱 안에 두었습니다"].compactMap(\.self).joined(separator: " · ")
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return "번역 음성을 만들지 못했습니다(\(error.localizedDescription))"
        }
    }

    private func makeDubbedVideos(
        request: StartJobRequest, asset: AVURLAsset, duration: TimeInterval, speechFolder: URL, modelsURL: URL,
        transcripts: [TranscriptSegment], translations: [String: [UUID: TranslationSegment]], snapshot: inout JobSnapshot
    ) async throws -> String? {
        var used = Set<String>(), failed = 0, spoken = 0
        let workers = request.speechWorkers ?? [], standard = request.options.speechVoice ?? .woman, chosen = request.options.speakerVoices ?? [:]
        func voice(_ line: DubbingLine) -> SpeechVoice { line.speaker.flatMap { chosen[$0] } ?? standard }
        /// 화자별로 고른 적이 없으면 전과 같은 목소리라 만들어 둔 음성을 그대로 씁니다.
        func localVoice(_ line: DubbingLine) -> SpeechVoice? { chosen.isEmpty ? nil : voice(line) }
        func file(_ line: DubbingLine, _ language: String, plain: Bool = false) -> URL {
            // 글이 그대로인 줄은 전에 만든 음성을 다시 씁니다.
            let voiceID = workers.isEmpty ? LocalTTSEngine.voiceID(for: language, plain ? nil : localVoice(line)) : "\(workers[0].engine.cacheID)-\(voice(line).rawValue)"
            let key = SHA256.hash(data: Data("\(voiceID)|\(language)|\(line.text)".utf8))
            return speechFolder.appending(path: "line-" + key.prefix(12).map { String(format: "%02x", $0) }.joined() + (workers.isEmpty ? ".m4a" : ".wav"))
        }
        let languages = request.options.targetLanguages
        let ledgerURL = speechFolder.appending(path: "lines.json"), exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        let ledger = (try? JSONDecoder().decode(SpeechLedger.self, from: Data(contentsOf: ledgerURL))) ?? SpeechLedger()
        var nextLedger = SpeechLedger()
        for (turn, language) in languages.enumerated() {
            // 음성이 90%, 영상으로 합치는 일이 10%입니다. 언어가 여럿이면 똑같이 나눕니다.
            let overall: @Sendable (Double) -> Double = { (Double(turn) + $0) / Double(max(1, languages.count)) }
            let lines = DubbingPlan.lines(transcript: transcripts, translations: translations[language] ?? [:])
            let bases = lines.map { file($0, language) }
            let files = ledger.choose(lines, language: language, remaking: request.remakingSpeakers.map(Set.init), bases: bases,
                                      older: lines.map { file($0, language, plain: true) }, exists: exists)
            var clips: [(url: URL, duration: TimeInterval)?] = []
            if !workers.isEmpty {
                var asked = Set<URL>()
                let missing = lines.indices.compactMap { index -> RemoteSpeech.Line? in
                    let line = lines[index], url = files[index]
                    guard !FileManager.default.fileExists(atPath: url.path), asked.insert(url).inserted else { return nil }
                    return .init(text: line.text, language: language, voice: voice(line), url: url, take: SpeechTake.take(of: url, from: bases[index]) ?? 0)
                }
                snapshot.status = .synthesizing
                snapshot.message = "\(language) 번역 음성 준비 중 · \(workers.map(\.name).joined(separator: ", "))"
                snapshot.updatedAt = .now
                publish(snapshot)
                let started = snapshot
                try await RemoteSpeech.make(missing, on: workers) { [onSnapshot] done, name in
                    var current = started
                    current.message = "\(language) 번역 음성 \(done)/\(missing.count) · \(name)"
                    if request.speechOnly == true { current.progress = overall(Double(done) / Double(max(1, missing.count)) * 0.9) }
                    current.updatedAt = .now
                    onSnapshot(current)
                }
            }
            for (index, line) in lines.enumerated() {
                try Task.checkCancellation()
                let url = files[index]
                used.insert(url.lastPathComponent)
                nextLedger.record(url, for: line, language: language)
                if !workers.isEmpty {
                    // 위에서 만들지 못한 줄은 비워 둡니다. 한 영상에 다른 목소리를 섞지 않습니다.
                    if FileManager.default.fileExists(atPath: url.path), let length = try? await AVURLAsset(url: url).load(.duration).seconds {
                        clips.append((url, length))
                        spoken += 1
                    } else {
                        clips.append(nil)
                        failed += 1
                    }
                    continue
                }
                snapshot.status = .synthesizing
                snapshot.message = "\(language) 번역 음성 \(index + 1)/\(lines.count) 만드는 중"
                if request.speechOnly == true { snapshot.progress = overall(Double(index) / Double(lines.count) * 0.9) }
                snapshot.updatedAt = .now
                publish(snapshot)
                do {
                    if !FileManager.default.fileExists(atPath: url.path) {
                        try await tts.synthesize(line.text, languageCode: language, voice: localVoice(line), outputURL: url, modelsURL: modelsURL)
                    }
                    clips.append((url, try await AVURLAsset(url: url).load(.duration).seconds))
                    spoken += 1
                } catch is CancellationError {
                    try? FileManager.default.removeItem(at: url)
                    throw CancellationError()
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    // 처음부터 계속 실패하면 모델을 못 쓰는 것이라 나머지 줄도 시도하지 않습니다.
                    if spoken == 0, failed >= 2 { throw error }
                    failed += 1
                    clips.append(nil)
                }
            }
            guard clips.contains(where: { $0 != nil }) else { continue }
            snapshot.message = "\(language) 번역 음성 MP4 조합 중"
            if request.speechOnly == true { snapshot.progress = overall(0.9) }
            snapshot.updatedAt = .now
            publish(snapshot)
            let combining = snapshot
            let placed = DubbingPlan.place(lines, durations: clips.map { $0?.duration }, total: duration)
            try await DubbedVideoExporter.export(
                sourceAsset: asset, clips: placed.compactMap { place in clips[place.line].map { ($0.url, place) } },
                outputURL: request.workspaceURL.appending(path: "dubbed-\(language).mp4"), length: duration
            ) { [onSnapshot] fraction in
                guard request.speechOnly == true else { return }
                var current = combining
                current.progress = overall(0.9 + fraction * 0.1)
                current.updatedAt = .now
                onSnapshot(current)
            }
        }
        // 기록하지 못하면 다음에 일부 화자만 다시 만들 때 지금 설정의 파일 이름으로 찾습니다.
        try? JSONEncoder().encode(nextLedger).write(to: ledgerURL, options: .atomic)
        for file in (try? FileManager.default.contentsOfDirectory(atPath: speechFolder.path)) ?? []
        where file.hasPrefix("line-") && !used.contains(file) {
            try? FileManager.default.removeItem(at: speechFolder.appending(path: file))
        }
        if spoken == 0, failed == 0 { return "읽을 번역이 없어 번역 음성을 만들지 않았습니다" }
        return failed > 0 ? "번역 음성 \(failed)줄은 만들지 못했습니다" : nil
    }

    /// 받아쓰기나 번역 중인 영상이 있으면 끝날 때까지 다듬기를 쉽니다. 이미 나온 결과는 그대로입니다.
    private func waitForRefiningTurn(snapshot: inout JobSnapshot, store: JobStore) async throws {
        let id = snapshot.id
        var told = false
        while !refinementQueue.withLock({ $0.mayRefine(id, now: uptime) }) {
            if !told {
                told = true
                snapshot.message = "완료 결과 유지 · 다른 영상 번역이 끝나면 품질 개선"
                snapshot.updatedAt = .now
                try store.save(snapshot: snapshot)
                publish(snapshot)
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    private func runContinuousRefinement(
        request: StartJobRequest,
        asset: AVURLAsset,
        duration: TimeInterval,
        chunkDuration: TimeInterval,
        total: Int,
        chunksFolder: URL,
        modelsURL: URL,
        glossary: [GlossaryEntry],
        timeline: SpeakerTimeline?,
        store: JobStore,
        sidecar: MediaSidecarStore,
        snapshot: inout JobSnapshot,
        transcripts: inout [Int: TranscriptSegment],
        translations: inout [String: [UUID: TranslationSegment]]
    ) async throws {
        guard request.options.continuousImprovement ?? false else { return }
        let maximumPasses = min(5, max(1, request.options.maximumRefinementPasses ?? 3))
        var pass = snapshot.refinementPass ?? 0
        guard pass < maximumPasses else { return }
        var accumulatedImprovements = snapshot.refinementImprovements ?? 0

        // 더빙은 다듬은 뒤에 만들므로, 더빙까지 부탁한 영상은 차례를 양보하지 않습니다.
        let yields = !request.options.synthesizeSpeech
        if yields {
            refinementQueue.withLock {
                $0.endWork(request.jobID, now: uptime)
                $0.beginRefining(request.jobID)
            }
        }
        defer { if yields { refinementQueue.withLock { $0.endRefining(request.jobID) } } }

        while pass < maximumPasses {
            try Task.checkCancellation()
            let orderedIndices = transcripts.keys.sorted {
                let left = transcripts[$0]?.qualityStatus == .warning ? 0 : 1
                let right = transcripts[$1]?.qualityStatus == .warning ? 0 : 1
                return left == right ? $0 < $1 : left < right
            }
            let operationCount = max(1, orderedIndices.count * (1 + request.options.targetLanguages.count))
            var completedOperations = 0
            var passImprovements = 0

            snapshot.status = .refining
            snapshot.progress = 1
            snapshot.sttProgress = 1
            snapshot.translationProgress = 1
            snapshot.refinementPass = pass + 1
            snapshot.refinementProgress = 0
            snapshot.message = "완료 결과 유지 · 백그라운드 품질 개선 \(pass + 1)/\(maximumPasses)회차"
            snapshot.updatedAt = .now
            try store.save(snapshot: snapshot)
            publish(snapshot)

            for index in orderedIndices {
                try Task.checkCancellation()
                if yields { try await waitForRefiningTurn(snapshot: &snapshot, store: store) }
                guard var currentTranscript = transcripts[index] else { continue }
                var transcriptChanged = false
                let shouldRetrySTT = currentTranscript.qualityStatus != .good || (currentTranscript.confidence ?? 0) < 0.82

                if shouldRetrySTT {
                    snapshot.message = "기존 STT 유지 · \(index + 1)/\(total) 개선 후보 비교 중"
                    snapshot.currentChunk = index
                    snapshot.updatedAt = .now
                    try store.save(snapshot: snapshot)
                    publish(snapshot)

                    let overlap: TimeInterval = 2
                    let start = Double(index) * chunkDuration
                    let end = min(duration, start + chunkDuration)
                    let extractionStart = max(0, start - overlap)
                    let extractionEnd = min(duration, end + overlap)
                    let audioURL = chunksFolder.appending(path: String(format: "refine-%05d.m4a", index))
                    if !FileManager.default.fileExists(atPath: audioURL.path) {
                        try await exportAudio(asset: asset, start: extractionStart, duration: extractionEnd - extractionStart, to: audioURL)
                    }
                    defer { try? FileManager.default.removeItem(at: audioURL) }
                    let output = try await transcribeAudioChunk(
                        audioURL: audioURL,
                        options: request.options,
                        language: currentTranscript.language ?? request.options.sourceLanguage,
                        modelsURL: modelsURL,
                        qualityMode: .maximum,
                        onPartialText: { [onLiveTranscript] text in
                            onLiveTranscript(request.jobID, index, total, "품질 개선 후보 · \(text)")
                        }
                    )
                    var candidateCues = TranscriptTextSanitizer.assignChunkCues(
                        output.cues,
                        extractionStart: extractionStart,
                        chunkStart: start,
                        chunkEnd: end,
                        isLastChunk: index == total - 1
                    )
                    var candidateText = output.cues.isEmpty ? output.text : candidateCues.map(\.text).joined(separator: "\n")
                    if let timeline, !candidateCues.isEmpty, candidateCues.count != currentTranscript.cues?.count {
                        // 줄 수가 달라 기존 화자를 옮길 수 없으면 소리로 나눈 화자를 붙입니다.
                        candidateCues = timeline.labeled(candidateCues, splits: true)
                        candidateText = candidateCues.map(\.text).joined(separator: "\n")
                    } else if let carried = carryingSpeakerLabels(from: currentTranscript.text, to: candidateText) {
                        candidateText = carried
                        if containsSpeakerLabels(currentTranscript.text) {
                            if let originalCues = currentTranscript.cues,
                               originalCues.count == candidateCues.count {
                                candidateCues = zip(originalCues, candidateCues).map { original, candidate in
                                    TranscriptCue(
                                        startTime: candidate.startTime,
                                        endTime: candidate.endTime,
                                        text: carryingSpeakerLabels(from: original.text, to: candidate.text) ?? candidate.text,
                                        words: candidate.words
                                    )
                                }
                            } else {
                                candidateText = ""
                            }
                        }
                    } else {
                        candidateText = ""
                    }
                    let candidateStatus: SegmentQualityStatus = output.qualityNotes.contains(where: { $0.contains("검토 권장") })
                        ? .warning
                        : .reviewed
                    let confidenceGain = (output.confidence ?? 0) - (currentTranscript.confidence ?? 0)
                    let statusImproved = qualityRank(candidateStatus) > qualityRank(currentTranscript.qualityStatus ?? .warning)
                    if !candidateText.isEmpty,
                       candidateText != currentTranscript.text,
                       confidenceGain >= 0.03 || (statusImproved && confidenceGain >= 0) {
                        currentTranscript = TranscriptSegment(
                            id: currentTranscript.id,
                            jobID: currentTranscript.jobID,
                            chunkIndex: currentTranscript.chunkIndex,
                            startTime: candidateCues.first?.startTime ?? currentTranscript.startTime,
                            endTime: candidateCues.last?.endTime ?? currentTranscript.endTime,
                            text: candidateText,
                            language: currentTranscript.language ?? output.language,
                            confidence: output.confidence,
                            cues: candidateCues,
                            qualityStatus: candidateStatus,
                            retryCount: (currentTranscript.retryCount ?? 0) + output.retryCount + 1,
                            qualityNotes: output.qualityNotes + ["백그라운드 품질 개선 \(pass + 1)회차 채택"]
                                + (timeline == nil ? [] : [SpeakerTimeline.note])
                        )
                        transcripts[index] = currentTranscript
                        transcriptChanged = true
                        passImprovements += 1
                        accumulatedImprovements += 1
                        snapshot.refinementRevision = (snapshot.refinementRevision ?? 0) + 1
                        snapshot.refinementImprovements = accumulatedImprovements
                        snapshot.lastTranscriptText = currentTranscript.text
                        try store.saveTranscript(currentTranscript, snapshot: snapshot)
                        try sidecar.saveTranscripts(Array(transcripts.values))
                        publish(snapshot)
                    }
                }

                completedOperations += 1
                snapshot.refinementProgress = Double(completedOperations) / Double(operationCount)
                snapshot.updatedAt = .now
                try store.save(snapshot: snapshot)
                publish(snapshot)

                for language in request.options.targetLanguages {
                    try Task.checkCancellation()
                    let existing = translations[language]?[currentTranscript.id]
                    // 이미 검수를 통과했고 원문도 그대로면 다시 번역하지 않습니다.
                    // 예전에는 실행할 때마다 전 구간을 다시 번역해 같은 일을 반복했습니다.
                    if !transcriptChanged,
                       let existing,
                       existing.qualityStatus == .reviewed,
                       !existing.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        continue
                    }
                    snapshot.message = "기존 번역 유지 · \(language.uppercased()) \(index + 1)/\(total) 개선 후보 비교 중"
                    snapshot.updatedAt = .now
                    try store.save(snapshot: snapshot)
                    publish(snapshot)

                    let candidate = try await translateLine(
                        currentTranscript.text,
                        jobID: request.jobID,
                        sourceLanguage: currentTranscript.language ?? request.options.sourceLanguage,
                        targetLanguage: language,
                        modelID: request.options.translationModel,
                        modelsURL: modelsURL,
                        previousContext: translationContext(before: index, transcripts: transcripts),
                        previousTranslations: previousTranslations(before: index, language: language, transcripts: transcripts, translations: translations),
                        nextContext: translationContext(after: index, transcripts: transcripts),
                        glossary: glossary,
                        brief: Self.brief(for: currentTranscript, among: transcripts, language: language, options: request.options, timeline: timeline),
                        qualityMode: .maximum,
                        options: request.options,
                        onPartialText: { [onLiveTranslation] text in
                            onLiveTranslation(request.jobID, index, total, language, "품질 개선 후보 · \(text)")
                        }
                    )
                    let candidateImproved = existing == nil
                        || transcriptChanged
                        || qualityRank(candidate.qualityStatus) > qualityRank(existing?.qualityStatus ?? .warning)
                        || (existing?.qualityStatus == .warning && WorkerNote.qualityCount(candidate.qualityNotes) < WorkerNote.qualityCount(existing?.qualityNotes))
                    let candidateText = timeline == nil ? candidate.text : SpeakerLines.matching(candidate.text, to: currentTranscript)
                    if candidateImproved,
                       !candidate.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       candidateText != existing?.text {
                        let refined = TranslationSegment(
                            id: existing?.id ?? UUID(),
                            transcriptID: currentTranscript.id,
                            jobID: request.jobID,
                            targetLanguage: language,
                            modelID: request.options.translationModel,
                            text: candidateText,
                            qualityStatus: candidate.qualityStatus,
                            qualityNotes: candidate.qualityNotes + ["백그라운드 품질 개선 \(pass + 1)회차 채택"]
                        )
                        translations[language, default: [:]][currentTranscript.id] = refined
                        passImprovements += 1
                        accumulatedImprovements += 1
                        snapshot.refinementRevision = (snapshot.refinementRevision ?? 0) + 1
                        snapshot.refinementImprovements = accumulatedImprovements
                        snapshot.lastTranslationText = refined.text
                        try store.saveTranslation(refined, snapshot: snapshot)
                        try sidecar.saveTranslations(
                            Array(translations[language, default: [:]].values),
                            language: language,
                            modelID: request.options.translationModel,
                            transcripts: Array(transcripts.values)
                        )
                        publish(snapshot)
                    }
                    completedOperations += 1
                    snapshot.refinementProgress = Double(completedOperations) / Double(operationCount)
                    snapshot.liveTranslationText = nil
                    snapshot.updatedAt = .now
                    try store.save(snapshot: snapshot)
                    publish(snapshot)
                }
            }

            pass += 1
            snapshot.refinementPass = pass
            snapshot.refinementProgress = 1
            snapshot.refinementImprovements = accumulatedImprovements
            snapshot.message = passImprovements == 0
                ? "품질 개선 수렴 완료 · 기존 결과 유지"
                : "\(pass)회차에서 \(passImprovements)건 개선 · 다음 회차 확인"
            snapshot.updatedAt = .now
            try store.save(snapshot: snapshot)
            publish(snapshot)
            if passImprovements == 0 { break }
        }
    }

    private func qualityRank(_ status: SegmentQualityStatus) -> Int {
        switch status {
        case .warning: 0
        case .reviewed: 1
        case .good: 2
        }
    }

    private func carryingSpeakerLabels(from original: String, to candidate: String) -> String? {
        let originalLines = original.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let candidateLines = candidate.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let labels = originalLines.map(speakerPrefix)
        guard labels.contains(where: { $0 != nil }) else { return candidate }
        guard originalLines.count == candidateLines.count else { return nil }
        return zip(labels, candidateLines).map { label, line in
            guard let label else { return line }
            let content = removingSpeakerPrefix(from: line)
            return content.isEmpty ? label : "\(label) \(content)"
        }.joined(separator: "\n")
    }

    private func speakerPrefix(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), let end = trimmed.firstIndex(of: "]") else { return nil }
        let prefix = String(trimmed[...end])
        return prefix.count <= 80 ? prefix : nil
    }

    private func containsSpeakerLabels(_ text: String) -> Bool {
        text.split(separator: "\n", omittingEmptySubsequences: false).contains { speakerPrefix(String($0)) != nil }
    }

    private func removingSpeakerPrefix(from text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let prefix = speakerPrefix(trimmed) else { return trimmed }
        return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }

    /// 선택된 STT 엔진(WhisperKit / 자체 whisper.cpp / Apple 음성 인식 / Deepgram Nova-3)으로 오디오 청크를 전사합니다.
    private func transcribeAudioChunk(
        audioURL: URL,
        options: ProcessingOptions,
        language: String?,
        modelsURL: URL,
        qualityMode: ProcessingQualityMode,
        onPartialText: @escaping @Sendable (String) -> Void
    ) async throws -> WhisperSTTEngine.Output {
        if let remoteSTT {
            let output = try await remoteSTT.transcribe(audioURL: audioURL, language: language)
            if !output.text.isEmpty { onPartialText(output.text) }
            return output
        }
        switch options.effectiveSTTEngine {
        case .whisperKit:
            return try await stt.transcribe(
                audioURL: audioURL,
                model: options.sttModel,
                language: language,
                modelsURL: modelsURL,
                qualityMode: qualityMode,
                labelsSpeakers: options.speakerDiarization != true,
                onPartialText: onPartialText
            )

        case .cohere:
            return try await CohereSTTEngine.shared.transcribe(
                audioURL: audioURL, language: language, modelsURL: modelsURL,
                labelsSpeakers: options.speakerDiarization != true, onPartialText: onPartialText)

        case .managedWhisper:
            let baseURL = options.managedSTTURL.flatMap(URL.init(string:)) ?? ManagedRuntimeRole.stt.baseURL
            let wav = try await AudioWAVConverter.wavData(from: audioURL)
            let client = ManagedWhisperClient(baseURL: baseURL, apiKey: options.managedSTTAPIKey ?? "")
            let result = try await client.transcribe(audioData: wav, language: language)
            if !result.text.isEmpty { onPartialText(result.text) }
            let notes: [String] = result.text.isEmpty
                ? [TranscriptCoverage.verifiedSilenceNote, TranscriptCoverage.promptFreeVerificationNote]
                : ["자체 whisper.cpp 서버"]
            return WhisperSTTEngine.Output(
                text: result.text,
                language: result.language ?? VideoLingoLanguageCatalog.detectLanguage(for: result.text)?.whisperCode,
                confidence: result.confidence,
                cues: result.cues,
                retryCount: 0,
                qualityNotes: notes
            )

        case .appleSpeech:
            let result = try await AppleSpeechFileSTTEngine.transcribe(
                audioURL: audioURL,
                language: language,
                onPartialText: onPartialText
            )
            return WhisperSTTEngine.Output(
                text: result.text,
                language: result.language,
                confidence: result.confidence,
                cues: result.cues,
                retryCount: 0,
                qualityNotes: result.qualityNotes
            )

        case .deepgram:
            let modelName = options.deepgramModel ?? "nova-3"
            let client = DeepgramPreRecordedClient(apiKey: options.deepgramAPIKey ?? "", model: modelName)
            let result = try await client.transcribe(audioURL: audioURL, language: language)
            if !result.text.isEmpty { onPartialText(result.text) }
            let notes: [String] = result.text.isEmpty
                ? [TranscriptCoverage.verifiedSilenceNote, TranscriptCoverage.promptFreeVerificationNote]
                : ["Deepgram \(modelName)"]
            return WhisperSTTEngine.Output(
                text: result.text,
                language: result.language ?? VideoLingoLanguageCatalog.detectLanguage(for: result.text)?.whisperCode,
                confidence: result.confidence,
                cues: result.cues,
                retryCount: 0,
                qualityNotes: notes
            )
        }
    }

    private func exportAudio(asset: AVURLAsset, start: TimeInterval, duration: TimeInterval, to outputURL: URL) async throws {
        do {
            try await copyAudio(asset: asset, start: start, duration: duration, to: outputURL)
            if AudioRescue.isReadable(outputURL) { return }
        } catch {
            try Task.checkCancellation()
        }
        try await AudioRescue.extract(from: asset.url, start: start, duration: duration, to: outputURL)
    }

    /// 원본 조각을 그대로 옮겨 빠르지만, 깨진 조각도 함께 옮겨집니다.
    private func copyAudio(asset: AVURLAsset, start: TimeInterval, duration: TimeInterval, to outputURL: URL) async throws {
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw VideoLingoError.mediaHasNoAudio
        }
        exporter.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: duration, preferredTimescale: 600)
        )
        try await exporter.export(to: outputURL, as: .m4a)
    }

    private func resolveMediaURL(_ request: StartJobRequest, accessedURL: inout URL?) throws -> URL {
        guard let bookmark = request.securityScopedBookmark else { return request.mediaURL }
        do {
            var stale = false
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            if url.startAccessingSecurityScopedResource() { accessedURL = url }
            return url
        } catch {
            // 비샌드박스 빌드의 XPC 서비스에서는 security-scoped bookmark가
            // 유효한 로컬 파일을 가리켜도 복원되지 않을 수 있습니다.
            // 실제 파일을 읽을 수 있을 때만 원본 URL로 안전하게 복구합니다.
            guard FileManager.default.isReadableFile(atPath: request.mediaURL.path) else {
                throw error
            }
            return request.mediaURL
        }
    }

    private func resolveAlternateResultDirectoryURL(
        _ request: StartJobRequest,
        accessedURL: inout URL?
    ) throws -> URL? {
        guard let requestedURL = request.alternateResultDirectoryURL else { return nil }
        guard let bookmark = request.alternateResultDirectoryBookmark else { return requestedURL }
        do {
            var stale = false
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            if url.startAccessingSecurityScopedResource() { accessedURL = url }
            return url
        } catch {
            guard FileManager.default.isWritableFile(atPath: requestedURL.path) else { throw error }
            return requestedURL
        }
    }

    private func update(_ value: JobSnapshot, status: JobStatus, index: Int, total: Int, message: String) -> JobSnapshot {
        var copy = value
        copy.status = status
        copy.currentChunk = index
        copy.totalChunks = total
        copy.progress = combinedProgress(copy)
        copy.message = message
        copy.updatedAt = .now
        return copy
    }

    private func stageProgress(completed: Int, total: Int) -> Double {
        guard total > 0 else { return 1 }
        return min(1, max(0, Double(completed) / Double(total)))
    }

    private func translationContext(before index: Int, transcripts: [Int: TranscriptSegment]) -> [String] {
        transcripts.values
            .filter { $0.chunkIndex < index && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.chunkIndex < $1.chunkIndex }
            .suffix(2)
            .map(\.text)
    }

    private func translationContext(after index: Int, transcripts: [Int: TranscriptSegment]) -> [String] {
        transcripts.values
            .filter { $0.chunkIndex > index && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.chunkIndex < $1.chunkIndex }
            .prefix(1)
            .map(\.text)
    }

    private func previousTranslations(
        before index: Int,
        language: String,
        transcripts: [Int: TranscriptSegment],
        translations: [String: [UUID: TranslationSegment]]
    ) -> [String] {
        guard let byTranscriptID = translations[language] else { return [] }
        return transcripts.values
            .filter { $0.chunkIndex < index }
            .sorted { $0.chunkIndex < $1.chunkIndex }
            .compactMap { segment -> String? in
                guard let text = byTranscriptID[segment.id]?.text.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { return nil }
                return text
            }
            .suffix(2)
    }

    private func combinedProgress(_ snapshot: JobSnapshot) -> Double {
        min(1, max(0, (snapshot.sttProgress + snapshot.translationProgress) / 2))
    }

    /// STT가 끝난 오디오 청크를 정리합니다. 필요하면 원본 영상에서 다시 추출하므로 결과에는 영향이 없습니다.
    private func discardAudioChunks(at folder: URL) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension == "m4a" {
            try? fileManager.removeItem(at: url)
        }
    }

    /// 번역할 때 함께 알려 줄 화자 정보와 줄마다 말할 수 있는 길이입니다.
    fileprivate static func brief(
        for segment: TranscriptSegment, among transcripts: [Int: TranscriptSegment], language: String, options: ProcessingOptions, timeline: SpeakerTimeline?
    ) -> TranslationBrief {
        let next = transcripts[segment.chunkIndex + 1].map { $0.cues?.first?.startTime ?? $0.startTime }
        return .init(speakers: SpeakerCard.merged(options.speakerCards ?? [:], with: SpeakerCard.heard(in: transcripts.values, timeline: timeline)),
                     limits: options.fitsDubbing != false ? TranslationBrief.limits(for: segment, next: next, language: language) : [])
    }

    /// 한 구간을 번역합니다. 원격을 골랐으면 분산 워커의 모델에 같은 지시와 문맥을 보냅니다.
    private func translateLine(
        _ text: String, jobID: UUID, sourceLanguage: String?, targetLanguage: String, modelID: String, modelsURL: URL,
        previousContext: [String], previousTranslations: [String], nextContext: [String], glossary: [GlossaryEntry],
        brief: TranslationBrief, qualityMode: ProcessingQualityMode, options: ProcessingOptions, onPartialText: @escaping @Sendable (String) -> Void
    ) async throws -> FoundationTranslationEngine.TranslationOutput {
        @Sendable func ask(_ server: ExternalLLMClient.Configuration?, _ options: ProcessingOptions, _ modelID: String) async throws -> FoundationTranslationEngine.TranslationOutput {
            try await translator.translate(
                text, jobID: jobID, sourceLanguage: sourceLanguage, targetLanguage: targetLanguage, modelID: modelID, modelsURL: modelsURL,
                previousContext: previousContext, previousTranslations: previousTranslations, nextContext: nextContext, glossary: glossary,
                brief: brief, qualityMode: qualityMode, externalServer: server, options: options, onPartialText: onPartialText)
        }
        guard let remoteLLM else { return try await ask(externalServerConfiguration(options), options, modelID) }
        var away = options
        away.translationEngine = .externalOpenAI
        return try await remoteLLM.run { [away] server, note in
            let done = try await ask(server, away, ProcessingOptions.externalServerModelID)
            return .init(text: done.text, qualityStatus: done.qualityStatus, qualityNotes: done.qualityNotes + [note])
        }
    }

    /// 외부 LLM 서버 설정을 작업 옵션에서 만듭니다. 설정이 불완전하면 nil이라 엔진이 명확히 오류를 냅니다.
    private func externalServerConfiguration(_ options: ProcessingOptions) -> ExternalLLMClient.Configuration? {
        guard options.usesExternalServer else { return nil }
        return ExternalLLMClient.Configuration(
            endpoint: options.externalServerEndpoint ?? "",
            model: options.externalServerModel ?? "",
            apiKey: options.externalServerAPIKey
        )
    }

    private func publish(_ snapshot: JobSnapshot) {
        onSnapshot(snapshot)
    }
}

/// 분산 워커에 미리 맡긴 번역입니다.
private struct SentTranslations {
    struct Key: Hashable {
        let index: Int, language: String
        init(_ index: Int, _ language: String) { self.index = index; self.language = language }
    }

    var tasks: [Key: Task<FoundationTranslationEngine.TranslationOutput, Error>] = [:]
    private var begun: Set<Key> = []

    /// 이번 작업에서 아직 맡긴 적이 없으면 true입니다.
    mutating func begin(_ index: Int, _ language: String) -> Bool { begun.insert(.init(index, language)).inserted }
}

/// STT와 번역 태스크가 공유하는 스냅샷·전사·번역 상태를 직렬화해 데이터 경합 없이 갱신합니다.
/// 같은 퍼센트를 되풀이해 알리지 않습니다.
private final class SpeakerProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var percent = -1

    func advance(to value: Int) -> Int? {
        lock.withLock {
            guard value > percent else { return nil }
            percent = value
            return value
        }
    }
}

private actor PipelineCoordinator {
    private var snapshot: JobSnapshot
    private var transcripts: [Int: TranscriptSegment]
    private var translations: [String: [UUID: TranslationSegment]]
    private var completedTranslations: Int
    private var detectedLanguage: String?
    private var sttFinished = false
    /// 이번에 할 구간 수입니다. 앞부분만 하면 `total`보다 작습니다.
    private var goal: Int
    private let total: Int
    private let targetCount: Int
    private let translationModelID: String
    private let store: JobStore
    private let sidecar: MediaSidecarStore
    private let publish: @Sendable (JobSnapshot) -> Void

    init(
        snapshot: JobSnapshot,
        transcripts: [Int: TranscriptSegment],
        translations: [String: [UUID: TranslationSegment]],
        completedTranslations: Int,
        detectedLanguage: String?,
        total: Int,
        targetCount: Int,
        translationModelID: String,
        store: JobStore,
        sidecar: MediaSidecarStore,
        publish: @escaping @Sendable (JobSnapshot) -> Void,
        goal: Int
    ) {
        self.goal = goal
        self.snapshot = snapshot
        self.transcripts = transcripts
        self.translations = translations
        self.completedTranslations = completedTranslations
        self.detectedLanguage = detectedLanguage
        self.total = total
        self.targetCount = targetCount
        self.translationModelID = translationModelID
        self.store = store
        self.sidecar = sidecar
        self.publish = publish
    }

    // MARK: 읽기
    func currentSnapshot() -> JobSnapshot { snapshot }
    func currentTranscripts() -> [Int: TranscriptSegment] { transcripts }
    func currentTranslations() -> [String: [UUID: TranslationSegment]] { translations }
    func currentCompletedTranslations() -> Int { completedTranslations }
    func currentDetectedLanguage() -> String? { detectedLanguage }
    func transcript(at index: Int) -> TranscriptSegment? { transcripts[index] }
    func existingTranslation(language: String, transcriptID: UUID) -> TranslationSegment? {
        translations[language]?[transcriptID]
    }
    func sttGoalProgress() -> Double { PartialWork.share(snapshot.sttProgress, total: total, goal: goal) }
    func currentGoal() -> Int { goal }
    func setGoal(_ value: Int) { goal = value }
    func isSTTFinished() -> Bool { sttFinished }

    func translationContextBefore(index: Int) -> [String] {
        transcripts.values
            .filter { $0.chunkIndex < index && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.chunkIndex < $1.chunkIndex }
            .suffix(2)
            .map(\.text)
    }

    func translationContextAfter(index: Int) -> [String] {
        transcripts.values
            .filter { $0.chunkIndex > index && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.chunkIndex < $1.chunkIndex }
            .prefix(1)
            .map(\.text)
    }

    func brief(for segment: TranscriptSegment, language: String, options: ProcessingOptions, timeline: SpeakerTimeline?) -> TranslationBrief {
        MediaPipeline.brief(for: segment, among: transcripts, language: language, options: options, timeline: timeline)
    }

    func previousTranslations(before index: Int, language: String) -> [String] {
        guard let byTranscriptID = translations[language] else { return [] }
        return transcripts.values
            .filter { $0.chunkIndex < index }
            .sorted { $0.chunkIndex < $1.chunkIndex }
            .compactMap { segment -> String? in
                guard let text = byTranscriptID[segment.id]?.text.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { return nil }
                return text
            }
            .suffix(2)
    }

    // MARK: STT 갱신
    func setDetectedLanguage(_ language: String?) { detectedLanguage = language }

    func markStatus(_ status: JobStatus, index: Int, message: String) throws {
        snapshot.status = status
        snapshot.currentChunk = index
        snapshot.totalChunks = total
        snapshot.message = message
        snapshot.progress = combinedProgress()
        snapshot.updatedAt = .now
        try store.save(snapshot: snapshot)
        publish(snapshot)
    }

    func commitTranscript(_ transcript: TranscriptSegment) throws {
        transcripts[transcript.chunkIndex] = transcript
        let completed = TranscriptCoverage.completedChunkCount(transcripts: transcripts.values, totalChunks: total)
        snapshot.sttProgress = stageProgress(completed: completed, total: total)
        snapshot.lastTranscriptText = transcript.text
        snapshot.liveTranscriptText = nil
        snapshot.status = .transcribing
        snapshot.currentChunk = transcript.chunkIndex + 1
        snapshot.message = "STT \(transcript.chunkIndex + 1)/\(total) 저장 완료"
        snapshot.progress = combinedProgress()
        snapshot.updatedAt = .now
        try store.saveTranscript(transcript, snapshot: snapshot)
        try sidecar.saveTranscripts(Array(transcripts.values))
        publish(snapshot)
    }

    func markRetryKeptExisting(index: Int) throws {
        snapshot.liveTranscriptText = nil
        snapshot.status = .transcribing
        snapshot.currentChunk = index + 1
        snapshot.message = "STT \(index + 1)/\(total) 기존 결과 유지"
        snapshot.updatedAt = .now
        try store.save(snapshot: snapshot)
        publish(snapshot)
    }

    func markSTTFinished() { sttFinished = true }

    // MARK: 번역 갱신
    func markTranslating(index: Int, language: String, message: String) throws {
        snapshot.liveTranslationText = nil
        snapshot.status = .translating
        snapshot.totalChunks = total
        snapshot.message = message
        snapshot.progress = combinedProgress()
        snapshot.updatedAt = .now
        try store.save(snapshot: snapshot)
        publish(snapshot)
    }

    func commitTranslation(_ translation: TranslationSegment, index: Int, language: String) throws {
        let isNewTranslation = translations[language]?[translation.transcriptID] == nil
        translations[language, default: [:]][translation.transcriptID] = translation
        if isNewTranslation { completedTranslations += 1 }
        snapshot.translationProgress = targetCount == 0
            ? 1
            : stageProgress(completed: completedTranslations, total: total * targetCount)
        snapshot.lastTranslationText = translation.text
        snapshot.liveTranslationText = nil
        snapshot.status = .translating
        snapshot.message = "\(language.uppercased()) 번역 \(index + 1)/\(total) 저장 완료"
        snapshot.progress = combinedProgress()
        snapshot.updatedAt = .now
        try store.saveTranslation(translation, snapshot: snapshot)
        try sidecar.saveTranslations(
            Array(translations[language, default: [:]].values),
            language: language,
            modelID: translationModelID,
            transcripts: Array(transcripts.values)
        )
        publish(snapshot)
    }

    func markRetryKeptExisting(index: Int, language: String) throws {
        snapshot.liveTranslationText = nil
        snapshot.status = .translating
        snapshot.message = "\(language.uppercased()) 번역 \(index + 1)/\(total) 기존 결과 유지"
        snapshot.updatedAt = .now
        try store.save(snapshot: snapshot)
        publish(snapshot)
    }

    // MARK: 보조 계산
    private func stageProgress(completed: Int, total: Int) -> Double {
        guard total > 0 else { return 1 }
        return min(1, max(0, Double(completed) / Double(total)))
    }

    private func combinedProgress() -> Double {
        (sttGoalProgress() + PartialWork.share(snapshot.translationProgress, total: total, goal: goal)) / 2
    }
}

private enum DubbedVideoExporter {
    static func export(
        sourceAsset: AVAsset,
        clips: [(url: URL, place: DubbingPlan.Placement)],
        outputURL: URL,
        length: TimeInterval,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        // 다 만든 뒤에 바꿔 놓아, 중지하거나 실패해도 전에 만든 영상이 남습니다.
        let partial = outputURL.deletingPathExtension().appendingPathExtension("partial.mp4")
        try? FileManager.default.removeItem(at: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        let composition = AVMutableComposition()
        let duration = min(try await sourceAsset.load(.duration), CMTime(seconds: length, preferredTimescale: 48_000))

        if let sourceVideo = try await sourceAsset.loadTracks(withMediaType: .video).first,
           let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: sourceVideo, at: .zero)
            videoTrack.preferredTransform = try await sourceVideo.load(.preferredTransform)
        }

        var originalAudioTrack: AVMutableCompositionTrack?
        if let sourceAudio = try await sourceAsset.loadTracks(withMediaType: .audio).first,
           let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: sourceAudio, at: .zero)
            originalAudioTrack = track
        }

        guard let voiceTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw VideoLingoError.mediaHasNoAudio
        }
        for (url, place) in clips {
            let speech = AVURLAsset(url: url)
            guard let track = try await speech.loadTracks(withMediaType: .audio).first else { continue }
            let length = CMTime(seconds: place.duration * place.speed, preferredTimescale: 48_000)
            let start = CMTime(seconds: place.start, preferredTimescale: 48_000)
            try voiceTrack.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: track, at: start)
            if place.speed > 1 {
                voiceTrack.scaleTimeRange(CMTimeRange(start: start, duration: length),
                                          toDuration: CMTime(seconds: place.duration, preferredTimescale: 48_000))
            }
        }

        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw VideoLingoError.mediaHasNoAudio
        }
        if let originalAudioTrack {
            let original = AVMutableAudioMixInputParameters(track: originalAudioTrack)
            // 원래 소리는 번역 음성이 나오는 동안만 줄여 음악과 현장음을 살립니다.
            original.setVolume(1, at: .zero)
            let fade = 0.12
            var quiet: [(start: Double, end: Double)] = []
            for (_, place) in clips {
                if let last = quiet.last, place.start - last.end < 0.8 { quiet[quiet.count - 1].end = place.end }
                else { quiet.append((place.start, place.end)) }
            }
            for range in quiet {
                let down = CMTimeRange(start: CMTime(seconds: max(0, range.start - fade), preferredTimescale: 48_000),
                                       end: CMTime(seconds: max(0.001, range.start), preferredTimescale: 48_000))
                let up = CMTimeRange(start: CMTime(seconds: range.end, preferredTimescale: 48_000),
                                     duration: CMTime(seconds: fade * 2, preferredTimescale: 48_000))
                original.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0.12, timeRange: down)
                original.setVolumeRamp(fromStartVolume: 0.12, toEndVolume: 1, timeRange: up)
            }
            let voice = AVMutableAudioMixInputParameters(track: voiceTrack)
            voice.setVolume(1, at: .zero)
            let mix = AVMutableAudioMix()
            mix.inputParameters = [original, voice]
            exporter.audioMix = mix
        }
        // 빠르게 읽어도 목소리 높이는 그대로 둡니다.
        exporter.audioTimePitchAlgorithm = .spectral
        nonisolated(unsafe) let watched = exporter
        let watching = Task {
            for await state in watched.states(updateInterval: 1) {
                if case .exporting(let done) = state { progress(done.fractionCompleted) }
            }
        }
        defer { watching.cancel() }
        try await exporter.export(to: partial, as: .mp4)
        try Task.checkCancellation()
        try? FileManager.default.removeItem(at: outputURL)
        try FileManager.default.moveItem(at: partial, to: outputURL)
    }
}
