import CoreGraphics
import Foundation
import VideoLingoCore

/// 영상 샷 색인과 단계별 AI 편집(고르기 → 구성하기 → 다듬기).
extension VideoEditorModel {
    var footageIndex: FootageIndex? { project.footageIndex }
    var footageIndexIsCurrent: Bool { project.footageIndex?.covers(project) ?? false }

    /// 장면 이미지를 볼 모델입니다. 워커의 편집 모델은 글만 받으므로, 워커에 켜 둔 그림 읽기 모델을 쓰고 없으면 이 Mac의 모델이 봅니다.
    func resolveEditingVision(appModel: AppModel) async throws -> (llm: ResolvedAIEditLLM, onWorker: Bool) {
        var preference = aiEditPreference
        if preference.mode == .remoteWorker {
            if let server = await EditLLMPool.visionServer() { return (server, true) }
            preference.mode = .managedLocal
        }
        return (try await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel), false)
    }

    /// 비전 LLM을 쓸 클라이언트(편집 LLM이 없으면 nil). 직접 적은 비전 모델 이름은 워커에는 쓰지 않습니다.
    private func visionClient(appModel: AppModel) async -> (client: ExternalLLMClient, label: String)? {
        let found = try? await resolveEditingVision(appModel: appModel)
        return FootageIndexService.visionClient(for: found?.llm, modelOverride: found?.onWorker == true ? "" : aiVisionModel)
    }

    private func resolveVision(appModel: AppModel) async -> (client: ExternalLLMClient, label: String)? {
        guard aiUseVisionLLM else { return nil }
        return await visionClient(appModel: appModel)
    }

    func buildFootageIndex(appModel: AppModel, binIDs: Set<UUID>? = nil, localOnly: Bool = false, agentVision: Bool = false) {
        guard !isRunningAIEdit, binIDs != nil || !project.clips.isEmpty else { return }
        let run = UUID()
        sceneRun = run
        indexingBin = binIDs != nil
        sceneCardsInProgress = []
        isRunningAIEdit = true
        isBuildingFootageIndex = true
        aiEditErrorMessage = nil
        aiEditStatusMessage = "영상 색인 준비 중…"
        aiEditTask = Task(priority:.utility) { [weak self] in
            guard let self, self.sceneRun == run else { return }
            defer {
                if self.sceneRun == run {
                    self.isRunningAIEdit = false
                    self.isBuildingFootageIndex = false
                    self.aiEditStatusMessage = ""
                    self.sceneCardsInProgress = []
                    self.aiEditTask = nil
                }
            }
            do {
                let index = try await self.makeIndex(appModel:appModel, binIDs:binIDs, localOnly:localOnly, agentVision:agentVision)
                self.statusMessage = "영상 색인 완료 · 샷 \(index.cards.count)개 · \(index.visionLabel)"
            } catch is CancellationError {
            } catch {
                if self.sceneRun == run { self.aiEditErrorMessage = error.localizedDescription }
            }
        }
    }

    private func makeIndex(appModel: AppModel, binIDs: Set<UUID>? = nil, localOnly: Bool = false, agentVision: Bool = false) async throws -> FootageIndex {
        let snapshot = project, run = sceneRun
        let input: VideoEditProject
        if let binIDs {
            let clips = snapshot.mediaBin.filter { binIDs.contains($0.id) && !$0.isImage }.map {
                VideoClipSegment(sourcePath:$0.sourcePath, displayName:$0.displayName,sourceDuration:$0.duration)
            }
            input = VideoEditProject(clips:clips)
        } else { input = snapshot }
        let vision: (client: ExternalLLMClient, label: String)?
        if agentVision && !aiUseVisionLLM {
            throw VideoLingoError.modelUnavailable("채팅 모델 설정에서 ‘영상 분석 LLM 사용’을 켜 주세요.")
        }
        if agentVision && agentUsesVLMServer {
            let config = try await resolveVLMConfiguration(appModel: appModel)
            vision = (ExternalLLMClient(configuration: config, timeout: 240, maxAttempts: 1), config.model)
        } else {
            vision = localOnly ? nil : await resolveVision(appModel: appModel)
        }
        if agentVision && vision == nil {
            throw VideoLingoError.modelUnavailable("영상 분석 LLM 연결을 확인하세요. 장면 이미지를 읽을 수 있는 모델이 필요합니다.")
        }
        try Task.checkCancellation()
        var index = try await FootageIndexService.build(project:input,vision:vision,analyzeSounds:classifySceneSounds,
            partial: { [weak self] batch in
                guard let self, self.sceneRun == run else { return }
                self.sceneCardsInProgress.append(contentsOf:batch)
            }) { [weak self] message in
                guard self?.sceneRun == run else { return }
                self?.aiEditStatusMessage = message
            }
        try Task.checkCancellation()
        guard project.id == snapshot.id, sceneRun == run else { throw CancellationError() }
        if agentVision && !index.cards.contains(where: { $0.editCue != nil }) {
            let why = index.analysisWarnings?.first(where: { $0.contains("비전 LLM") }) ?? "이미지 입력과 모델 설정을 확인하세요."
            throw VideoLingoError.modelUnavailable("영상 분석 LLM 결과가 없어 기존 색인을 유지했습니다. " + why)
        }
        if let binIDs {
            guard project.mediaBin.filter({ binIDs.contains($0.id) }) == snapshot.mediaBin.filter({ binIDs.contains($0.id) }) else {
                throw VideoLingoError.modelUnavailable("미디어 빈 원본이 바뀌었습니다. 다시 분석하세요.")
            }
            binAnalysis = index
            let byPath = Dictionary(grouping: index.cards, by: \.sourcePath)
            for i in project.mediaBin.indices where binIDs.contains(project.mediaBin[i].id) {
                guard let cards = byPath[project.mediaBin[i].sourcePath] else { continue }
                project.mediaBin[i].screenSamples = cards.flatMap { $0.screenSamples ?? [] }
            }
            scheduleAutoSave()
        } else {
            guard Self.sameTiming(snapshot.clips,project.clips) else {
                throw VideoLingoError.modelUnavailable("분석 중 영상 구간이 변경되었습니다. 다시 분석하세요.")
            }
            if snapshot.subtitleTracks != project.subtitleTracks {
                index.cards = FootageIndexer.attachingDialogue(to:index.cards,project:project)
            }
            project.footageIndex = index
            scheduleAutoSave()
        }
        return index
    }

    /// 단계별 AI 편집: 색인(없으면 먼저 만듦) → 1단계 고르기(묶음별) → 2단계 구성 → 3단계 길이 다듬기 → 조립.
    func runStagedStoryEdit(appModel: AppModel) {
        guard !isRunningAIEdit, !project.clips.isEmpty else { return }
        indexingBin = false
        sceneCardsInProgress = []
        let brief = aiBrief.trimmingCharacters(in: .whitespacesAndNewlines)
        let target: TimeInterval? = storyTargetSeconds > 0 ? storyTargetSeconds : nil
        isRunningAIEdit = true
        aiEditErrorMessage = nil
        aiEditStatusMessage = "편집용 LLM 연결 중…"
        aiEditTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isRunningAIEdit = false
                self.isBuildingFootageIndex = false
                self.aiEditStatusMessage = ""
            }
            do {
                let llm = try await AIEditPlannerService.resolveLLM(preference: self.aiEditPreference, appModel: appModel)
                var index: FootageIndex
                let snapshot = self.project
                let current = await FootageIndexService.isCurrent(snapshot)
                try Task.checkCancellation()
                guard self.project == snapshot else { throw CancellationError() }
                if var existing = snapshot.footageIndex, current {
                    existing.cards = FootageIndexer.attachingDialogue(to: existing.cards, project: snapshot)
                    index = existing
                } else {
                    self.isBuildingFootageIndex = true
                    index = try await self.makeIndex(appModel: appModel)
                    self.isBuildingFootageIndex = false
                }
                let source = self.project
                let total = index.sourceDurations.values.reduce(0, +)
                let client = ExternalLLMClient(configuration: llm.configuration, timeout: 240, maxAttempts: 2)
                // 모델 입력 한도에 맞춰 카드 묶음 크기를 정합니다(잘라내지 않고 나눠 보냅니다).
                let budget = llm.contextSize.map { max(2500, min(14000, Int(Double($0 - llm.maxOutputTokens - 900) * 1.3))) } ?? 12000

                // 1단계: 고르기
                let chunks = FootageIndexer.chunks(index.cards.filter { $0.quality != "black" }, maxChars: budget)
                var picks: [StagedStoryEditor.Pick] = []
                var failedChunks = 0
                var lastChunkError: String?
                self.aiEditStatusMessage = "1/3 고르기 · 묶음 1/\(chunks.count) · \(llm.displayLabel)"
                let answers = try await EditLLMPool.shared.map(Array(chunks.enumerated()), client: client, continues: true, onProgress: { [weak self] done, count in
                    self?.aiEditStatusMessage = "1/3 고르기 · 묶음 \(min(done + 1, count))/\(count) · \(llm.displayLabel)"
                }) { part, client, remote in
                    let (i, chunk) = (part.offset, part.element)
                    let prompt = StagedStoryEditor.pickPrompt(cards: chunk, brief: brief, targetSeconds: target, totalSeconds: total,
                                                              part: i + 1, parts: chunks.count)
                    let user = try await llm.fittedPrompt(system: prompt.system, user: prompt.user)
                    let raw = try await client.complete(instructions: prompt.system, prompt: user,
                                                        maximumTokens: min(2000, llm.maxOutputTokens), schema: StagedStoryEditor.pickSchema)
                    let found = StagedStoryEditor.parsePicks(raw, valid: Set(chunk.map(\.id)))
                    if remote, found.isEmpty { throw EditLLMPool.BadAnswer() }
                    return found
                }
                for answer in answers {
                    switch answer {
                    case .success(let found): picks += found
                    case .failure(let error):
                        failedChunks += 1
                        lastChunkError = error.localizedDescription
                    }
                }
                guard !picks.isEmpty else {
                    throw VideoLingoError.modelUnavailable(lastChunkError.map { "샷 고르기 요청 실패 · " + $0 }
                        ?? "LLM이 쓸 만한 샷을 고르지 못했습니다. 브리프를 바꾸거나 다른 모델을 써 보세요.")
                }

                // 2단계: 구성 — 후보가 많으면 점수 높은 것부터 한도 안에서 넘깁니다.
                try Task.checkCancellation()
                self.aiEditStatusMessage = "2/3 구성하기 · 후보 \(picks.count)개 · \(llm.displayLabel)"
                var shortlist: [StagedStoryEditor.Pick] = []
                var used = 0
                for pick in picks.sorted(by: { $0.score > $1.score }) {
                    guard let card = index.card(pick.shot) else { continue }
                    let size = FootageIndexer.line(card, transcriptLimit: 220).count + 40
                    if used + size > budget && !shortlist.isEmpty { break }
                    shortlist.append(pick)
                    used += size
                }
                let structurePrompt = StagedStoryEditor.structurePrompt(index: index, picks: shortlist, brief: brief, targetSeconds: target)
                var structure: (steps: [StagedStoryEditor.Step], summary: String) = ([], "")
                if let user = try? await llm.fittedPrompt(system: structurePrompt.system, user: structurePrompt.user),
                   let raw = try? await client.complete(instructions: structurePrompt.system, prompt: user,
                                                        maximumTokens: min(2500, llm.maxOutputTokens), schema: StagedStoryEditor.structureSchema) {
                    structure = StagedStoryEditor.parseStructure(raw, index: index, allowed: Set(shortlist.map(\.shot)))
                }
                if structure.steps.isEmpty {
                    // 구성 응답이 없으면: 훅 → 원래 순서 → 마무리로 둡니다.
                    let hook = shortlist.filter { $0.role == "hook" }.max { $0.score < $1.score }
                    let ending = shortlist.filter { $0.role == "ending" && $0.shot != hook?.shot }.max { $0.score < $1.score }
                    var steps: [StagedStoryEditor.Step] = []
                    if let hook { steps.append(.init(shot: hook.shot, part: "opening", reason: hook.reason)) }
                    for pick in shortlist.sorted(by: { $0.shot < $1.shot }) where pick.shot != hook?.shot && pick.shot != ending?.shot {
                        steps.append(.init(shot: pick.shot, part: "body", reason: pick.reason))
                    }
                    if let ending { steps.append(.init(shot: ending.shot, part: "ending", reason: ending.reason)) }
                    structure = (steps, "구성 응답을 받지 못해 원래 순서로 배치했습니다.")
                }

                // 3단계: 길이 다듬기
                self.aiEditStatusMessage = "3/3 다듬기"
                let pruned = StagedStoryEditor.prune(structure.steps, index: index, picks: picks, targetSeconds: target)
                var steps = structure.steps
                for i in steps.indices where pruned.dropped.contains(steps[i].shot) { steps[i].isEnabled = false }
                var proposal = StoryProposal(index: index, picks: picks, steps: steps, summary: structure.summary,
                                             targetSeconds: target, dropped: pruned.dropped, source: source)
                if failedChunks > 0 { proposal.summary += " (응답 실패 묶음 \(failedChunks)개)" }

                // 결과 자기 검토: 컷을 다시 보고 고칩니다(설정한 횟수만큼, 고칠 게 없으면 멈춤).
                for round in 1...max(1, self.storyReviewRounds) where self.storyReviewRounds > 0 {
                    try Task.checkCancellation()
                    self.aiEditStatusMessage = "결과 검토 \(round)차 · \(llm.displayLabel)"
                    guard let review = await self.critique(&proposal, round: round, brief: brief, llm: llm, appModel: appModel) else { break }
                    if review.applied.isEmpty || review.score >= 85 { break }
                }
                guard proposal.enabledCount > 0 else {
                    throw VideoLingoError.modelUnavailable("조립할 샷이 없습니다.")
                }
                self.pendingStory = proposal
                self.storyDecisions = []
                self.statusMessage = String(format: "단계별 AI 편집 제안 · 샷 %d개 · %@ — 검토 후 적용하세요", proposal.enabledCount,
                                            VideoEditorModel.formatTimestamp(proposal.enabledDuration))
            } catch is CancellationError {
            } catch {
                self.aiEditErrorMessage = error.localizedDescription
            }
        }
    }

    // MARK: 4. 검토·승인

    func toggleStoryStep(_ shot: Int) { pendingStory?.toggle(shot) }
    func moveStoryStep(_ shot: Int, by offset: Int) { pendingStory?.move(shot, by: offset) }
    func addStoryAlternate(_ shot: Int) { pendingStory?.add(shot) }
    func discardPendingStory() { pendingStory = nil }

    /// 원본에서 그 샷을 미리 봅니다(타임라인에 있으면 그 위치로).
    func previewStoryShot(_ shot: Int) {
        guard let proposal = pendingStory ?? Optional(StoryProposal(index: project.footageIndex ?? FootageIndex(cards: [], visionLabel: "", sourceDurations: [:]),
                                                                    picks: [], steps: [], summary: "", targetSeconds: nil, source: project)),
              let item = proposal.index.timelineCards(for: project).first(where: { $0.card.id == shot }) else { return }
        previewTimeRange(start: item.start)
    }

    func applyPendingStory() {
        guard let proposal = pendingStory else { return }
        guard project == proposal.source else {
            aiEditErrorMessage = "제안을 만든 뒤 타임라인이 바뀌었습니다. 단계별 AI 편집을 다시 실행하세요."
            return
        }
        let result = proposal.assemble()
        guard !result.project.clips.isEmpty else { aiEditErrorMessage = "켜 둔 샷이 없습니다."; return }
        commitProject(result.project, rebuildComposition: true, targetTime: 0)
        let variant = VideoEditVariant(name: "단계별 AI 편집 #\(savedVariants.count + 1)", project: result.project)
        savedVariants.insert(variant, at: 0)
        persistVariants()
        storyDecisions = result.decisions
        var notes = [String(format: "%d개 샷 · %@", result.decisions.count, VideoEditorModel.formatTimestamp(result.project.totalDuration))]
        if result.removedOverlays > 0 { notes.append("V2 오버레이 \(result.removedOverlays)개 제거") }
        storySummary = (proposal.summary.isEmpty ? "" : proposal.summary + "\n") + notes.joined(separator: " · ")
        pendingStory = nil
        statusMessage = "단계별 AI 편집 적용 · " + notes.joined(separator: " · ") + " — ⌘Z로 되돌리기"
    }

    // MARK: 5. 결과 자기 검토

    /// 검토 한 번 더(사람이 손본 제안도 다시 볼 수 있게).
    func reviewPendingStory(appModel: AppModel) {
        guard var proposal = pendingStory, !isRunningAIEdit else { return }
        isRunningAIEdit = true
        aiEditErrorMessage = nil
        aiEditStatusMessage = "결과 검토 중…"
        let brief = aiBrief.trimmingCharacters(in: .whitespacesAndNewlines)
        aiEditTask = Task { [weak self] in
            guard let self else { return }
            defer { self.isRunningAIEdit = false; self.aiEditStatusMessage = "" }
            do {
                let llm = try await AIEditPlannerService.resolveLLM(preference: self.aiEditPreference, appModel: appModel)
                let round = proposal.reviews.count + 1
                if await self.critique(&proposal, round: round, brief: brief, llm: llm, appModel: appModel) == nil {
                    self.aiEditErrorMessage = "검토 응답을 읽지 못했습니다."
                }
                if !Task.isCancelled { self.pendingStory = proposal }
            } catch is CancellationError {
            } catch {
                self.aiEditErrorMessage = error.localizedDescription
            }
        }
    }

    /// 규칙 검사 + (가능하면 컷 지점 화면을 보여 주고) LLM 비평 → 고칠 점 적용. 기록을 제안에 남깁니다.
    func critique(_ proposal: inout StoryProposal, round: Int, brief: String, llm: ResolvedAIEditLLM, appModel: AppModel) async -> StoryCritic.Review? {
        let cues = FootageIndexer.sourceCues(for: proposal.source)
        let notes = StoryCritic.lint(proposal, sourceCues: cues)
        var images: [Data] = []
        let vision = await resolveVisionForCritique(appModel: appModel)
        if vision != nil {
            let steps = proposal.steps.filter(\.isEnabled)
            for (a, b) in zip(steps, steps.dropFirst()).prefix(8) {
                guard let ca = proposal.index.card(a.shot), let cb = proposal.index.card(b.shot) else { continue }
                var frames: [CGImage] = []
                if let f = await VideoEditSignalAnalyzer.extractFrame(url: URL(fileURLWithPath: ca.sourcePath), maxDimension: 384, at: max(0, (a.keepTo ?? ca.end) - 0.15)) { frames.append(f) }
                if let f = await VideoEditSignalAnalyzer.extractFrame(url: URL(fileURLWithPath: cb.sourcePath), maxDimension: 384, at: (b.keepFrom ?? cb.start) + 0.15) { frames.append(f) }
                if frames.count == 2, let sheet = FootageIndexService.contactSheet(frames) { images.append(sheet) }
            }
        }
        let prompt = StoryCritic.prompt(proposal, notes: notes, brief: brief, sourceCues: cues, withImages: !images.isEmpty)
        var raw: String?
        if let vision, !images.isEmpty {
            raw = try? await vision.client.completeWithImages(instructions: prompt.system, prompt: prompt.user, jpegImages: images,
                                                              maximumTokens: 1500, schema: StoryCritic.schema)
        }
        if raw == nil {
            let client = ExternalLLMClient(configuration: llm.configuration, timeout: 240, maxAttempts: 2)
            if let user = try? await llm.fittedPrompt(system: prompt.system, user: prompt.user) {
                raw = try? await client.complete(instructions: prompt.system, prompt: user, maximumTokens: min(1500, llm.maxOutputTokens), schema: StoryCritic.schema)
            }
        }
        guard let raw, let parsed = StoryCritic.parse(raw) else { return nil }
        let applied = StoryCritic.apply(parsed.fixes, to: &proposal)
        let review = StoryCritic.Review(round: round, score: parsed.score, verdict: parsed.verdict, applied: applied, notes: notes)
        proposal.reviews.append(review)
        return review
    }

    private func resolveVisionForCritique(appModel: AppModel) async -> (client: ExternalLLMClient, label: String)? {
        // 색인할 때 비전 LLM이 이미지를 못 읽었으면 컷 화면은 보내지 않습니다.
        guard aiUseVisionLLM, project.footageIndex?.usesVisionLLM == true else { return nil }
        return await visionClient(appModel: appModel)
    }

    // MARK: 6. 대화형 편집 조수

    func sendChat(appModel: AppModel) {
        let message = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, !isChatting, !isRunningAIEdit else { return }
        guard !project.clips.isEmpty else { aiEditErrorMessage = "먼저 편집할 영상을 열어주세요."; return }
        chatInput = ""
        let turn = EditChatTurn(user: message)
        chatTurns.append(turn)
        isChatting = true
        let before = project
        let clipIndex = selectedClipID.flatMap { id in project.clips.firstIndex { $0.id == id } }
        let context = VideoLingoCore.EditChat.Context(playhead: currentTime, selectedClipIndex: clipIndex, selectedCueID: selectedCueID)
        let history = chatTurns.dropLast().filter { !$0.isError }.map { VideoLingoCore.EditChat.Turn(user: $0.user, reply: $0.reply) }
        Task { [weak self] in
            guard let self else { return }
            defer { self.isChatting = false }
            @MainActor func finish(_ update: (inout EditChatTurn) -> Void) {
                guard let i = self.chatTurns.firstIndex(where: { $0.id == turn.id }) else { return }
                update(&self.chatTurns[i])
            }
            do {
                let llm = try await AIEditPlannerService.resolveLLM(preference: self.aiEditPreference, appModel: appModel)
                let prompt = VideoLingoCore.EditChat.prompt(project: before, context: context, history: Array(history), message: message)
                let client = ExternalLLMClient(configuration: llm.configuration, timeout: 180, maxAttempts: 2)
                let user = try await llm.fittedPrompt(system: prompt.system, user: prompt.user)
                let raw = try await client.complete(instructions: prompt.system, prompt: user,
                                                    maximumTokens: min(2000, llm.maxOutputTokens), schema: AIEditPlanParser.schema)
                let plan = try AIEditPlanParser.parse(rawOutput: raw, project: before, engineLabel: llm.displayLabel)
                let reply = plan.summary
                guard !plan.operations.isEmpty else {
                    finish { $0.reply = reply }
                    return
                }
                if let issue = AIEditConform(plan, project: before).issue {
                    finish { $0.reply = reply + "\n(적용하지 못함: \(issue))"; $0.isError = true }
                    return
                }
                guard self.project == before else {
                    finish { $0.reply = reply + "\n(그 사이 편집이 바뀌어 적용하지 않았습니다. 다시 말씀해 주세요.)"; $0.isError = true }
                    return
                }
                let result = AIEditPlanExecutor.apply(plan, to: before, rippleSubtitles: self.rippleSubtitles)
                guard result.appliedCount > 0 else {
                    finish { $0.reply = reply + "\n(바뀐 것이 없습니다.)" }
                    return
                }
                self.commitProject(result.project, rebuildComposition: self.needsPreviewRebuild(from: before, to: result.project))
                // 되돌리기는 가장 최근 적용분만 가능합니다(그 뒤 편집이 없을 때).
                for i in self.chatTurns.indices { self.chatTurns[i].after = nil }
                finish {
                    $0.reply = reply
                    $0.applied = plan.operations.map { "\($0.badgeTitle) · \($0.reason)" }
                    $0.after = result.project
                }
            } catch is CancellationError {
            } catch {
                finish { $0.reply = error.localizedDescription; $0.isError = true }
            }
        }
    }

    /// 이 대화 차례에서 적용한 편집을 되돌립니다(그 뒤로 다른 편집이 없을 때만).
    func undoChatTurn(_ id: UUID) {
        guard let i = chatTurns.firstIndex(where: { $0.id == id }), let after = chatTurns[i].after, project == after else { return }
        undo()
        chatTurns[i].after = nil
        chatTurns[i].undone = true
    }

    func clearChat() { chatTurns = [] }
}

/// 대화 한 차례.
struct EditChatTurn: Identifiable, Equatable {
    let id = UUID()
    var user: String
    var reply = ""
    var applied: [String] = []
    var isError = false
    var undone = false
    /// 적용 직후 프로젝트(되돌리기 가능 여부 판단용). 최신 적용분만 남깁니다.
    var after: VideoEditProject?
}
