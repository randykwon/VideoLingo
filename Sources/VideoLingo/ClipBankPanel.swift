import AppKit
import AVKit
import SwiftUI
import VideoLingoCore

// MARK: - 클립 뱅크 패널 (편집 사이드바 › 뱅크 › 클립)

/// 편집에 쓸 장면들을 모아 두고 골라 쓰는 곳.
/// 담기: 타임라인 선택·구간, 멀티 보기(B), 미디어 빈, 파일 끌어놓기.
/// 꺼내 쓰기: 선택한 순서대로 V1 끝(⏎)·현재 위치(⇧⏎)·V2, 또는 멀티 보기에서 다시 고르기.
struct ClipBankPanel: View {
    let editor: VideoEditorModel
    @State private var bank = ClipBankManager.shared
    @State private var selection = Set<UUID>()
    @State private var query = ""
    @SettingStorage("clipBank.sort") private var sortRaw = ClipBankSort.manual.rawValue
    @SettingStorage("clipBank.minRating") private var minRating = 0
    @SettingStorage("clipBank.collection") private var collectionRaw = "\u{1}all"
    @State private var labelFilter: ClipBankLabel?
    @State private var isDropTargeted = false
    @State private var newCollectionName = ""
    @State private var isNamingCollection = false
    @State private var renamingCollection: String?
    @State private var editingID: UUID?
    @FocusState private var listFocused: Bool
    /// 방금 뺀 클립(되살리기용). 원본 파일은 지우지 않습니다.
    @State private var lastRemoved: (entries: [ClipBankEntry], order: [UUID])?

    private static let allToken = "\u{1}all"
    private var sort: ClipBankSort { ClipBankSort(rawValue: sortRaw) ?? .manual }
    /// nil = 모든 모음
    private var collection: String? { collectionRaw == Self.allToken ? nil : collectionRaw }

    private var filter: ClipBankFilter {
        ClipBankFilter(collection: collection, minRating: minRating, label: labelFilter, query: query, sort: sort)
    }

    private var visible: [ClipBankEntry] { ClipBankEngine.filter(bank.entries, filter) }
    /// 선택한 클립을 '목록에 보이는 순서'대로.
    private var selectedInOrder: [ClipBankEntry] { visible.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let id = bank.previewingID, let entry = bank.entries.first(where: { $0.id == id }) {
                previewArea(entry)
                Divider()
            }
            content
            Divider()
            footer
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                .padding(4)
                .opacity(isDropTargeted ? 1 : 0)
        )
        .dropDestination(for: URL.self) { urls, _ in
            bank.importFiles(urls, collection: collection ?? "")
            return true
        } isTargeted: { isDropTargeted = $0 }
        .onChange(of: listFocused) { _, focused in editor.clipBankHasFocus = focused }
        .onChange(of: collectionRaw) { _, _ in
            editor.clipBankTargetCollection = collection ?? ""
            selection.removeAll()
        }
        .onAppear { editor.clipBankTargetCollection = collection ?? "" }
        .onDisappear {
            editor.clipBankHasFocus = false
            bank.stopPreview()
        }
        .alert("새 모음", isPresented: $isNamingCollection) {
            TextField("예: 오프닝 후보", text: $newCollectionName)
            Button("만들기") {
                if let name = bank.createCollection(newCollectionName) {
                    if !selection.isEmpty { bank.updateMany(selection) { $0.collection = name } }
                    collectionRaw = name
                }
                newCollectionName = ""
            }
            Button("취소", role: .cancel) { newCollectionName = "" }
        } message: {
            Text(selection.isEmpty ? "클립을 프로젝트·주제별로 묶어 둡니다." : "선택한 클립 \(selection.count)개를 새 모음으로 옮깁니다.")
        }
        .alert("모음 이름 바꾸기", isPresented: Binding(get: { renamingCollection != nil }, set: { if !$0 { renamingCollection = nil } })) {
            TextField("모음 이름", text: $newCollectionName)
            Button("바꾸기") {
                if let old = renamingCollection {
                    bank.renameCollection(old, to: newCollectionName)
                    if collectionRaw == old { collectionRaw = newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
                renamingCollection = nil
                newCollectionName = ""
            }
            Button("취소", role: .cancel) { renamingCollection = nil; newCollectionName = "" }
        }
    }

    // MARK: 머리: 모음 · 담기 · 검색 · 필터

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                collectionMenu
                Spacer(minLength: 4)
                Menu {
                    Button("파일·폴더 통째로 담기…", systemImage: "folder.badge.plus") { chooseFiles() }
                    Divider()
                    Text("멀티 보기 타일에서 B · 미디어 빈과 타임라인 클립의 우클릭 메뉴로도 담을 수 있습니다")
                } label: {
                    Label("담기", systemImage: "tray.and.arrow.down")
                } primaryAction: {
                    editor.addTimelineSelectionToClipBank()
                }
                .menuStyle(.borderedButton)
                .fixedSize()
                .help("타임라인에서 선택한 V1 클립(또는 ⌥I/⌥O로 표시한 구간)을 지금 모음에 담기")
            }

