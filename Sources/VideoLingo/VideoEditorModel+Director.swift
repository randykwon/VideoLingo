import Foundation
import VideoLingoCore

// MARK: - 편집 문법 감독 (멀티캠 자동 연출)

extension VideoEditorModel {

    /// 발화 분석 → 화면 크기 분석 → (LLM 연출 지시) → 최적 샷 계산 → 멀티캠 컷 기록 순서로 실행합니다.
    /// 결과는 멀티캠 컷으로만 기록되며, "V1 타임라인 반영"을 눌러야 타임라인이 바뀝니다.
    func runEditGrammarDirector(appModel: AppModel) {
        guard let session = project.multicamSession, session.angles.count >= 2 else {
            multicamStatusMessage = "편집 감독을 쓰려면 카메라 앵글이 2개 이상 필요합니다."
            return
        }
        guard !isRunningDirector, !isSyncingMulticam else { return }
        directorTask?.cancel()
        isRunningDirector = true
        directorSummary = ""
        let brief = directorBrief.trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = directorPreset
        let preference = aiEditPreference
        let language = preferredSubtitleLanguage.isEmpty ? "ko" : preferredSubtitleLanguage
        let translationModel = preferredTranslationModel
        let sessionID = session.id
        let detectsReactions = directorDetectsReactions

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
                        Task { @MainActor [weak self] in
                            self?.multicamStatusMessage = "편집 감독: 반응 분석 \(Int(progress * 100))%"
                        }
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

                let shots = EditGrammarDirector.plan(angles: planAngles, lines: lines, style: style, duration: duration)
                guard let self, self.project.multicamSession?.id == sessionID else { return }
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
