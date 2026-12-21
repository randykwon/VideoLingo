import SwiftUI
import VideoLingoCore

@MainActor @Observable final class EditChat {
    struct Message: Identifiable {
        let id = UUID()
        let user: Bool
        let text: String
        let steps: [EditAgentExecutionStep]
        let canUndoAction: Bool
        /// 에이전트가 되물을 때 고를 수 있는 선택지.
        let options: [String]
        /// 인물 색인 결과(얼굴과 함께 보여 줌).
        let people: [PersonIndex.Entry]
        /// 사람마다 이름 후보를 찾아 보여 줄지.
        let findsNames: Bool

        init(user: Bool, text: String, steps: [EditAgentExecutionStep] = [], canUndoAction: Bool = false, options: [String] = [], people: [PersonIndex.Entry] = [], findsNames: Bool = false) {
            self.people = people
            self.findsNames = findsNames
            self.user = user
            self.text = text
            self.steps = steps
            self.canUndoAction = canUndoAction
            self.options = options
        }
    }

    struct Proposal {
        let source: VideoEditProject
        let output: VideoEditProject
        let summary: String
        let clipID: UUID?
        let trackID: UUID?
        let cueID: UUID?
    }

    let voice = EditDictation()
    @ObservationIgnored private let speaker = EditAgentSpeechResponder()

