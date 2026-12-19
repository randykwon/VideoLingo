import SwiftUI
import VideoLingoCore

@MainActor @Observable final class EditChat {
    struct Message: Identifiable {
        let id = UUID()
        let user: Bool
        let text: String
        let steps: [EditAgentExecutionStep]
        let canUndoAction: Bool

        init(user: Bool, text: String, steps: [EditAgentExecutionStep] = [], canUndoAction: Bool = false) {
            self.user = user
            self.text = text
            self.steps = steps
            self.canUndoAction = canUndoAction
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

    var draft = ""
    var messages = [Message]()
    var local: Proposal?
    var pendingAgent: EditAgentResponse?
    var review = false
    var busy = false
    var statusText = ""
    var context = [String]()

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
        voice.cancel()
        voice.error = nil
        speaker.stop()
        agentTask?.cancel()
        agentTask = nil
        draft = ""
        messages = []
        local = nil
        pendingAgent = nil
        review = false
        busy = false
        statusText = ""
        context = []
        requestID = UUID()
    }

    func say(_ text: String, user: Bool = false, steps: [EditAgentExecutionStep] = [], canUndoAction: Bool = false) {
        messages.append(Message(user: user, text: text, steps: steps, canUndoAction: canUndoAction))
        if messages.count > 60 { messages.removeFirst() }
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
            let enabled = pending.actions.filter(\.isEnabled)
            guard !enabled.isEmpty else {
                say("선택된 작업이 없습니다.")
                return
            }
            pendingAgent = nil
            runAgentActions(enabled, replyPrefix: pending.reply, on: e, app: app)
            return
        }
        if let local {
            guard e.project == local.source else {
                say("편집 내용이 바뀌었습니다. 새 요청을 보내 주세요.")
                return
            }
            e.commitProject(local.output, rebuildComposition: local.clipID != nil)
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
        say("타임라인에 적용했습니다. ⌘Z로 되돌릴 수 있습니다.", canUndoAction: true)
    }

    func submit(_ e: VideoEditorModel, app: AppModel) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, voice.state == .idle, !busy, !e.isRunningAIEdit, !e.isExporting else { return }
        draft = ""
        voice.error = nil
        speaker.stop()
        say(text, user: true)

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

        // 2) 고속 한국어 로컬 에이전트 파서 (24종 도구 + 복합 명령 즉시 해석)
        if let localResponse = EditAgentLocalParser.parse(text, duration: p.totalDuration, playhead: t, selection: span) {
            handleAgentResponse(localResponse, on: e, app: app)
            return
        }

        // 3) 복합/창의적 자연어 요청 -> LLM Tool-Calling 에이전트 호출
        let id = UUID()
        requestID = id
        busy = true
        statusText = "AI 편집 에이전트가 요청을 분석하고 있습니다…"
        let recent = messages.suffix(6).map { (user: $0.user, text: $0.text) }

        agentTask?.cancel()
        agentTask = Task { [weak self, weak e, weak app] in
            guard let self, let e, let app else { return }
            do {
                let response = try await EditAgentService.planWithLLM(
                    userRequest: text,
                    editor: e,
                    appModel: app,
                    recentHistory: recent,
                    onLookup: { [weak self] tools in
                        guard let self, self.requestID == id else { return }
                        let names = tools.map { ["search_transcript": "대사", "find_shots": "샷", "list_clips": "클립 목록"][$0] ?? $0 }
                        self.statusText = "\(Set(names).sorted().joined(separator: "·")) 찾아보는 중…"
                    }
                )
                guard self.requestID == id else { return }
                self.busy = false
                self.statusText = ""
                self.handleAgentResponse(response, on: e, app: app)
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

    private func handleAgentResponse(_ response: EditAgentResponse, on editor: VideoEditorModel, app: AppModel) {
        if !response.lookups.isEmpty {
            say("🔎 찾아본 내용\n" + response.lookups.map { String($0.prefix(400)) }.joined(separator: "\n"))
        }
        if response.actions.isEmpty {
            say(response.reply)
            return
        }
        // 단순 제어(재생/정지/이동/실행취소)만 있으면 모드와 무관하게 즉시 실행
        let controlOnly = response.actions.allSatisfy { !$0.mutatesProject }
        if autoApply || controlOnly {
            pendingAgent = nil
            local = nil
            runAgentActions(response.actions, replyPrefix: response.reply, on: editor, app: app)
        } else {
            local = nil
            editor.discardPendingAIPlan()
            pendingAgent = response
            say(response.reply + " 아래 체크리스트를 확인한 뒤 실행하세요.")
        }
    }

    private func runAgentActions(
        _ actions: [EditAgentAction],
        replyPrefix: String,
        on editor: VideoEditorModel,
        app: AppModel
    ) {
        let id = UUID()
        requestID = id
        busy = true
        statusText = "편집 도구 \(actions.count)개 실행 중…"
        let didMutateAny = actions.contains { $0.mutatesProject }

        agentTask?.cancel()
        agentTask = Task { [weak self, weak editor, weak app] in
            guard let self, let editor, let app else { return }
            let steps = await EditAgentService.execute(actions: actions, on: editor, appModel: app)
            guard self.requestID == id else { return }
            self.busy = false
            self.statusText = ""
            let okCount = steps.filter(\.succeeded).count
            let failCount = steps.count - okCount
            let headline: String
            if failCount == 0 {
                headline = replyPrefix.isEmpty ? "\(okCount)개 편집 작업을 완료했습니다." : replyPrefix
            } else {
                headline = "\(okCount)개 완료, \(failCount)개 실패했습니다."
            }
            self.say(headline, steps: steps, canUndoAction: didMutateAny && okCount > 0)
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
                Spacer()
            }
            .toggleStyle(.checkbox)
            .controlSize(.mini)
            .font(.caption2)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        if chat.messages.isEmpty { welcome }
                        ForEach(chat.messages) { m in
                            messageBubble(m)
                        }
                        if !editor.isRunningAIEdit && !chat.busy { proposal }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.vertical, 3)
                }
                .onChange(of: chat.messages.last?.id) { proxy.scrollTo("end", anchor: .bottom) }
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
        .onDisappear { chat.voice.cancel() }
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

                if m.canUndoAction && editor.canUndo {
                    HStack {
                        Spacer()
                        Button("방금 작업 되돌리기", systemImage: "arrow.uturn.backward") {
                            editor.undo()
                            chat.say("방금 실행한 작업을 되돌렸습니다.")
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
