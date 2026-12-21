import AppKit
import SwiftUI
import VideoLingoCore

/// 인물 한 명의 정보를 찾거나 직접 입력하는 창. 찾은 결과를 고르면 아래 입력란이 채워지고, 저장을 눌러야 붙습니다.
struct PersonProfileSheet: View {
    let editor: VideoEditorModel
    let personID: UUID
    /// 이름 후보를 눌러 열었으면 그 이름. 바로 찾습니다.
    var startName: String?
    @Environment(\.dismiss) private var dismiss

    private enum Search { case idle, running, done([PersonLookup.Match]), failed }
    @State private var query = ""
    @State private var search = Search.idle
    @State private var searched = ""
    @State private var webNote = ""
    @State private var hints: [PersonLookup.NameHint]?
    @State private var picked: String?
    @State private var name = ""
    @State private var profile = PersonProfile()
    @State private var task: Task<Void, Never>?

    private var person: RecognizedPerson? { editor.recognizedPeople.first { $0.id == personID } }
    private var canSave: Bool { person != nil && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section { finder } footer: {
                    HStack {
                        Text("이름은 위키백과·위키데이터에서 검색합니다. 웹 이미지 검색을 켜면 영상 속 대표 얼굴을 Google에 보냅니다.")
                        PersonWebOptions(editor: editor)
                    }
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("붙일 정보 (직접 입력·수정 가능)") {
                    TextField("이름", text: $name)
                    TextField("직업·소속", text: $profile.occupation)
                    TextField("출생", text: $profile.birth)
                    TextField("국적", text: $profile.nationality)
                    TextField("소개", text: $profile.summary, axis: .vertical).lineLimit(1...4)
                    TextField("링크", text: $profile.link)
                    if let url = profile.url { Link("링크 열기", destination: url) }
                    TextField("메모", text: $profile.note, axis: .vertical).lineLimit(1...3)
                    if !profile.source.isEmpty { LabeledContent("출처", value: profile.source) }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if person?.profile != nil {
                    Button("정보 지우기", role: .destructive) {
                        editor.setPersonProfile(personID, name: person?.name ?? name, profile: nil)
                        dismiss()
                    }
                    .help("이름은 두고 붙인 정보만 지웁니다.")
                }
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("저장") {
                    editor.setPersonProfile(personID, name: name, profile: profile)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
                .help(canSave ? "이 인물에 이름과 정보를 붙입니다." : "이름을 입력하세요.")
            }
            .padding(12)
        }
        .frame(width: 520, height: 680)
        .task { await start() }
        .onDisappear { task?.cancel() }
    }

    @ViewBuilder private var finder: some View {
        HStack(spacing: 12) {
            Group {
                if let image = editor.personThumbnails[personID] {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "person.crop.square").resizable().aspectRatio(contentMode: .fit).foregroundStyle(.secondary).padding(12)
                }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(person?.name ?? "없는 인물").font(.headline)
                HStack(spacing: 8) {
                    TextField("이름", text: $query, prompt: Text("이름으로 찾기 (예: 가수 유이)"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { find(query) }
                    Button("찾기") { find(query) }
                        .disabled(PersonLookup.query(query) == nil)
                        .help("공개 인물 정보를 찾습니다.")
                }
            }
        }
        if !webNote.isEmpty { Text(webNote).font(.caption).foregroundStyle(.secondary) }
        if let hints {
            if !hints.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("자막·화면 글자·파일 이름 후보 (★ 우선 확인)").font(.caption).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 4, alignment: .leading)], alignment: .leading, spacing: 4) {
                        ForEach(hints, id: \.name) { hint in
                            Button((hint.isLikely ? "★ " : "") + hint.name) { query = hint.name; find(hint.name) }.controlSize(.small).lineLimit(1)
                                .help("‘\(hint.name)’(으)로 찾기" + (hint.isLikely ? "" : " · 말하는 다른 사람의 이름일 수 있습니다."))
                        }
                    }
                }
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("화면 글자에서 이름을 읽는 중… 처음에는 30초쯤 걸릴 수 있습니다.").font(.caption).foregroundStyle(.secondary)
            }
        }
        switch search {
        case .idle: EmptyView()
        case .running:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("‘\(searched)’ 찾는 중…").font(.caption).foregroundStyle(.secondary)
            }
        case .failed:
            HStack {
                Label("인터넷에 연결하지 못했거나 응답이 없습니다.", systemImage: "wifi.exclamationmark").font(.caption)
                Spacer()
                Button("다시 시도") { find(searched) }.controlSize(.small)
            }
        case .done(let matches) where matches.isEmpty:
            VStack(alignment: .leading, spacing: 8) {
                Label("‘\(searched)’의 공개 정보를 찾지 못했습니다.", systemImage: "person.crop.circle.badge.questionmark").font(.callout)
                Text("이름을 바꿔 다시 찾거나, 아래에 직접 입력하세요.").font(.caption).foregroundStyle(.secondary)
                Button("브라우저에서 ‘\(searched)’ 검색", systemImage: "safari") {
                    if let url = URL(string: "https://www.google.com/search")?.appending(queryItems: [.init(name: "q", value: searched)]) { NSWorkspace.shared.open(url) }
                }
                .controlSize(.small)
            }
        case .done(let matches):
            // 고르면 목록을 접어 채워진 입력란이 바로 보이게 합니다.
            ForEach(matches.filter { picked == nil || $0.id == picked }) { match in row(match) }
            if picked != nil, matches.count > 1 {
                Button("다른 결과 \(matches.count - 1)명 보기") { picked = nil }.controlSize(.small)
            }
        }
    }

    private func row(_ match: PersonLookup.Match) -> some View {
        Button { pick(match) } label: {
            HStack(alignment: .top, spacing: 8) {
                AsyncImage(url: PersonLookupService.imageURL(match.imageFile)) { $0.resizable().aspectRatio(contentMode: .fill) } placeholder: {
                    Image(systemName: "person.crop.square").foregroundStyle(.secondary)
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(match.name).font(.callout.weight(.medium))
                    let facts = [match.profile.occupation, match.profile.birth, match.profile.nationality].filter { !$0.isEmpty }.joined(separator: " · ")
                    if !facts.isEmpty { Text(facts).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    Text(match.profile.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 4)
                Image(systemName: picked == match.id ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(picked == match.id ? Color.accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("이 사람의 정보로 아래를 채웁니다.")
        .accessibilityAddTraits(picked == match.id ? .isSelected : [])
    }

    private func start() async {
        guard hints == nil, let person else { return }
        profile = person.profile ?? PersonProfile()
        let known = PersonLookup.query(person.name)
        name = known ?? ""
        query = known ?? ""
        // 이미 붙인 정보가 있으면 고치러 온 것이므로 저절로 찾지 않습니다.
        if let startName, person.profile == nil {
            query = startName
            find(startName)
        } else if let known, person.profile == nil {
            find(known)
        }
        let project = editor.project
        let names = await Task.detached(priority: .utility) {
            let spans = PersonIndex.entries(people: [person], in: project).first?.spans ?? []
            return PersonLookup.subtitleNames(in: project, spans: spans)
        }.value
        guard !Task.isCancelled else { return }
        var read: [PersonLookup.NameHint] = []
        if names.isEmpty {
            read = await PersonLookupService.hints(for: person, among: editor.recognizedPeople)
        } else {
            let web = person.profile == nil && startName == nil ? await PersonWebSearch.check(person, candidates: names) : PersonWebSearch.Result()
            webNote = web.note
            let ordered = web.names + names.filter { !web.names.contains($0) }
            read = ordered.map { .init(name: $0, isLikely: web.names.contains($0) || $0 == ordered.first) }
        }
        guard !Task.isCancelled else { return }
        hints = read
        // 읽는 동안 사용자가 이미 이름을 썼으면 그대로 둡니다.
        if person.profile == nil, query.isEmpty, name.isEmpty, case .idle = search, let first = read.first(where: \.isLikely)?.name {
            // 화면의 이름이 이 사람 이름이 아닐 수 있으니(관객 등) 찾기만 하고 이름 칸은 채우지 않습니다.
            query = first
            find(first, fillsName: false)
        }
    }

    private func find(_ raw: String, fillsName: Bool = true) {
        guard let text = PersonLookup.query(raw) else { return }
        task?.cancel()
        searched = text
        picked = nil
        search = .running
        task = Task {
            do {
                let found = try await PersonLookupService.search(text)
                guard !Task.isCancelled else { return }
                search = .done(found)
                // 못 찾았으면 찾던 이름을 입력란에 옮겨 바로 이어 쓸 수 있게 합니다.
                if found.isEmpty, fillsName, name.isEmpty { name = text }
            } catch {
                guard !Task.isCancelled else { return }
                search = .failed
            }
        }
    }

    private func pick(_ match: PersonLookup.Match) {
        picked = match.id
        name = match.name
        let note = profile.note
        profile = match.profile
        profile.note = note
    }
}


struct PersonWebOptions: View {
    let editor: VideoEditorModel
    @AppStorage(PersonWebSearch.preference) private var enabled = false
    @State private var open = false
    @State private var key = ""
    @State private var note = ""

    var body: some View {
        Button {
            open = true
        } label: {
            Label("웹 이미지 검색 설정", systemImage: enabled ? "globe.americas.fill" : "globe")
                .labelStyle(.iconOnly)
        }
        .help("인물 이름 찾기 · 웹 이미지 검색 설정")
        .popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: 10) {
                Text("인물 이름 찾기").font(.headline)
                Text("자막 속 이름으로 공개 사진을 찾아 Mac에서 얼굴을 비교합니다.")
                Toggle("Google 웹 이미지 검색도 사용", isOn: Binding(
                    get: { enabled },
                    set: { value in
                        if value && APIKeyStore.read(rawAccount: PersonWebSearch.keyAccount).isEmpty {
                            note = "먼저 Google Cloud Vision API 키를 저장해 주세요."
                        } else {
                            enabled = value
                            editor.editChat.suggestions = [:]
                            note = ""
                        }
                    }
                ))
                Text("켜면 이 Mac의 모든 프로젝트에서 인물 이름을 찾을 때마다 영상 속 대표 얼굴 사진을 Google Cloud Vision에 보냅니다. API 이용료가 발생할 수 있습니다. 채팅에 직접 첨부한 사진은 보내지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SecureField("Google Cloud Vision API 키", text: $key)
                HStack {
                    Button("키체인에 저장") { save(key) }.disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("키 삭제") { save("") }
                    Link("설정 안내", destination: URL(string: "https://cloud.google.com/vision/docs/detecting-web")!)
                }
                if !note.isEmpty { Text(note).font(.caption) }
            }
            .padding().frame(width: 340)
            .onDisappear { key = "" }
        }
    }

    private func save(_ value: String) {
        do {
            try APIKeyStore.write(value, rawAccount: PersonWebSearch.keyAccount)
            if value.isEmpty { enabled = false }
            key = ""
            note = value.isEmpty ? "키를 삭제했습니다." : "키를 저장했습니다. 웹 이미지 검색을 켜 주세요."
            editor.editChat.suggestions = [:]
        } catch { note = "키체인에 저장하지 못했습니다." }
    }
}
