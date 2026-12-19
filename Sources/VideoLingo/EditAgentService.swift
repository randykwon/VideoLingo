import AVFoundation
import Foundation
import VideoLingoCore

/// 대신 해주는 말로 편집 에이전트의 LLM Tool-Calling 계획 생성 및 일괄 실행 서비스입니다.
@MainActor
enum EditAgentService {

    /// 현재 프로젝트 상태와 최근 대화 이력을 함께 LLM에 전달해 구조화된 편집 도구 호출 목록을 생성합니다.
    static func planWithLLM(
        userRequest: String,
        editor: VideoEditorModel,
        appModel: AppModel,
        recentHistory: [(user: Bool, text: String)]
    ) async throws -> EditAgentResponse {
        let llm = try await AIEditPlannerService.resolveLLM(
            preference: editor.aiEditPreference,
            appModel: appModel
        )
        try Task.checkCancellation()

        let system = EditAgentPromptBuilder.systemPrompt
        let rawUserPrompt = EditAgentPromptBuilder.buildUserPrompt(
            userRequest: userRequest,
            project: editor.project,
            currentTime: editor.currentTime,
            selectedClipIDs: editor.selectedClipIDs,
            recentHistory: recentHistory
        )
        let fitted = try await llm.fittedPrompt(system: system, user: rawUserPrompt)
        try Task.checkCancellation()

        let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 2)
        let raw = try await client.complete(
            instructions: system,
            prompt: fitted,
            maximumTokens: min(1024, llm.maxOutputTokens)
        )
        try Task.checkCancellation()

        if let parsed = EditAgentPromptBuilder.parseLLMResponse(
            raw,
            engineLabel: llm.displayLabel,
            duration: editor.project.totalDuration,
            playhead: editor.currentTime
        ) {
            return parsed
        }

