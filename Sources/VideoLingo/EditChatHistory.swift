import SwiftUI
import VideoLingoCore

/// 지난 대화 목록. 찾기·이름 바꾸기·고정·삭제를 합니다.
struct EditChatHistory: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let editor: VideoEditorModel
    @State private var query = ""
    @State private var renaming: ChatRecord?
    @State private var newTitle = ""
    @State private var deleting: ChatRecord?
    private var chat: EditChat { editor.editChat }
    private var canOpen: Bool { chat.canSwitchChat && !editor.isRunningAIEdit }

    private var shown: [ChatRecord] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return chat.store.chats }
        return chat.store.chats.filter { c in
            c.title.localizedCaseInsensitiveContains(q) || c.projectName.localizedCaseInsensitiveContains(q) || c.turns.contains { $0.text.localizedCaseInsensitiveContains(q) }
        }
    }

    var body: some View {
        @Bindable var chat = chat
        VStack(spacing: 8) {
            Picker("대화 유형", selection: $chat.historyMode) {
                ForEach(EditChat.HistoryMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
            }.pickerStyle(.segmented).labelsHidden()
            HStack(spacing: 8) {
                TextField("대화 찾기", text: $query).textFieldStyle(.roundedBorder)
                Button("새 채팅방", systemImage: "plus.bubble") { chat.createRoom(editor, app: app); dismiss() }
                    .disabled(!canOpen)
            }
            let list = shown
            if chat.historyMode != .rooms {
                transcript
            } else if list.isEmpty {
                ContentUnavailableView(query.isEmpty ? "지난 대화가 없습니다" : "찾는 대화가 없습니다", systemImage: "bubble.left.and.bubble.right",
                                       description: Text(query.isEmpty ? "말을 걸면 대화가 여기에 저장됩니다." : "다른 낱말로 찾아보세요."))
                    .frame(maxHeight: .infinity)
            } else {
                List {
                    section("고정", list.filter(\.isPinned))
                    section("이 영상", list.filter { !$0.isPinned && chat.isThisVideo($0) })
                    section("다른 영상", list.filter { !$0.isPinned && !chat.isThisVideo($0) })
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
            HStack {
                Button("기억 관리…", systemImage: "brain") { dismiss(); chat.managesMemory = true }
                    .buttonStyle(.borderless)
                Spacer()
                Text("\(chat.store.chats.count)개 대화 · 이 Mac에만 저장").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 380, height: 480)
        .alert("대화 이름 바꾸기", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { item in
            TextField("이름", text: $newTitle)
            Button("취소", role: .cancel) {}
            Button("바꾸기") {
                let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { chat.updateChat(item.id) { $0.title = title; $0.isRenamed = true } }
            }
        }
        .confirmationDialog("‘\(deleting?.title ?? "")’ 대화를 삭제할까요?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { item in
            Button("삭제", role: .destructive) { chat.deleteChat(item.id, editor: editor) }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("이 대화에서 앱이 만든 기억도 함께 지워지며 되돌릴 수 없습니다. 영상 편집은 그대로입니다.")
        }
    }

    @ViewBuilder private var transcript: some View {
        let voiceOnly = chat.historyMode == .voice
        let rooms = chat.isPrivate ? [chat.record] : [chat.record] + chat.store.chats.filter { $0.id != chat.record.id }
        let groups = rooms.map { ($0, $0.exchanges(voiceOnly: voiceOnly, query: query)) }.filter { !$0.1.isEmpty }
        if groups.isEmpty {
            ContentUnavailableView(voiceOnly ? "음성 대화가 없습니다" : "대화가 없습니다", systemImage: voiceOnly ? "mic" : "text.bubble",
                description: Text(query.isEmpty ? "보낸 질문과 에이전트의 답변이 여기에 표시됩니다." : "다른 검색어로 찾아보세요."))
        } else {
            List {
                ForEach(groups, id: \.0.id) { room, items in
                    Section {
                        ForEach(items) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Label(item.question.voiceInput == true ? "음성 입력" : "채팅", systemImage: item.question.voiceInput == true ? "mic.fill" : "keyboard")
                                    Spacer()
                                    Text(item.question.date.formatted(date: .abbreviated, time: .shortened)).monospacedDigit()
                                }.font(.caption).foregroundStyle(.secondary)
                                Text(item.question.text).fontWeight(.medium)
                                ForEach(item.replies) { reply in
                                    Label { Text(reply.text) } icon: { Image(systemName: "bubble.left").foregroundStyle(.secondary) }
                                }
                            }.textSelection(.enabled).padding(.vertical, 4)
                        }
                    } header: {
                        HStack {
                            Text(chat.isPrivate ? "시크릿 채팅" : room.title).lineLimit(1)
                            Spacer()
                            if room.id != chat.record.id {
                                Button("열기") { chat.openChat(room.id, editor: editor, app: app); dismiss() }
                                    .buttonStyle(.borderless).disabled(!canOpen)
                            }
                        }
                    }
                }
            }.listStyle(.inset)
        }
    }

    @ViewBuilder private func section(_ title: String, _ list: [ChatRecord]) -> some View {
        if !list.isEmpty { Section(title) { ForEach(list) { row($0) } } }
    }

    private func row(_ item: ChatRecord) -> some View {
        let isCurrent = item.id == chat.record.id && !chat.isPrivate
        return HStack(spacing: 8) {
            Button { chat.openChat(item.id, editor: editor, app: app); dismiss() } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.callout.weight(isCurrent ? .semibold : .regular)).lineLimit(1)
                    Text(item.updated.formatted(.relative(presentation: .named)) + (chat.isThisVideo(item) ? "" : " · " + item.projectName))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canOpen)
            .help(canOpen ? "이 대화를 엽니다." : "진행 중인 작업이 끝나면 열 수 있습니다.")
            if isCurrent { Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityLabel("지금 대화") }
            Menu { actions(item) } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("이름 바꾸기·고정·삭제")
        }
        .contextMenu { actions(item) }
    }

    @ViewBuilder private func actions(_ item: ChatRecord) -> some View {
        Button(item.isPinned ? "고정 해제" : "고정", systemImage: item.isPinned ? "pin.slash" : "pin") { chat.updateChat(item.id) { $0.isPinned.toggle() } }
        Button("이름 바꾸기…", systemImage: "pencil") { newTitle = item.title; renaming = item }
        Divider()
        Button("삭제…", systemImage: "trash", role: .destructive) { deleting = item }
            .disabled(item.id == chat.record.id && !canOpen)
    }
}

