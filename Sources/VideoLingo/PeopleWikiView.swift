import AVKit
import SwiftUI
import VideoLingoCore

/// 인물 위키 창입니다. 왼쪽에서 사람을 고르고 오른쪽에서 문서를 읽고 고칩니다.
struct PeopleWikiView: View {
    @State private var search = ""
    @State private var isCollecting = false
    private var wiki: PeopleWikiManager { .shared }
    private var bank: FaceBankManager { .shared }
    private var collector: PeopleCollector { .shared }

    var body: some View {
        @Bindable var wiki = wiki
        NavigationSplitView {
            List(selection: Binding(get: { isCollecting ? nil : wiki.selection }, set: { if let id = $0 { wiki.selection = id; isCollecting = false } })) {
                ForEach(wiki.wiki.search(search, in: bank.bank)) { person in
                    let page = wiki.wiki[person.id]
                    HStack(spacing: 8) {
                        PersonPhoto(face: person.cover, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.title).lineLimit(1).foregroundStyle(person.isNamed ? .primary : .secondary)
                            Text(person.profile?.occupation.isEmpty == false ? person.profile!.occupation : page.clips.isEmpty ? "얼굴 \(person.faces.count)장" : "클립 \(page.clips.count)개")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .tag(person.id)
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: "이름, #태그, 한 말")
            .overlay {
                if wiki.isLoaded, !search.isEmpty, wiki.wiki.search(search, in: bank.bank).isEmpty { ContentUnavailableView.search(text: search) }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        } detail: {
            VStack(spacing: 0) {
                if let error = wiki.error ?? bank.error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
                if !wiki.isLoaded { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                else if isCollecting { PeopleCollectView(open: open) }
                else if let id = wiki.selection, let person = bank.bank[id] { PersonPageView(person: person, open: open).id(id) }
                else {
                    ContentUnavailableView {
                        Label(bank.bank.people.isEmpty ? "저장한 인물이 없습니다" : "인물을 고르세요", systemImage: "person.text.rectangle")
                    } description: {
                        Text("유튜브 영상에서 말하는 사람의 얼굴과 짧은 영상, 목소리를 모아 문서로 정리합니다.")
                    } actions: {
                        Button("유튜브에서 수집…") { isCollecting = true }.buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .navigationTitle("인물 위키")
        .navigationSubtitle("\(bank.bank.people.count)명")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if collector.isBusy, !isCollecting { ProgressView().controlSize(.small).help(collector.status) }
                Button("유튜브에서 수집", systemImage: "person.crop.rectangle.badge.plus") { isCollecting = true }
                    .help("유튜브 영상에 나온 사람들의 얼굴과 짧은 영상, 목소리를 모읍니다")
                Button("문서 폴더 보기", systemImage: "folder") { NSWorkspace.shared.open(wiki.pagesFolder) }
                    .disabled(bank.bank.people.isEmpty)
                    .help("마크다운 문서가 든 폴더를 엽니다. 이 문서는 앱이 새로 쓰므로 고치려면 이 창에서 고치세요")
            }
        }
        .task {
            await wiki.load()
            // 전에 저장한 사람들의 문서도 처음 열 때 만듭니다.
            wiki.bankChanged()
        }
        .onChange(of: wiki.request, initial: true) { _, request in
            guard let request else { return }
            wiki.request = nil
            Task {
                await wiki.load()
                switch request {
                case .collect(let text):
                    isCollecting = true
                    if !text.isEmpty, !collector.isBusy, collector.phase != .reviewing { collector.query = text; collector.search() }
                case .open(let name):
                    if let name {
                        if let person = wiki.wiki.person(called: name, in: bank.bank) { open(person.id) } else { search = name; isCollecting = false }
                    }
                case .insert: break
                }
            }
        }
    }

    private func open(_ id: UUID) { wiki.selection = id; isCollecting = false }
}

struct PersonPhoto: View {
    var face: FaceBank.Face?
    var jpeg: Data?
    let size: CGFloat
    var body: some View {
        Group {
            if let image = jpeg.flatMap(NSImage.init(data:)) ?? FaceBankManager.shared.image(face) { Image(nsImage: image).resizable().scaledToFill() }
            else { Image(systemName: "person.crop.square").resizable().scaledToFit().foregroundStyle(.secondary).padding(size / 6) }
        }
        .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
    }
}

// MARK: - 인물 문서

private struct PersonPageView: View {
    let person: FaceBank.Person
    let open: (UUID) -> Void
    @State private var name = ""
    @State private var aliases = ""
    @State private var affiliation = ""
    @State private var tags = ""
    @State private var text = ""
    @State private var isWriting = false
    @State private var player = AVPlayer()
    @State private var playing: UUID?
    @State private var deletingClip: PeopleWiki.Clip?
    @State private var isDeleting = false
    @State private var matches: [PersonLookup.Match]?
    @State private var isLooking = false
    @State private var lookupProblem: String?
    @State private var relation: UUID?
    @State private var kind = ""
    @FocusState private var focus: Field?
    private enum Field { case name, aliases, affiliation, tags }
    private var wiki: PeopleWikiManager { .shared }
    private var bank: FaceBankManager { .shared }
    private var page: PeopleWiki.Page { wiki.wiki[person.id] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                facts
                about
                clips
                people
                records
            }
            .padding(24).frame(maxWidth: 820, alignment: .leading).frame(maxWidth: .infinity)
        }
        .onAppear(perform: read)
        .onChange(of: focus) { old, _ in if old != nil { save() } }
        .onChange(of: page) { if focus == nil, !isWriting { read() } }
        .onDisappear { save(); if isWriting { saveBody() }; player.pause() }
        .confirmationDialog("이 클립을 삭제할까요?", isPresented: Binding(get: { deletingClip != nil }, set: { if !$0 { deletingClip = nil } }), presenting: deletingClip) { clip in
            Button("삭제", role: .destructive) { stop(); wiki.removeClip(clip.id, from: person.id) }
        } message: { _ in Text("저장한 짧은 영상과 목소리를 함께 지웁니다. 되돌릴 수 없습니다.") }
        .confirmationDialog("‘\(person.title)’을(를) 삭제할까요?", isPresented: $isDeleting) {
            Button("삭제", role: .destructive) { stop(); bank.remove([person.id]) }
        } message: { Text("얼굴 사진, 성문, 짧은 영상, 목소리, 문서를 모두 지웁니다. 되돌릴 수 없습니다.") }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            PersonPhoto(face: person.cover, size: 96)
            VStack(alignment: .leading, spacing: 8) {
                TextField("이름", text: $name).textFieldStyle(.plain).font(.largeTitle.weight(.semibold)).focused($focus, equals: .name).onSubmit(save)
                if let line = person.profile?.headline, !line.isEmpty { Text(line).foregroundStyle(.secondary) }
                if let summary = person.profile?.summary, !summary.isEmpty { Text(summary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                HStack(spacing: 8) {
                    Button(isLooking ? "찾는 중…" : "위키백과에서 정보 찾기") { look() }.disabled(isLooking || PersonLookup.query(name) == nil)
                        .help("이름만 보내 공개된 인물 정보를 찾습니다. 얼굴 사진은 보내지 않습니다")
                    if let url = person.profile?.url { Link("출처 열기", destination: url) }
                    Spacer()
                    Button("인물 삭제…", role: .destructive) { isDeleting = true }
                }
                .controlSize(.small)
                if let lookupProblem { Text(lookupProblem).font(.caption).foregroundStyle(.orange) }
                if let matches {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(matches.prefix(5)) { match in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) { Text(match.name); Text(match.profile.headline).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                                Spacer()
                                Button("이 사람") { bank.setProfile(match.profile, for: person.id); self.matches = nil }.controlSize(.small)
                            }
                        }
                        Button("닫기") { self.matches = nil }.controlSize(.small)
                    }
                    .padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private var facts: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
            row("별칭", "쉼표로 나눠 적기", $aliases, .aliases)
            row("소속", "회사, 팀, 프로그램", $affiliation, .affiliation)
            row("태그", "예: 배우, 예능", $tags, .tags)
            GridRow {
                Text("목소리").foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(person.voice?.tone.map { "\($0.isLow ? "낮은" : "높은") 목소리 약 \(Int($0.pitch.rounded()))Hz" } ?? "아직 모름").monospacedDigit()
                    if person.voice?.prints?.isEmpty == false { Label("성문 있음", systemImage: "waveform").font(.caption).foregroundStyle(.secondary).help("얼굴이 안 보여도 목소리로 알아봅니다") }
                    Text("더빙").foregroundStyle(.secondary)
                    VoicePicker(voice: Binding(get: { person.voice?.dubbing }, set: { if let voice = $0 { bank.setVoice(voice, for: person.id) } }), allowsAutomatic: person.voice?.dubbing == nil)
                }
                .controlSize(.small)
            }
        }
    }

    private func row(_ title: String, _ hint: String, _ value: Binding<String>, _ field: Field) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            TextField(title, text: value, prompt: Text(hint)).labelsHidden().textFieldStyle(.roundedBorder).focused($focus, equals: field).onSubmit(save)
        }
    }

    private var about: some View {
        section("본문") {
            if isWriting {
                TextEditor(text: $text).font(.body).frame(minHeight: 160).padding(4).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                HStack {
                    Text("마크다운으로 적습니다. [[이름]]은 그 인물의 문서로 이어집니다.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("취소") { text = page.body; isWriting = false }.keyboardShortcut(.cancelAction)
                    Button("저장") { saveBody() }.keyboardShortcut("s").buttonStyle(.borderedProminent)
                }
            } else {
                if page.body.isEmpty { Text("아직 적은 내용이 없습니다.").foregroundStyle(.secondary) } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(page.body.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { Text(rendered(String($0.element))) }
                    }
                    .textSelection(.enabled)
                    .environment(\.openURL, OpenURLAction { url in
                        guard url.scheme == "person", let id = UUID(uuidString: url.host() ?? "") else { return .systemAction }
                        open(id)
                        return .handled
                    })
                }
                Button("본문 고치기") { text = page.body; isWriting = true }.controlSize(.small)
            }
        }
    }

    private func rendered(_ line: String) -> AttributedString {
        var source = line.replacing(/^#+\s*(.+)$/) { "**\($0.1)**" }.replacing(/^[-*]\s+/, with: "• ")
        for name in Set(PeopleWiki.links(in: line)) {
            let link = wiki.wiki.person(called: name, in: bank.bank).map { "[\(name)](person://\($0.id.uuidString))" } ?? name
            source = source.replacingOccurrences(of: "[[\(name)]]", with: link)
        }
        return (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
    }

    private var clips: some View {
        section("영상과 목소리 \(page.clips.count)개") {
            if page.clips.isEmpty { Text("유튜브에서 수집하면 이 사람이 말하는 짧은 대목이 여기에 모입니다.").foregroundStyle(.secondary) }
            if playing != nil { VideoPlayer(player: player).aspectRatio(16 / 9, contentMode: .fit).frame(maxWidth: 480).clipShape(RoundedRectangle(cornerRadius: 8)) }
            ForEach(page.clips) { clip in
                let source = wiki.wiki.sources[clip.source]
                HStack(spacing: 8) {
                    Button(playing == clip.id ? "멈추기" : "재생", systemImage: playing == clip.id ? "stop.fill" : "play.fill") { playing == clip.id ? stop() : play(wiki.video(clip.id), clip.id) }.labelStyle(.iconOnly)
                    Button("목소리만 듣기", systemImage: "waveform") { play(wiki.voice(clip.id), clip.id) }.labelStyle(.iconOnly).help("목소리만 듣기")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(clip.text.isEmpty ? "말한 내용 없음" : clip.text).lineLimit(2).foregroundStyle(clip.text.isEmpty ? .secondary : .primary)
                        Text("\(Int((clip.end - clip.start).rounded()))초 · \(source?.title ?? "") \(PeopleWiki.clock(clip.start))").font(.caption).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
                    }
                    Spacer(minLength: 8)
                    Button("편집에 넣기") { if let editor = wiki.app?.editor { wiki.insert([clip], name: person.title, into: editor) } }
                        .disabled(wiki.app == nil)
                        .help(wiki.app == nil ? "편집 화면의 인물 탭에서 위키를 열면 쓸 수 있습니다" : "편집 중인 타임라인의 재생 위치에 넣습니다")
                }
                .controlSize(.small)
                .draggable(wiki.video(clip.id))
                .contextMenu {
                    Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([wiki.video(clip.id)]) }
                    if let url = source.flatMap({ URL(string: $0.link(at: clip.start)) }) { Button("원본 영상의 그 대목 열기") { NSWorkspace.shared.open(url) } }
                    Button("삭제…", role: .destructive) { deletingClip = clip }
                }
            }
        }
    }

    @ViewBuilder private var people: some View {
        let met = wiki.wiki.together(with: person.id), back = wiki.wiki.backlinks(to: person.id, in: bank.bank)
        section("이어진 사람") {
            ForEach(page.relations, id: \.self) { item in
                HStack(spacing: 8) {
                    link(item.person, item.kind)
                    Button("관계 지우기", systemImage: "xmark") { wiki.edit(person.id, "관계 지움") { $0.relations.removeAll { $0 == item } } }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            ForEach(met.prefix(12), id: \.person) { link($0.person, "함께 나온 영상 \($0.videos)편") }
            ForEach(back.filter { id in !met.contains { $0.person == id } }, id: \.self) { link($0, "문서에서 이 사람을 적음") }
            HStack(spacing: 8) {
                Picker("사람", selection: $relation) {
                    Text("사람 고르기").tag(UUID?.none)
                    ForEach(bank.bank.sorted().filter { $0.isNamed && $0.id != person.id }) { Text($0.name).tag(UUID?.some($0.id)) }
                }
                .labelsHidden().fixedSize()
                TextField("관계", text: $kind, prompt: Text("예: 동료")).labelsHidden().textFieldStyle(.roundedBorder).frame(maxWidth: 160).onSubmit(relate)
                Button("관계 추가", action: relate).disabled(relation == nil)
            }
            .controlSize(.small)
        }
    }

    private func relate() {
        guard let other = relation else { return }
        let item = PeopleWiki.Relation(person: other, kind: kind.trimmingCharacters(in: .whitespacesAndNewlines))
        wiki.edit(person.id, "관계 추가") { if !$0.relations.contains(item) { $0.relations.append(item) } }
        relation = nil
        kind = ""
    }

    @ViewBuilder private func link(_ id: UUID, _ note: String) -> some View {
        if let other = bank.bank[id] {
            Button { save(); open(id) } label: {
                HStack(spacing: 8) { PersonPhoto(face: other.cover, size: 24); Text(other.title); Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var records: some View {
        if !page.sources.isEmpty {
            section("출처") {
                ForEach(page.sources.compactMap { wiki.wiki.sources[$0] }) { source in
                    HStack(spacing: 8) {
                        if let url = URL(string: source.url) { Link(destination: url) { Text(source.title).lineLimit(1) } } else { Text(source.title).lineLimit(1) }
                        Text([source.channel, source.day].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        if !page.changes.isEmpty {
            DisclosureGroup("바뀐 기록") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(page.changes.reversed().enumerated()), id: \.offset) { Text("\($0.element.at.formatted(date: .abbreviated, time: .shortened)) · \($0.element.what)").font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
            }
        }
    }

    private func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) { Text(title).font(.headline); content() }
    }

    private func play(_ url: URL, _ id: UUID) {
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        playing = id
        player.play()
    }
    private func stop() { player.pause(); player.replaceCurrentItem(with: nil); playing = nil }

    private func read() {
        name = person.name
        aliases = page.aliases.joined(separator: ", ")
        affiliation = page.affiliation
        tags = page.tags.joined(separator: ", ")
        text = page.body
    }

    private func save() {
        guard let now = bank.bank[person.id] else { return }
        if name != now.name {
            bank.rename(person.id, to: name)
            if let new = bank.bank[person.id]?.name {
                name = new
                wiki.app?.editor.applyBankName(new, was: now.name, bankID: person.id)
            }
        }
        func items(_ text: String) -> [String] { PeopleWiki.list(text.split(separator: ",").map(String.init)) }
        wiki.edit(person.id, "정보 고침") { page in
            page.aliases = items(aliases)
            page.affiliation = affiliation.trimmingCharacters(in: .whitespacesAndNewlines)
            page.tags = items(tags)
        }
    }

    private func saveBody() {
        isWriting = false
        wiki.edit(person.id, "본문 고침") { $0.body = text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func look() {
        save()
        isLooking = true
        lookupProblem = nil
        let query = name
        Task {
            defer { isLooking = false }
            do {
                let found = PersonAutoLookup.exact(try await PersonLookupService.search(query), name: query)
                matches = found.isEmpty ? nil : found
                if found.isEmpty { lookupProblem = "이름이 같은 공개 인물 정보를 찾지 못했습니다." }
            } catch { lookupProblem = "정보를 찾지 못했습니다. 인터넷 연결을 확인해 주세요." }
        }
    }
}

// MARK: - 수집

private struct PeopleCollectView: View {
    let open: (UUID) -> Void
    @State private var player = AVPlayer()
    @State private var playing: UUID?
    private var collector: PeopleCollector { .shared }

    var body: some View {
        @Bindable var collector = collector
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("찾을 말이나 유튜브 주소", text: $collector.query, prompt: Text("유튜브 주소, 채널 주소, 또는 찾을 말")).labelsHidden().textFieldStyle(.roundedBorder).onSubmit(collector.search)
                    .disabled(collector.isBusy || collector.phase == .reviewing)
                Button("찾기", action: collector.search).disabled(collector.isBusy || collector.phase == .reviewing || collector.query.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(16)
            Divider()
            if !collector.isReady {
                ContentUnavailableView("얼굴 전용 모델이 필요합니다", systemImage: "face.dashed", description: Text("편집 화면의 인물 탭에서 얼굴 모델을 설치하면 같은 사람을 알아보고 모을 수 있습니다."))
            } else { content }
            Divider()
            footer.padding(16)
        }
        .onDisappear { player.pause() }
    }

    @ViewBuilder private var content: some View {
        @Bindable var collector = collector
        switch collector.phase {
        case .searching, .scanning, .saving:
            VStack(spacing: 12) {
                ProgressView(value: collector.progress).frame(maxWidth: 320)
                Text(collector.status).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .choosing:
            List($collector.choices) { $choice in
                Toggle(isOn: $choice.isOn) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(choice.video.title).lineLimit(2)
                        Text([choice.video.channel, choice.video.duration.map(PeopleWiki.clock) ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
        case .reviewing:
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(collector.notes, id: \.self) { Label($0, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary) }
                    if playing != nil { VideoPlayer(player: player).aspectRatio(16 / 9, contentMode: .fit).frame(maxWidth: 480).clipShape(RoundedRectangle(cornerRadius: 8)) }
                    ForEach($collector.found) { $person in card($person); Divider() }
                }
                .padding(16)
            }
        case .idle:
            ContentUnavailableView(collector.savedCount > 0 ? "\(collector.savedCount)명을 저장했습니다" : "영상에서 인물 모으기", systemImage: collector.savedCount > 0 ? "checkmark.circle" : "person.crop.rectangle.badge.plus",
                                   description: Text("영상에서 말하는 사람을 찾아 보여 드립니다. 이름을 확인해 저장한 사람만 이 Mac에 남습니다."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func card(_ person: Binding<PeopleCollector.Person>) -> some View {
        let one = person.wrappedValue
        return HStack(alignment: .top, spacing: 12) {
            Toggle("저장", isOn: person.isOn).labelsHidden().toggleStyle(.checkbox).accessibilityLabel("이 사람 저장")
            PersonPhoto(jpeg: one.faces.first?.sample.thumbnailJPEGData, size: 72)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("이름", text: person.name, prompt: Text("이름을 적으면 저장합니다")).labelsHidden().textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                        .onChange(of: one.name) { old, new in if old.isEmpty != new.isEmpty { person.wrappedValue.isOn = !new.isEmpty } }
                    ForEach(one.suggestions.filter { $0 != one.name }.prefix(4), id: \.self) { name in Button(name) { person.wrappedValue.name = name; person.wrappedValue.isOn = true } }
                }
                .controlSize(.small)
                Text([one.evidence, "말한 대목 \(one.lines)곳", one.match?.profile.headline ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 4) { ForEach(one.faces.dropFirst().prefix(6)) { PersonPhoto(jpeg: $0.sample.thumbnailJPEGData, size: 36) } }
                ForEach(person.takes) { $take in
                    HStack(spacing: 8) {
                        Toggle("클립 저장", isOn: $take.isOn).labelsHidden().toggleStyle(.checkbox)
                        Button(playing == take.id ? "멈추기" : "재생", systemImage: playing == take.id ? "stop.fill" : "play.fill") { play(take) }.labelStyle(.iconOnly)
                        Text("\(PeopleWiki.clock(take.start)) · \(Int((take.end - take.start).rounded()))초").monospacedDigit().foregroundStyle(.secondary)
                        Text(take.text).lineLimit(1)
                    }
                    .font(.caption).controlSize(.small)
                }
                if one.takes.isEmpty { Text("목소리를 확인하지 못해 얼굴만 저장합니다.").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
    }

    private func play(_ take: PeopleCollector.Take) {
        if playing == take.id { player.pause(); playing = nil; return }
        let item = AVPlayerItem(url: take.file)
        item.forwardPlaybackEndTime = CMTime(seconds: take.end, preferredTimescale: 600)
        player.replaceCurrentItem(with: item)
        player.seek(to: CMTime(seconds: take.start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        playing = take.id
        player.play()
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let problem = collector.problem { Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange).lineLimit(2) }
            else { Text("얼굴과 목소리는 이 Mac에만 저장합니다. 이름을 찾을 때는 사람과 프로그램의 이름만 위키백과에 보냅니다.").font(.caption).foregroundStyle(.secondary) }
            Spacer()
            if collector.isBusy { Button("중지", action: collector.cancel).keyboardShortcut(.cancelAction) }
            else if collector.phase == .choosing {
                let count = collector.choices.filter(\.isOn).count
                Button(count == 0 ? "인물 찾기" : "영상 \(count)편에서 인물 찾기", action: collector.scan).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(count == 0)
            } else if collector.phase == .reviewing {
                let count = collector.found.filter { $0.isOn && !FaceBank.cleanName($0.name).isEmpty }.count
                Button("모두 버리기") { player.pause(); player.replaceCurrentItem(with: nil); playing = nil; collector.discard() }.help("저장하지 않은 사람과 받은 영상을 지웁니다")
                Button(count == 0 ? "저장" : "\(count)명 저장") { player.pause(); player.replaceCurrentItem(with: nil); playing = nil; collector.save() }.buttonStyle(.borderedProminent).disabled(count == 0)
                    .help(count == 0 ? "저장할 사람의 이름을 적으세요" : "이름을 확인한 사람만 저장합니다")
            }
        }
    }
}