        // JSON 파싱에 실패하면 일반 텍스트 응답으로 안전 폴백
        let fallbackReply = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return EditAgentResponse(
            reply: fallbackReply.isEmpty ? "요청을 처리하지 못했습니다. 조금 더 구체적으로 말씀해 주세요." : fallbackReply,
            actions: [],
            source: .llmAgent(llm.displayLabel)
        )
    }

    /// 활성화된 에이전트 작업 목록을 실행합니다.
    /// 프로젝트 상태를 바꾸는 동기 작업들은 하나의 Undo 스냅샷으로 묶어 1클릭 전체 되돌리기를 보장합니다.
    static func execute(
        actions: [EditAgentAction],
        on editor: VideoEditorModel,
        appModel: AppModel
    ) async -> [EditAgentExecutionStep] {
        let enabled = actions.filter(\.isEnabled)
        guard !enabled.isEmpty else { return [] }

        var steps: [EditAgentExecutionStep] = []
        var draft = editor.project
        var didMutateDraft = false
        var needsRebuild = false
        var selectedClipIDToSet: UUID?
        var selectedTrackAndCueToSet: (UUID, UUID?)?

        // 비동기/후행 실행할 작업 큐
        var postActions: [EditAgentAction] = []

        func targetClipIndex(in proj: VideoEditProject) -> Int? {
            if let sel = editor.selectedClipID, let idx = proj.clips.firstIndex(where: { $0.id == sel }) {
                return idx
            }
            if let located = EditTimelineEngine.locate(timelineTime: editor.currentTime, in: proj.clips) {
                return proj.clips.firstIndex(where: { $0.id == located.placement.clip.id })
            }
            return proj.clips.isEmpty ? nil : 0
        }

        for action in enabled {
            switch action.kind {
            case .setAspectRatio(let preset):
                draft.aspectPreset = preset
                didMutateDraft = true
                needsRebuild = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .clearDynamicReframe:
                draft.dynamicReframe = nil
                didMutateDraft = true
                needsRebuild = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .applyDesignTemplate(let template):
                template.apply(to: &draft)
                didMutateDraft = true
                needsRebuild = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .applyLUTPreset(let preset):
                draft.colorEffect.isEnabled = true
                var adv = draft.colorEffect.advanced ?? AdvancedColorGradingConfig()
                adv.lutPreset = preset
                adv.customCubeLUTPath = nil
                draft.colorEffect.advanced = adv.isIdentity ? nil : adv
                didMutateDraft = true
                needsRebuild = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .adjustColor(let b, let c, let s, let w, let reset):
                if reset {
                    draft.colorEffect = VideoEditColorEffect()
                } else {
                    draft.colorEffect.isEnabled = true
                    if let b { draft.colorEffect.brightness = min(0.3, max(-0.3, draft.colorEffect.brightness + b)) }
                    if let c { draft.colorEffect.contrast = min(1.8, max(0.5, draft.colorEffect.contrast + c)) }
                    if let s { draft.colorEffect.saturation = min(2.0, max(0.0, draft.colorEffect.saturation + s)) }
                    if let w { draft.colorEffect.warmth = min(1.0, max(-1.0, draft.colorEffect.warmth + w)) }
                }
                didMutateDraft = true
                needsRebuild = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .configureVoiceEnhancement(let nr, let vr, let dr, let strength, let reset):
                if reset {
                    draft.exportOptions.voiceEnhancement = VoiceEnhancementConfig()
                } else {
                    if let nr { draft.exportOptions.voiceEnhancement.enableNoiseReduction = nr }
                    if let vr { draft.exportOptions.voiceEnhancement.enableVoiceRestoration = vr }
                    if let dr { draft.exportOptions.voiceEnhancement.enableDereverb = dr }
                    if let strength {
                        draft.exportOptions.voiceEnhancement.strength = min(1.0, max(0.2, strength))
                    }
                }
                didMutateDraft = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .applyTransitionToAllClips(let type, let duration):
                guard draft.clips.count >= 2 else {
                    steps.append(EditAgentExecutionStep(
                        summary: action.summary,
                        succeeded: false,
                        detail: "전환 효과를 적용하려면 클립이 2개 이상 필요합니다."
                    ))
                    continue
                }
                for idx in 1..<draft.clips.count {
                    draft.clips[idx].transitionIn = VideoClipTransition(type: type, duration: duration)
                }
                didMutateDraft = true
                needsRebuild = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .toggleReverseSelectedClip(let enable):
                guard let idx = targetClipIndex(in: draft) else {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: "대상 클립이 없습니다."))
                    continue
                }
                draft.clips[idx].isReversed = enable ?? !draft.clips[idx].isReversed
                didMutateDraft = true
                needsRebuild = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .setStabilizationSelectedClip(let isEnabled, let strength):
                guard let idx = targetClipIndex(in: draft) else {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: "대상 클립이 없습니다."))
                    continue
                }
                draft.clips[idx].stabilization = VideoStabilizationConfig(isEnabled: isEnabled, strength: strength)
                didMutateDraft = true
                needsRebuild = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .applySpeedCurvePreset(let preset):
                guard let idx = targetClipIndex(in: draft) else {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: "대상 클립이 없습니다."))
                    continue
                }
                draft.clips[idx].speedCurve = (preset == .none) ? nil : SpeedCurveConfig(preset: preset)
                didMutateDraft = true
                needsRebuild = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .setExportPreset(let res, let fps):
                if let res {
                    draft.resolutionPreset = res
                    needsRebuild = true
                }
                if let fps {
                    draft.exportOptions.frameRate = fps
                }
                didMutateDraft = true
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))

            case .splitAt(let time):
                let result = EditTimelineEngine.splitClip(in: draft, at: time)
                if let rightID = result.rightClipID {
                    draft = result.project
                    selectedClipIDToSet = rightID
                    didMutateDraft = true
                    needsRebuild = true
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
                } else {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: "클립 경계에서 0.2초 이상 떨어진 위치가 필요합니다."))
                }

            case .addSubtitleAtPlayhead(let text):
                guard draft.totalDuration - editor.currentTime >= EditTimelineEngine.minimumCueDuration else {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: "영상 끝보다 앞에 플레이헤드를 놓아 주세요."))
                    continue
                }
                let track = editor.selectedTrack ?? draft.subtitleTracks.first ?? EditableSubtitleTrack(name: "편집 도우미")
                if !draft.subtitleTracks.contains(where: { $0.id == track.id }) {
                    draft.subtitleTracks.append(track)
                }
                let res = EditTimelineEngine.addCue(in: draft, trackID: track.id, startTime: editor.currentTime, text: text)
                if let cueID = res.cueID {
                    draft = res.project
                    selectedTrackAndCueToSet = (track.id, cueID)
                    didMutateDraft = true
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
                } else {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: "자막 추가에 실패했습니다."))
                }

            case .cutRange(let start, let end):
                let plan = AIEditPlan(
                    summary: action.summary,
                    operations: [AIEditOperation(kind: .cutRange(start: start, end: end), reason: action.summary)],
                    engineLabel: "편집 에이전트"
                )
                if let issue = AIEditConform(plan, project: draft).issue {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: issue))
                } else {
                    let applied = AIEditPlanExecutor.apply(plan, to: draft, rippleSubtitles: true)
                    draft = applied.project
                    didMutateDraft = true
                    needsRebuild = true
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
                }

            case .keepRange(let start, let end):
                let plan = AIEditPlan(
                    summary: action.summary,
                    operations: [AIEditOperation(kind: .keepRanges([AITimeRange(start: start, end: end)]), reason: action.summary)],
                    engineLabel: "편집 에이전트"
                )
                if let issue = AIEditConform(plan, project: draft).issue {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: issue))
                } else {
                    let applied = AIEditPlanExecutor.apply(plan, to: draft, rippleSubtitles: true)
                    draft = applied.project
                    didMutateDraft = true
                    needsRebuild = true
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
                }

            case .setSpeedRange(let start, let end, let rate):
                let plan = AIEditPlan(
                    summary: action.summary,
                    operations: [AIEditOperation(kind: .setSpeed(start: start, end: end, rate: rate), reason: action.summary)],
                    engineLabel: "편집 에이전트"
                )
                if let issue = AIEditConform(plan, project: draft).issue {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: issue))
                } else {
                    let applied = AIEditPlanExecutor.apply(plan, to: draft, rippleSubtitles: true)
                    draft = applied.project
                    didMutateDraft = true
                    needsRebuild = true
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
                }

            case .runDynamicReframe, .insertSFX, .insertFreezeFrame, .removeSilences, .seek, .play, .pause, .undo:
                postActions.append(action)
            }
        }

        if didMutateDraft {
            editor.commitProject(draft, rebuildComposition: needsRebuild)
            if let clipID = selectedClipIDToSet {
                editor.selectedClipID = clipID
            }
            if let (trackID, cueID) = selectedTrackAndCueToSet {
                editor.selectedTrackID = trackID
                editor.selectedCueID = cueID
            }
        }

        // 비동기/제어 도구 실행
        for action in postActions {
            switch action.kind {
            case .play:
                editor.play()
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
            case .pause:
                editor.pause()
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
            case .seek(let t):
                editor.pause()
                editor.seek(to: t)
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
            case .undo:
                if editor.canUndo {
                    editor.undo()
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
                } else {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: "되돌릴 편집 이력이 없습니다."))
                }
            case .runDynamicReframe:
                editor.runDynamicReframeTracking()
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true, detail: "백그라운드 인물 추적 시작됨"))
            case .insertFreezeFrame(let duration):
                editor.insertFreezeFrameAtPlayhead(duration: duration)
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true))
            case .insertSFX(let sfxID, let title):
                if let item = OnlineStockMediaService.builtInSFXCatalog.first(where: { $0.id == sfxID }) {
                    do {
                        let url = try await OnlineStockMediaService.materializeSFX(item)
                        let track = AudioBGMTrack(
                            sourcePath: url.path,
                            displayName: "🔊 \(item.title)",
                            sourceDuration: item.duration,
                            timelineStart: editor.currentTime,
                            volume: 0.9,
                            isLooping: false,
                            fadeInDuration: 0.0,
                            fadeOutDuration: 0.05,
                            duckDuringSubtitles: false
                        )
                        editor.mutateProject(rebuildComposition: true) { proj in
                            proj = EditTimelineEngine.addAudio(track, to: nil, in: proj)
                        }
                        steps.append(EditAgentExecutionStep(summary: "효과음 '\(title)' 삽입 완료", succeeded: true))
                    } catch {
                        steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: error.localizedDescription))
                    }
                } else {
                    steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: false, detail: "효과음을 찾을 수 없습니다."))
                }
            case .removeSilences:
                editor.runAIEditRecipe(.removeSilences, appModel: appModel)
                steps.append(EditAgentExecutionStep(summary: action.summary, succeeded: true, detail: "무음 구간 분석 시작됨"))
            default:
                break
            }
        }

        return steps
    }
}

/// 챗봇의 완료 요약·안내를 한국어 음성(TTS)으로 읽어주는 선택적 스피커입니다.
@MainActor
final class EditAgentSpeechResponder {
    private let synthesizer = AVSpeechSynthesizer()

    func speak(_ text: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        stop()
        let utterance = AVSpeechUtterance(string: String(cleaned.prefix(160)))
        utterance.voice = AVSpeechSynthesisVoice(language: "ko-KR")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.04
        synthesizer.speak(utterance)
    }

    func stop() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}
