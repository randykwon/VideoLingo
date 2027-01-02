import SwiftUI
import UniformTypeIdentifiers
import VideoLingoCore

@MainActor @Observable final class EditChat {
    struct Message: Identifiable {
        let id: UUID
        let user: Bool
        var voiceInput = false
        var date = Date.now
        let text: String
        let steps: [EditAgentExecutionStep]
        let canUndoAction: Bool
        /// 에이전트가 되물을 때 고를 수 있는 선택지.
        let options: [String]
        /// 인물 색인 결과(얼굴과 함께 보여 줌).
        let people: [PersonIndex.Entry]
        /// 사람마다 이름 후보를 찾아 보여 줄지.
        let findsNames: Bool
        /// 지난 대화 검색으로 찾은 대화들.
        let chats: [UUID]

        init(id: UUID = UUID(), user: Bool, text: String, steps: [EditAgentExecutionStep] = [], canUndoAction: Bool = false, options: [String] = [], people: [PersonIndex.Entry] = [], findsNames: Bool = false, chats: [UUID] = []) {
            self.id = id
            self.chats = chats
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
    @ObservationIgnored private var switchingRoom = false
    @ObservationIgnored private var dictatedText: String?
    func receiveDictation(_ text: String) {
        draft = text
        dictatedText = text
    }
    var draft = "" {
        didSet {
            if draft != dictatedText { dictatedText = nil }
            guard !switchingRoom, !isPrivate, attachedProject != nil else { return }
            if !draft.isEmpty && record.turns.isEmpty && record.title.isEmpty {
                nameEmptyRoom()
            }
            if !record.title.isEmpty || !record.turns.isEmpty { store.saveDraft(draft, for: record.id) }
        }
    }
    private(set) var openRooms: [UUID] = []
    private struct RoomState {
        var dictatedText: String?
        var messages: [Message]
        var proposal: Proposal?
        var agent: EditAgentResponse?
        var target: EditRequestTarget?
        var lesson: (request: String, json: String)?
        var roles: [UUID: String]
        var suggestions: [UUID: PersonSuggestion]
        var lookedUp: [UUID]
        var context: [String]
        var production: ProductionAssistant?
        var plan: AIEditPlan?
        var source: VideoEditProject?
        var seconds: Double?
        var cues: [EditableSubtitleCue]
    }
    @ObservationIgnored private var states: [UUID: RoomState] = [:]
    var messages = [Message]()

    // MARK: 대화 저장과 기억

    let store = EditChatStore.shared
    /// 지금 보고 있는 대화. 첫 말을 보내면 목록에 저장됩니다.
    private(set) var record = ChatRecord(projectID: UUID())
    /// 시크릿 채팅: 저장하지 않고, 기억을 쓰거나 만들지도 않습니다.
    var isPrivate = false
    @ObservationIgnored private var attachedProject: UUID?
    @ObservationIgnored private var sourcePath: String?
    /// 답을 마친 뒤 기억을 정리하는 작업. 새 요청이 오면 모델을 내주고 멈춥니다.
    @ObservationIgnored private var upkeep: Task<Void, Never>?
    private(set) var isUpdatingMemory = false
    var local: Proposal?
    var pendingAgent: EditAgentResponse?
    @ObservationIgnored private var pendingLesson: (request: String, json: String)?
    private var directorRoles: [UUID:String] = [:]
    /// 직전에 실행한 작업과 그 결과를 알린 말. "그거 지워줘"를 풀 때 씁니다.
    @ObservationIgnored private var lastRun: (message: UUID, actions: [EditAgentAction])?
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
    var askedRequest: String?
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

    /// 직전 편집에 기대는 말이면 그 편집을 바탕으로 바로 합니다. 그 뒤에 다른 편집을 했으면 풀지 않습니다.
    private func followUp(_ text: String, editor: VideoEditorModel, app: AppModel, target: EditRequestTarget) -> Bool {
        guard let last = lastRun, messages.last(where: \.canUndoAction)?.id == last.message, let point = checkpoints[last.message] else { return false }
        var now = editor.project
        now.updatedAt = point.1.updatedAt
        guard now == point.1, let next = EditAgentFollowUp.read(text, last: last.actions, project: now) else { return false }
        switch next {
        case .undoLast:
            revert(last.message, editor: editor)
        case .also(let actions):
            handleAgentResponse(.init(reply: actions.map(\.summary).joined(separator: ", "), actions: actions, source: .localFastParser), on: editor, app: app, target: target, request: text)
        case .instead(let actions):
            guard editor.commitProject(point.0, rebuildComposition: true) else { return false }
            runAgentActions(actions, replyPrefix: "앞서 한 것을 물리고 " + actions.map(\.summary).joined(separator: ", "), on: editor, app: app)
        }
        return true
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
        if !isPrivate { store.memory.undo(id, in: &record) }
        say("해당 요청으로 바뀐 내용을 복원했습니다.")
    }
    enum HistoryMode: String, CaseIterable { case rooms = "채팅방", all = "전체 대화", voice = "음성 대화" }
    var historyMode: HistoryMode = .rooms
    var showsChats = false
    var review = false
    /// 정보 찾기 창을 띄울 인물.
    var profilePerson: RecognizedPerson?
    /// 스스로 찾은 인물 정보 후보와, 방금 살펴본 인물들.
    var suggestions: [UUID: PersonSuggestion] = [:]
    @ObservationIgnored var lookedUp: [UUID] = []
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

    /// 채팅에서 영상을 구해 더빙하는 일이 다른 파일에 있어 함께 씁니다.
    var requestID = UUID()
    private(set) var planningStages: [String] = []
    /// 보여 준 하이라이트 후보. 영상이 바뀌면 시각이 어긋나므로 그때의 프로젝트를 함께 둡니다.
    @ObservationIgnored private var offer: (project: VideoEditProject, list: [HighlightCandidate], shown: Range<Int>, vertical: Bool)?
    /// 검토를 기다리는 계획의 원래 요청.
    @ObservationIgnored private var pendingGoal: (request: String, recalled: String?)?
    var photoFaces: [PersonRecognitionService.Reference] = []
    private var photoScanRun: Int?
    /// 더빙을 마친 뒤 이름을 물어볼 화자입니다.
    var unknownSpeakers: [UnknownSpeaker] = []

    @ObservationIgnored var agentTask: Task<Void, Never>?
    /// 내려받은 영상으로 편집 화면을 바꾸는 중입니다. 이때는 대화를 비워도 하던 일을 멈추지 않습니다.
    @ObservationIgnored var keepsWebTask = false
    /// 맞는 영상이 없을 때 고르라고 보여 준 영상입니다.
    @ObservationIgnored var webOffers: [String: URL] = [:]

    func reset() {
        showsChats = false
        historyMode = .rooms
        states.removeAll()
        openRooms.removeAll()
        pendingLesson = nil
        photoFaces = []
        unknownSpeakers = []
        photoScanRun = nil
        upkeep?.cancel()
        upkeep = nil
        store.flush()
        attachedProject = nil
        isPrivate = false
        record = ChatRecord(projectID: UUID())
        askedRequest = nil
        profilePerson = nil
        suggestions = [:]
        lookedUp = []
        production?.stop()
        production = nil
        voice.cancel()
        voice.error = nil
        speaker.stop()
        if !keepsWebTask {
            agentTask?.cancel()
            agentTask = nil
            busy = false
            statusText = ""
            requestID = UUID()
        }
        draft = ""
        messages = []
        pendingTarget = nil
        directorRoles.removeAll()
        checkpoints.removeAll()
        local = nil
        pendingAgent = nil
        review = false
        context = []
        insights = []
        dismissedInsights = []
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

    func say(_ text: String, user: Bool = false, voiceInput: Bool = false, steps: [EditAgentExecutionStep] = [], canUndoAction: Bool = false, options: [String] = [], people: [PersonIndex.Entry] = [], findsNames: Bool = false, chats: [UUID] = []) {
        var message = Message(user: user, text: text, steps: steps, canUndoAction: canUndoAction, options: options, people: people, findsNames: findsNames, chats: chats)
        message.voiceInput = user ? voiceInput : (record.turns.last(where: \.user)?.voiceInput == true)
        messages.append(message)
        if user && record.turns.isEmpty && !record.isRenamed { record.title = "" }
        var turn = ChatTurn(id: message.id, user: user, text: text, date: message.date, steps: steps.map { .init(summary: $0.summary, succeeded: $0.succeeded, detail: $0.detail) },
                               options: options, people: people.map(\.id), chats: chats)
        turn.voiceInput = message.voiceInput
        record.append(turn)
        if !isPrivate {
            if !user, store.memory.isOn { store.memory.digest(&record) }
            store.save(record)
            if user { trackRoom() }
        }
        if !user && speakReplies {
            speaker.speak(text)
        }
    }

    // MARK: 새 채팅·지난 대화

    /// 지금 영상에 맞는 대화를 엽니다. 이 영상에서 나눈 마지막 대화가 있으면 이어서 보여 줍니다.
    func attach(_ editor: VideoEditorModel) {
        let id = editor.project.id
        sourcePath = (editor.primarySourceURL?.path(percentEncoded: false)) ?? editor.project.clips.first?.sourcePath
        guard attachedProject != id else { return }
        attachedProject = id
        // 예전 버전의 '편집 기준 기억'을 새 기억으로 옮깁니다.
        var old = memory(id)
        if !old.brief.isEmpty {
            store.memory.add(ChatMemoryItem(text: old.brief, projectID: id, sourcePath: sourcePath))
            old.brief = ""
            save(old, id)
        }
        guard messages.isEmpty, !isPrivate else { return }
        let last = store.chats.first(where: { isThisVideo($0) })
        let layout = store.layout(id) ?? last.flatMap { store.layout($0.projectID) }
        var seen = Set<UUID>()
        openRooms = (layout?.ids ?? []).filter { seen.insert($0).inserted && store.chat($0) != nil }
        if let selected = layout?.selected.flatMap({ store.chat($0) }) ?? openRooms.last.flatMap({ store.chat($0) }) ?? (layout == nil ? last : nil) {
            show(selected, editor: editor)
        } else {
            record = ChatRecord(projectID: id, sourcePath: sourcePath)
        }
    }

    private func trackRoom() {
        guard !isPrivate, let project = attachedProject, store.chat(record.id) != nil else { return }
        if !openRooms.contains(record.id) { openRooms.append(record.id) }
        store.saveLayout(.init(ids: openRooms, selected: record.id), project: project)
    }

    private func nameEmptyRoom() {
        let titles = Set(store.chats.filter { isThisVideo($0) }.map(\.title))
        var number = 1
        while titles.contains("채팅방 \(number)") { number += 1 }
        record.title = "채팅방 \(number)"
        store.save(record)
        trackRoom()
    }

    func createRoom(_ editor: VideoEditorModel, app: AppModel) {
        guard canSwitchChat, !editor.isRunningAIEdit else { return }
        attach(editor)
        startNewChat(editor, app: app)
        nameEmptyRoom()
    }

    func closeRoom(_ id: UUID, editor: VideoEditorModel, app: AppModel) {
        guard let index = openRooms.firstIndex(of: id), canSwitchChat, !editor.isRunningAIEdit, let project = attachedProject else { return }
        openRooms.remove(at: index)
        if id == record.id {
            if openRooms.isEmpty {
                startNewChat(editor, app: app)
            } else {
                openChat(openRooms[min(index, openRooms.count - 1)], editor: editor, app: app)
            }
        }
        store.saveLayout(.init(ids: openRooms, selected: openRooms.contains(record.id) ? record.id : openRooms.last), project: project)
    }

    private func parkRoom(_ editor: VideoEditorModel) {
        guard !isPrivate else { return }
        if store.chat(record.id) == nil, local != nil || pendingAgent != nil || editor.pendingAIPlan != nil || production != nil {
            nameEmptyRoom()
        }
        guard store.chat(record.id) != nil else { return }
        states[record.id] = RoomState(dictatedText: dictatedText, messages: messages, proposal: local, agent: pendingAgent, target: pendingTarget,
            lesson: pendingLesson, roles: directorRoles, suggestions: suggestions, lookedUp: lookedUp, context: context,
            production: production, plan: editor.pendingAIPlan, source: editor.pendingSource,
            seconds: editor.pendingTarget, cues: editor.reviewCues)
    }

    var canSwitchChat: Bool { !busy && production?.busy != true && voice.state == .idle }

    /// 새 채팅. 지금 대화는 목록에 남고, 그 대화에서 기억할 것을 정리합니다.
    func startNewChat(_ editor: VideoEditorModel, app: AppModel, isPrivate secret: Bool = false) {
        guard canSwitchChat, !editor.isRunningAIEdit else { return }
        attach(editor)
        parkRoom(editor)
        clearScreen(editor)
        isPrivate = secret
        record = ChatRecord(projectID: editor.project.id, sourcePath: sourcePath)
        tidyUp(editor: editor, app: app)
    }

    func openChat(_ id: UUID, editor: VideoEditorModel, app: AppModel) {
        guard canSwitchChat, !editor.isRunningAIEdit, id != record.id || isPrivate, let chat = store.chat(id) else { return }
        parkRoom(editor)
        clearScreen(editor)
        isPrivate = false
        show(chat, editor: editor)
        tidyUp(editor: editor, app: app)
    }

    func deleteChat(_ id: UUID, editor: VideoEditorModel) {
        guard id != record.id || canSwitchChat else { return }
        upkeep?.cancel()
        openRooms.removeAll { $0 == id }
        states[id] = nil
        store.delete(id)
        guard id == record.id else { return }
        clearScreen(editor)
        record = ChatRecord(projectID: editor.project.id, sourcePath: sourcePath)
    }

    func updateChat(_ id: UUID, _ change: (inout ChatRecord) -> Void) {
        guard var chat = store.chat(id) else { return }
        change(&chat)
        store.save(chat)
        if id == record.id { change(&record) }
    }

    /// 지금 대화가 다른 영상에서 나눈 것이면 그 영상 이름.
    var otherVideoName: String? {
        guard !messages.isEmpty, attachedProject != nil, !isThisVideo(record) else { return nil }
        return record.projectName
    }

    /// 지금 프로젝트의 대화인지. 같은 영상의 다른 프로젝트에서 나눈 대화는 섞지 않습니다.
    func isThisVideo(_ chat: ChatRecord) -> Bool {
        attachedProject.map { EditProjectLibrary.shared.shares(owner: chat.projectID, ownerPath: chat.sourcePath, with: $0, path: sourcePath) } ?? false
    }

    private static func applies(_ item: ChatMemoryItem, to project: UUID, sourcePath: String?) -> Bool {
        item.projectID.map { EditProjectLibrary.shared.shares(owner: $0, ownerPath: item.sourcePath, with: project, path: sourcePath) } ?? true
    }

    private func show(_ chat: ChatRecord, editor: VideoEditorModel) {
        record = chat
        trackRoom()
        draft = store.draft(chat.id)
        if let state = states.removeValue(forKey: chat.id) {
            dictatedText = state.dictatedText
            messages = state.messages
            local = state.proposal
            pendingAgent = state.agent
            pendingTarget = state.target
            pendingLesson = state.lesson
            directorRoles = state.roles
            suggestions = state.suggestions
            lookedUp = state.lookedUp
            context = state.context
            production = state.production
            if let plan = state.plan, let source = state.source {
                editor.stageAIPlan(plan, for: source, target: state.seconds, cues: state.cues)
            }
        } else {
            messages = chat.turns.map { turn in
                var message = Message(id: turn.id, user: turn.user, text: turn.text,
                    steps: turn.steps.map { .init(summary: $0.summary, succeeded: $0.succeeded, detail: $0.detail) },
                    canUndoAction: checkpoints[turn.id] != nil, options: turn.options,
                    people: turn.people.map { .init(id: $0, name: "", spans: [], seconds: 0) }, chats: turn.chats)
                message.voiceInput = turn.voiceInput == true
                message.date = turn.date
                return message
            }
        }
        // 되묻고 끝난 대화면 그 질문의 원래 요청을 이어받습니다.
        if chat.turns.last?.options.isEmpty == false { askedRequest = chat.turns.last(where: \.user)?.text }
    }

    private func clearScreen(_ editor: VideoEditorModel) {
        switchingRoom = true
        defer { switchingRoom = false }
        suggestions = [:]
        lookedUp = []
        photoFaces = []
        production?.stop()
        production = nil
        speaker.stop()
        draft = ""
        messages = []
        local = nil
        pendingAgent = nil
        pendingTarget = nil
        pendingLesson = nil
        pendingGoal = nil
        offer = nil
        directorRoles.removeAll()
        editor.discardPendingAIPlan()
        askedRequest = nil
        profilePerson = nil
        review = false
        context = []
    }

    // MARK: 기억

    /// 지금 영상에 쓰는 기억.
    var memories: [ChatMemoryItem] {
        guard store.memory.isOn, !isPrivate, let attachedProject else { return [] }
        return store.memory.items.filter { Self.applies($0, to: attachedProject, sourcePath: sourcePath) }
    }

    func isThisVideo(_ item: ChatMemoryItem) -> Bool {
        item.projectID != nil && attachedProject.map { Self.applies(item, to: $0, sourcePath: sourcePath) } == true
    }

    /// 직접 적은 기억을 더합니다.
    @discardableResult
    func addMemory(_ text: String, onlyThisVideo: Bool) -> Bool {
        store.memory.add(ChatMemoryItem(text: text, projectID: onlyThisVideo ? attachedProject : nil, sourcePath: onlyThisVideo ? sourcePath : nil))
    }

    private func remember(_ fact: String, onlyThisVideo: Bool) {
        guard !isPrivate else { say("시크릿 채팅에서는 기억을 남기지 않습니다. 새 채팅에서 말씀해 주세요."); return }
        let added = addMemory(fact, onlyThisVideo: onlyThisVideo)
        say((added ? "기억했습니다: " : "이미 기억하고 있습니다: ") + "‘\(fact)’ · \(onlyThisVideo ? "이 영상에만" : "모든 영상에") 씁니다."
            + (store.memory.isOn ? "" : " 지금은 기억 기능이 꺼져 있어 ‘기억 관리’에서 켜야 적용됩니다."))
    }

    private func run(_ command: ChatMemoryCommand, state: Memory) {
        switch command {
        case .remember(let fact, let video):
            remember(fact, onlyThisVideo: video)
        case .rememberLast(let video):
            // 방금 한 "기억해 줘"를 뺀 마지막 사용자 말.
            guard let last = record.turns.dropLast().last(where: { $0.user && ChatMemoryCommand.parse($0.text) == nil }) else {
                say("무엇을 기억할지 함께 말씀해 주세요. 예: ‘자막은 노란색으로 기억해 줘’"); return
            }
            remember(last.text, onlyThisVideo: video)
        case .forget(let query):
            let pool = store.memory.items.filter { $0.projectID == nil || isThisVideo($0) }
            let found = query.isEmpty ? [] : store.memory.matching(query, among: pool)
            if found.count == 1 {
                store.memory.forget([found[0].id])
                say("잊었습니다: ‘\(found[0].text)’")
            } else if pool.isEmpty {
                say("저장한 기억이 없습니다.")
            } else {
                managesMemory = true
                say(query.isEmpty ? "‘기억 관리’에서 지울 것을 고르거나 모두 지울 수 있습니다."
                    : found.isEmpty ? "‘\(query)’에 맞는 기억을 찾지 못했습니다. ‘기억 관리’에서 골라 지워 주세요." : "맞는 기억이 \(found.count)개입니다. ‘기억 관리’에서 골라 지워 주세요.")
            }
        case .show:
            let mine = store.memory.items.filter { $0.projectID == nil || isThisVideo($0) }
            let disabled = state.choices.keys.filter { (state.choices[$0] ?? 0) < 0 }.sorted()
            let kept = mine.filter { !$0.isMidTerm }, decided = mine.filter(\.isMidTerm)
            var lines = kept.map { "• \($0.text)\($0.projectID == nil ? "" : " (이 영상)")" }
            if !decided.isEmpty { lines += ["이 영상에서 정한 것"] + decided.map { "• \($0.text)" } }
            if lines.isEmpty { lines = ["아직 기억한 것이 없습니다. ‘자막은 노란색으로 기억해 줘’처럼 말씀하시거나, 편하게 대화하면 취향을 알아서 기억합니다."] }
            if !disabled.isEmpty { lines.append("기본 선택 해제 · " + disabled.joined(separator: ", ")) }
            if !state.recent.isEmpty { lines.append("최근 확정 변경 · " + state.recent.joined(separator: ", ")) }
            say(lines.joined(separator: "\n"))
        case .searchChats(let query):
            guard !isPrivate, store.memory.searchesPast else { say(isPrivate ? "시크릿 채팅에서는 지난 대화를 찾지 않습니다." : "‘기억 관리’에서 지난 대화 참고가 꺼져 있습니다."); return }
            let hits = ChatRecall.search(store.chats, query: query, excluding: record.id)
            var seen = Set<UUID>()
            say(hits.isEmpty ? "지난 대화에서 ‘\(query)’을(를) 찾지 못했습니다." : "지난 대화에서 \(hits.count)곳을 찾았습니다.\n" + hits.map { "• ‘\($0.title)’ " + $0.text }.joined(separator: "\n"),
                chats: hits.map(\.chat).filter { seen.insert($0).inserted })
        }
    }
    /// 기억 관리 창.
    var managesMemory = false

    /// 끝난 대화와 지금 대화에서 앞으로도 쓸 취향을 골라 기억하고, 길어진 대화의 앞부분을 요약합니다. 편집에는 손대지 않습니다.
    func tidyUp(editor: VideoEditorModel, app: AppModel) {
        guard !isPrivate || !store.chats.isEmpty else { return }
        upkeep?.cancel()
        upkeep = Task { [weak self, weak editor, weak app] in
            guard let self, let editor, let app else { return }
            self.isUpdatingMemory = true
            defer { self.isUpdatingMemory = false }
            if self.store.memory.isOn {
                // 나중에 정한 것이 이기도록 오래된 대화부터 봅니다.
                for chat in self.store.chats.prefix(20).reversed() where (chat.decided ?? 0) < chat.turns.count {
                    self.updateChat(chat.id) { self.store.memory.digest(&$0) }
                }
                for chat in self.store.chats.prefix(20) where chat.memorized < chat.turns.count {
                    guard !Task.isCancelled else { return }
                    await self.memorize(chat, editor: editor, app: app)
                }
            }
            guard !Task.isCancelled, !self.isPrivate else { return }
            await self.summarize(editor: editor, app: app)
        }
    }

    private func memorize(_ chat: ChatRecord, editor: VideoEditorModel, app: AppModel) async {
        let end = chat.turns.count
        let fresh = chat.turns[min(chat.memorized, end)..<end].filter { $0.user && ChatRecall.isLasting($0.text) }.suffix(12)
        func done() { updateChat(chat.id) { $0.memorized = max($0.memorized, end) } }
        guard !fresh.isEmpty else { done(); return }
        let says = fresh.map(\.text)
        let known = store.memory.items.filter { !$0.isMidTerm && Self.applies($0, to: chat.projectID, sourcePath: chat.sourcePath) }.suffix(30).map { $0 }
        let raw = try? await EditAgentService.complete(instructions: ChatRecall.memoryInstructions, prompt: ChatRecall.memoryPrompt(says: says, known: known),
                                                       schema: ChatRecall.memorySchema, editor: editor, app: app)
        // 멈췄거나 모델을 쓸 수 없으면 다음에 다시 봅니다. 그 사이 대화가 지워졌을 수도 있습니다.
        guard !Task.isCancelled, let raw, let facts = ChatRecall.learned(from: raw, says: says, known: known), store.chat(chat.id) != nil, store.memory.isOn else { return }
        for fact in facts {
            let video = says[fact.from].range(of: "(?:이|이번) ?(?:영상|프로젝트|작품|편)", options: .regularExpression) != nil
            store.memory.add(ChatMemoryItem(text: fact.text, projectID: video ? chat.projectID : nil, sourcePath: video ? chat.sourcePath : nil, chatID: chat.id), replacing: fact.replaces)
        }
        done()
    }

    private func summarize(editor: VideoEditorModel, app: AppModel) async {
        let end = ChatRecall.history(record, request: "", budget: EditAgentService.historyBudget(editor)).omitted
        let id = record.id
        // 조금씩 넘칠 때마다 요약하지 않고 여섯 마디가 모이면 합니다.
        while !Task.isCancelled, record.id == id, end - record.summarized >= 6 {
            let part = ChatRecall.summaryPrompt(record, upTo: end, budget: 5000)
            guard let raw = try? await EditAgentService.complete(instructions: ChatRecall.summaryInstructions, prompt: part.text, maximumTokens: 900,
                                                                 schema: ChatRecall.summarySchema, editor: editor, app: app),
                  !Task.isCancelled, let text = ChatRecall.summary(from: raw), record.id == id else { return }
            updateChat(id) { $0.summary = ChatRecall.joined($0.summary, text); $0.summarized = part.through }
        }
    }

    func mic(_ editor: VideoEditorModel, app: AppModel) {
        if voice.state != .idle {
            voice.finishForReview()
            return
        }
        speaker.stop()
        editor.pause()
        let prefix = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        voice.start(
            autoFinishOnSilence: handsFreeVoice,
            onText: { [weak self] text in
                self?.receiveDictation(prefix.isEmpty ? text : prefix + " " + text)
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
        if photoScanRun == editor.personScanRun { editor.cancelPersonScan() }
        photoScanRun = nil
        photoFaces = []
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
            let goal = enabled.count == pending.actions.count ? pendingGoal : nil
            pendingGoal = nil
            let lesson = enabled.count == pending.actions.count && pending.rawJSON != nil ? pendingLesson : nil
            pendingLesson = nil
            var factual = false
            if case .llmAgent = pending.source { factual = votes.isEmpty }
            runAgentActions(enabled, replyPrefix: factual ? "" : votes.isEmpty ? pending.reply : "선택한 감독 제안을 적용했습니다.", on: e, app: app, target: target, votes: votes, lesson: lesson, factual: factual, goal: factual ? goal : nil)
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

    private func highlight(_ text: String, editor: VideoEditorModel, app: AppModel, named: [PersonIndex.Entry]) {
        let source = editor.project
        guard !source.clips.isEmpty else { say("하이라이트를 만들 영상을 타임라인에 추가해 주세요."); return }
        let compact = text.filter { !$0.isWhitespace }
        if compact.range(of: "선택한|초부터|초까지|분부터|분까지|여기만|번째클립", options: .regularExpression) != nil {
            say("하이라이트는 타임라인 전체 또는 색인된 인물의 등장 구간에서 만들 수 있습니다. 범위를 다시 지정해 주세요.")
            return
        }
        let focus = named.flatMap(\.spans).filter { $0.track == 1 }
        if focus.isEmpty && (!named.isEmpty || compact.range(of: "인물[0-9]|이사람|중심으로|위주로|만나오는", options: .regularExpression) != nil) {
            say("대상 인물의 V1 등장 구간을 확인할 수 없습니다. 인물 목록에서 이름을 확인한 뒤 ‘인물 1 하이라이트 만들어줘’처럼 요청해 주세요.")
            return
        }
        if let seconds = ChatHighlight.seconds(text), seconds >= source.totalDuration {
            say("원본보다 짧은 하이라이트 길이를 지정해 주세요."); return
        }
        let id = UUID()
        requestID = id
        busy = true
        statusText = "하이라이트에 쓸 장면과 대사를 분석하는 중…"
        agentTask = Task { [weak self, weak editor] in
            guard let self, let editor else { return }
            defer { if self.requestID == id { self.busy = false; self.statusText = "" } }
            let current = await FootageIndexService.isCurrent(source)
            guard self.requestID == id, !Task.isCancelled else { return }
            guard editor.project == source else { self.say("영상이 변경되었습니다. 다시 요청해 주세요."); return }
            var analysis = source
            if !current {
                do {
                    analysis.footageIndex = try await FootageIndexService.build(project: source, vision: nil,
                        analyzeSounds: editor.classifySceneSounds, highlightsOnly: true) { [weak self] message in
                            if self?.requestID == id { self?.statusText = "하이라이트 · " + message }
                        }
                } catch {
                    if self.requestID == id, !Task.isCancelled { self.say("장면 분석을 완료하지 못했습니다. " + error.localizedDescription) }
                    return
                }
            }
            guard self.requestID == id, !Task.isCancelled else { return }
            let snapshot = source
            guard editor.project == source else { self.say("분석 중 편집이 바뀌었습니다. 다시 요청해 주세요."); return }
            self.statusText = "하이라이트 구간을 고르는 중…"
            let job = Task.detached(priority: .userInitiated) { [analysis] in ChatHighlight.ranges(analysis, request: text, focus: focus) }
            let ranges = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
            guard self.requestID == id, !Task.isCancelled else { return }
            guard editor.project == snapshot else { self.say("편집이 변경되었습니다. 다시 요청해 주세요."); return }
            guard !ranges.isEmpty else { self.say("사용할 수 있는 하이라이트 장면을 찾지 못했습니다."); return }
            let length = ranges.reduce(0) { $0 + $1.duration }
            let subject = named.isEmpty ? "" : named.map(\.name).joined(separator: "·") + " "
            let summary = "\(subject)하이라이트 · \(ranges.count)구간 · 약 \(Int(length.rounded()))초"
            self.pendingAgent = nil
            self.pendingTarget = nil
            self.local = nil
            editor.stageAIPlan(.init(summary: summary, operations: [.init(kind: .keepRanges(ranges), reason: "장면 품질과 대사, 주요 반응을 고려해 원래 순서로 구성")], engineLabel: "하이라이트 편집"), for: snapshot)
            self.say(summary + " 편집안을 만들었습니다. 선택한 구간만 남깁니다. ‘검토’로 확인하거나 ‘적용’으로 타임라인에 반영하세요.")
        }
    }

    private static let makeSuffix = "번으로 만들기"

    /// 재밌는 부분·쇼츠: 대사와 장면에서 후보를 추리고, 모델이 있으면 읽고 고르게 합니다. 자르는 것은 사용자가 고른 뒤입니다.
    private func offerHighlights(_ text: String, _ wish: HighlightRequest, editor: VideoEditorModel, app: AppModel, named: [PersonIndex.Entry]) {
        let source = editor.project
        guard !source.clips.isEmpty else { say("먼저 타임라인에 영상을 추가해 주세요."); return }
        if let seconds = wish.seconds, seconds >= source.totalDuration - 0.5 {
            say("영상이 \(Int(source.totalDuration.rounded()))초라서 \(Int(seconds))초짜리를 고를 수 없습니다. 더 짧은 길이를 말해 주세요."); return
        }
        let focus = named.flatMap(\.spans).filter { $0.track == 1 }
        let id = UUID()
        requestID = id
        busy = true
        statusText = "\(wish.mood.rawValue) 부분을 찾는 중…"
        agentTask?.cancel()
        agentTask = Task { [weak self, weak editor, weak app] in
            guard let self, let editor, let app else { return }
            defer { if self.requestID == id { self.busy = false; self.statusText = "" } }
            var analysis = source
            var heard = true
            if await !FootageIndexService.isCurrent(source) {
                do {
                    analysis.footageIndex = try await FootageIndexService.build(project: source, vision: nil,
                        analyzeSounds: editor.classifySceneSounds, highlightsOnly: true) { [weak self] message in
                            if self?.requestID == id { self?.statusText = "후보 찾기 · " + message }
                        }
                } catch {
                    // 장면을 못 읽어도 대사만으로 고를 수 있습니다.
                    guard self.requestID == id, !Task.isCancelled else { return }
                    analysis.footageIndex = nil
                    heard = false
                }
            }
            guard self.requestID == id, !Task.isCancelled else { return }
            let job = Task.detached(priority: .userInitiated) { [analysis] in HighlightPicker.candidates(analysis, request: wish, focus: focus) }
            var list = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
            guard self.requestID == id, !Task.isCancelled else { return }
            if list.count > 1, list.contains(where: { !$0.lines.isEmpty }) {
                self.statusText = "후보 \(list.count)개를 읽고 고르는 중…"
                let ask = HighlightPicker.prompt(list, request: text)
                if let reply = try? await EditAgentService.complete(instructions: ask.system, prompt: ask.user, maximumTokens: 300, schema: HighlightPicker.schema, editor: editor, app: app) {
                    list = HighlightPicker.ranked(list, reply: reply)
                }
            }
            guard self.requestID == id, !Task.isCancelled else { return }
            guard editor.project == source else { self.say("찾는 동안 편집이 바뀌었습니다. 다시 요청해 주세요."); return }
            guard !list.isEmpty else {
                self.say(named.isEmpty ? "고를 만한 구간을 찾지 못했습니다. 영상이 너무 짧거나 대사와 장면 정보가 없습니다." : "\(named.map(\.name).joined(separator: "·")) 중심으로 고를 만한 구간을 찾지 못했습니다."); return
            }
            self.pendingAgent = nil
            self.pendingTarget = nil
            self.local = nil
            editor.discardPendingAIPlan()
            self.offer = (source, list, 0..<min(3, list.count), wish.vertical)
            let note = !heard ? "\n장면을 분석하지 못해 대사만 보고 골랐습니다." : list.allSatisfy(\.lines.isEmpty) ? "\n대사가 없어 소리와 화면만 보고 골랐습니다. 자막을 만들면 더 잘 고를 수 있습니다." : ""
            self.showOffer("\(wish.mood.rawValue) 부분 후보 \(min(3, list.count))개입니다." + note)
        }
    }

    private func showOffer(_ title: String) {
        guard let offer else { return }
        let list = Array(offer.list[offer.shown])
        say(title + "\n" + HighlightPicker.describe(list, from: offer.shown.lowerBound + 1)
            + "\n\n고르면 그 구간만 \(offer.vertical ? "남기고 9:16 세로로 바꿉니다" : "남깁니다"). ⌘Z로 되돌릴 수 있습니다. ‘\(offer.shown.lowerBound + 1)번 보여줘’라고 하면 먼저 재생합니다.",
            options: offer.shown.map { "\($0 + 1)" + Self.makeSuffix } + (offer.shown.upperBound < offer.list.count ? ["다른 후보 보기"] : []))
    }

    private func choose(_ choice: HighlightPicker.Choice, editor: VideoEditorModel, app: AppModel) {
        guard let offer, offer.project == editor.project else {
            offer = nil
            say("후보를 고른 뒤 영상이 바뀌었거나 후보가 사라졌습니다. ‘재밌는 부분 골라줘’처럼 다시 요청해 주세요."); return
        }
        func item(_ n: Int) -> HighlightCandidate? {
            guard n >= 1, n <= offer.shown.upperBound else {
                say("1번부터 \(offer.shown.upperBound)번까지 있습니다."); return nil
            }
            return offer.list[n - 1]
        }
        switch choice {
        case .more:
            let next = offer.shown.upperBound..<min(offer.list.count, offer.shown.upperBound + 3)
            guard !next.isEmpty else { showOffer("다른 후보가 더 없습니다."); return }
            self.offer?.shown = next
            showOffer("다른 후보입니다.")
        case .preview(let n):
            guard let item = item(n) else { return }
            editor.seek(to: item.start)
            editor.play()
            showOffer("\(n)번을 \(FootageIndexer.clock(item.start))부터 재생합니다.")
        case .make(let n):
            guard let item = item(n) else { return }
            self.offer = nil
            runAgentActions([.init(kind: .keepRange(start: item.start, end: item.end))] + (offer.vertical ? [.init(kind: .setAspectRatio(.shortForm9x16))] : []),
                            replyPrefix: "", on: editor, app: app, target: EditRequestTarget(editor), factual: true, chosen: true)
        }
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
        let brief = memories.map(\.text).joined(separator: " ")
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
                let plan = EditDirector.plan(snapshot, brief: text + " " + brief, choices: state.choices)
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

    func inspectVideo(editor: VideoEditorModel, full: Bool, app: AppModel, vision: Bool = false) {
        guard canSwitchChat, !editor.isRunningAIEdit, !editor.isExporting else { return }
        guard !editor.project.clips.isEmpty else { say("먼저 V1에 영상을 넣어 주세요."); return }
        let target = EditRequestTarget(editor)
        let id = UUID()
        requestID = id
        busy = true
        statusText = vision ? "영상 LLM · 장면별 편집 정보 분석 중…" : full ? "V1 전체 장면과 화면 글자 분석 중…" : "영상 정보 확인 중…"
        agentTask = Task { [weak self, weak editor] in
            guard let self, let editor else { return }
            defer { if self.requestID == id { self.busy = false; self.statusText = "" } }
            if full {
                editor.buildFootageIndex(appModel: app, localOnly: !vision, agentVision: vision)
                await editor.aiEditTask?.value
                guard self.requestID == id, !Task.isCancelled else { return }
                if let error = editor.aiEditErrorMessage { self.say(error); return }
            }
            let snapshot = editor.project
            var original = target.project
            original.footageIndex = snapshot.footageIndex
            guard snapshot == original else { self.say("편집이 바뀌었습니다. 다시 요청해 주세요."); return }
            do {
                let info = try await FootageIndexService.agentEvidence(project: snapshot, query: "영상 정보", time: target.time,
                    selection: target.selection, people: editor.recognizedPeople, profile: editor.lastSignalProfile, budget: 1200)
                guard self.requestID == id, !Task.isCancelled else { return }
                guard editor.project == snapshot else { self.say("분석 중 타임라인이 변경되었습니다."); return }
                let dialogue = EditAgentGrounding.transcript(of: snapshot).count
                var intro = "V1 클립 \(snapshot.clips.count)개 · \(VideoEditorModel.formatTimestamp(snapshot.totalDuration)) · 대사 \(dialogue)줄"
                if let index = info.project.footageIndex {
                    let textCount = index.timelineText(for: snapshot).count
                    intro += "\n화면 글자 \(textCount)건 · ‘화면 글자 검색 단어’로 찾을 수 있습니다."
                    let count = index.cards.filter { $0.editCue != nil }.count
                    if count > 0 {
                        intro += "\n\(index.visionLabel) · \(index.cards.count)개 장면 중 \(count)개 분석"
                        if count < index.cards.count { intro += " · 나머지는 기기 분석 결과" }
                        intro += "\n다음 편집 요청에서 관련 장면을 자동으로 참고합니다."
                    }
                }
                let hint = info.project.footageIndex == nil ? "\n‘영상 전체 분석’으로 장면과 화면 글자를 더 자세히 확인할 수 있습니다." : ""
                self.say(intro + "\n" + info.block + hint)
            } catch {
                if self.requestID == id && !Task.isCancelled { self.say(error.localizedDescription) }
            }
        }
    }

    @ObservationIgnored private var waitsForPeople = false

    func submit(_ e: VideoEditorModel, app: AppModel) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, voice.state == .idle, !busy, !e.isRunningAIEdit, !e.isExporting else { return }
        // 저장된 인물 기록을 읽는 중이면 다 읽은 뒤에 보냅니다. 먼저 보내면 이미 찾아 둔 인물을 모른 채 답합니다.
        if e.isLoadingPersonScans {
            guard !waitsForPeople else { return }
            waitsForPeople = true
            let projectID = e.project.id
            Task { [weak self, weak e, weak app] in
                await e?.waitForPersonScans()
                guard let self else { return }
                self.waitsForPeople = false
                guard let e, let app, e.project.id == projectID else { return }
                self.submit(e, app: app)
            }
            return
        }
        planningStages = []
        let spoken = dictatedText == draft
        let photoCommand = text.filter { !$0.isWhitespace && !".!?".contains($0) }
        if ["음성대화목록", "음성대화목록보여줘", "음성대화기록", "전체대화목록","대화목록","채팅기록"].contains(photoCommand) {
            draft = ""
            historyMode = photoCommand.hasPrefix("음성") ? .voice : .all
            showsChats = true
            return
        }
        if photoCommand.firstMatch(of: /^(?:사진|이미지)(?:으로|로)(?:이)?(?:인물|사람|얼굴)(?:을)?(?:찾기|검색|찾아줘|찾아주세요|검색해줘)$/) != nil {
            draft = ""
            choosePersonPhoto(e)
            return
        }
        photoFaces = []
        attach(e)
        upkeep?.cancel()
        draft = ""
        voice.error = nil
        speaker.stop()
        say(text, user: true, voiceInput: spoken)
        if let told = SpeakerBank.naming(text), let speaker = unknownSpeakers.first(where: { $0.id == told.speaker }) {
            Task { await name(speaker, as: told.name, in: e) }
            return
        }
        if photoCommand.lowercased().wholeMatch(of: /(?:영상|동영상)?(?:분석용|분석)?(?:비전llm|llm|vlm|비전모델)(?:으로|로)?(?:영상|동영상)?(?:을|를)?(?:전체)?분석(?:해줘|해주세요|시작)?/) != nil {
            inspectVideo(editor: e, full: true, app: app, vision: true)
            return
        }
        if let inspection = EditFeatureWiki.Inspection.match(photoCommand) {
            inspectVideo(editor: e, full: inspection != .overview, app: app)
            return
        }
        if photoCommand.hasPrefix("화면글자검색") || photoCommand == "화면글자목록" {
            let query = String(photoCommand.dropFirst(6))
            guard let index = e.project.footageIndex, index.covers(e.project) else {
                say("먼저 ‘화면 글자 분석’을 실행하세요.")
                return
            }
            var seen = Set<String>()
            let hits = index.timelineText(for: e.project).filter {
                (query.isEmpty || $0.sample.text.filter { !$0.isWhitespace }.localizedCaseInsensitiveContains(query)) &&
                seen.insert("\(Int($0.time))-\($0.sample.text)").inserted
            }
            let lines = hits.prefix(20).map { "\(VideoEditorModel.formatTimestamp($0.time)) · \($0.sample.text)" }
            say(lines.isEmpty ? "일치하는 글자가 없습니다. 이전 분석 결과라면 ‘화면 글자 분석’을 다시 실행하세요." :
                "화면 글자 \(hits.count)건 중 \(lines.count)건\n" + lines.joined(separator: "\n"))
            return
        }
        var target = EditRequestTarget(e)
        let key = e.project.id
        let state = memory(key)
        if let command = text.firstMatch(of: /^(?:편집\s*)?기능\s*위키(?:\s+|$)/) {
            let query = String(text[command.range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            say(EditFeatureWiki.manual(query))
            return
        }
        if text == "편집 기억 초기화" {
            UserDefaults.standard.removeObject(forKey: memoryKey(key))
            UserDefaults.standard.removeObject(forKey: EditAgentExampleBank.storageKey)
            learned.removeAll()
            checkpoints.removeAll()
            store.memory.forget(Set(store.memory.items.filter { $0.projectID != nil && Self.applies($0, to: key, sourcePath: sourcePath) }.map(\.id)))
            say("이 영상의 편집 기억을 삭제했습니다. 모든 영상에 쓰는 기억은 ‘기억 관리’에서 지울 수 있습니다."); return
        }
        if text.hasPrefix("편집 기준 기억 ") {
            remember(String(text.dropFirst("편집 기준 기억 ".count)), onlyThisVideo: true); return
        }
        if let command = ChatMemoryCommand.parse(text) {
            run(command, state: state); return
        }
        if let command = PeopleWikiCommand.parse(text) { run(command, editor: e, app: app); return }
        if startWebVideo(text, editor: e, app: app) { return }
        // "지난번에 말한 대로 해줘"처럼 지난 이야기를 가리키면 정해진 말 풀이 대신 기억과 지난 대화를 붙여 모델에게 맡깁니다.
        let known = PersonIndex.entries(people: e.recognizedPeople, in: e.project)
        if EditAgentIntent.readOnlyQuestion(text) || EditAgentIntent.needsScreenTime(text) {
            askModel(text, editor: e, app: app, target: target, state: state)
            return
        }
        if EditFeatureWiki.isHelpQuestion(text), !ChatRecall.refersToPast(text) {
            askModel(text, editor: e, app: app, target: target, state: state, featureHelp: true)
            return
        }
        if let choice = HighlightPicker.choice(text), offer != nil || text.hasSuffix(Self.makeSuffix) {
            choose(choice, editor: e, app: app)
            return
        }
        let wish = HighlightRequest.parse(text)
        if wish != nil || ChatHighlight.requested(text) {
            let named = PersonIndex.mentioned(in: text, entries: known)
            askModel(text, editor: e, app: app, target: target, state: state,
                     candidates: ["원본 장면과 대사를 분석해 요청에 맞는 구간 찾기", "하이라이트 후보 또는 편집 계획을 만들어 검토용으로 제안"]) { [weak self, weak e, weak app] in
                guard let self, let e, let app else { return }
                if let wish { self.offerHighlights(text, wish, editor: e, app: app, named: named) }
                else { self.highlight(text, editor: e, app: app, named: named) }
            }
            return
        }
        if let answer = EditAgentIntent.smallTalk(text) ?? EditAgentIntent.whereAnswer(text, project: e.project) { say(answer); return }
        if followUp(text, editor: e, app: app, target: target) { return }
        let asksPast = ChatRecall.refersToPast(text)
        // 지금 상태를 묻는 말("자막이 몇 개야?")까지 결정으로 답하지 않도록, 중기는 정한 것을 물을 때만 봅니다.
        let answers = ChatRecall.asksDecision(text) ? memories : memories.filter { !$0.isMidTerm }
        if asksPast || (ChatRecall.isQuestion(text) && !answers.isEmpty && !ChatRecall.relevant(answers, to: text).isEmpty && PersonIndex.mentioned(in: text, entries: known).isEmpty) {
            askModel(text, editor: e, app: app, target: target, state: state, recalls: true, answersOnly: ChatRecall.isQuestion(text)); return
        }
        // 취향만 말했으면 편집하지 않고 새겨 둡니다.
        if ChatRecall.isStatement(text) {
            say(isPrivate ? "알겠습니다. 이 대화에서만 참고하겠습니다." : store.memory.isOn ? "알겠습니다. 앞으로 편집할 때 참고하도록 기억하겠습니다." : "알겠습니다. 이 대화에서 참고하겠습니다. 새 채팅에서도 쓰려면 ‘기억 관리’에서 기억을 켜 주세요.")
            tidyUp(editor: e, app: app); return
        }
        // 인물이 누구인지 찾기: 결과는 사용자가 확인해 고르므로 창이나 목록으로 안내합니다.
        let named = PersonIndex.mentioned(in: text, entries: known)
        if let change = PersonLookup.rename(text, entries: known), let person = e.recognizedPeople.first(where: { $0.id == change.id }) {
            e.setPersonProfile(person.id, name: change.name, profile: person.profile)
            say("‘\(person.name)’의 이름을 ‘\(change.name)’(으)로 바꿨습니다. ‘정보 찾기’로 공개 정보도 붙일 수 있습니다.",
                people: PersonIndex.entries(people: e.recognizedPeople.filter { $0.id == person.id }, in: e.project))
            return
        }
        if PersonLookup.isRequest(text, named: !named.isEmpty) {
            let who = !named.isEmpty ? named.map(\.name).joined(separator: ", ") : PersonLookup.asksAboutScreen(text) ? "화면" : nil
            runAgentActions([EditAgentAction(kind: .findPeopleInfo(who: who))], replyPrefix: "", on: e, app: app, target: target)
            return
        }
        if EditAgentIntent.asksForPictures(text) { askModel(text, editor: e, app: app, target: target, state: state); return }
        if EditAgentIntent.asksToPhrase(text) { askModel(text, editor: e, app: app, target: target, state: state); return }
        // 여러 분야가 섞인 요청은 총괄이 담당별로 나눕니다(개발용 스위치가 켜졌을 때만).
        if EditAgentOrchestrator.handles(text, editor: e) {
            askModel(text, editor: e, app: app, target: target, state: state, orchestrated: true); return
        }
        if EditAgentIntent.rewriteInstruction(text) != nil { askModel(text, editor: e, app: app, target: target, state: state); return }
        // 명확한 수치와 대상은 앱에서 후보로 고정하고 모델 검토 후 적용합니다.
        if let actions = EditAgentIntent.direct(text, project: e.project, playhead: target.time) {
            let reply = actions.map(\.summary).joined(separator: ", ")
            handleAgentResponse(.init(reply: reply, actions: actions, source: .localFastParser), on: e, app: app, target: target, request: text); return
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
            let captured = target
            askModel(text, editor: e, app: app, target: captured, state: state,
                     candidates: ["전체 타임라인 구성과 편집 기준 확인", "편집 감독의 작업 목록을 만들어 검토 요청"]) { [weak self, weak e] in
                guard let self, let e else { return }
                self.direct(text, target: captured, editor: e, audit: false)
            }
            return
        }
        if ["품질검수","영상검수","자동검수","자막자동교정"].contains(where: compactRequest.hasPrefix) {
            let captured = target
            askModel(text, editor: e, app: app, target: captured, state: state,
                     candidates: ["영상과 자막 품질 검수", "문제점과 수정 가능 항목을 제안"]) { [weak self, weak e] in
                guard let self, let e else { return }
                self.direct(text, target: captured, editor: e, audit: true)
            }
            return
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
        if compactRequest.contains("장면"), !EditAgentIntent.isMixed(text), compactRequest.range(of: "느리게|빠르게|밝게|어둡게|크게|작게|확대해", options: .regularExpression) == nil, ["찾아줘","찾아","보여줘","검색","검색해줘","찾아주세요"].contains(where: compactRequest.hasSuffix) {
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
            if action == nil, EditAgentIntent.clauseCount(text) == 1 {
                if rest.range(of: "거꾸로|역재생|뒤집어재생", options: .regularExpression) != nil { action = .init(kind: .toggleReverseSelectedClip(enable: rest.range(of: "끄|꺼|해제|취소", options: .regularExpression) == nil)) }
                else if rest.range(of: "흔들|손떨림|안정", options: .regularExpression) != nil { action = .init(kind: .setStabilizationSelectedClip(enabled: rest.range(of: "끄|꺼|해제|취소", options: .regularExpression) == nil, strength: .medium)) }
            }
            // 여기서 풀지 못한 말은 그 클립을 고른 것으로 보고 모델에게 맡깁니다.
            if let action {
                handleAgentResponse(.init(reply: "\(index + 1)번째 클립 · \(action.summary)", actions: [action], source: .localFastParser), on: e, app: app, target: target, request: text)
                return
            }
        }
        if let theme = ProductionTheme.detect(text) {
            askModel(text, editor: e, app: app, target: target, state: state,
                     candidates: ["\(theme.rawValue) 제작 조건 정리", "원본을 유지하고 테마 초안 만들기"]) { [weak self, weak e, weak app] in
                guard let self, let e, let app else { return }
                _ = self.productionRequest(text, editor: e, app: app)
            }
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
            say("‘기능 위키’로 전체 기능을 보고 ‘기능 위키 전환’처럼 검색할 수 있습니다.\n예시: ‘9:16으로 바꾸고 시네마 색감 넣고 잡음 제거해 줘’, ‘여기에 우쉬 효과음 넣어 줘’, ‘예능 템플릿 적용해 줘’, ‘모든 클립에 줌인 전환 넣어 줘’, ‘4K 60fps로 설정해 줘’. 복잡한 편집도 말로 요청하면 대신 실행합니다.")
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

        // "흑돼지를 흑우로 바꿔줘"는 자막에 있는 그 낱말만 바꿉니다.
        if let actions = EditAgentIntent.wordReplacement(text, project: p) {
            handleAgentResponse(.init(reply: "자막 \(actions.count)곳에서 낱말을 바꿨습니다.", actions: actions, source: .localFastParser), on: e, app: app, target: target, request: text)
            return
        }

        // 2) 한국어 파서가 알아낸 작업도 실행 전에 두 단계로 검토합니다.
        let spot = EditAgentIntent.place(text, project: p)
        if let localResponse = EditAgentLocalParser.parse(text, duration: p.totalDuration, playhead: spot ?? t, selection: span, placed: spot != nil) {
            handleAgentResponse(localResponse, on: e, app: app, target: target, request: text)
            return
        }

        // 새 채팅의 첫 말이면 '그거'가 무엇인지 추측하지 않고 묻습니다.
        if EditAgentIntent.pointsAtNothing(text), record.turns.count <= 1 {
            say("무엇을 말씀하시는지 아직 알 수 없습니다. 색감, 자막, 효과음처럼 바꿀 것을 함께 말해 주세요."); return
        }

        // 이 채팅에서 실제로 한 편집이 없으면 "똑같이"가 무엇인지 짐작하지 않습니다.
        if EditAgentIntent.repeatsPrevious(text), !messages.contains(where: { $0.steps.contains(where: \.succeeded) }) {
            say("앞서 실행한 편집이 없어 무엇을 똑같이 할지 알 수 없습니다. 바꿀 것을 함께 말해 주세요."); return
        }

        // 3) 복합/창의적 자연어 요청 -> LLM Tool-Calling 에이전트 호출
        askModel(text, editor: e, app: app, target: target, state: state)
    }

    /// 지금까지 알아낸 인물. 모델이 색인할지 정보를 찾을지 스스로 정하는 데 씁니다.
    private func askModel(_ text: String, editor e: VideoEditorModel, app: AppModel, target: EditRequestTarget, state: Memory, recalls: Bool = false, answersOnly: Bool = false, featureHelp: Bool = false,
                          candidates: [String] = [], orchestrated: Bool = false, approved: (@MainActor () -> Void)? = nil) {
        let id = UUID()
        let learnedBlock = isPrivate ? nil : EditAgentExampleBank.promptBlock(EditAgentExampleBank.relevant(to: text, in: examples))
        let hits = recalls && !isPrivate && store.memory.searchesPast ? ChatRecall.search(store.chats, query: text, excluding: record.id) : []
        let used = ChatRecall.recall(memories, for: text, in: record, budget: EditAgentService.historyBudget(e))
        store.memory.touch(Set(used.map(\.id)))
        let recalled = ChatRecall.block(memories: used, hits: hits)
        let conversation = record
        if answersOnly, recalled == nil, conversation.turns.count <= 1 {
            say(isPrivate ? "시크릿 채팅에서는 기억과 지난 대화를 쓰지 않습니다. 새 채팅에서 물어봐 주세요." : "그 내용은 기억이나 지난 대화에서 찾지 못했습니다. 알려 주시면 기억하겠습니다."); return
        }
        requestID = id
        busy = true
        statusText = "AI 편집 에이전트가 요청을 분석하고 있습니다…"

        agentTask?.cancel()
        agentTask = Task { [weak self, weak e, weak app] in
            guard let self, let e, let app else { return }
            do {
                var response = orchestrated ? try await EditAgentOrchestrator.plan(request: text, target: target, editor: e, appModel: app) { [weak self] stage in
                    guard let self, self.requestID == id else { return }
                    self.planningStages.append(stage)
                    self.statusText = stage
                } : try await EditAgentService.planWithLLM(
                    userRequest: text, target: target,
                    editor: e,
                    appModel: app,
                    conversation: conversation,
                    recalled: recalls && ChatRecall.isVague(text) ? recalled : nil,
                    answersOnly: answersOnly,
                    featureHelp: featureHelp,
                    extraBlocks: [learnedBlock, recalled].compactMap { $0 },
                    candidateSteps: candidates,
                    onLookup: { [weak self] tools in
                        guard let self, self.requestID == id else { return }
                        if let stage = tools.first { self.planningStages.append(stage) }
                        if tools.first == "direction" { self.statusText = "1단계 · 위키와 요청을 바탕으로 다음 행동 판단 중…"; return }
                        if tools.first == "details" { self.statusText = "2단계 · 세부 작업 \(tools.last ?? "")개 계획 및 검토 중…"; return }
                        if tools.first == "video_context" { self.statusText = tools.dropFirst().joined(separator: " · ") + " 확인 중…"; return }
                        if tools.first == "planning" { self.statusText = "영상 근거를 바탕으로 편집 계획 작성 중…"; return }
                        if tools.first == "feature_wiki" {
                            let matches = tools.dropFirst().joined(separator: " · ")
                            self.statusText = matches.isEmpty ? "기능 위키 전체 목록 확인 중…" : "기능 위키 · " + matches
                            return
                        }
                        let names = tools.map { ["search_transcript": "대사", "find_shots": "샷", "list_clips": "클립 목록", "review_edit": "편집 점검", "repair": "답 고치기"][$0] ?? $0 }
                        self.statusText = "\(Set(names).sorted().joined(separator: "·")) 찾아보는 중…"
                    }
                )
                guard self.requestID == id, self.record.id == conversation.id, !Task.isCancelled else { return }
                // 지난 이야기를 가리킨 말은 그 말만으로는 뜻이 없으므로 비슷한 요청의 예시로 남기지 않습니다.
                if recalls { response.rawJSON = nil }
                self.busy = false
                self.statusText = ""
                if let approved {
                    guard self.record.id == conversation.id, e.project == target.project, !Task.isCancelled else {
                        self.say("계획 중 편집 대상이 변경되어 실행하지 않았습니다."); return
                    }
                    guard !candidates.isEmpty, response.reviewedSteps == candidates else {
                        self.say("실행 보류 · " + response.reply); return
                    }
                    approved()
                    return
                }
                if featureHelp || EditAgentIntent.readOnlyQuestion(text) { self.say(response.reply); return }
                self.handleAgentResponse(response, on: e, app: app, target: target, request: text, recalled: recalls && ChatRecall.isVague(text) ? recalled : nil)
                self.tidyUp(editor: e, app: app)
            } catch is CancellationError {
                guard self.requestID == id else { return }
                self.busy = false
                self.statusText = ""
            } catch {
                guard self.requestID == id else { return }
                self.busy = false
                self.statusText = ""
                if featureHelp {
                    self.say("모델 응답을 받지 못해 기능 위키를 표시합니다.\n" + EditFeatureWiki.manual(text))
                    return
                }
                self.say("AI 에이전트 호출 실패: \(error.localizedDescription)")
            }
        }
    }

    private static func reviewSteps(_ actions: [EditAgentAction], project: VideoEditProject, request: String) -> [String] {
        lazy var placements = EditTimelineEngine.clipPlacements(in: project.clips)
        lazy var lines = EditEvidenceSource.route(request).contains(.dialogue) ? EditAgentGrounding.transcript(of: project) : []
        return actions.map { action in
            switch action.kind {
            case .cutRange(let start, let end), .keepRange(let start, let end), .setSpeedRange(let start, let end, _):
                func matches(_ a: Double, _ b: Double) -> Bool { abs(start - a) < 0.01 && abs(end - b) < 0.01 }
                var facts = [action.summary]
                if matches(0, project.totalDuration) { facts.append("영상 전체") }
                if let place = placements.first(where: { matches($0.timelineStart, $0.timelineEnd) }) {
                    facts.append("\(place.clipIndex + 1)번째 클립 전체")
                }
                if let line = lines.first(where: { matches($0.start, $0.end) }) {
                    facts.append("일치하는 대사 ‘\(line.text.prefix(50))’")
                }
                return facts.joined(separator: " · ")
            default: return action.summary
            }
        }
    }

    private func handleAgentResponse(_ response: EditAgentResponse, on editor: VideoEditorModel, app: AppModel, target: EditRequestTarget, request: String, recalled: String? = nil, reviewed: Bool = false) {
        guard editor.project == target.project else { say("계획 중 프로젝트가 바뀌었습니다. 다시 요청하세요."); return }
        var target = target
        if let index = response.clipIndex, editor.clipPlacements.indices.contains(index) {
            target.clip = editor.clipPlacements[index].clip.id
            target.time = editor.clipPlacements[index].timelineStart
        }
        if !reviewed, response.source == .localFastParser, response.question == nil,
           response.actions.contains(where: \.mutatesProject),
           !EditAgentLocalParser.violatesScope(response.actions, request: request) {
            askModel(request, editor: editor, app: app, target: target, state: memory(target.project.id),
                     candidates: Self.reviewSteps(response.actions, project: target.project, request: request)) { [weak self, weak editor, weak app] in
                guard let self, let editor, let app else { return }
                self.handleAgentResponse(response, on: editor, app: app, target: target, request: request, recalled: recalled, reviewed: true)
            }
            return
        }
        var response = response
        if case .llmAgent = response.source,
           request.range(of: "인물|사람|얼굴|출연|등장|누구|누가|프로필|이름|정보|색인|배우|멤버", options: .regularExpression) == nil {
            let count = response.actions.count
            response.actions.removeAll {
                switch $0.kind { case .findPeopleInfo, .indexPeople: true; default: false }
            }
            if count != response.actions.count {
                response = .init(reply: "요청과 관련 없는 인물 검색은 제외했습니다.", actions: response.actions, source: response.source)
                if response.actions.isEmpty { say("편집할 구간이나 원하는 결과를 조금 더 구체적으로 알려 주세요."); return }
            }
        }
        response.actions = EditAgentIntent.corrected(response.actions, request: request, project: target.project)
        guard response.scopeChecked || !EditAgentLocalParser.violatesScope(response.actions, request: request) else {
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
            // 한 일이 없는데 했다고 말하는 답은 그대로 전하지 않습니다.
            let empty = !ChatRecall.isQuestion(request) && EditAgentIntent.claimsWork(response.reply)
            say(empty ? "아무것도 바꾸지 않았습니다. 이 요청을 처리할 수 있는 편집 도구를 찾지 못했습니다. 다른 방법으로 말씀하시거나 ‘기능 위키’에서 할 수 있는 일을 확인해 주세요." : response.reply)
            return
        }
        // 모델이 대상을 멋대로 좁히지 않게, 사용자가 말한 사람이나 '이 사람'일 때만 그 사람만 찾습니다.
        if let n = response.actions.firstIndex(where: { if case .findPeopleInfo = $0.kind { true } else { false } }) {
            let named = PersonIndex.mentioned(in: request, entries: PersonIndex.entries(people: editor.recognizedPeople, in: editor.project))
            let who = !named.isEmpty ? named.map(\.name).joined(separator: ", ") : PersonLookup.asksAboutScreen(request) ? "화면" : nil
            // 사람을 찾아 달라는 말에 편집을 끼워 넣지 않습니다.
            runAgentActions([EditAgentAction(id: response.actions[n].id, kind: .findPeopleInfo(who: who))], replyPrefix: "", on: editor, app: app, target: target)
            return
        }
        let vetted = Self.vet(response, target: target, request: request, recalled: recalled)
        response = vetted.response
        target = vetted.target
        guard !response.actions.isEmpty else { say(response.reply); return }
        if response.actions.contains(where: \.mutatesProject) {
            planningStages.append("preview")
            let preview = EditAgentVerifier.preview(response.actions, project: target.project, request: request, trackID: target.track?.id)
            var failures = preview.problems
            if case .llmAgent = response.source {
                failures += EditAgentIntent.missed(response.actions, request: request).map { "빠진 요청 · \($0)" }
            }
            if !failures.isEmpty {
                say("적용 전 검증에서 중단했습니다. " + failures.prefix(3).joined(separator: " / "))
                return
            }
        }
        let lesson = response.rawJSON.flatMap(EditAgentExampleBank.actionsJSON(fromRaw:)).map { (request, $0) }
        // 모델이 말한 결과 대신 앱이 확인한 사실로 답합니다. 고른 이유 같은 설명만 남깁니다.
        var factual = false
        if case .llmAgent = response.source { factual = true }
        let said = factual ? EditAgentIntent.withoutClaims(response.reply) : response.reply
        let replyText = ([said].filter { !$0.isEmpty } + response.adjustments.map { "✳︎ " + $0 }).joined(separator: "\n")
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
            runAgentActions(response.actions, replyPrefix: replyText, on: editor, app: app, target: target, lesson: lesson, factual: factual && !controlOnly, goal: factual && !controlOnly ? (request, recalled) : nil)
        } else {
            local = nil
            editor.discardPendingAIPlan()
            directorRoles.removeAll()
            pendingTarget = target
            pendingAgent = response
            pendingLesson = lesson
            pendingGoal = (request, recalled)
            say(([factual ? EditAgentIntent.planSummary(response.actions, project: target.project) : "", replyText].filter { !$0.isEmpty } + ["아래 체크리스트를 확인한 뒤 실행하세요."] + warnings).joined(separator: "\n"))
        }
    }

    /// 요청에 없던 작업을 빼고, 말로 가리킨 시각에 맞추고, 요청과 어긋난 작업을 막습니다. actions가 비면 reply가 그 이유입니다.
    private static func vet(_ response: EditAgentResponse, target: EditRequestTarget, request: String, recalled: String?) -> (response: EditAgentResponse, target: EditRequestTarget) {
        var response = response, target = target
        var isModel = false
        if case .llmAgent = response.source { isModel = true }
        if isModel {
            response = EditAgentRelevance.filtered(response, request: request + (recalled.map { " " + $0 } ?? ""))
            guard !response.actions.isEmpty else { return (response, target) }
        }
        // 남길 곳을 지우거나, 이미 있는 자막을 또 넣는 것처럼 요청과 어긋난 작업은 실행하지 않습니다.
        if !EditAgentIntent.needsScreenTime(request), let time = EditAgentIntent.place(request, project: target.project), let moved = EditAgentIntent.placing(response.actions, at: time) {
            response.actions = moved
            target.time = time
        }
        response = EditAgentIntent.enforced(response, request: request, project: target.project, playhead: target.time)
        // 모델이 내용으로 정한 자르기 경계는 말이 끊기지 않게 문장 경계로 맞춥니다(사용자가 숫자로 지정한 경우는 그대로).
        if isModel, !EditAgentIntent.needsScreenTime(request), !response.actions.isEmpty, !request.contains(where: \.isNumber) {
            let snapped = EditAgentRepair.snapToSpeech(response.actions, project: target.project)
            response.actions = snapped.actions
            response.adjustments += snapped.notes
        }
        return (response, target)
    }

    /// 실행 결과를 모델에게 보여 주고 계획을 다시 세웁니다. 고칠 것이 없거나, 새로 지우는 곳이 생기면 nil.
    private func revise(_ actions: [EditAgentAction], report: EditAgentReport, outcome: String, goal: (request: String, recalled: String?),
                        editor: VideoEditorModel, app: AppModel, target: EditRequestTarget) async -> (actions: [EditAgentAction], target: EditRequestTarget)? {
        guard var answer = try? await EditAgentService.planWithLLM(
            userRequest: goal.request, target: target, editor: editor, appModel: app, conversation: record, recalled: goal.recalled,
            extraBlocks: [report.block(outcome: outcome)], revising: true), answer.question == nil else { return nil }
        answer.actions = EditAgentIntent.corrected(answer.actions, request: goal.request, project: target.project)
        guard !EditAgentLocalParser.violatesScope(answer.actions, request: goal.request) else { return nil }
        let vetted = Self.vet(answer, target: target, request: goal.request, recalled: goal.recalled)
        let next = vetted.response.actions.filter(\.isEnabled)
        // 지우는 곳은 사용자가 확인했거나 처음 계획에서 검사한 그대로여야 합니다.
        func cuts(_ list: [EditAgentAction]) -> [String] { list.filter(\.isDestructiveCut).map(\.summary).sorted() }
        guard !next.isEmpty, next.map(\.kind) != actions.filter(\.isEnabled).map(\.kind), cuts(next) == cuts(actions.filter(\.isEnabled)),
              // 겹침을 피하려고 원래 있던 자막을 덮어쓰거나 지우면 안 됩니다.
              Self.subtitleRewrites(next).allSatisfy(Self.subtitleRewrites(actions).contains),
              next.allSatisfy({ $0.mutatesProject && !Self.isBackground($0) }) else { return nil }
        return (next, vetted.target)
    }

    private static func subtitleRewrites(_ actions: [EditAgentAction]) -> [String] {
        actions.filter { ["edit_subtitle", "delete_subtitle"].contains(EditAgentRelevance.tool(of: $0) ?? "") }.map(\.summary)
    }

    private static func isBackground(_ action: EditAgentAction) -> Bool {
        switch action.kind { case .runDynamicReframe, .removeSilences, .indexPeople, .findPeopleInfo: true; default: false }
    }

    /// 이 요청이 한 일만 거둬들입니다. 그사이 다른 편집이 끼었으면 건드리지 않습니다.
    private static func rollBack(_ editor: VideoEditorModel, to before: VideoEditProject, from after: VideoEditProject) -> Bool {
        guard editor.project == after else { return false }
        var count = 0
        while editor.project != before, editor.canUndo, count < 20 { editor.undo(); count += 1 }
        if editor.project == before { return true }
        while count > 0 { editor.redo(); count -= 1 }
        return false
    }

    private func runAgentActions(
        _ actions: [EditAgentAction],
        replyPrefix: String,
        on editor: VideoEditorModel,
        app: AppModel, target: EditRequestTarget? = nil, votes: [String:Int] = [:],
        lesson: (request: String, json: String)? = nil, factual: Bool = false,
        /// 모델이 세운 계획이면 원래 요청. 실행 결과에 문제가 있을 때 한 번 다시 세웁니다.
        goal: (request: String, recalled: String?)? = nil,
        /// 사용자가 남길 구간을 직접 골랐는지.
        chosen: Bool = false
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
            // 결과를 보고 고치기: 실패했거나 이상이 생겼을 때만, 한 번만, 정말 나아졌을 때만 바꿉니다.
            var ran = actions
            var fixedNote: String?
            if let goal, didMutateAny, !actions.contains(where: Self.isBackground) {
                let first = editor.project
                @MainActor func inspect(_ list: [EditAgentAction], _ steps: [EditAgentExecutionStep]) -> EditAgentReport {
                    let result = editor.project
                    return .init(steps: steps, warnings: steps.contains(where: { $0.succeeded }) ? EditAgentVerifier.check(before: before, after: result, actions: list, steps: steps)
                        // 많이 자른 것은 사용자가 확인한 일이므로 고칠 문제로 보지 않습니다.
                        .filter { !$0.contains("거의 다 잘렸") }
                        // 자막이나 제목을 넣어 달라고 했으면 그 자리의 자막과 겹치는 것은 다시 세워도 그대로입니다.
                        .filter { !($0.contains("겹치는 자막") && list.contains { EditAgentRelevance.tool(of: $0) == "add_subtitle" }) } : [])
                }
                let report = inspect(actions, steps)
                if report.needsAnotherTry {
                    self.statusText = "결과를 확인하고 고치는 중…"
                    let outcome = EditAgentIntent.outcome(before: before, after: first, succeeded: report.done.count)
                    let work = Task { await self.revise(actions, report: report, outcome: outcome, goal: goal, editor: editor, app: app, target: anchor) }
                    // 이미 적용된 결과가 있으므로 오래 붙잡지 않습니다. 30초가 넘으면 처음 결과로 마칩니다.
                    let limit = Task { try await Task.sleep(for: .seconds(30)); work.cancel() }
                    let next = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
                    limit.cancel()
                    guard self.requestID == id, !Task.isCancelled else {
                        if editor.project == first, first != before { self.say("다시 고치기는 중지했고, 처음 결과는 그대로 적용되어 있습니다. ⌘Z로 되돌릴 수 있습니다.") }
                        return
                    }
                    if let next, Self.rollBack(editor, to: before, from: first) {
                        let retried = await EditAgentService.execute(actions: next.actions, on: editor, appModel: app, target: next.target)
                        if inspect(next.actions, retried).improves(on: report) {
                            steps = retried
                            ran = next.actions
                            fixedNote = "✳︎ 결과를 확인하고 계획을 한 번 고쳐 다시 했습니다: " + (report.failed + report.warnings).prefix(1).joined()
                        } else {
                            // 나아지지 않았으면 처음 결과로 돌아갑니다.
                            let second = editor.project
                            if second == before || Self.rollBack(editor, to: before, from: second) {
                                steps = await EditAgentService.execute(actions: actions, on: editor, appModel: app, target: anchor)
                            }
                        }
                        guard self.requestID == id else { return }
                    }
                }
            }
            let okCount = steps.filter(\.succeeded).count
            let failCount = steps.count - okCount
            let background = actions.contains {
                switch $0.kind {
                case .runDynamicReframe, .removeSilences: return true
                default: return false
                }
            }
            if didMutateAny && okCount > 0 && !background {
                var notes = warnings + EditAgentVerifier.check(before: before, after: editor.project, actions: ran, steps: steps).filter { !chosen || !$0.contains("거의 다 잘렸") }
                // 하지 말라고 한 구간의 영상이 실제 결과에 그대로 남았는지 원본 기준으로 확인합니다.
                if let goal {
                    let plan = EditRequestPlan.read(goal.request, project: before, people: PersonIndex.entries(people: editor.recognizedPeople, in: before))
                    notes += plan.preserved(before: before, after: editor.project)
                }
                if !votes.isEmpty {
                    let output = editor.project
                    let qc = await Task.detached(priority: .utility) { EditDirector.review(output) }.value
                    guard self.requestID == id, !Task.isCancelled else { return }
                    if output != editor.project { self.say("검수 중 편집이 변경되어 이전 결과를 보류했습니다."); return }
                    notes += qc.prefix(3)
                }
                steps += notes.map { EditAgentExecutionStep(summary: "확인 필요", succeeded: false, detail: $0) }
                if notes.isEmpty { steps.append(EditAgentExecutionStep(summary: "결과 확인: 깨진 클립·겹친 자막 없음", succeeded: true)) }
            }
            let looked = actions.contains { if case .findPeopleInfo = $0.kind { $0.isEnabled } else { false } }
            let headline: String
            if background && failCount == 0 {
                headline = "백그라운드 작업을 시작했습니다. 상단 작업 목록에서 결과를 확인하세요."
            } else if failCount == 0 {
                headline = replyPrefix.isEmpty ? (looked ? "인물 정보를 찾아봤습니다." : "\(okCount)개 편집 작업을 완료했습니다.") : replyPrefix
            } else {
                headline = "\(okCount)개 완료, \(failCount)개 실패했습니다."
            }
            let facts = factual && didMutateAny && !background && okCount > 0 ? EditAgentIntent.outcome(before: before, after: editor.project, succeeded: okCount) : nil
            let changed = !background && didMutateAny && okCount > 0 && before != editor.project && before.id == editor.project.id
            let indexed = failCount == 0 && actions.contains { $0.isEnabled && $0.kind == .indexPeople }
            let subjects = Set(self.lookedUp)
            let people = looked ? PersonIndex.entries(people: editor.recognizedPeople.filter { subjects.contains($0.id) }, in: editor.project)
                : indexed ? PersonIndex.entries(people: editor.recognizedPeople, in: editor.project) : []
            let hint = looked ? (people.isEmpty ? "" : "\n자막 이름과 웹 검색 결과는 단서입니다. 사진을 확인하고 맞으면 ‘맞아요’를 눌러 저장하세요. 단서가 없는 사람은 ‘직접 입력’에서 이름을 넣을 수 있습니다.")
                : people.isEmpty ? "" : "\n시각을 누르면 그 장면으로 갑니다. ‘\(people[0].name) 나오는 장면 찾아줘’처럼 물어볼 수도 있습니다. 어둡거나 흐린 얼굴은 나뉘거나 섞일 수 있습니다. 이름 바꾸기·합치기\(FaceModelManager.shared.hasInstalledCoreMLModel ? "" : "와 더 정확한 얼굴 모델 설치")는 전문가 화면의 ‘인물’ 탭에서 합니다."
            // "앞으로 자막은 노란색으로 해줘"처럼 앞으로도 쓸 말이면 기억도 한다고 알립니다.
            let lasting = !self.isPrivate && self.store.memory.isOn && self.record.turns.last.map { $0.user && ChatRecall.isLasting($0.text) } == true
            let told = facts.map { [failCount == 0 ? $0 : $0 + " \(failCount)개는 하지 못했습니다.", replyPrefix, fixedNote ?? ""].filter { !$0.isEmpty }.joined(separator: "\n") } ?? headline
            self.say(told + hint + (lasting ? "\n앞으로도 참고하도록 기억하겠습니다." : ""), steps: steps, canUndoAction: changed, people: people, findsNames: looked)
            if changed, let message = self.messages.last {
                var state = self.memory(before.id)
                if self.checkpoints.count >= 8, let oldest = self.messages.first(where: { self.checkpoints[$0.id] != nil })?.id ?? self.checkpoints.keys.first {
                    self.checkpoints[oldest] = nil
                }
                self.checkpoints[message.id] = (before,editor.project,state)
                self.lastRun = (message.id, zip(ran, ran.map(\.isEnabled)).compactMap { $1 ? $0 : nil })
                // 모두 성공한 LLM 편집은 비슷한 요청의 예시로 남깁니다(되돌리면 지움).
                if failCount == 0, fixedNote == nil, !self.isPrivate, let lesson {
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
            if lasting { self.tidyUp(editor: editor, app: app) }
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

extension EditChat {
    func choosePersonPhoto(_ editor: VideoEditorModel) {
        let panel = NSOpenPanel()
        panel.title = "사진으로 인물 찾기"
        panel.message = "이 Mac에서만 사진을 분석해 현재 타임라인의 얼굴과 비교합니다."
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "인물 찾기"
        if panel.runModal() == .OK, let url = panel.url {
            searchPhoto(.file(url), editor: editor)
        }
    }

    func pastePersonPhoto(_ editor: VideoEditorModel) {
        let board = NSPasteboard.general
        if let data = board.data(forType: .png) ?? board.data(forType: .tiff) {
            searchPhoto(.clipboard(data), editor: editor)
        } else if let url = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first {
            searchPhoto(.file(url), editor: editor)
        } else {
            say("클립보드에 사진이 없습니다. 사진이나 스크린샷을 복사해 주세요.")
        }
    }

    func searchPhoto(_ input: PersonRecognitionService.Photo?, selected: PersonRecognitionService.Reference? = nil,
                     editor: VideoEditorModel) {
        guard !busy, !editor.isRunningAIEdit, !editor.isExporting, voice.state == .idle else { return }
        attach(editor)
        guard !editor.project.clips.isEmpty else { say("먼저 타임라인에 영상을 추가해 주세요."); return }
        guard !editor.isScanningPeople, !editor.isReclusteringPeople else {
            say("인물 분석이 끝난 뒤 다시 시도해 주세요."); return
        }
        guard !editor.isLoadingPersonScans else {
            say("저장된 인물 기록을 불러오는 중입니다. 잠시 뒤 다시 시도해 주세요."); return
        }
        let id = UUID()
        requestID = id
        let project = editor.project
        photoFaces = []
        busy = true
        statusText = "사진에서 얼굴을 찾는 중…"
        upkeep?.cancel()
        speaker.stop()
        if input != nil { say("사진으로 인물 찾기", user: true) }
        agentTask = Task { [weak self, weak editor] in
            guard let self, let editor else { return }
            defer {
                if requestID == id {
                    busy = false
                    statusText = ""
                    photoScanRun = nil
                }
            }
            @MainActor func valid() -> Bool {
                guard requestID == id, !Task.isCancelled, editor.project.id == project.id else { return false }
                guard editor.project.clips == project.clips, editor.project.overlayClips == project.overlayClips else {
                    say("타임라인이 바뀌었습니다. 사진으로 다시 찾아 주세요.")
                    return false
                }
                return true
            }
            do {
                let reference: PersonRecognitionService.Reference
                if let selected {
                    reference = selected
                } else if let input {
                    let faces = try await PersonRecognitionService.shared.references(input)
                    guard valid(), let first = faces.first else { return }
                    if faces.count > 1 {
                        photoFaces = faces
                        say("사진에서 얼굴 \(faces.count)개를 찾았습니다. 아래에서 한 명을 선택해 주세요.")
                        return
                    }
                    reference = first
                } else { return }
                guard valid() else { return }
                if editor.recognizedPeople.isEmpty {
                    guard !editor.isScanningPeople else { say("인물 색인이 진행 중입니다."); return }
                    statusText = "타임라인의 인물 색인 만들기…"
                    editor.scanPeopleInProject(timelineOnly: true, faceOnly: true)
                    let run = editor.personScanRun
                    photoScanRun = run
                    while editor.isScanningPeople && run == editor.personScanRun {
                        try Task.checkCancellation()
                        statusText = "얼굴 색인 \(Int(editor.personScanProgress * 100))% · \(editor.personScanStatus)"
                        try await Task.sleep(for: .milliseconds(200))
                    }
                    guard valid() else { return }
                    photoScanRun = nil
                    guard run == editor.personScanRun else { say("인물 색인이 중지되었습니다."); return }
                    if let error = editor.personScanError { say(error); return }
                }
                let people = editor.recognizedPeople.filter { $0.recognitionKind != .voice }
                let entries = PersonIndex.entries(people: people, in: project)
                guard !entries.isEmpty else {
                    say("타임라인에 비교할 얼굴이 없습니다. 인물 탭에서 얼굴 색인을 다시 만들거나 다른 영상을 선택해 주세요.")
                    return
                }
                statusText = "사진과 타임라인 속 얼굴을 비교하는 중…"
                let ids = Set(entries.map(\.id))
                let ranked = try await PersonRecognitionService.shared.photoMatches(
                    reference, people: people.filter { ids.contains($0.id) }, threshold: Float(editor.faceClusterSensitivity))
                guard valid() else { return }
                guard !editor.isScanningPeople, people == editor.recognizedPeople.filter({ $0.recognitionKind != .voice }) else {
                    say("인물 색인이 바뀌었습니다. 사진으로 다시 찾아 주세요."); return
                }
                let matches = ranked.compactMap { id in entries.first { $0.id == id } }
                say(matches.isEmpty
                    ? "사진과 충분히 비슷한 얼굴을 찾지 못했습니다. 다른 각도의 사진으로 시도하거나 인물 색인을 갱신해 주세요."
                    : "비슷한 얼굴 \(matches.count)명을 가까운 순서로 표시했습니다. 시각을 눌러 같은 사람인지 확인하세요.", people: matches)
            } catch is CancellationError {
            } catch {
                if valid() { say(error.localizedDescription) }
            }
        }
    }
}

private struct ChatPhotoSearch: View {
    let editor: VideoEditorModel
    let chat: EditChat
    let disabled: Bool

    var body: some View {
        HStack(spacing: 10) {
            Button("사진으로 인물 찾기…", systemImage: "person.crop.rectangle.badge.plus") {
                chat.choosePersonPhoto(editor)
            }
            Button("사진 붙여넣기", systemImage: "doc.on.clipboard") { chat.pastePersonPhoto(editor) }
            Spacer(minLength: 0)
            PersonWebOptions(editor: editor)
        }
        .buttonStyle(.borderless).controlSize(.small)
        .help("사진을 선택하거나 이곳에 놓으세요. 이 Mac에서만 얼굴을 비교합니다.")
        .disabled(disabled)
        UnknownSpeakerCards(chat: chat, editor: editor)
        if !chat.photoFaces.isEmpty {
            HStack {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(chat.photoFaces.enumerated()), id: \.element.id) { i, face in
                            Button {
                                chat.searchPhoto(nil, selected: face, editor: editor)
                            } label: {
                                if let data = face.sample.thumbnailJPEGData, let image = NSImage(data: data) {
                                    Image(nsImage: image).resizable().scaledToFill().frame(width: 52, height: 52)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                } else { Text("\(i + 1)번") }
                            }
                            .buttonStyle(.plain).accessibilityLabel("왼쪽에서 \(i + 1)번째 얼굴 찾기")
                        }
                    }
                }
                Button("취소") { chat.photoFaces = [] }
            }
        }
    }
}

struct ChatSpeechControls: View {
    @Bindable var chat: EditChat

    var body: some View {
        HStack(spacing: 6) {
            Toggle(isOn: $chat.speakReplies) {
                Label(chat.speakReplies ? "음성 답변" : "글자 답변",
                      systemImage: chat.speakReplies ? "speaker.wave.2.fill" : "text.bubble")
            }
            .accessibilityLabel("답변 읽어주기")
            .accessibilityValue(chat.speakReplies ? "음성과 글자" : "글자만")
            .help(chat.speakReplies ? "읽기를 멈추고 글자로만 답변 받기" : "채팅 답변을 한국어 음성으로도 듣기")
            Toggle(isOn: $chat.handsFreeVoice) {
                Label(chat.handsFreeVoice ? "자동 전송" : "받아쓰기",
                      systemImage: chat.handsFreeVoice ? "paperplane.fill" : "keyboard")
            }
            .disabled(chat.voice.state != .idle)
            .accessibilityLabel("음성 입력 자동 전송")
            .accessibilityValue(chat.handsFreeVoice ? "자동 전송" : "받아쓰기 후 직접 전송")
            .help(chat.handsFreeVoice ? "받아쓰기로 전환해 말한 내용을 수정한 뒤 직접 보내기" : "말을 멈추면 1.6초 후 자동으로 보내기")
            Spacer(minLength: 0)
        }
        .labelStyle(.titleAndIcon)
        .toggleStyle(.button)
        .controlSize(.small)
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
        ("인물 정보", "각 인물의 이름과 정보를 자동으로 찾아 줘"),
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
                Button { chat.historyMode = .rooms; chat.showsChats = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: chat.isPrivate ? "eye.slash.fill" : "bubble.left.and.text.bubble.right")
                        Text(chat.isPrivate ? "시크릿 채팅" : chat.record.title.isEmpty ? "새 채팅" : chat.record.title)
                            .font(.headline).lineLimit(1).truncationMode(.tail)
                        Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .labelStyle(.titleAndIcon)
                .help("채팅방 · 전체 대화 · 음성 대화 보기")
                .accessibilityLabel("지난 대화 보기")
                .popover(isPresented: $chat.showsChats, arrowEdge: .bottom) { EditChatHistory(editor: editor) }
                Spacer(minLength: 4)
                Menu {
                    Button("새 채팅방", systemImage: "plus.bubble") { chat.createRoom(editor, app: app) }
                    Button("시크릿 채팅", systemImage: "eye.slash") { chat.startNewChat(editor, app: app, isPrivate: true) }
                    Divider()
                    Button("음성 대화 목록", systemImage: "waveform") { chat.historyMode = .voice; chat.showsChats = true }
                    Button("전체 대화 목록", systemImage: "text.bubble") { chat.historyMode = .all; chat.showsChats = true }
                    Button("영상 정보 보기", systemImage: "film") {
                        chat.say("영상 정보 보기", user: true)
                        chat.inspectVideo(editor: editor, full: false, app: app)
                    }
                    Button("영상 LLM 분석", systemImage: "sparkles.tv") {
                        chat.say("영상 LLM 분석", user: true)
                        chat.inspectVideo(editor: editor, full: true, app: app, vision: true)
                    }
                    .help("장면 대표 이미지와 대사 일부를 설정한 비전 모델 서버로 보냅니다.")
                    Button("영상 전체 분석", systemImage: "film.stack") {
                        chat.say("영상 전체 분석", user: true)
                        chat.inspectVideo(editor: editor, full: true, app: app)
                    }
                    Button("기억 관리…", systemImage: "brain") { chat.managesMemory = true }
                } label: {
                    Label("채팅방 메뉴", systemImage: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(disabled || !chat.canSwitchChat)
                .help("새 채팅방 · 시크릿 채팅 · 기억 관리")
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

                Button("모델 설정", systemImage: "gearshape") { settings = true }
                    .popover(isPresented: $settings) { AIEditLLMSettingsPopover() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)

            EditRoomTabs(editor: editor)
            EditModelPlaceBar(locked: disabled || AppModel.isEditingLLMBusy)

            // 에이전트 동작 옵션 바
            HStack(spacing: 10) {
                Toggle("즉시 실행", isOn: $chat.autoApply)
                    .help("켜면 명령 즉시 타임라인에 적용하고 1클릭 되돌리기를 제공합니다. 끄면 체크리스트 검토 후 적용합니다.")
                Toggle("능동 제안", isOn: $chat.proactive)
                    .help("편집을 스스로 살펴 군말·빈 구간·반복 촬영 같은 다듬을 곳을 먼저 알려 줍니다.")
                Spacer()
            }
            .toggleStyle(.checkbox)
            .controlSize(.mini)
            .font(.caption2)

            Divider()

            if chat.isPrivate {
                Label("시크릿 대화는 저장되지 않으며 다른 방으로 이동하면 사라집니다.", systemImage: "eye.slash")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let other = chat.otherVideoName {
                Label("‘\(other)’에서 나눈 대화입니다. 이어서 말하면 지금 영상을 편집합니다.", systemImage: "film")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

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

            ChatPhotoSearch(editor: editor, chat: chat, disabled: disabled)
            ChatSpeechControls(chat: chat)
            HStack(alignment: .bottom, spacing: 6) {
                Button { chat.mic(editor, app: app) } label: {
                    Image(systemName: chat.voice.state == .idle ? "mic.fill" : "stop.circle.fill")
                        .frame(width: 20, height: 24)
                }
                .foregroundStyle(chat.voice.state == .idle ? Color.primary : Color.red)
                .help(chat.voice.state == .idle
                    ? (chat.handsFreeVoice ? "말을 멈추면 1.6초 후 자동 전송" : "말한 내용을 글자로 입력하고 직접 전송")
                    : "녹음을 멈추고 입력한 글 확인")
                .accessibilityLabel(chat.voice.state == .idle ? "말하기" : "중지")
                .disabled(chat.voice.state == .finishing || (chat.voice.state == .idle && (editor.isRunningAIEdit || chat.busy || editor.isExporting)))

                TextField("말하거나 입력해서 대신 편집시키기…", text: $chat.draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .disabled(chat.voice.state != .idle)
                    .onSubmit { chat.submit(editor, app: app) }
                    .id(chat.record.id)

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
        .dropDestination(for: URL.self) { urls, _ in
            guard !disabled, urls.count == 1, let url = urls.first, url.isFileURL,
                  UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return false }
            chat.searchPhoto(.file(url), editor: editor)
            return true
        }
        .onAppear { chat.refreshInsights(editor) }
        .onChange(of: editor.project.id, initial: true) { chat.attach(editor) }
        .sheet(isPresented: $chat.managesMemory) { EditChatMemorySheet(editor: editor) }
        .onChange(of: editor.project) { chat.scheduleScan(editor) }
        .onDisappear { chat.voice.cancel(); chat.store.flush() }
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
                if m.voiceInput {
                    HStack(spacing: 5) {
                        Label(m.user ? "음성 입력" : "에이전트 답변", systemImage: m.user ? "mic.fill" : "bubble.left")
                        Text(m.date, style: .time).monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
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

                ForEach(m.chats.compactMap { chat.store.chat($0) }) { found in
                    Button(found.title, systemImage: "bubble.left") { chat.openChat(found.id, editor: editor, app: app) }
                        .controlSize(.small)
                        .lineLimit(1)
                        .disabled(disabled || !chat.canSwitchChat)
                        .help("이 대화를 엽니다.")
                }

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
        case .listening: chat.handsFreeVoice ? "듣고 있습니다… 말을 멈추면 1.6초 후 자동 전송됩니다." : "듣고 있습니다. 중지 후 문장을 확인하고 보내세요."
        case .finishing: "받아쓰기를 마무리하고 있습니다."
        case .idle:
            switch editor.aiEditPreference.mode {
            case .managedLocal: "기기 내 한국어 받아쓰기 · 24종 로컬 도구 + 자체 LLM 에이전트"
            case .remoteWorker: "기기 내 받아쓰기 · 24종 로컬 도구 + 분산 워커 LLM 에이전트"
            default: "기기 내 받아쓰기 · 24종 로컬 도구 + 설정된 외부 LLM 에이전트"
            }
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