    var production: ProductionAssistant?
    var draft = ""
    var messages = [Message]()
    var local: Proposal?
    var pendingAgent: EditAgentResponse?
    @ObservationIgnored private var pendingLesson: (request: String, json: String)?
    private var directorRoles: [UUID:String] = [:]
    private var pendingTarget: EditRequestTarget?
    private struct Memory: Codable {
        var brief = ""
        var recent: [String] = []
        var lastClip: UUID?
        var choices: [String:Int] = [:]
    }
    private func memoryKey(_ id: UUID) -> String { "director.v1." + id.uuidString }
    private func memory(_ id: UUID) -> Memory {
        guard let data = UserDefaults.standard.data(forKey: memoryKey(id)),
              let value = try? JSONDecoder().decode(Memory.self, from: data) else { return Memory() }
        return value
    }
    private func save(_ value: Memory, _ id: UUID) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: memoryKey(id))
    }
    @ObservationIgnored private var checkpoints: [UUID:(VideoEditProject,VideoEditProject,Memory)] = [:]
    /// 되물은 질문의 원래 요청(답을 고르면 함께 보냅니다).
    private var askedRequest: String?
    /// 결과 메시지 → 배운 예시로 남긴 요청(되돌리면 지웁니다).
    @ObservationIgnored private var learned: [UUID:String] = [:]

    private var examples: [EditAgentExample] {
        get {
            guard let data = UserDefaults.standard.data(forKey: EditAgentExampleBank.storageKey) else { return [] }
            return (try? JSONDecoder().decode([EditAgentExample].self, from: data)) ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: EditAgentExampleBank.storageKey) }
    }

    /// 되물은 질문에 답합니다. 원래 요청에 고른 답을 붙여 다시 보냅니다.
    func answer(_ option: String, editor: VideoEditorModel, app: AppModel) {
        guard !busy else { return }
        let base = askedRequest ?? ""
        askedRequest = nil
        draft = base.isEmpty ? option : "\(base) → \(option)"
        submit(editor, app: app)
    }

    func revert(_ id: UUID, editor: VideoEditorModel) {
        guard let (before,after,prior) = checkpoints[id] else { say("복원 기록이 만료되었습니다."); return }
        var current = editor.project
        var restored = before
        current.updatedAt = after.updatedAt
        if before.graphicLayers == after.graphicLayers && before.clips.map(\.id) == after.clips.map(\.id) && before.clips.map(\.effectiveDuration) == after.clips.map(\.effectiveDuration) {
            restored.graphicLayers = current.graphicLayers
            current.graphicLayers = after.graphicLayers
        }
        guard current == after, editor.commitProject(restored, rebuildComposition: true) else {
            say("이후 편집과 충돌하여 복원하지 않았습니다."); return
        }
        var state = memory(before.id)
        state.choices = prior.choices
        state.lastClip = prior.lastClip
        state.recent = prior.recent
        save(state, before.id)
        checkpoints[id] = nil
        if let request = learned.removeValue(forKey: id) {
            examples = EditAgentExampleBank.removing(request: request, from: examples)
        }
        say("해당 요청으로 바뀐 내용을 복원했습니다.")
    }
    var review = false
    /// 정보 찾기 창을 띄울 인물.
    var profilePerson: RecognizedPerson?
    /// 이름을 찾으려고 먼저 색인하는 중인지.
    private var namesAfterIndex = false
    var busy = false
    var statusText = ""
    var context = [String]()
    /// 에이전트가 스스로 찾은 개선점(편집이 바뀔 때마다 다시 살펴봅니다).
    var insights = [EditAgentInsight]()
    @ObservationIgnored private var dismissedInsights = Set<String>()
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    /// 능동 제안: 편집을 살펴 다듬을 곳을 먼저 알려 줍니다.
    var proactive: Bool = UserDefaults.standard.object(forKey: "editChat.proactive") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(proactive, forKey: "editChat.proactive")
            if !proactive { insights = [] }
        }
    }

    /// 즉시 실행 모드: ON이면 에이전트가 파악한 편집 도구를 바로 실행하고 결과 카드 + 1클릭 되돌리기를 표시합니다.
    var autoApply: Bool = UserDefaults.standard.object(forKey: "editChat.autoApply") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoApply, forKey: "editChat.autoApply") }
    }
    /// 핸즈프리 음성 자동 전송: 말을 멈추고 1.6초가 지나면 자동으로 전송합니다.
    var handsFreeVoice: Bool = UserDefaults.standard.object(forKey: "editChat.handsFreeVoice") as? Bool ?? true {
        didSet { UserDefaults.standard.set(handsFreeVoice, forKey: "editChat.handsFreeVoice") }
    }
    /// 음성 응답(TTS): 챗봇의 완료 요약을 한국어 음성으로 읽어줍니다.
    var speakReplies: Bool = UserDefaults.standard.bool(forKey: "editChat.speakReplies") {
        didSet {
            UserDefaults.standard.set(speakReplies, forKey: "editChat.speakReplies")
            if !speakReplies { speaker.stop() }
        }
    }

    private var requestID = UUID()
    @ObservationIgnored private var agentTask: Task<Void, Never>?

    func reset() {
        production?.stop()
        production = nil
        voice.cancel()
        voice.error = nil
        speaker.stop()
        agentTask?.cancel()
        agentTask = nil
        draft = ""
        messages = []
        pendingTarget = nil
        directorRoles.removeAll()
        checkpoints.removeAll()
        local = nil
        pendingAgent = nil
        review = false
        busy = false
        statusText = ""
        context = []
        insights = []
        dismissedInsights = []
        requestID = UUID()
    }

    // MARK: 능동 분석

    /// 편집이 바뀐 뒤 잠시 기다렸다가 다시 살펴봅니다.
    func scheduleScan(_ editor: VideoEditorModel, delay: Double = 1.2) {
        guard proactive else { return }
        scanTask?.cancel()
        scanTask = Task { [weak self, weak editor] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let editor else { return }
            self.refreshInsights(editor)
        }
    }

    func refreshInsights(_ editor: VideoEditorModel) {
        guard proactive else { insights = []; return }
        insights = EditAgentAnalyst.scan(editor.project).filter { !dismissedInsights.contains($0.id) }
    }

    func dismissInsight(_ insight: EditAgentInsight) {
        dismissedInsights.insert(insight.id)
        insights.removeAll { $0.id == insight.id }
    }

    func applyInsight(_ insight: EditAgentInsight, editor: VideoEditorModel, app: AppModel) {
        guard !busy, !editor.isRunningAIEdit, !editor.isExporting, !insight.actions.isEmpty else { return }
        say("💡 " + insight.title, user: true)
        runAgentActions(insight.actions, replyPrefix: insight.isActionable ? "‘\(insight.title)’ 다듬었습니다." : "", on: editor, app: app)
    }

    /// 실행 가능한 제안을 한 번에(같은 타임라인 기준이라 시각이 서로 어긋나지 않습니다).
    func applyAllInsights(editor: VideoEditorModel, app: AppModel) {
        let picked = insights.filter(\.isActionable)
        guard !busy, !picked.isEmpty else { return }
        say("💡 제안 \(picked.count)개 모두 적용", user: true)
        let actions = picked.flatMap { $0.actions.filter(\.mutatesProject) }
        runAgentActions(actions, replyPrefix: "제안 \(picked.count)개를 적용했습니다.", on: editor, app: app)
    }

    func say(_ text: String, user: Bool = false, steps: [EditAgentExecutionStep] = [], canUndoAction: Bool = false, options: [String] = [], people: [PersonIndex.Entry] = [], findsNames: Bool = false) {
        messages.append(Message(user: user, text: text, steps: steps, canUndoAction: canUndoAction, options: options, people: people, findsNames: findsNames))
        if messages.count > 60 { checkpoints[messages.removeFirst().id] = nil }
        if !user && speakReplies {
            speaker.speak(text)
        }
    }

    func mic(_ editor: VideoEditorModel, app: AppModel) {
        if voice.state != .idle {
            voice.finish()
            return
        }
        speaker.stop()
        editor.pause()
        let prefix = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        voice.start(
            autoFinishOnSilence: handsFreeVoice,
            onText: { [weak self] text in
                self?.draft = prefix.isEmpty ? text : prefix + " " + text
            },
            onAutoFinish: { [weak self, weak editor, weak app] in
                guard let self, let editor, let app else { return }
                if !self.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.submit(editor, app: app)
                }
            }
        )
    }

    func cancel(_ editor: VideoEditorModel) {
        guard busy else { return }
        requestID = UUID()
        agentTask?.cancel()
        agentTask = nil
        editor.cancelAIEdit()
        busy = false
        statusText = ""
        say("작업을 중지했습니다.")
    }

    func dismissProposal(_ editor: VideoEditorModel) {
        local = nil
        pendingAgent = nil
        pendingTarget = nil
        editor.discardPendingAIPlan()
        context = []
        say("제안을 버렸습니다. 타임라인은 그대로입니다.")
    }

    func togglePendingAgentAction(id: UUID) {
        guard var pending = pendingAgent,
              let idx = pending.actions.firstIndex(where: { $0.id == id }) else { return }
        pending.actions[idx].isEnabled.toggle()
        pendingAgent = pending
    }

    func apply(_ e: VideoEditorModel, app: AppModel) {
        guard !e.isRunningAIEdit, !e.isExporting, !busy else { return }
        if let pending = pendingAgent {
            guard let target = pendingTarget, target.project == e.project else {
                pendingAgent = nil
                pendingTarget = nil
                say("제안 후 타임라인이 바뀌었습니다. 현재 상태에서 다시 요청하세요.")
                return
            }
            let enabled = pending.actions.filter(\.isEnabled)
            guard !enabled.isEmpty else {
                say("선택된 작업이 없습니다.")
                return
            }
            pendingAgent = nil
            pendingTarget = nil
            var votes: [String:Int] = [:]
            for action in pending.actions {
                if let role = directorRoles[action.id] { votes[role, default: 0] += action.isEnabled ? 1 : -1 }
            }
            directorRoles.removeAll()
            // 하나라도 빼고 실행했으면 그대로 배우지 않습니다.
            let lesson = enabled.count == pending.actions.count && pending.rawJSON != nil ? pendingLesson : nil
            pendingLesson = nil
            runAgentActions(enabled, replyPrefix: votes.isEmpty ? pending.reply : "선택한 감독 제안을 적용했습니다.", on: e, app: app, target: target, votes: votes, lesson: lesson)
            return
        }
        if let local {
            guard e.project == local.source else {
                say("편집 내용이 바뀌었습니다. 새 요청을 보내 주세요.")
                return
            }
            guard e.commitProject(local.output, rebuildComposition: local.clipID != nil) else {
                say("잠금 또는 연결 상태 때문에 적용하지 못했습니다."); return
            }
            if let id = local.clipID { e.selectedClipID = id }
            if let id = local.trackID { e.selectedTrackID = id; e.selectedCueID = local.cueID }
            self.local = nil
        } else if let plan = e.pendingAIPlan, plan.enabledOperationCount > 0 {
            e.applyPendingAIPlan(appModel: app)
            guard e.pendingAIPlan == nil else {
                say(e.aiEditErrorMessage ?? e.statusMessage)
                return
            }
        } else {
            say("적용할 제안이 없습니다.")
            return
        }
        context = []
        say("타임라인에 적용했습니다. ⌘Z로 되돌릴 수 있습니다.")
    }

    private func searchScenes(_ text: String, editor: VideoEditorModel, app: AppModel) {
        let id = UUID()
        requestID = id
        let original = editor.project
        busy = true
        statusText = "화면과 대사를 함께 검색 중…"
        agentTask = Task { [weak self, weak editor] in
            guard let self, let editor else { return }
            defer { if self.requestID == id { self.busy = false; self.statusText = "" } }
            let current = await FootageIndexService.isCurrent(original)
            guard self.requestID == id, !Task.isCancelled, editor.project == original else { return }
            if !current && !original.clips.isEmpty {
                editor.buildFootageIndex(appModel: app)
                await editor.aiEditTask?.value
            }
            guard self.requestID == id, !Task.isCancelled else { return }
            let snapshot = editor.project
            let hits = await Task.detached(priority: .userInitiated) {
                EditAgentGrounding.sceneMatches(snapshot, query: text)
            }.value
            guard self.requestID == id, !Task.isCancelled else { return }
            guard snapshot == editor.project, VideoEditorModel.sameTiming(original.clips,snapshot.clips) else {
                self.say("검색 중 영상이 바뀌었습니다. 다시 검색하세요."); return
            }
            let note = editor.footageIndexIsCurrent ? "" : "영상 색인을 만들지 못해 대사 중심으로 검색했습니다.\n"
            self.say(note + (hits.isEmpty ? "일치하는 장면이 없습니다." : hits.joined(separator: "\n")))
        }
    }

    private func direct(_ text: String, target: EditRequestTarget, editor: VideoEditorModel, audit: Bool) {
        let snapshot = target.project
        guard !snapshot.clips.isEmpty else { say("먼저 영상을 추가해 주세요."); return }
        let state = memory(snapshot.id)
        let id = UUID()
        requestID = id
        busy = true
        statusText = audit ? "영상과 자막 검수 중…" : "구성·화면·음성 연출 계획 중…"
        agentTask = Task { [weak self, weak editor] in
            let job = Task.detached(priority: .utility) { () -> (EditDirector.Plan?,VideoEditProject?,[String]) in
                if audit {
                    let issues = EditDirector.review(snapshot)
                    let fixed = EditDirector.repair(snapshot)
                    return (nil, fixed, issues)
                }
                let plan = EditDirector.plan(snapshot, brief: text + " " + state.brief, choices: state.choices)
                return (plan, nil, plan.notes)
            }
            let (plan, fixed, notes) = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
            guard let self, let editor, self.requestID == id, !Task.isCancelled else { return }
            self.busy = false
            self.statusText = ""
            guard snapshot == editor.project else { self.say("분석 중 편집이 변경되었습니다. 다시 요청하세요."); return }
            let detail = notes.prefix(6).joined(separator: "\n")
            if let plan {
                guard !plan.actions.isEmpty else {
                    self.say("현재 조건에서 자동 적용할 제안이 없습니다.\n" + detail); return
                }
                self.local = nil
                editor.discardPendingAIPlan()
                self.directorRoles = plan.roles
                self.pendingTarget = target
                self.pendingAgent = .init(reply: "편집 감독", actions: plan.actions, source: .localFastParser)
                self.say("편집 감독이 \(plan.actions.count)개 작업을 제안합니다. 선택해서 적용하세요.\n" + detail)
            } else if let fixed, fixed != snapshot {
                self.pendingAgent = nil
                self.pendingTarget = nil
                editor.discardPendingAIPlan()
                self.local = Proposal(source: snapshot, output: fixed, summary: "자막 줄바꿈·표시 시간 교정안", clipID: nil, trackID: nil, cueID: nil)
                self.say("검수 경고 \(notes.count)건. 자막 교정안을 검토하세요.\n" + detail)
            } else {
                self.say(notes.isEmpty ? "타임라인과 자막 검사에서 경고가 없습니다." : "경고 \(notes.count)건 · 수동 확인 필요\n" + detail)
            }
        }
    }

    func submit(_ e: VideoEditorModel, app: AppModel) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, voice.state == .idle, !busy, !e.isRunningAIEdit, !e.isExporting else { return }
        draft = ""
        voice.error = nil
        speaker.stop()
        say(text, user: true)
        var target = EditRequestTarget(e)
        let key = e.project.id
        var state = memory(key)
        if text == "편집 기억 초기화" {
            UserDefaults.standard.removeObject(forKey: memoryKey(key))
            UserDefaults.standard.removeObject(forKey: EditAgentExampleBank.storageKey)
            learned.removeAll()
            checkpoints.removeAll()
            say("이 프로젝트의 편집 기억을 삭제했습니다."); return
        }
        if text == "편집 기억 보기" {
            let disabled = state.choices.keys.filter { (state.choices[$0] ?? 0) < 0 }.sorted()
            let preference = disabled.isEmpty ? [] : ["기본 선택 해제 · " + disabled.joined(separator: ", ")]
            say(([state.brief.isEmpty ? "저장한 편집 기준 없음" : state.brief] + preference + state.recent).joined(separator: "\n")); return
        }
        if text.hasPrefix("편집 기준 기억 ") {
            state.brief = String(text.dropFirst("편집 기준 기억 ".count).prefix(400))
            save(state, key)
            say("이 프로젝트의 AI 계획에 참고할 기준을 저장했습니다."); return
        }
        // 인물이 누구인지 찾기: 결과는 사용자가 확인해 고르므로 창이나 목록으로 안내합니다.
        let known = PersonIndex.entries(people: e.recognizedPeople, in: e.project)
        let named = PersonIndex.mentioned(in: text, entries: known)
        if let change = PersonLookup.rename(text, entries: known), let person = e.recognizedPeople.first(where: { $0.id == change.id }) {
            e.setPersonProfile(person.id, name: change.name, profile: person.profile)
            say("‘\(person.name)’의 이름을 ‘\(change.name)’(으)로 바꿨습니다. ‘정보 찾기’로 공개 정보도 붙일 수 있습니다.",
                people: PersonIndex.entries(people: e.recognizedPeople.filter { $0.id == person.id }, in: e.project))
            return
        }
        if PersonLookup.isRequest(text, named: !named.isEmpty) {
            let guide = "화면 자막에서 이 사람이 나올 때 유독 자주 뜨는 이름을 후보로 보여 드립니다. 자막 이름은 말하는 사람일 수 있으니, 후보나 ‘정보 찾기’를 눌러 확인한 뒤 저장하세요. ‘인물 2 이름을 ○○로 바꿔줘’라고 해도 됩니다."
            if known.isEmpty {
                namesAfterIndex = true
                runAgentActions([EditAgentAction(kind: .indexPeople)], replyPrefix: "먼저 인물을 색인했습니다. " + guide, on: e, app: app)
            } else if !named.isEmpty {
                say(guide, people: named, findsNames: named.count > 1)
                if named.count == 1 { profilePerson = e.recognizedPeople.first { $0.id == named[0].id } }
            } else if PersonLookup.asksAboutScreen(text) {
                let here = known.filter { $0.spans.contains { $0.start - 0.5 <= e.currentTime && e.currentTime <= $0.end + 0.5 } }
                say(here.isEmpty ? "지금 화면(\(PersonIndex.clock(e.currentTime)))에서 색인한 얼굴이 없습니다. 얼굴이 잘 보이는 곳으로 옮겨 다시 물어보세요." : "지금 화면에 나오는 사람입니다. " + guide, people: here, findsNames: true)
            } else {
                say(guide, people: known, findsNames: true)
            }
            return
        }
        if let result = EditAgentLocalParser.intercept(text) {
            handleAgentResponse(result, on: e, app: app, target: target, request: text); return
        }
        let compactRequest = text.filter { !$0.isWhitespace }
        if let match = compactRequest.firstMatch(of: /^(박수|웃음|환호|음악)(?:소리)?(?:가|를|만|나오는|있는|장면|구간|부분|시작|끝난|전부터|뒤|후|까지|부터|초|[0-9.])*모아(?:줘|주세요)?[.!?]?$/) {
            let label = String(match.1)
            let lead = compactRequest.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)초전/).flatMap { Double($0.1) } ?? 0
            let tail = compactRequest.firstMatch(of: /(?:뒤|후)([0-9]+(?:\.[0-9]+)?)초/).flatMap { Double($0.1) } ?? 0
            let snapshot = e.project
            guard let index = snapshot.footageIndex, index.covers(snapshot) else {
                say("장면 분석에서 소리 분류를 켜고 V1 원본을 분석해 주세요."); return
            }
            let ranges = index.eventRanges(in: snapshot, labels: [label], lead: lead, tail: tail)
            guard !ranges.isEmpty else {
                say("\(label) 구간을 찾지 못했습니다. 장면 분석에서 소리 분류를 켜고 V1 원본을 다시 분석해 보세요."); return
            }
            let summary = "\(label) 구간 \(ranges.count)개만 유지"
            pendingAgent = nil
            pendingTarget = nil
            local = nil
            e.stageAIPlan(AIEditPlan(summary: summary, operations: [
                .init(kind: .keepRanges(ranges), reason: summary)
            ], engineLabel: "소리 분석"), for: snapshot)
            say("\(summary)하는 계획입니다. 나머지 구간은 제거되니 적용 전에 검토해 주세요.")
            return
        }
        if compactRequest.hasPrefix("편집감독") || compactRequest.hasPrefix("AI편집감독") {
            guard !EditAgentLocalParser.scoped(text) else { say("편집 감독은 영상 전체에 대한 계획을 만듭니다."); return }
            direct(text, target: target, editor: e, audit: false); return
        }
        if ["품질검수","영상검수","자동검수","자막자동교정"].contains(where: compactRequest.hasPrefix) {
            direct(text, target: target, editor: e, audit: true); return
        }
        // 색인한 인물 이름을 부르며 어디 나오는지 물으면 색인에서 바로 답합니다.
        if compactRequest.count <= 40, compactRequest.range(of: "(?:찾아|보여|알려)(?:줘|주세요|봐)?[.!?]?$|(?:어디|언제)(?:에)?(?:나와|나오|있어)", options: .regularExpression) != nil,
           !e.recognizedPeople.isEmpty {
            let hits = PersonIndex.mentioned(in: text, entries: PersonIndex.entries(people: e.recognizedPeople, in: e.project))
            if !hits.isEmpty {
                say("\(hits.map(\.name).joined(separator: "·"))이(가) 나오는 곳입니다.", people: hits)
                return
            }
        }
        if compactRequest.contains("장면") && ["찾아줘","찾아","보여줘","검색","검색해줘","찾아주세요"].contains(where: compactRequest.hasSuffix) {
            searchScenes(text, editor: e, app: app)
            return
        }
        if let match = compactRequest.firstMatch(of: /^(첫번째|첫|두번째|세번째|마지막|아까그|방금그|그|[0-9]+번째)(?:클립|컷|구간)(?:만|을|를|은|는)?/) {
            let token = String(match.1)
            let index: Int?
            switch token {
            case "첫", "첫번째": index = 0
            case "두번째": index = 1
            case "세번째": index = 2
            case "마지막": index = e.project.clips.count - 1
            case "방금그","그","아까그": index = e.project.clips.firstIndex { $0.id == state.lastClip }
            default: index = Int(token.dropLast(2)).flatMap { $0 > 0 ? $0 - 1 : nil }
            }
            guard let index, e.clipPlacements.indices.contains(index) else { say("대상 클립을 다시 지정해 주세요."); return }
            let place = e.clipPlacements[index]
            target.clip = place.clip.id
            target.time = place.timelineStart
            let rest = String(compactRequest.dropFirst(match.output.0.count))
            var action: EditAgentAction?
            if let m = rest.firstMatch(of: /^([0-9]+(?:\.[0-9]+)?)배속/), let rate = Double(m.1), (0.25...4).contains(rate) {
                action = .init(kind: .setSpeedRange(start: place.timelineStart, end: place.timelineEnd, rate: rate))
            } else if let parsed = EditAgentLocalParser.parse(rest, duration: e.project.totalDuration, playhead: target.time), parsed.actions.count == 1, let candidate = parsed.actions.first {
                switch candidate.kind {
                case .toggleReverseSelectedClip, .setStabilizationSelectedClip, .applySpeedCurvePreset: action = candidate
                default: break
                }
            }
            guard let action else { say("클립 번호로는 배속·역재생·흔들림 보정을 지정할 수 있습니다."); return }
            handleAgentResponse(.init(reply: "\(index + 1)번째 클립 · \(action.summary)", actions: [action], source: .localFastParser), on: e, app: app, target: target, request: text)
            return
        }
        if productionRequest(text, editor: e, app: app) { return }

        let selected = e.clipPlacements.filter { e.selectedClipIDs.contains($0.clip.id) }
        var span: Range<Double>?
        if let first = selected.first, let last = selected.last, last.clipIndex - first.clipIndex + 1 == selected.count {
            span = first.timelineStart..<last.timelineEnd
        }
        let p = e.project
        let t = e.currentTime

        // 1) 도움말·상태·제안 제어 명령 우선 처리
        let basic = EditUtterance.parse(text, duration: p.totalDuration, playhead: t, selection: span)
        switch basic {
        case .help:
            say("예시: ‘9:16으로 바꾸고 시네마 색감 넣고 잡음 제거해 줘’, ‘여기에 우쉬 효과음 넣어 줘’, ‘예능 템플릿 적용해 줘’, ‘모든 클립에 줌인 전환 넣어 줘’, ‘4K 60fps로 설정해 줘’. 복잡한 편집도 말로 요청하면 대신 실행합니다.")
            return
        case .status:
            let lut = p.colorEffect.advanced?.lutPreset.title ?? "없음"
            say("현재 \(VideoEditorModel.formatTimestamp(t)) / 전체 \(VideoEditorModel.formatTimestamp(p.totalDuration)) · 클립 \(p.clips.count)개 · \(p.aspectPreset.title) · LUT \(lut)")
            return
        case .review:
            if let local {
                if local.source == p {
                    e.deskMedia.render(local.output)
                    say("아래에서 렌더 결과를 재생할 수 있습니다.")
                } else {
                    say("타임라인이 바뀌었습니다. 다시 요청해 주세요.")
                }
            } else if e.pendingAIPlan != nil && !e.aiPlanIsStale {
                review = true
            } else {
                say("검토할 편집안이 없습니다.")
            }
            return
        case .apply:
            apply(e, app: app)
            return
        case .discard:
            dismissProposal(e)
            return
        case .invalid(let message):
            say(message)
            return
        default:
            break
        }

        // 1.5) 멀티모달 5축 분석 및 다중 테마 생성 자연어 요청 즉시 연결
        let compact = text.components(separatedBy: .whitespacesAndNewlines).joined().lowercased()
        if (compact.contains("분석") && (compact.contains("테마") || compact.contains("제안") || compact.contains("멀티모달")))
            || compact.contains("여러테마") || compact.contains("다중테마") {
            e.isShowingMultimodalAgentSheet = e.multimodalReport != nil || UserDefaults.standard.object(forKey: "editor.backgroundSheets") as? Bool == false
            if e.multimodalReport == nil {
                e.runMultimodalAnalysis(appModel: app)
            }
            say("5축 멀티모달 분석 · 다중 테마 스튜디오를 열었습니다. 영상·얼굴/참여자·배경·음성/BGM·텍스트를 분석해 맞춤 제안과 여러 테마 결과물을 생성합니다.")
            return
        }

        // 2) 고속 한국어 로컬 에이전트 파서 (24종 도구 + 복합 명령 즉시 해석)
        if let localResponse = EditAgentLocalParser.parse(text, duration: p.totalDuration, playhead: t, selection: span) {
            handleAgentResponse(localResponse, on: e, app: app, target: target, request: text)
            return
        }

        // 3) 복합/창의적 자연어 요청 -> LLM Tool-Calling 에이전트 호출
        let id = UUID()
        requestID = id
        busy = true
        statusText = "AI 편집 에이전트가 요청을 분석하고 있습니다…"
        let recent = messages.suffix(6).map { (user: $0.user, text: $0.text) }
        let learnedBlock = EditAgentExampleBank.promptBlock(EditAgentExampleBank.relevant(to: text, in: examples))

        agentTask?.cancel()
        agentTask = Task { [weak self, weak e, weak app] in
            guard let self, let e, let app else { return }
            do {
                let response = try await EditAgentService.planWithLLM(
                    userRequest: text + "\n프로젝트 편집 참고 기준: " + state.brief + "\n최근 확정 변경: " + state.recent.joined(separator: ", "), target: target,
                    editor: e,
                    appModel: app,
                    recentHistory: recent,
                    extraBlocks: learnedBlock.map { [$0] } ?? [],
                    onLookup: { [weak self] tools in
                        guard let self, self.requestID == id else { return }
                        let names = tools.map { ["search_transcript": "대사", "find_shots": "샷", "list_clips": "클립 목록", "review_edit": "편집 점검", "repair": "답 고치기"][$0] ?? $0 }
                        self.statusText = "\(Set(names).sorted().joined(separator: "·")) 찾아보는 중…"
                    }
                )
                guard self.requestID == id else { return }
                self.busy = false
                self.statusText = ""
                self.handleAgentResponse(response, on: e, app: app, target: target, request: text)
            } catch is CancellationError {
                guard self.requestID == id else { return }
                self.busy = false
                self.statusText = ""
            } catch {
                guard self.requestID == id else { return }
                self.busy = false
                self.statusText = ""
                self.say("AI 에이전트 호출 실패: \(error.localizedDescription)")
            }
        }
    }

    private func handleAgentResponse(_ response: EditAgentResponse, on editor: VideoEditorModel, app: AppModel, target: EditRequestTarget, request: String) {
        guard editor.project == target.project else { say("계획 중 프로젝트가 바뀌었습니다. 다시 요청하세요."); return }
        guard !EditAgentLocalParser.violatesScope(response.actions, request: request) else {
            say("지정 범위를 벗어나는 전체 편집을 보류했습니다."); return
        }
        if !response.lookups.isEmpty {
            say("🔎 찾아본 내용\n" + response.lookups.map { String($0.prefix(400)) }.joined(separator: "\n"))
        }
        if let question = response.question {
            askedRequest = request
            say(question.options.isEmpty ? response.reply : response.reply + "\n아래에서 고르거나 직접 적어 주세요.", options: question.options)
            return
        }
        askedRequest = nil
        if response.actions.isEmpty {
            say(response.reply)
            return
        }
        // 모델이 내용으로 정한 자르기 경계는 말이 끊기지 않게 문장 경계로 맞춥니다(사용자가 숫자로 지정한 경우는 그대로).
        var response = response
        if case .llmAgent = response.source {
            let kept = EditAgentRelevance.filtered(response, request: request)
            guard !kept.actions.isEmpty else { say(kept.reply); return }
            response = kept
        }
        if case .llmAgent = response.source, !request.contains(where: \.isNumber) {
            let snapped = EditAgentRepair.snapToSpeech(response.actions, project: target.project)
            response.actions = snapped.actions
            response.adjustments += snapped.notes
        }
        let lesson = response.rawJSON.flatMap(EditAgentExampleBank.actionsJSON(fromRaw:)).map { (request, $0) }
        let replyText = ([response.reply] + response.adjustments.map { "✳︎ " + $0 }).joined(separator: "\n")
        // 단순 제어(재생/정지/이동/실행취소)만 있으면 모드와 무관하게 즉시 실행
        let controlOnly = response.actions.allSatisfy { !$0.mutatesProject }
        let warnings = EditAgentVerifier.preflight(response.actions, project: target.project)
        // 사용자가 직접 분명하게 말한 랜덤 영상 만들기는 바로 합니다(한 번에 되돌릴 수 있음).
        var spokenRandomCut = false
        if response.source == .localFastParser, response.actions.count == 1, case .randomCut = response.actions[0].kind { spokenRandomCut = true }
        let needsReview = !warnings.isEmpty || (!spokenRandomCut && response.actions.contains(where: \.isDestructiveCut))
        if (autoApply && !needsReview) || controlOnly {
            pendingAgent = nil
            local = nil
            runAgentActions(response.actions, replyPrefix: replyText, on: editor, app: app, target: target, lesson: lesson)
        } else {
            local = nil
            editor.discardPendingAIPlan()
            directorRoles.removeAll()
            pendingTarget = target
            pendingAgent = response
            pendingLesson = lesson
            say(([replyText, "아래 체크리스트를 확인한 뒤 실행하세요."] + warnings).joined(separator: "\n"))
        }
    }

    private func runAgentActions(
        _ actions: [EditAgentAction],
        replyPrefix: String,
        on editor: VideoEditorModel,
        app: AppModel, target: EditRequestTarget? = nil, votes: [String:Int] = [:],
        lesson: (request: String, json: String)? = nil
    ) {
        let anchor = target ?? EditRequestTarget(editor)
        let id = UUID()
        requestID = id
        busy = true
        statusText = "편집 도구 \(actions.count)개 실행 중…"
        let didMutateAny = actions.contains { $0.mutatesProject }

        agentTask?.cancel()
        agentTask = Task { [weak self, weak editor, weak app] in
            guard let self, let editor, let app else { return }
            // 살펴보기 → 실행 → 확인
            let before = editor.project
            let warnings = EditAgentVerifier.preflight(actions, project: before)
            var steps = await EditAgentService.execute(actions: actions, on: editor, appModel: app, target: anchor)
            guard self.requestID == id else { return }
            defer { if self.requestID == id { self.busy = false; self.statusText = "" } }
            let okCount = steps.filter(\.succeeded).count
            let failCount = steps.count - okCount
            let background = actions.contains {
                switch $0.kind {
                case .runDynamicReframe, .removeSilences: return true
                default: return false
                }
            }
            if didMutateAny && okCount > 0 && !background {
                var notes = warnings + EditAgentVerifier.check(before: before, after: editor.project, actions: actions, steps: steps)
                if !votes.isEmpty {
                    let output = editor.project
                    let qc = await Task.detached(priority: .utility) { EditDirector.review(output) }.value
                    guard self.requestID == id, !Task.isCancelled else { return }
                    if output != editor.project { self.say("검수 중 편집이 변경되어 이전 결과를 보류했습니다."); return }
                    notes += qc.prefix(3)
                }
                steps += notes.map { EditAgentExecutionStep(summary: "확인 필요", succeeded: false, detail: $0) }
                if notes.isEmpty { steps.append(EditAgentExecutionStep(summary: "결과 확인: 길이·자막·클립 이상 없음", succeeded: true)) }
            }
            let headline: String
            if background && failCount == 0 {
                headline = "백그라운드 작업을 시작했습니다. 상단 작업 목록에서 결과를 확인하세요."
            } else if failCount == 0 {
                headline = replyPrefix.isEmpty ? "\(okCount)개 편집 작업을 완료했습니다." : replyPrefix
            } else {
                headline = "\(okCount)개 완료, \(failCount)개 실패했습니다."
            }
            let changed = !background && didMutateAny && okCount > 0 && before != editor.project && before.id == editor.project.id
            let indexed = failCount == 0 && actions.contains { $0.isEnabled && $0.kind == .indexPeople }
            let people = indexed ? PersonIndex.entries(people: editor.recognizedPeople, in: editor.project) : []
            let hint = people.isEmpty ? "" : "\n시각을 누르면 그 장면으로 갑니다. ‘\(people[0].name) 나오는 장면 찾아줘’처럼 물어볼 수도 있습니다. 어둡거나 흐린 얼굴은 나뉘거나 섞일 수 있습니다. 이름 바꾸기·합치기\(FaceModelManager.shared.hasInstalledCoreMLModel ? "" : "와 더 정확한 얼굴 모델 설치")는 전문가 화면의 ‘인물’ 탭에서 합니다."
            let findsNames = indexed && self.namesAfterIndex
            self.namesAfterIndex = false
            self.say(headline + hint, steps: steps, canUndoAction: changed, people: people, findsNames: findsNames)
            if changed, let message = self.messages.last {
                var state = self.memory(before.id)
                if self.checkpoints.count >= 8, let oldest = self.messages.first(where: { self.checkpoints[$0.id] != nil }) {
                    self.checkpoints[oldest.id] = nil
                }
                self.checkpoints[message.id] = (before,editor.project,state)
                // 모두 성공한 LLM 편집은 비슷한 요청의 예시로 남깁니다(되돌리면 지움).
                if failCount == 0, let lesson {
                    self.examples = EditAgentExampleBank.adding(.init(request: lesson.request, actionsJSON: lesson.json), to: self.examples)
                    self.learned[message.id] = lesson.request
                }
                if failCount == 0 {
                    for (role, vote) in votes where vote != 0 {
                        state.choices[role] = vote.signum()
                    }
                }
                state.recent = Array((state.recent + steps.filter(\.succeeded).prefix(okCount).map { String($0.summary.prefix(100)) }).suffix(6))
                if actions.count == 1 {
                    switch actions[0].kind {
                    case .toggleReverseSelectedClip, .setStabilizationSelectedClip, .applySpeedCurvePreset:
                        state.lastClip = anchor.clip ?? EditTimelineEngine.locate(timelineTime: anchor.time, in: before.clips)?.placement.clip.id
                    case .setSpeedRange(let start, _, _):
                        state.lastClip = EditTimelineEngine.locate(timelineTime: start + 0.001, in: editor.project.clips)?.placement.clip.id
                    default: break
                    }
                }
                self.save(state, before.id)
            }
            if didMutateAny && self.proactive {
                let known = Set(self.insights.map(\.id))
                self.refreshInsights(editor)
                let fresh = self.insights.filter { !known.contains($0.id) && $0.isActionable }
                if let next = fresh.first {
                    self.say("💡 하나 더 보여요: \(next.title). 아래 제안 카드에서 바로 적용할 수 있어요.")
                }
            }
        }
    }
}

