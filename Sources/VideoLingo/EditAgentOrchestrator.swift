import Foundation
import VideoLingoCore

/// 총괄 에이전트. 여러 분야가 섞인 요청을 담당별로 나눠 맡기고, 편집안을 합쳐 검사한 뒤 하나로 돌려줍니다.
/// 타임라인은 바꾸지 않습니다. 모델은 하나이므로 담당을 차례로 부릅니다. 설계는 docs/edit-agent-orchestration-ko.md에 있습니다.
@MainActor
enum EditAgentOrchestrator {
    static let key = "editChat.orchestrator"
    /// 채점 기준을 넘어 기본으로 켭니다. 이전 방식으로 되돌리려면 `-editChat.orchestrator NO`나 defaults로 끕니다.
    static var isOn: Bool { UserDefaults.standard.object(forKey: key) == nil || UserDefaults.standard.bool(forKey: key) }
    /// 요청 하나에 모델을 부르는 횟수. 자막 전체 다시 쓰기는 줄 수에 따라 늘어나므로 따로 셉니다.
    static let maxCalls = 6

    static func handles(_ request: String, editor: VideoEditorModel) -> Bool {
        guard isOn, !editor.project.clips.isEmpty, ProductionTheme.detect(request) == nil else { return false }
        return EditAgentCrew.isCompound(request, plan: read(request, project: editor.project, people: editor.recognizedPeople), project: editor.project)
    }

    private static func read(_ request: String, project: VideoEditProject, people: [RecognizedPerson]) -> EditRequestPlan {
        .read(request, project: project, people: PersonIndex.entries(people: people, in: project))
    }

    static func plan(request: String, target: EditRequestTarget, editor: VideoEditorModel, appModel: AppModel,
                     onStage: @escaping @MainActor (String) -> Void) async throws -> EditAgentResponse {
        // 원본이 바뀌어 맞지 않는 장면 분석은 근거로 쓰지 않습니다.
        var project = target.project
        if project.footageIndex != nil, await !FootageIndexService.isCurrent(project) { project.footageIndex = nil }
        let plan = read(request, project: project, people: editor.recognizedPeople)
        let llm = try await AIEditPlannerService.resolveLLM(preference: editor.aiEditPreference, appModel: appModel)
        try Task.checkCancellation()
        func stop(_ why: String) -> EditAgentResponse { .init(reply: why, actions: [], source: .llmAgent(llm.displayLabel)) }
        if let why = EditAgentCrew.blocker(in: plan) { return stop(why) }

        let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 2)
        var calls = 0
        func ask(_ system: String, _ user: String, tokens: Int, schema: LLMResponseSchema) async throws -> String {
            calls += 1
            let raw = try await client.complete(instructions: system, prompt: try await llm.fittedPrompt(system: system, user: user),
                                                maximumTokens: min(tokens, llm.maxOutputTokens), schema: schema)
            try Task.checkCancellation()
            return raw
        }

        var tickets = EditAgentCrew.tickets(for: plan)
        let open = tickets.filter { $0.role == nil }
        if !open.isEmpty {
            onStage("총괄이 할 일을 나누는 중…")
            let raw = try await ask(EditAgentCrew.assignmentInstructions, EditAgentCrew.assignmentPrompt(open, request: request),
                                    tokens: 160, schema: EditAgentCrew.assignmentSchema(count: open.count))
            if let why = EditAgentCrew.assign(raw, to: &tickets) { return stop(why) }
        }
        guard var jobs = EditAgentCrew.jobs(tickets, project: project, playhead: target.time), !jobs.isEmpty else {
            return stop("할 일을 담당에게 나누지 못해 아무것도 바꾸지 않았습니다.")
        }

        var proposals: [Int: EditAgentProposal] = [:], answers: [Int: String] = [:]
        func run(_ job: EditAgentCrew.Job, fixing problems: [String] = []) async throws -> [String] {
            onStage("\(job.role.title) 담당이 \(problems.isEmpty ? "계획하는" : "고치는") 중…")
            let system = EditAgentCrew.instructions(for: job.role)
            let user = EditAgentCrew.prompt(for: job, request: request, project: project, playhead: target.time, problems: problems, previous: answers[job.id] ?? "")
            // 앱이 다 읽은 일을 되물었으면 두 번째에는 작업만 고르게 합니다. 맞는 작업이 없으면 비워 둘 수 있습니다.
            let tools = !problems.isEmpty && job.isRead ? job.role.tools : job.role.offered
            let raw = try await ask(system, user, tokens: 700, schema: EditAgentCatalog.responseSchema(allowReads: false, only: tools))
            let result = EditAgentCrew.review(raw, job: job, project: project, playhead: target.time)
            answers[job.id] = raw
            proposals[job.id] = result.proposal
            return result.problems
        }
        for i in jobs.indices {
            let job = jobs[i]
            var problems = try await run(job)
            // 남은 담당이 한 번씩은 일할 수 있을 때만 다시 묻습니다.
            if !problems.isEmpty, calls + jobs.count - i - 1 < maxCalls { problems = try await run(job, fixing: problems) }
            if problems.isEmpty {
                EditAgentCrew.inherit(from: job, actions: proposals[job.id]?.actions ?? [], to: &jobs, project: project, playhead: target.time)
            } else if proposals[job.id]?.question == nil { proposals[job.id]?.unable = problems[0] }
        }

        onStage("담당별 편집안을 합치고 검사하는 중…")
        var merged = EditAgentCrew.merge(jobs.compactMap { proposals[$0.id] }, tickets: jobs.map(\.ticket), project: project)
        // 혼자서는 맞았지만 합치니 어긋난 담당에게만 한 번 더 맡깁니다.
        for job in jobs where merged.failed[job.id] != nil && proposals[job.id]?.unable == nil && calls < maxCalls {
            if try await run(job, fixing: [merged.failed[job.id]!]).isEmpty {
                merged = EditAgentCrew.merge(jobs.compactMap { proposals[$0.id] }, tickets: jobs.map(\.ticket), project: project)
            }
        }
        if let question = merged.questions.first {
            var asked = stop(question.question)
            asked.question = question
            return asked
        }
        guard merged.isComplete else { return stop(EditAgentCrew.shortfall(merged, jobs: jobs)) }

        // 요청 전체로 다시 봅니다: 빠진 일, 금지 위반, 조건과 다른 구간.
        let wrong = plan.rehearse(merged.actions, project: project, trackID: target.track?.id)
        guard wrong.isEmpty else { return stop("적용 전 검수에서 중단했습니다. " + wrong.prefix(3).map(EditAgentIntent.forUser).filter { !$0.isEmpty }.joined(separator: " / ")) }
        let clip = EditAgentCrew.clip(in: jobs, actions: merged.actions, count: project.clips.count)
        if let why = clip.problem { return stop(why) }

        var response = EditAgentResponse(reply: "", actions: merged.actions, source: .llmAgent(llm.displayLabel))
        response.clipIndex = clip.index
        response.scopeChecked = true
        for i in response.actions.indices {
            guard case .rewriteSubtitles(let instruction, let lines) = response.actions[i].kind, lines.isEmpty else { continue }
            let made = try await EditAgentService.rewritten(instruction, project: project, client: client) { onStage($0 + " 다시 쓰는 중…") }
            response.actions[i] = made.action
            response.adjustments += [made.note].compactMap { $0 }
        }
        return response
    }
}
