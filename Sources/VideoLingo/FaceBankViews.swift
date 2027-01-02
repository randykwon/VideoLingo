import SwiftUI
import VideoLingoCore

/// 인물 탭의 "인물 뱅크". 스캔한 사람들의 얼굴과 목소리를 저장하고 관리 창을 엽니다.
struct FaceBankSection: View {
    let editor: VideoEditorModel
    @Environment(AppModel.self) private var app: AppModel?
    @Environment(\.openWindow) private var openWindow
    @State private var isOpen = false
    private var bank: FaceBankManager { .shared }
    private var hasModel: Bool { FaceModelManager.shared.hasInstalledCoreMLModel }

    var body: some View {
        @Bindable var bank = bank
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("인물 뱅크", systemImage: "person.crop.square.filled.and.at.rectangle")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !bank.bank.people.isEmpty {
                    Text("\(bank.bank.people.count)명").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            EditorSpeakerMatchButton(editor: editor, fills: true, explains: true)
                .buttonStyle(.borderedProminent)
            HStack(spacing: 8) {
                Button { isOpen = true } label: { Label("열기…", systemImage: "square.grid.2x2").frame(maxWidth: .infinity) }
                    .help("저장한 얼굴을 보고 이름을 붙이거나 합치고, 사진을 추가합니다.")
                Button("모두 저장") { editor.savePeopleToFaceBank() }
                    .disabled(editor.isScanningPeople || !editor.recognizedPeople.contains { $0.recognitionKind != .voice })
                    .help("아래 인물 목록의 얼굴을 모두 인물 뱅크에 저장합니다.")
            }
            .buttonStyle(.bordered)
            Button {
                PeopleWikiManager.shared.app = app
                openWindow(id: "people-wiki")
            } label: { Label("인물 위키…", systemImage: "person.text.rectangle").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
                .help("인물마다 정보와 짧은 영상, 목소리를 문서로 봅니다. 유튜브에서 새 인물을 모을 수도 있습니다.")
            Toggle("스캔하면 자동으로 저장", isOn: $bank.autoSaves)
                .toggleStyle(.checkbox).font(.caption).disabled(!hasModel)
                .help(hasModel ? "인물 스캔이 끝나면 처음 보는 얼굴을 저장하고, 아는 얼굴에는 이름을 붙입니다. 얼굴은 이 Mac에만 저장합니다."
                      : "얼굴 전용 모델을 설치하면 쓸 수 있습니다. 없으면 같은 사람을 알아보지 못해 중복으로 쌓입니다.")
            FaceBankMessages()
        }
        .controlSize(.small)
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task { await bank.load() }
        .sheet(isPresented: $isOpen) { FaceBankSheet(editor: editor) }
    }
}

private struct FaceBankMessages: View {
    private var bank: FaceBankManager { .shared }
    var body: some View {
        if !bank.status.isEmpty { Text(bank.status).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
        if let error = bank.error {
            Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct FaceBankSheet: View {
    let editor: VideoEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State var selection: Set<UUID> = []
    @State private var deleting: Set<UUID> = []
    private var bank: FaceBankManager { .shared }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("인물 뱅크").font(.headline)
                Text("\(bank.bank.people.count)명").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if bank.isImporting { ProgressView().controlSize(.small) }
                Button("사진 추가…", systemImage: "photo.badge.plus") { bank.choosePhotos() }
                    .disabled(bank.isImporting)
                    .help("사진 속 얼굴을 저장합니다. 이미 있는 사람이면 그 사람에게 더합니다. 사진을 이 창에 끌어다 놓아도 됩니다.")
            }
            .padding(16)
            Divider()
            if !bank.isLoaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if bank.bank.people.isEmpty {
                ContentUnavailableView("저장한 얼굴이 없습니다", systemImage: "person.crop.square",
                                       description: Text("인물 탭에서 영상을 스캔하거나, 얼굴이 나온 사진을 이곳에 끌어다 놓으세요."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    people.frame(width: 260)
                    Divider()
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) { FaceBankMessages() }
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .frame(width: 760, height: 560)
        .task { await bank.load() }
        .dropDestination(for: URL.self) { urls, _ in
            let photos = urls.filter(FaceBankManager.isPhoto)
            guard !photos.isEmpty, !bank.isImporting else { return false }
            Task { await bank.addPhotos(photos) }
            return true
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button("삭제", role: .destructive) {
                bank.remove(deleting)
                selection.subtract(deleting)
                deleting = []
            }
        } message: {
            Text("저장한 얼굴 사진과 인물 위키의 문서, 짧은 영상, 목소리도 함께 지웁니다. 되돌릴 수 없습니다. 원본 영상과 인물 목록은 그대로입니다.")
        }
    }

    private var deleteTitle: String {
        if deleting.count == 1, let id = deleting.first { return "‘\(bank.bank[id]?.title ?? "")’을(를) 인물 뱅크에서 삭제할까요?" }
        return "\(deleting.count)명을 인물 뱅크에서 삭제할까요?"
    }

    private var people: some View {
        VStack(spacing: 0) {
            TextField("이름 검색", text: $search).textFieldStyle(.roundedBorder).padding(12)
            List(selection: $selection) {
                ForEach(bank.bank.sorted(matching: search)) { person in
                    HStack(spacing: 8) {
                        FaceBankPhoto(face: person.cover, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.title).lineLimit(1).foregroundStyle(person.isNamed ? .primary : .secondary)
                            Text("얼굴 \(person.faces.count)장 · 영상 \(person.videos.count)개" + (person.voice == nil ? "" : " · 목소리"))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .tag(person.id)
                }
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                if ids.count > 1 { Button("한 사람으로 합치기") { merge(ids) } }
                if !ids.isEmpty { Button("삭제…", role: .destructive) { deleting = ids } }
            }
            .onDeleteCommand { deleting = selection }
        }
    }

    private func merge(_ ids: Set<UUID>) { if let kept = bank.merge(ids) { selection = [kept] } }

    @ViewBuilder private var detail: some View {
        let picked = bank.bank.people.filter { selection.contains($0.id) }
        if picked.count == 1, let person = picked.first {
            FaceBankPersonView(editor: editor, person: person, merge: merge, delete: { deleting = [person.id] }, close: { dismiss() })
                .id(person.id)
        } else if picked.count > 1 {
            VStack(spacing: 16) {
                HStack(spacing: 8) { ForEach(picked.prefix(6)) { FaceBankPhoto(face: $0.cover, size: 64) } }
                Text("\(picked.count)명 선택").font(.headline)
                HStack(spacing: 8) {
                    Button("한 사람으로 합치기") { merge(selection) }.buttonStyle(.borderedProminent)
                        .help("모두 같은 사람일 때 합칩니다. 이름이 있는 쪽의 이름을 씁니다.")
                    Button("삭제…", role: .destructive) { deleting = selection }
                }
            }
        } else {
            ContentUnavailableView("사람을 고르세요", systemImage: "person.crop.square",
                                   description: Text("같은 사람이 나뉘어 있으면 ⌘를 누른 채 여러 명을 골라 합칠 수 있습니다."))
        }
    }
}

private struct FaceBankPersonView: View {
    let editor: VideoEditorModel
    let person: FaceBank.Person
    let merge: (Set<UUID>) -> Void
    let delete: () -> Void
    let close: () -> Void
    @State private var name = ""
    @FocusState private var isNaming: Bool
    private var bank: FaceBankManager { .shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    FaceBankPhoto(face: person.cover, size: 72)
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("이름 입력", text: $name).textFieldStyle(.roundedBorder).font(.title3)
                            .focused($isNaming).onSubmit(save)
                        if let headline = person.profile?.headline, !headline.isEmpty {
                            Text(headline).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Text("\(person.addedAt.formatted(date: .abbreviated, time: .omitted)) 저장").font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 8) {
                    Button("이 사람이 나오는 영상 찾기", systemImage: "person.crop.badge.magnifyingglass", action: find)
                        .buttonStyle(.borderedProminent)
                        .disabled(person.faces.isEmpty || editor.faceFinder.running || editor.isScanningPeople || editor.isExporting)
                        .help("지금 프로젝트의 영상에서 이 사람이 나오는 곳을 찾아 인물 탭에 보여 줍니다.")
                    Button("사진 추가…") { bank.choosePhotos(for: person.id) }.disabled(bank.isImporting)
                    Spacer()
                    Button("삭제…", role: .destructive, action: delete)
                }

                group("목소리") {
                    HStack(spacing: 8) {
                        Text("더빙 목소리").foregroundStyle(.secondary)
                        VoicePicker(voice: Binding(get: { person.voice?.dubbing }, set: { if let voice = $0 { bank.setVoice(voice, for: person.id) } }), allowsAutomatic: person.voice?.dubbing == nil)
                        Spacer()
                        if person.voice != nil { Button("목소리 지우기") { bank.removeVoice(of: person.id) } }
                    }
                    .controlSize(.small)
                    Text(voiceNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }

                let alike = bank.similar(to: person.id)
                if !alike.isEmpty {
                    group("같은 사람일 수 있음") {
                        ForEach(alike) { other in
                            HStack(spacing: 8) {
                                FaceBankPhoto(face: other.cover, size: 36)
                                Text(other.title).lineLimit(1)
                                Spacer()
                                Button("합치기") { merge([person.id, other.id]) }.controlSize(.small)
                            }
                        }
                    }
                }
                group("얼굴 \(person.faces.count)장") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 8) {
                        ForEach(person.faces) { face in
                            FaceBankPhoto(face: face, size: 72)
                                .contextMenu {
                                    Button("이 얼굴 빼기", role: .destructive) { bank.removeFace(face.id, from: person.id) }
                                        .disabled(person.faces.count < 2)
                                }
                                .help("다른 사람의 얼굴이면 오른쪽 클릭해서 뺄 수 있습니다.")
                        }
                    }
                }
                if !person.videos.isEmpty {
                    group("나온 영상 \(person.videos.count)개") {
                        ForEach(person.videos, id: \.self) { path in
                            HStack {
                                Text(URL(filePath: path).lastPathComponent).lineLimit(1).truncationMode(.middle).help(path)
                                Spacer()
                                Button("Finder에서 보기", systemImage: "magnifyingglass.circle") {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)])
                                }
                                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Finder에서 보기")
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
        .onAppear { name = person.name }
        .onChange(of: person.name) { name = person.name }
        .onChange(of: isNaming) { if !isNaming { save() } }
        .onDisappear { save(); VoicePreview.shared.stop() }
    }

    private var voiceNote: String {
        let use = "이름이 ‘\(person.title)’인 화자를 더빙할 때 이 목소리를 씁니다."
        guard let tone = person.voice?.tone else {
            return person.isNamed ? use : "이름을 붙이면 같은 이름의 화자를 더빙할 때 이 목소리를 씁니다."
        }
        return "원본은 \(tone.isLow ? "낮은" : "높은") 목소리 약 \(Int(tone.pitch.rounded()))Hz입니다. " + (person.voice?.dubbing == nil ? "" : use)
    }

    private func group(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            content()
        }
    }

    private func save() {
        let old = person.name
        guard name != old else { return }
        // 합치거나 지워 사라진 사람이면 할 일이 없습니다.
        guard bank.bank[person.id] != nil else { return }
        bank.rename(person.id, to: name)
        guard let new = bank.bank[person.id]?.name else { return }
        name = new
        editor.applyBankName(new, was: old, bankID: person.id)
    }

    private func find() {
        save()
        let id = person.id, title = bank.bank[id]?.title ?? person.title, image = bank.image(person.cover)
        close()
        Task { editor.faceFinder.pick(await bank.references(id), name: title, image: image, editor) }
    }
}

private struct FaceBankPhoto: View {
    let face: FaceBank.Face?
    let size: CGFloat
    var body: some View {
        Group {
            if let image = FaceBankManager.shared.image(face) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "person.crop.square").resizable().scaledToFit().foregroundStyle(.secondary).padding(size / 6)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}