/// 도우미가 기억하는 내용을 보고 고치고 지우는 창.
struct EditChatMemorySheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let editor: VideoEditorModel
    @State private var fact = ""
    @State private var onlyThisVideo = false
    @State private var clearsAll = false
    private var chat: EditChat { editor.editChat }

    var body: some View {
        @Bindable var store = chat.store
        let everywhere = store.memory.items.filter { $0.projectID == nil }
        let mine = store.memory.items.filter { chat.isThisVideo($0) }
        let here = mine.filter { !$0.isMidTerm }, decided = mine.filter(\.isMidTerm)
        let elsewhere = store.memory.items.count - everywhere.count - mine.count
        let recent = ChatRecall.history(chat.record, request: "", budget: EditAgentService.historyBudget(editor))
        let turns = chat.record.turns.count
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle("대화에서 기억 만들고 쓰기", isOn: $store.memory.isOn)
                    Toggle("지난 대화 찾아 참고하기", isOn: $store.memory.searchesPast)
                } footer: {
                    Text("“앞으로 자막은 노란색으로 해줘”처럼 앞으로도 쓸 취향을 말하면 새 채팅에서도 기억합니다. 대화와 기억은 이 Mac에 저장되며, 요청을 처리할 때 설정한 AI 모델에 함께 전달됩니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    LabeledContent("그대로 기억하는 말", value: "\(max(0, turns - recent.omitted))마디")
                    if recent.omitted > 0 {
                        LabeledContent("요약으로 기억하는 앞부분", value: "\(recent.omitted)마디")
                        if !chat.record.summary.isEmpty {
                            Text(chat.record.summary).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(6)
                        }
                    }
                } header: {
                    Text("단기 · 이 대화")
                } footer: {
                    Text("최근 말은 그대로, 길어진 앞부분은 요약해서 씁니다.").font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    if decided.isEmpty { Text("아직 없습니다. ‘자막 노란색으로 바꿔줘’처럼 정한 것이 여기에 남습니다.").foregroundStyle(.secondary) }
                    ForEach(decided) { row($0) }
                } header: {
                    Text("중기 · 이 영상에서 정한 것")
                } footer: {
                    Text("새 채팅방에서도 이어집니다. 다시 정하면 바뀌고, 되돌리면 지워지며, 30일 동안 쓰지 않으면 사라집니다. 세 영상에서 똑같이 정하면 장기로 올라갑니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("장기 · 모든 영상") {
                    if everywhere.isEmpty { Text("아직 없습니다.").foregroundStyle(.secondary) }
                    ForEach(everywhere) { row($0) }
                }
                Section("장기 · 이 영상") {
                    if here.isEmpty { Text("아직 없습니다.").foregroundStyle(.secondary) }
                    ForEach(here) { row($0) }
                    if elsewhere > 0 { Text("다른 영상의 기억 \(elsewhere)개는 그 영상을 열면 보입니다.").font(.caption).foregroundStyle(.secondary) }
                }
                Section("직접 추가") {
                    TextField("기억할 내용", text: $fact, prompt: Text("예: 쇼츠는 항상 9:16, 자막은 크게"), axis: .vertical).lineLimit(1...3)
                    Toggle("이 영상에만 쓰기", isOn: $onlyThisVideo)
                    Button("추가") { if chat.addMemory(fact, onlyThisVideo: onlyThisVideo) { fact = "" } }
                        .disabled(fact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("모두 지우기…", role: .destructive) { clearsAll = true }.disabled(store.memory.items.isEmpty)
                if chat.isUpdatingMemory {
                    ProgressView().controlSize(.small)
                    Text("기억 정리 중…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("완료") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .frame(width: 520, height: 680)
        .confirmationDialog("기억 \(store.memory.items.count)개를 모두 지울까요?", isPresented: $clearsAll) {
            Button("모두 지우기", role: .destructive) { store.memory.forget(Set(store.memory.items.map(\.id))) }
            Button("취소", role: .cancel) {}
        } message: {
            Text("다른 영상의 기억도 함께 지워지며 되돌릴 수 없습니다. 지난 대화는 남습니다.")
        }
    }

    private func row(_ item: ChatMemoryItem) -> some View {
        MemoryRow(item: item) { text in
            guard let n = chat.store.memory.items.firstIndex(where: { $0.id == item.id }) else { return }
            // 고친 기억은 직접 알려 준 것으로 봅니다. 대화를 지워도 남습니다.
            chat.store.memory.items[n].text = String(text.prefix(300))
            chat.store.memory.items[n].chatID = nil
            chat.store.memory.items[n].decision = nil
        } keep: { everywhere in
            chat.store.memory.keep(item.id, everywhere: everywhere)
        } forget: {
            chat.store.memory.forget([item.id])
        }
    }

    private struct MemoryRow: View {
        let item: ChatMemoryItem
        let save: (String) -> Void
        let keep: (Bool) -> Void
        let forget: () -> Void
        @State private var text = ""
        @FocusState private var isFocused: Bool

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    TextField("기억", text: $text, axis: .vertical).labelsHidden().textFieldStyle(.plain).lineLimit(1...4)
                        .focused($isFocused)
                        .onSubmit(commit)
                    Text((item.decision.map { "\($0.daysLeft())일 뒤 사라짐" } ?? (item.chatID == nil ? "직접 알려 줌" : "대화에서 기억함")) + " · " + item.date.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if item.isMidTerm {
                    Menu("계속 기억") {
                        Button("이 영상에서 계속") { keep(false) }
                        Button("모든 영상에서 계속") { keep(true) }
                    }
                    .controlSize(.small).fixedSize()
                    .help("사라지지 않게 장기 기억으로 옮깁니다.")
                }
                Button("지우기", systemImage: "trash", action: forget).labelStyle(.iconOnly).buttonStyle(.borderless).help("이 기억을 지웁니다.")
            }
            .onAppear { text = item.text }
            .onChange(of: isFocused) { if !isFocused { commit() } }
            .onDisappear(perform: commit)
        }

        private func commit() {
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty { text = item.text } else if clean != item.text { save(clean) }
        }
    }
}


/// The tab strip keeps its order even when sending a message reorders the history.
struct EditRoomTabs: View {
    @Environment(AppModel.self) private var app
    let editor: VideoEditorModel
    private var chat: EditChat { editor.editChat }
    private var canSwitch: Bool { chat.canSwitchChat && !editor.isRunningAIEdit && !editor.isExporting }
    @State private var renaming: UUID?
    @State private var title = ""

    var body: some View {
        HStack(spacing: 4) {
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        if chat.openRooms.isEmpty {
                            Text(chat.isPrivate ? "시크릿 채팅" : "채팅방").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(chat.openRooms, id: \.self) { id in
                            if let room = chat.store.chat(id) { tab(room).id(id) }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollIndicators(.hidden)
                .onChange(of: chat.record.id, initial: true) { _, id in reader.scrollTo(id, anchor: .center) }
            }
            Button { chat.createRoom(editor, app: app) } label: {
                Label("새 채팅방", systemImage: "plus")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .editorShortcut(editor, "o", modifiers: [.command, .shift])
            .help(canSwitch ? "새 채팅방 만들기 (⇧⌘O)" : "진행 중인 작업을 마치거나 중지한 뒤 방을 만들 수 있습니다.")
        }
        .disabled(!canSwitch)
        .alert("채팅방 이름 바꾸기", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { id in
            TextField("채팅방 이름", text: $title)
            Button("취소", role: .cancel) {}
            Button("바꾸기") {
                let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { chat.updateChat(id) { $0.title = value; $0.isRenamed = true } }
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private func tab(_ room: ChatRecord) -> some View {
        let active = room.id == chat.record.id && !chat.isPrivate
        let hasDraft = !active && !chat.store.draft(room.id).isEmpty
        return HStack(spacing: 4) {
            Button {
                chat.openChat(room.id, editor: editor, app: app)
            } label: {
                HStack(spacing: 4) {
                    if active || room.isPinned || hasDraft {
                        Image(systemName: active ? "bubble.left.fill" : hasDraft ? "pencil" : "pin.fill")
                    }
                    Text(room.title).fontWeight(active ? .semibold : .regular).lineLimit(1).frame(maxWidth: 128)
                }.contentShape(Rectangle())
            }
            .help(room.title + (hasDraft ? " · 작성 중" : ""))
            .accessibilityAddTraits(active ? .isSelected : [])
            Button {
                chat.closeRoom(room.id, editor: editor, app: app)
            } label: {
                Label("채팅방 탭 닫기", systemImage: "xmark").labelStyle(.iconOnly)
                    .frame(width: 16, height: 16).contentShape(Rectangle())
            }
            .foregroundStyle(.secondary)
            .help("탭 닫기 · 대화 목록에서 다시 열 수 있습니다.")
        }
        .buttonStyle(.plain)
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(active ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .contextMenu {
            Button("이름 바꾸기…", systemImage: "pencil") { title = room.title; renaming = room.id }
            Button(room.isPinned ? "고정 해제" : "고정", systemImage: room.isPinned ? "pin.slash" : "pin") {
                chat.updateChat(room.id) { $0.isPinned.toggle() }
            }
            Divider()
            Button("탭 닫기", systemImage: "xmark") { chat.closeRoom(room.id, editor: editor, app: app) }
        }
    }
}