struct EditChatPane: View {
    @Environment(AppModel.self) private var app
    let editor: VideoEditorModel
    @State private var settings = false
    private var chat: EditChat { editor.editChat }
    private var disabled: Bool { chat.busy || editor.isRunningAIEdit || editor.isExporting || chat.voice.state != .idle }

    private static let quickPresets: [(category: String, prompt: String)] = [
        ("편집 감독", "편집 감독, 숏폼으로 기획해 줘"),
        ("검수", "품질 검수해 줘"),
        ("장면 검색", "바다 장면 찾아줘"),
        ("인물 색인", "각 인물을 찾아 색인을 해줘"),
        ("인물 이름", "각 인물의 이름을 찾아 줘"),
        ("랜덤 영상", "V1, V2, V3에서 랜덤하게 뽑아서 3분짜리 영상 만들어줘"),
        ("편집 기억", "편집 기억 보기"),
        ("테마 제작", "뮤직비디오를 만들어줘"),
        ("CF", "CF처럼 영상을 만들어줘"),
        ("영화", "영화처럼 편집해 줘"),
        ("시트콤", "시트콤처럼 만들어줘"),
        ("자막 편집", "현재 자막을 노란색으로 바꿔 줘"),
        ("그래픽", "여기에 빨간 동그라미 추가해 줘"),
        ("효과 수정", "방금 효과를 파란색으로 바꿔 줘"),
        ("장면 연출", "장면별로 효과를 넣어 줘"),
        ("숏폼 완성", "9:16 숏폼으로 바꾸고 움직이는 인물 추적해 줘"),
        ("시네마 색감", "시네마 틸앤오렌지 색감 적용하고 잡음 제거해 줘"),
        ("예능 스타일", "예능 템플릿 적용하고 모든 클립에 줌인 전환 넣어 줘"),
        ("효과음", "여기에 우쉬 효과음 넣어 줘"),
        ("음성 정리", "배경 잡음 제거하고 대사 복원 켜고 잔향 제거해 줘"),
        ("4K 60fps", "4K 60fps로 출력 설정 바꿔 줘")
    ]

