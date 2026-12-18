import Foundation
import VideoLingoCore

enum DirectorMode: String, CaseIterable, Identifiable {
    case dialogue
    case music

    var id: String { rawValue }
    var title: String {
        switch self {
        case .dialogue: "대화 연출"
        case .music: "음악 몽타주"
        }
    }
}

// MARK: - 편집 문법 감독 (멀티캠 자동 연출)

extension VideoEditorModel {

    /// 발화 분석 → 화면 크기 분석 → (LLM 연출 지시) → 최적 샷 계산 → 멀티캠 컷 기록 순서로 실행합니다.
    /// 결과는 멀티캠 컷으로만 기록되며, "V1 타임라인 반영"을 눌러야 타임라인이 바뀝니다.
    func runEditGrammarDirector(appModel: AppModel) {
        if directorMode == .music {
            runMusicGridDirector()
            return
        }
        guard let session = project.multicamSession, session.angles.count >= 2 else {
            multicamStatusMessage = "편집 감독을 쓰려면 카메라 앵글이 2개 이상 필요합니다."
            return
        }
        guard !isRunningDirector, !isSyncingMulticam else { return }
        directorTask?.cancel()
        isRunningDirector = true
        directorSummary = ""
        directorCriticNotes = []
        let usesCritic = directorUsesCritic
        let brief = directorBrief.trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = directorPreset
        let preference = aiEditPreference
        let language = preferredSubtitleLanguage.isEmpty ? "ko" : preferredSubtitleLanguage
        let translationModel = preferredTranslationModel
        let sessionID = session.id
        let detectsReactions = directorDetectsReactions
        let status: @MainActor @Sendable (String) -> Void = { [weak self] in self?.multicamStatusMessage = $0 }

        directorTask = Task { [weak self] in
            var angles = session.angles
            do {
                if angles.contains(where: { $0.energyEnvelope.isEmpty }) {
                    self?.multicamStatusMessage = "편집 감독: 카메라별 발화 분석 중…"
                    angles = try await MulticamSyncService.syncAndAnalyze(angles: angles).angles
                }
                if angles.contains(where: { $0.framing == nil }) {
                    self?.multicamStatusMessage = "편집 감독: 카메라 화면 크기 분석 중…"
                    let framings = await MulticamFramingAnalyzer.analyze(angles)
                    for i in angles.indices where angles[i].framing == nil && framings.indices.contains(i) {
                        angles[i].framing = framings[i]
                    }
                }
                if detectsReactions, angles.contains(where: { $0.motionEnvelope == nil }) {
                    self?.multicamStatusMessage = "편집 감독: 듣는 사람 반응(얼굴 움직임) 분석 중…"
                    let motion = await MulticamReactionAnalyzer.analyze(angles) { progress in
                        Task { @MainActor in status("편집 감독: 반응 분석 \(Int(progress * 100))%") }
                    }
                    for i in angles.indices where motion.indices.contains(i) { angles[i].motionEnvelope = motion[i] }
                }
                try Task.checkCancellation()

                var planAngles = angles
                if !detectsReactions {
                    for i in planAngles.indices { planAngles[i].motionEnvelope = nil }
                }

                let snapshot = angles
                var lines = await Task.detached(priority: .utility) {
                    Self.directorLines(for: snapshot, language: language, translationModel: translationModel)
                }.value
                let duration = MulticamSession(angles: angles).totalDuration
                var style = (preset ?? .interview).style
                var rationale = preset.map { "\($0.title) 프리셋" } ?? ""
                var engine = preset == nil ? "기본 규칙" : "프리셋"

                if preset == nil {
                    self?.multicamStatusMessage = "편집 감독: LLM이 연출 방향을 정하는 중…"
                    if let llm = try? await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel) {
                        let prompt = EditGrammarPrompt.build(brief: brief, angles: angles, lines: lines, duration: duration)
                        let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 2)
                        do {
                            let user = try await llm.fittedPrompt(system: prompt.system, user: prompt.user)
                            let raw = try await client.complete(instructions: prompt.system, prompt: user, maximumTokens: min(1200, llm.maxOutputTokens))
                            let direction = try EditGrammarPrompt.parse(raw, lineCount: min(lines.count, 160), fallback: style)
                            style = direction.style
                            for (index, strength) in direction.emphasis { lines[index].emphasis = strength }
                            rationale = direction.summary
                            engine = llm.displayLabel
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            rationale = "LLM 응답을 읽지 못해 인터뷰 규칙으로 편집했습니다."
                        }
                    } else {
                        rationale = "연결된 LLM이 없어 인터뷰 규칙으로 편집했습니다."
                    }
                }
                try Task.checkCancellation()

                var shots = EditGrammarDirector.plan(angles: planAngles, lines: lines, style: style, duration: duration)
                var criticNotes: [String] = []
                if usesCritic {
                    var criticLLM: ResolvedAIEditLLM?
                    if preset == nil {
                        criticLLM = try? await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel)
                    }
                    let reviewed = try await Self.criticLoop(
                        shots: shots, angles: planAngles, lines: lines, style: style, duration: duration, brief: brief, llm: criticLLM
                    ) { message in status(message) }
                    shots = reviewed.shots
                    criticNotes = reviewed.notes
                }
                guard let self, self.project.multicamSession?.id == sessionID else { return }
                self.directorCriticNotes = criticNotes
                let cuts = EditGrammarDirector.cuts(from: shots)
                self.mutateProject(rebuildComposition: false) { proj in
                    proj.multicamSession?.angles = angles
                    proj.multicamSession?.isAudioSynced = true
                    proj.multicamSession?.cuts = cuts
                }
                self.directorShots = shots
                let stats = EditGrammarDirector.summary(of: shots)
                self.directorSummary = rationale.isEmpty ? stats : "\(rationale)\n\(stats)"
                let source = lines.isEmpty ? "발화 구간" : "대사 \(lines.count)줄"
                self.multicamStatusMessage = "편집 감독 완료 (\(engine), \(source) 기준): \(stats)"
                self.isRunningDirector = false
            } catch {
                guard let self else { return }
                self.isRunningDirector = false
                self.multicamStatusMessage = error is CancellationError
                    ? "편집 감독을 취소했습니다."
                    : "편집 감독 실패: \(error.localizedDescription)"
            }
        }
    }

    /// 편집자·비평가 루프: 규칙 비평가(있으면 LLM 비평가도)가 지적하면 스타일을 고쳐 최대 두 번 다시 자르고,
    /// 규칙 점수가 가장 높은 결과를 고릅니다.
    static func criticLoop(
        shots first: [EditGrammarShot],
        angles: [MulticamAngle],
        lines: [EditGrammarLine],
        style: EditGrammarStyle,
        duration: TimeInterval,
        brief: String,
        llm: ResolvedAIEditLLM?,
        report: @MainActor (String) -> Void
    ) async throws -> (shots: [EditGrammarShot], notes: [String]) {
        var best = (shots: first, critique: EditGrammarCritic.review(shots: first, angles: angles, style: style))
        var current = best
        var currentStyle = style
        var notes: [String] = []
        let initialScore = best.critique.score
        for round in 1...2 {
            try Task.checkCancellation()
            await report("비평가 검토 \(round)차: 규칙 점수 \(Int(current.critique.score))점")
            var nextStyle = current.critique.revisedStyle
            var roundNotes = current.critique.notes
            var accepted = !current.critique.hasIssues
            if let llm {
                let prompt = EditGrammarCritic.llmPrompt(brief: brief, style: currentStyle, shots: current.shots, angles: angles, critique: current.critique)
                let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 1)
                if let user = try? await llm.fittedPrompt(system: prompt.system, user: prompt.user),
                   let raw = try? await client.complete(instructions: prompt.system, prompt: user, maximumTokens: min(900, llm.maxOutputTokens)),
                   let verdict = try? EditGrammarCritic.parseLLM(raw, base: nextStyle) {
                    nextStyle = verdict.style
                    roundNotes = verdict.notes.isEmpty ? roundNotes : verdict.notes
                    accepted = verdict.accept && !current.critique.hasIssues
                }
            }
            if accepted { break }
            notes += roundNotes.map { "\(round)차 · \($0)" }
            currentStyle = nextStyle
            let revised = EditGrammarDirector.plan(angles: angles, lines: lines, style: currentStyle, duration: duration)
            current = (revised, EditGrammarCritic.review(shots: revised, angles: angles, style: currentStyle))
            if current.critique.score > best.critique.score { best = current }
        }
        if best.critique.score > initialScore {
            notes.append("규칙 점수 \(Int(initialScore)) → \(Int(best.critique.score))점으로 고친 결과를 썼습니다.")
        } else if !notes.isEmpty {
            notes.append("고쳐 본 결과가 더 낫지 않아 첫 결과(\(Int(initialScore))점)를 썼습니다.")
        } else {
            notes.append("비평가가 고칠 점을 찾지 못했습니다 (\(Int(initialScore))점).")
        }
        return (best.shots, notes)
    }

    /// 음악 몽타주: 오디오 기준 카메라의 박자를 찾아 마디마다 컷하고, 음악이 커질수록 2분할·4분할로 늘립니다.
    func runMusicGridDirector() {
        guard let session = project.multicamSession, session.angles.count >= 2 else {
            multicamStatusMessage = "음악 몽타주를 쓰려면 카메라 앵글이 2개 이상 필요합니다."
            return
        }
        guard !isRunningDirector, !isSyncingMulticam else { return }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            multicamStatusMessage = "음악 몽타주에는 FFmpeg가 필요합니다 (`brew install ffmpeg`)."
            return
        }
        directorTask?.cancel()
        isRunningDirector = true
        directorSummary = ""
        directorCriticNotes = []
        let sessionID = session.id
        directorTask = Task { [weak self] in
            var angles = session.angles
            do {
                if !session.isAudioSynced || angles.contains(where: { $0.energyEnvelope.isEmpty }) {
                    self?.multicamStatusMessage = "음악 몽타주: 카메라 동기화 중…"
                    angles = try await MulticamSyncService.syncAndAnalyze(angles: angles).angles
                }
                let master = angles.firstIndex(where: \.isAudioMaster) ?? 0
                self?.multicamStatusMessage = "음악 몽타주: 박자 찾는 중…"
                let hz = 50
                let envelope = try await MulticamSyncService.extractRMSEnvelope(
                    ffmpeg: ffmpeg, url: angles[master].sourceURL, maxSeconds: min(3600, angles[master].duration), envelopeHz: hz
                )
                try Task.checkCancellation()
                // 기준 카메라 시각을 멀티캠 시각으로 옮깁니다.
                let offset = angles[master].audioOffsetSeconds
                let beat = MusicBeatAnalyzer.beats(envelope: envelope, hz: Double(hz))
                guard beat.times.count >= 8 else {
                    throw VideoLingoError.modelUnavailable("박자를 찾지 못했습니다. 음악이 뚜렷한 영상에서 써 주세요.")
                }
                let lead = Array(repeating: Float(0), count: max(0, Int(offset * Double(hz))))
                let duration = MulticamSession(angles: angles).totalDuration
                let shots = MusicGridDirector.plan(
                    angles: angles, beats: beat.times.map { $0 + offset }, energy: lead + envelope, hz: Double(hz), duration: duration
                )
                guard let self, self.project.multicamSession?.id == sessionID else { return }
                self.mutateProject(rebuildComposition: false) { proj in
                    proj.multicamSession?.angles = angles
                    proj.multicamSession?.isAudioSynced = true
                    proj.multicamSession?.cuts = EditGrammarDirector.cuts(from: shots)
                }
                self.directorShots = shots
                let stats = EditGrammarDirector.summary(of: shots)
                self.directorSummary = "템포 \(Int(beat.bpm.rounded())) BPM · 마디마다 컷\n\(stats)"
                self.multicamStatusMessage = "음악 몽타주 완료 (\(Int(beat.bpm.rounded())) BPM): \(stats)"
                self.isRunningDirector = false
            } catch {
                guard let self else { return }
                self.isRunningDirector = false
                self.multicamStatusMessage = error is CancellationError
                    ? "음악 몽타주를 취소했습니다."
                    : "음악 몽타주 실패: \(error.localizedDescription)"
            }
        }
    }

    /// 2분할 구간의 자막을 말하는 사람 쪽 또는 언어별 좌우로 옮깁니다.
    func placeSubtitlesForMultiView(_ mode: MultiViewSubtitlePlacement.Mode) {
        let result = MultiViewSubtitlePlacement.apply(mode, to: project)
        guard result.changed > 0 else {
            let hasSplit = project.overlayClips.contains { $0.layout == .splitLeftRight }
            statusMessage = hasSplit ? "바꿀 자막이 없습니다." : "타임라인에 좌우 2분할 구간이 없습니다. 먼저 멀티캠 컷을 반영하세요."
            multicamStatusMessage = statusMessage
            return
        }
        mutateProject(rebuildComposition: false) { proj in
            proj.subtitleTracks = result.project.subtitleTracks
        }
        statusMessage = "자막 \(result.changed)개를 '\(mode.title)'으로 배치했습니다 (⌘Z로 복구 가능)."
        multicamStatusMessage = statusMessage
    }

    func cancelEditGrammarDirector() {
        directorTask?.cancel()
    }

    /// 오디오 기준 카메라(없으면 자막이 있는 첫 카메라)의 자막을 멀티캠 시각으로 옮깁니다.
    nonisolated static func directorLines(for angles: [MulticamAngle], language: String, translationModel: String) -> [EditGrammarLine] {
        let order = angles.indices.sorted { (angles[$0].isAudioMaster ? 0 : 1, $0) < (angles[$1].isAudioMaster ? 0 : 1, $1) }
        for index in order {
            let angle = angles[index]
            let found = discoverSourceSubtitleCues(for: angle.sourceURL, preferredLanguage: language, preferredTranslationModel: translationModel)
            let cues = found.original.isEmpty ? found.translated : found.original
            guard !cues.isEmpty else { continue }
            return cues.sorted { $0.startTime < $1.startTime }.map {
                EditGrammarLine(start: $0.startTime + angle.audioOffsetSeconds, end: $0.endTime + angle.audioOffsetSeconds, text: $0.text)
            }
        }
        return []
    }
}
