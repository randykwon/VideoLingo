import Foundation
import VideoLingoCore

/// 영상 샷 색인과 단계별 AI 편집(고르기 → 구성하기 → 다듬기).
extension VideoEditorModel {
    var footageIndex: FootageIndex? { project.footageIndex }
    var footageIndexIsCurrent: Bool { project.footageIndex?.covers(project) ?? false }

    /// 비전 LLM을 쓸 클라이언트(설정에서 끄거나 편집 LLM이 없으면 nil).
    private func resolveVision(appModel: AppModel) async -> (client: ExternalLLMClient, label: String)? {
        guard aiUseVisionLLM else { return nil }
        let llm = try? await AIEditPlannerService.resolveLLM(preference: aiEditPreference, appModel: appModel)
        return FootageIndexService.visionClient(for: llm, modelOverride: aiVisionModel)
    }

    func buildFootageIndex(appModel: AppModel) {
        guard !isRunningAIEdit, !project.clips.isEmpty else { return }
        isRunningAIEdit = true
        isBuildingFootageIndex = true
        aiEditErrorMessage = nil
        aiEditStatusMessage = "영상 색인 준비 중…"
        aiEditTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isRunningAIEdit = false
                self.isBuildingFootageIndex = false
                self.aiEditStatusMessage = ""
            }
            do {
                let index = try await self.makeIndex(appModel: appModel)
                self.statusMessage = "영상 색인 완료 · 샷 \(index.cards.count)개 · \(index.visionLabel)"
            } catch is CancellationError {
            } catch {
                self.aiEditErrorMessage = "영상 색인 실패 · " + error.localizedDescription
            }
        }
    }

    private func makeIndex(appModel: AppModel) async throws -> FootageIndex {
        let vision = await resolveVision(appModel: appModel)
        let snapshot = project
        let index = try await FootageIndexService.build(project: snapshot, vision: vision) { [weak self] message in
            self?.aiEditStatusMessage = message
        }
        // 색인은 편집 내용이 아니라 분석 결과라 되돌리기 기록에 넣지 않습니다.
        mutateProject(rebuildComposition: false) { $0.footageIndex = index }
        return index
    }

    /// 단계별 AI 편집: 색인(없으면 먼저 만듦) → 1단계 고르기(묶음별) → 2단계 구성 → 3단계 길이 다듬기 → 조립.
    func runStagedStoryEdit(appModel: AppModel) {
        guard !isRunningAIEdit, !project.clips.isEmpty else { return }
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
                if let existing = self.project.footageIndex, existing.covers(self.project) {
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
                for (i, chunk) in chunks.enumerated() {
                    try Task.checkCancellation()
                    self.aiEditStatusMessage = "1/3 고르기 · 묶음 \(i + 1)/\(chunks.count) · \(llm.displayLabel)"
                    let prompt = StagedStoryEditor.pickPrompt(cards: chunk, brief: brief, targetSeconds: target, totalSeconds: total,
                                                              part: i + 1, parts: chunks.count)
                    do {
                        let user = try await llm.fittedPrompt(system: prompt.system, user: prompt.user)
                        let raw = try await client.complete(instructions: prompt.system, prompt: user,
                                                            maximumTokens: min(2000, llm.maxOutputTokens), schema: StagedStoryEditor.pickSchema)
                        picks += StagedStoryEditor.parsePicks(raw, valid: Set(chunk.map(\.id)))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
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
                let result = StagedStoryEditor.assemble(project: source, index: index, steps: pruned.steps, picks: picks,
                                                        summary: structure.summary, dropped: pruned.dropped)
                guard !result.project.clips.isEmpty else {
                    throw VideoLingoError.modelUnavailable("조립할 샷이 없습니다.")
                }
                try Task.checkCancellation()
                guard self.project == source else {
                    throw VideoLingoError.modelUnavailable("편집하는 동안 타임라인이 바뀌어 적용하지 않았습니다. 다시 실행하세요.")
                }
                self.commitProject(result.project, rebuildComposition: true, targetTime: 0)
                let variant = VideoEditVariant(name: "단계별 AI 편집 #\(self.savedVariants.count + 1)", project: result.project)
                self.savedVariants.insert(variant, at: 0)
                self.persistVariants()
                self.storyDecisions = result.decisions
                var notes = [String(format: "%d개 샷 · %@", result.decisions.count, VideoEditorModel.formatTimestamp(result.project.totalDuration))]
                if !result.droppedForLength.isEmpty { notes.append("길이 맞추느라 뺀 샷 \(result.droppedForLength.count)개") }
                if failedChunks > 0 { notes.append("응답 실패 묶음 \(failedChunks)개") }
                if result.removedOverlays > 0 { notes.append("V2 오버레이 \(result.removedOverlays)개 제거") }
                self.storySummary = (result.summary.isEmpty ? "" : result.summary + "\n") + notes.joined(separator: " · ")
                self.statusMessage = "단계별 AI 편집 적용 · " + notes.joined(separator: " · ") + " — ⌘Z로 되돌리기"
            } catch is CancellationError {
            } catch {
                self.aiEditErrorMessage = error.localizedDescription
            }
        }
    }
}