            TextField("이름 · 메모 · #태그 검색", text: $query)
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 6) {
                Menu {
                    Picker("별점", selection: $minRating) {
                        Text("모든 별점").tag(0)
                        ForEach(1...5, id: \.self) { n in Text(String(repeating: "★", count: n) + " 이상").tag(n) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label(minRating == 0 ? "별점" : "★\(minRating)+", systemImage: "star")
                }
                .fixedSize()

                Menu {
                    Button("모든 라벨") { labelFilter = nil }
                    Divider()
                    ForEach(ClipBankLabel.allCases) { label in
                        Button { labelFilter = label } label: {
                            Label(label.title, systemImage: label == labelFilter ? "checkmark.circle.fill" : "circle.fill")
                        }
                        .tint(label.color)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Circle().fill(labelFilter?.color ?? .secondary.opacity(0.4)).frame(width: 8, height: 8)
                        Text(labelFilter == nil ? "라벨" : (labelFilter == ClipBankLabel.none ? "없음" : "라벨"))
                    }
                }
                .fixedSize()

                Spacer(minLength: 0)

                Menu {
                    Picker("정렬", selection: $sortRaw) {
                        ForEach(ClipBankSort.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("정렬", systemImage: "arrow.up.arrow.down")
                }
                .labelStyle(.iconOnly)
                .fixedSize()
                .help("정렬: \(sort.title)")
            }
            .menuStyle(.borderlessButton)
            .font(.caption)

            if !bank.statusMessage.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(bank.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    if let removed = lastRemoved {
                        Button("되살리기") {
                            bank.restore(removed.entries, order: removed.order)
                            bank.statusMessage = "뺀 클립을 되살렸습니다."
                            lastRemoved = nil
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            }
        }
        .controlSize(.small)
        .padding(10)
    }

    private var collectionMenu: some View {
        Menu {
            Picker("모음", selection: $collectionRaw) {
                Text("모든 클립 (\(bank.entries.count))").tag(Self.allToken)
                Text("분류 안 됨 (\(bank.entries.filter { $0.collection.isEmpty }.count))").tag("")
                ForEach(bank.collections, id: \.self) { name in
                    Text("\(name) (\(bank.entries.filter { $0.collection == name }.count))").tag(name)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button("새 모음…", systemImage: "folder.badge.plus") { isNamingCollection = true }
            if let current = collection, !current.isEmpty {
                Button("'\(current)' 이름 바꾸기…") {
                    newCollectionName = current
                    renamingCollection = current
                }
                Button("'\(current)' 모음 풀기", role: .destructive) {
                    bank.deleteCollection(current)
                    collectionRaw = Self.allToken
                }
            }
        } label: {
            Label(collection.map { $0.isEmpty ? "분류 안 됨" : $0 } ?? "모든 클립", systemImage: "folder")
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .help("모음 고르기 · 새로 담는 클립도 이 모음에 들어갑니다")
    }

    // MARK: 미리보기

    private func previewArea(_ entry: ClipBankEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VideoPlayer(player: bank.previewPlayer)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            HStack(spacing: 6) {
                Text(entry.name).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Button("닫기", systemImage: "xmark") { bank.stopPreview() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("미리보기 닫기 (Space)")
            }
        }
        .padding(10)
    }

    // MARK: 목록

    @ViewBuilder private var content: some View {
        let list = visible
        if bank.entries.isEmpty {
            ContentUnavailableView {
                Label("클립 뱅크가 비어 있습니다", systemImage: "scissors")
            } description: {
                Text("편집에 쓸 장면을 모아 두세요. 멀티 보기에서 IN/OUT을 잡고 B, 타임라인 클립은 우클릭 › 클립 뱅크에 담기, 영상 파일은 여기로 끌어다 놓으면 됩니다.")
            } actions: {
                Button("파일 담기…") { chooseFiles() }
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if list.isEmpty {
            ContentUnavailableView.search(text: query)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            clipList(list)
        }
    }

    private var canReorder: Bool { sort == .manual && query.isEmpty && minRating == 0 && labelFilter == nil }

    private func clipList(_ list: [ClipBankEntry]) -> some View {
        let mover: ((IndexSet, Int) -> Void)? = canReorder ? { move(from: $0, to: $1) } : nil
        return List(selection: $selection) {
            ForEach(list) { entry in
                row(entry)
            }
            .onMove(perform: mover)
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds(.disabled)
        .focused($listFocused)
        .contextMenu(forSelectionType: UUID.self) { ids in
            contextMenu(for: ids)
        } primaryAction: { ids in
            if let first = visible.first(where: { ids.contains($0.id) }) { bank.togglePreview(first) }
        }
        .onKeyPress(.return, phases: .down) { press in handleReturn(shift: press.modifiers.contains(.shift)) }
        .onKeyPress(.space) { handleSpace() }
        .onKeyPress(.delete) { handleDelete() }
        .onKeyPress(characters: CharacterSet(charactersIn: "012345")) { press in handleRating(press.characters) }
    }

    private func row(_ entry: ClipBankEntry) -> some View {
        let id = entry.id
        return ClipBankRow(
            entry: entry,
            frames: bank.frames[id] ?? [],
            isMissing: bank.missingIDs.contains(id),
            isUsed: ClipBankEngine.isUsed(entry, in: editor.project),
            isPreviewing: bank.previewingID == id,
            isNew: bank.recentlyAddedIDs.contains(id),
            isEditing: Binding(get: { editingID == id }, set: { editingID = $0 ? id : nil }),
            onRate: { n in bank.update(id) { $0.rating = $0.rating == n ? 0 : n } },
            onPreview: { bank.togglePreview(entry) },
            onAppend: { editor.placeClipBankEntries([entry], .append) }
        )
        .tag(id)
        .draggable(entry.sourceURL)
    }

    private func handleReturn(shift: Bool) -> KeyPress.Result {
        guard !selection.isEmpty else { return .ignored }
        editor.placeClipBankEntries(selectedInOrder, shift ? .insert : .append)
        return .handled
    }

    private func handleSpace() -> KeyPress.Result {
        if let id = bank.previewingID, selection.isEmpty || selection.contains(id) {
            bank.stopPreview()
        } else if let first = selectedInOrder.first {
            bank.togglePreview(first)
        }
        return .handled
    }

    private func handleDelete() -> KeyPress.Result {
        guard !selection.isEmpty else { return .ignored }
        removeSelection()
        return .handled
    }

    private func handleRating(_ characters: String) -> KeyPress.Result {
        guard !selection.isEmpty, let n = Int(characters) else { return .ignored }
        bank.updateMany(selection) { $0.rating = n }
        return .handled
    }

    @ViewBuilder private func contextMenu(for ids: Set<UUID>) -> some View {
        let chosen = visible.filter { ids.contains($0.id) }
        if !chosen.isEmpty {
            let count = chosen.count
            Button(count == 1 ? "V1 끝에 추가" : "\(count)개를 순서대로 V1 끝에 추가", systemImage: "plus.rectangle") {
                editor.placeClipBankEntries(chosen, .append)
            }
            Button("현재 위치에 끼워넣기", systemImage: "arrow.down.to.line") {
                editor.placeClipBankEntries(chosen, .insert)
            }
            Menu("V2에 얹기", systemImage: "square.on.square") {
                Button("B-Roll 전체 덮기") { editor.placeClipBankEntries(chosen, .overlay(.fullCutaway)) }
                Button("PiP 우하단") { editor.placeClipBankEntries(chosen, .overlay(.pipBottomRight)) }
                Button("PiP 우상단") { editor.placeClipBankEntries(chosen, .overlay(.pipTopRight)) }
                Button("좌우 2분할") { editor.placeClipBankEntries(chosen, .overlay(.splitLeftRight)) }
            }
            if count == 1, let entry = chosen.first {
                Button("멀티 보기에서 다시 고르기", systemImage: "rectangle.split.2x2") {
                    editor.openClipBankEntryInMultiView(entry)
                }
                Button(bank.previewingID == entry.id ? "미리보기 멈추기" : "미리보기", systemImage: "play.rectangle") {
                    bank.togglePreview(entry)
                }
                Button("이름·메모·태그 고치기…", systemImage: "pencil") { editingID = entry.id }
            }
            Divider()
            Menu("별점", systemImage: "star") {
                ForEach(0...5, id: \.self) { n in
                    Button(n == 0 ? "별점 지우기" : String(repeating: "★", count: n)) {
                        bank.updateMany(ids) { $0.rating = n }
                    }
                }
            }
            Menu("라벨", systemImage: "tag") {
                ForEach(ClipBankLabel.allCases) { label in
                    Button(label.title) { bank.updateMany(ids) { $0.label = label } }
                }
            }
            Menu("모음으로 옮기기", systemImage: "folder") {
                Button("분류 안 됨") { bank.updateMany(ids) { $0.collection = "" } }
                ForEach(bank.collections, id: \.self) { name in
                    Button(name) { bank.updateMany(ids) { $0.collection = name } }
                }
                Divider()
                Button("새 모음…") {
                    selection = ids
                    isNamingCollection = true
                }
            }
            Divider()
            if count == 1, let entry = chosen.first {
                Button("Finder에서 원본 보기", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([entry.sourceURL])
                }
            }
            Button(count == 1 ? "클립 뱅크에서 빼기" : "\(count)개 빼기", systemImage: "trash", role: .destructive) {
                selection = ids
                removeSelection()
            }
        }
    }

    // MARK: 바닥: 선택 요약과 올리기

    private var footer: some View {
        let chosen = selectedInOrder
        return VStack(alignment: .leading, spacing: 6) {
            if chosen.isEmpty {
                Text(visible.isEmpty ? " " : "\(visible.count)개 · \(VideoEditorModel.formatTimestamp(ClipBankEngine.totalDuration(visible))) — 클릭·⌘클릭으로 고르고 ⏎로 V1에 올리기")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                Text("\(chosen.count)개 선택 · \(VideoEditorModel.formatTimestamp(ClipBankEngine.totalDuration(chosen)))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                HStack(spacing: 6) {
                    Button(chosen.count == 1 ? "V1에 올리기" : "순서대로 V1에", systemImage: "plus.rectangle") {
                        editor.placeClipBankEntries(chosen, .append)
                    }
                    .buttonStyle(.borderedProminent)
                    .help("선택한 클립을 목록 순서대로 타임라인 끝에 이어 붙이기 (⏎)")
                    Button("끼워넣기", systemImage: "arrow.down.to.line") {
                        editor.placeClipBankEntries(chosen, .insert)
                    }
                    .help("현재 재생 위치에 끼워 넣기 (⇧⏎)")
                    Spacer(minLength: 0)
                }
                .controlSize(.small)
                .labelStyle(.titleAndIcon)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 동작

    private func move(from source: IndexSet, to destination: Int) {
        let list = visible
        let ids = Set(source.map { list[$0].id })
        let target = destination < list.count ? list[destination].id : nil
        bank.move(ids, before: target)
    }

    private func removeSelection() {
        let removed = bank.entries.filter { selection.contains($0.id) }
        guard !removed.isEmpty else { return }
        let order = bank.entries.map(\.id)
        bank.remove(selection)
        selection.removeAll()
        bank.statusMessage = removed.count == 1 ? "'\(removed[0].name)'을(를) 뺐습니다." : "클립 \(removed.count)개를 뺐습니다."
        lastRemoved = (removed, order)
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie]
        panel.prompt = "클립 뱅크에 담기"
        panel.message = "영상 파일이나 폴더를 고르면 통째로 담습니다. 담은 뒤 멀티 보기에서 장면만 다시 골라 담을 수 있습니다."
        guard panel.runModal() == .OK else { return }
        bank.importFiles(panel.urls, collection: collection ?? "")
    }
}

// MARK: - 클립 한 줄

private struct ClipBankRow: View {
    let entry: ClipBankEntry
    let frames: [NSImage]
    let isMissing: Bool
    let isUsed: Bool
    let isPreviewing: Bool
    let isNew: Bool
    @Binding var isEditing: Bool
    let onRate: (Int) -> Void
    let onPreview: () -> Void
    let onAppend: () -> Void

    @State private var hoverFrame = 1
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            thumbnail
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if entry.label != .none {
                        Circle().fill(entry.label.color).frame(width: 7, height: 7)
                            .help(entry.label.title)
                    }
                    Text(entry.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(entry.isWholeFile
                     ? "원본 전체 · \(VideoEditorModel.formatTimestamp(entry.duration))"
                     : "\(entry.sourceName) · \(ClipBankEngine.clock(entry.start))–\(ClipBankEngine.clock(entry.end)) · \(String(format: "%.1f초", entry.duration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    stars
                    if isUsed { badge("사용됨", .green) }
                    if isMissing { badge("원본 없음", .red) }
                    if isNew { badge("새로 담음", .accentColor) }
                }
                if !entry.note.isEmpty || !entry.tags.isEmpty {
                    Text(([entry.note] + entry.tags.map { "#" + $0 }).filter { !$0.isEmpty }.joined(separator: " "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if isHovering && !isMissing {
                Button("V1 끝에 추가", systemImage: "plus.circle.fill", action: onAppend)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .imageScale(.large)
                    .help("V1 끝에 추가 (⏎)")
            }
        }
        .padding(.vertical, 3)
        .opacity(isMissing ? 0.55 : 1)
        .onHover { isHovering = $0 }
        .popover(isPresented: $isEditing, arrowEdge: .trailing) {
            ClipBankEditor(entry: entry)
        }
    }

    /// 마우스를 썸네일 위에서 좌우로 움직이면 시작·가운데·끝 장면을 바꿔 보여 줍니다.
    private var thumbnail: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if !frames.isEmpty {
                Image(nsImage: frames[min(hoverFrame, frames.count - 1)])
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: isMissing ? "exclamationmark.triangle" : "film")
                    .foregroundStyle(.secondary)
            }
            if isPreviewing {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.caption)
                    .padding(4)
                    .background(.black.opacity(0.55), in: Circle())
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 72, height: 41)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(alignment: .bottom) {
            if frames.count > 1 && isHovering {
                GeometryReader { geo in
                    Capsule().fill(.white)
                        .frame(width: geo.size.width / CGFloat(frames.count), height: 2)
                        .offset(x: geo.size.width / CGFloat(frames.count) * CGFloat(hoverFrame))
                }
                .frame(height: 2)
                .padding(.horizontal, 2)
                .padding(.bottom, 2)
            }
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let p):
                hoverFrame = min(max(0, frames.count - 1), Int(p.x / 72 * CGFloat(max(1, frames.count))))
            case .ended:
                hoverFrame = min(1, max(0, frames.count - 1))
            }
        }
        .onTapGesture(count: 2, perform: onPreview)
        .help("더블클릭: 구간 반복 미리보기 · 좌우로 움직이면 시작/가운데/끝 장면")
    }

    private var stars: some View {
        HStack(spacing: 0) {
            ForEach(1...5, id: \.self) { n in
                Image(systemName: n <= entry.rating ? "star.fill" : "star")
                    .font(.system(size: 9))
                    .foregroundStyle(n <= entry.rating ? Color.yellow : Color.secondary.opacity(isHovering ? 0.6 : 0.25))
                    .frame(width: 11, height: 12)
                    .contentShape(Rectangle())
                    .onTapGesture { onRate(n) }
            }
        }
        .help("별점 (목록에서 숫자 0~5 키로도 매김)")
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}

// MARK: - 이름·메모·태그·라벨 고치기

private struct ClipBankEditor: View {
    let entry: ClipBankEntry
    @State private var name = ""
    @State private var note = ""
    @State private var tags = ""
    @State private var label: ClipBankLabel = .none
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            TextField("이름", text: $name)
            TextField("메모", text: $note, axis: .vertical)
                .lineLimit(2...4)
            TextField("태그", text: $tags, prompt: Text("인터뷰, 야외, 웃음"))
            Picker("라벨", selection: $label) {
                ForEach(ClipBankLabel.allCases) { l in
                    Text(l.title).tag(l)
                }
            }
            LabeledContent("구간", value: "\(ClipBankEngine.clock(entry.start))–\(ClipBankEngine.clock(entry.end)) · \(String(format: "%.1f초", entry.duration))")
            LabeledContent("원본", value: entry.sourceURL.lastPathComponent)
        }
        .formStyle(.grouped)
        .frame(width: 320)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("저장") {
                    ClipBankManager.shared.update(entry.id) {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        $0.name = trimmed.isEmpty ? ClipBankEngine.defaultName(sourcePath: entry.sourcePath, start: entry.start, end: entry.end) : trimmed
                        $0.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
                        $0.tags = ClipBankEngine.parseTags(tags)
                        $0.label = label
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .onAppear {
            name = entry.name
            note = entry.note
            tags = entry.tags.joined(separator: ", ")
            label = entry.label
        }
    }
}

extension ClipBankLabel {
    var color: Color {
        switch self {
        case .none: .secondary
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        }
    }
}