    var body: some View {
        @Bindable var chat = chat
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Label("말로 편집 에이전트", systemImage: "sparkles.rectangle.stack.fill")
                    .font(.headline)
                Spacer()
                Button("5축 분석 · 테마", systemImage: "wand.and.rays") {
                    editor.isShowingMultimodalAgentSheet = true
                }
                .help("영상·얼굴/참여자·배경·음성/BGM·텍스트 5축 분석 및 다중 테마 결과물 생성")
                Menu {
                    ForEach(Self.quickPresets, id: \.prompt) { item in
                        Button("\(item.category): \(item.prompt)") {
                            chat.draft = item.prompt
                            chat.submit(editor, app: app)
                        }
                    }
                } label: {
                    Image(systemName: "bolt.fill")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(disabled)
                .help("원클릭 AI 편집 명령 바로 실행")

                Button("대화 지우기", systemImage: "trash") { chat.reset() }
                    .disabled(disabled)
                    .help("대화 이력과 제안을 지웁니다.")
                Button("모델 설정", systemImage: "gearshape") { settings = true }
                    .popover(isPresented: $settings) { AIEditLLMSettingsPopover() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)

            // 에이전트 동작 옵션 바
            HStack(spacing: 10) {
                Toggle("즉시 실행", isOn: $chat.autoApply)
                    .help("켜면 명령 즉시 타임라인에 적용하고 1클릭 되돌리기를 제공합니다. 끄면 체크리스트 검토 후 적용합니다.")
                Toggle("자동 전송", isOn: $chat.handsFreeVoice)
                    .help("마이크로 말한 뒤 1.6초 침묵하면 자동으로 전송합니다.")
                Toggle("음성 안내", isOn: $chat.speakReplies)
                    .help("완료 요약을 한국어 음성으로 읽어줍니다.")
                Toggle("능동 제안", isOn: $chat.proactive)
                    .help("편집을 스스로 살펴 군말·빈 구간·반복 촬영 같은 다듬을 곳을 먼저 알려 줍니다.")
                Spacer()
            }
            .toggleStyle(.checkbox)
            .controlSize(.mini)
            .font(.caption2)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        let showInsights = chat.proactive && !chat.insights.isEmpty && !chat.busy && chat.pendingAgent == nil
                        // 대화가 비어 있으면 에이전트가 찾은 개선점을 맨 위에 먼저 보여 줍니다.
                        if chat.messages.isEmpty && showInsights { insightCard }
                        if chat.messages.isEmpty { welcome }
                        ForEach(chat.messages) { m in
                            messageBubble(m)
                        }
                        if let production = chat.production {
                            ProductionPanel(state: production, editor: editor).id("production")
                        } else {
                            if !editor.isRunningAIEdit && !chat.busy { proposal }
                            if !chat.messages.isEmpty && showInsights { insightCard }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.vertical, 3)
                }
                .onChange(of: chat.messages.last?.id) {
                    if chat.production != nil && chat.production?.cut == nil { proxy.scrollTo("production", anchor: .top) }
                    else { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: chat.insights.map(\.id)) {
                    if !chat.messages.isEmpty && chat.production == nil { proxy.scrollTo("end", anchor: .bottom) }
                }
            }

            if chat.busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(chat.statusText.isEmpty ? editor.aiEditStatusMessage : chat.statusText)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Button("중지") { chat.cancel(editor) }
                        .controlSize(.mini)
                }
            }

            if let error = chat.voice.error {
                Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }

            HStack(alignment: .bottom, spacing: 6) {
                Button { chat.mic(editor, app: app) } label: {
                    Image(systemName: chat.voice.state == .idle ? "mic.fill" : "stop.circle.fill")
                        .frame(width: 20, height: 24)
                }
                .foregroundStyle(chat.voice.state == .idle ? Color.primary : Color.red)
                .help(chat.voice.state == .idle ? "한국어로 말하기 (침묵 시 자동 전송)" : "받아쓰기 중지")
                .accessibilityLabel(chat.voice.state == .idle ? "말하기" : "중지")
                .disabled(editor.isRunningAIEdit || chat.busy || editor.isExporting)

                TextField("말하거나 입력해서 대신 편집시키기…", text: $chat.draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .disabled(chat.voice.state != .idle)
                    .onSubmit { chat.submit(editor, app: app) }

                Button { chat.submit(editor, app: app) } label: {
                    Image(systemName: "arrow.up").frame(height: 24)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("보내기")
                .help("요청 보내기")
                .disabled(disabled || chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Text(hint)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(11)
        .onAppear { chat.refreshInsights(editor) }
        .onChange(of: editor.project) { chat.scheduleScan(editor) }
        .onDisappear { chat.voice.cancel() }
        .sheet(item: $chat.profilePerson) { PersonProfileSheet(editor: editor, personID: $0.id) }
        .sheet(isPresented: $chat.review) {
            if let plan = editor.pendingAIPlan {
                AIEditReviewSheet(editor: editor, plan: plan)
            }
        }

    }

    @ViewBuilder
    private func messageBubble(_ m: EditChat.Message) -> some View {
        HStack {
            if m.user { Spacer(minLength: 22) }
            VStack(alignment: .leading, spacing: 6) {
                Text(m.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if !m.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(m.steps) { step in
                            HStack(alignment: .top, spacing: 5) {
                                Image(systemName: step.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(step.succeeded ? .green : .orange)
                                    .font(.caption2)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(step.summary)
                                        .font(.caption)
                                    if let detail = step.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                }

                if !m.people.isEmpty { PersonIndexList(editor: editor, saved: m.people, findsNames: m.findsNames) }

                if !m.options.isEmpty && m.id == chat.messages.last(where: { !$0.user })?.id {
                    // 에이전트가 되물은 선택지: 누르면 원래 요청에 붙여 다시 보냅니다.
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(m.options, id: \.self) { option in
                            Button(option, systemImage: "arrow.turn.down.right") {
                                chat.answer(option, editor: editor, app: app)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(chat.busy)
                        }
                    }
                }

                if m.canUndoAction && editor.canUndo {
                    HStack {
                        Spacer()
                        Button("이 요청 되돌리기", systemImage: "arrow.uturn.backward") {
                            chat.revert(m.id, editor: editor)
                        }
                        .controlSize(.mini)
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(9)
            .background(
                m.user ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1),
                in: RoundedRectangle(cornerRadius: 11)
            )
            if !m.user { Spacer(minLength: 14) }
        }
    }

    private var hint: String {
        switch chat.voice.state {
        case .authorizing: "마이크와 음성 인식 권한을 확인하고 있습니다."
        case .listening: chat.handsFreeVoice ? "듣고 있습니다… 말을 멈추면 1.6초 후 자동 실행됩니다." : "듣고 있습니다. 중지 후 문장을 확인하고 보내세요."
        case .finishing: "받아쓰기를 마무리하고 있습니다."
        case .idle:
            editor.aiEditPreference.mode == .managedLocal
                ? "기기 내 한국어 받아쓰기 · 24종 로컬 도구 + 자체 LLM 에이전트"
                : "기기 내 받아쓰기 · 24종 로컬 도구 + 설정된 외부 LLM 에이전트"
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("말로 대신 편집해 드릴게요").font(.title3.bold())
            Text("마이크를 눌러 말하거나 아래 원클릭 예시를 눌러 바로 실행해 보세요.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(Self.quickPresets, id: \.prompt) { item in
                Button {
                    chat.draft = item.prompt
                    chat.submit(editor, app: app)
                } label: {
                    HStack(spacing: 6) {
                        Text(item.category)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                        Text(item.prompt)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(disabled)
            }
        }
        .padding(.vertical, 6)
    }

    private var insightCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("에이전트가 찾은 개선점 \(chat.insights.count)", systemImage: "lightbulb.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.yellow)
                    Spacer()
                    if chat.insights.filter(\.isActionable).count >= 2 {
                        Button("모두 적용") { chat.applyAllInsights(editor: editor, app: app) }
                            .controlSize(.mini)
                            .buttonStyle(.borderedProminent)
                            .help("실행할 수 있는 제안을 한 번에 적용합니다. ⌘Z 한 번으로 되돌릴 수 있습니다.")
                    }
                }
                ForEach(chat.insights) { insight in
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: insight.category.symbol)
                            .foregroundStyle(insight.severity == .warn ? Color.orange : insight.severity == .suggest ? Color.accentColor : Color.secondary)
                            .frame(width: 16)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(insight.title).font(.caption.weight(.medium))
                            Text(insight.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 6) {
                                if insight.isActionable {
                                    Button("적용") { chat.applyInsight(insight, editor: editor, app: app) }
                                } else if !insight.actions.isEmpty {
                                    Button("보러 가기") { chat.applyInsight(insight, editor: editor, app: app) }
                                }
                                if let t = insight.start, insight.isActionable {
                                    Button("위치 보기") { editor.pause(); editor.seek(to: min(t, editor.project.totalDuration)) }
                                }
                                Button("숨기기") { chat.dismissInsight(insight) }
                                    .foregroundStyle(.secondary)
                            }
                            .controlSize(.mini)
                            .buttonStyle(.bordered)
                            .padding(.top, 2)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(disabled)
    }

    @ViewBuilder private var proposal: some View {
        if let pending = chat.pendingAgent {
            let enabledCount = pending.actions.filter(\.isEnabled).count
            GroupBox {
                VStack(alignment: .leading, spacing: 7) {
                    let engineText: String = {
                        switch pending.source {
                        case .localFastParser: return "로컬 고속 에이전트"
                        case .llmAgent(let name): return name
                        }
                    }()
                    Text("\(engineText) · 실행 예정 \(enabledCount)/\(pending.actions.count)개")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(pending.actions) { action in
                        Toggle(isOn: Binding(
                            get: { action.isEnabled },
                            set: { _ in chat.togglePendingAgentAction(id: action.id) }
                        )) {
                            Text(action.summary).font(.caption)
                        }
                    }
                    buttons(stale: enabledCount == 0, applyLabel: "선택 작업 실행")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let local = chat.local {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Text(local.summary).font(.callout.bold())
                    if local.source == editor.project { RenderControls(editor: editor, project: local.output) }
                    else { Text("편집 내용이 변경됐습니다. 다시 요청하세요.").foregroundStyle(.orange) }
                    buttons(stale: local.source != editor.project)
                }
            }
        } else if let plan = editor.pendingAIPlan {
            let conform = AIEditConform(plan, project: editor.project)
            GroupBox {
                VStack(alignment: .leading, spacing: 7) {
                    Text("\(plan.engineLabel) · 작업 \(plan.enabledOperationCount)개").font(.caption).foregroundStyle(.secondary)
                    Text("\(VideoEditorModel.formatTimestamp(editor.project.totalDuration)) → \(VideoEditorModel.formatTimestamp(conform.duration))").monospacedDigit()
                    ForEach(plan.operations.prefix(5)) { op in
                        Toggle(isOn: Binding(get: { op.isEnabled }, set: { _ in editor.toggleAIOperation(id: op.id) })) {
                            Text(label(op)).font(.caption)
                        }
                    }
                    if editor.aiPlanIsStale { Text("타임라인이 바뀌어 다시 생성해야 합니다.").foregroundStyle(.orange) }
                    else if let issue = conform.issue { Text(issue).foregroundStyle(.orange) }
                    else if !plan.operations.isEmpty {
                        Button("전체 검토 · 미리보기") { chat.review = true }
                    }
                    if !plan.highlights.isEmpty { Button("하이라이트 후보 보기") { editor.desk = .ai } }
                    buttons(stale: editor.aiPlanIsStale || conform.issue != nil || plan.enabledOperationCount == 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func label(_ op: AIEditOperation) -> String {
        var title = op.badgeTitle
        if let range = op.reviewRange {
            title += " " + VideoEditorModel.formatTimestamp(range.start) + " – " + VideoEditorModel.formatTimestamp(range.end)
        }
        if case .setSpeed(_, _, let rate) = op.kind { title += " · \(rate)×" }
        return title
    }

    private func buttons(stale: Bool, applyLabel: String = "타임라인 적용") -> some View {
        HStack {
            Button("버리기") { chat.dismissProposal(editor) }
            Spacer()
            Button(applyLabel) { chat.apply(editor, app: app) }
                .buttonStyle(.borderedProminent)
                .disabled(stale)
        }
        .disabled(disabled)
    }
}
