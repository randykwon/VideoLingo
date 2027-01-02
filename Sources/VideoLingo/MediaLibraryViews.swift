import AppKit
import AVKit
import UniformTypeIdentifiers
import SwiftUI
import VideoLingoCore

private enum MediaLibraryResultFilter: String, CaseIterable, Identifiable {
    case all, translated, untranslated
    var id: Self { self }
    var title: String {
        switch self {
        case .all: "전체"
        case .translated: "결과 있음"
        case .untranslated: "미처리"
        }
    }
}

struct PlayerMediaLibraryView: View {
    /// 편집 화면에서 쓸 때의 편집기. 이때는 재생 대신 타임라인에 추가하고, 클릭은 줄을 고르기만 합니다.
    var editor: VideoEditorModel?
    @Environment(AppModel.self) private var model
    @State private var library = MediaLibrary.shared
    private var batch: BatchProcessor { .shared }
    @AppStorage("playerLibraryClickToBackgroundTranslate") private var clickToBackgroundTranslate = false
    @State private var searchText = ""
    @State private var pendingDeleteItem: MediaLibraryItem?
    @State private var pendingDeleteMode: MediaLibrary.VideoDeleteMode = .moveToTrash
    @State private var isTrashing = false
    @State private var trashMessage = ""
    @State private var cachedVisibleItems: [MediaLibraryItem] = []
    @State private var cachedMatchingCount = 0
    @AppStorage("playerLibrarySort") private var sort = LibrarySort(.name)
    @AppStorage("playerLibraryCompact") private var isCompact = true
    @State private var mediaInfo = LibraryMediaInfoStore.shared
    /// 포맷·길이·크기·날짜를 모두 넣어도 이름을 읽을 수 있는 너비인지
    @State private var isWide = false
    @State private var downloadDates: [String: Date] = [:]
    /// 키보드로 옮겨 다니는 줄. 재생은 클릭하거나 Return을 눌렀을 때만 합니다.
    @State private var highlighted: String?
    @State private var scrollRequest: ScrollRequest?
    @FocusState private var focus: Field?

    private enum Field { case search, list }
    private struct ScrollRequest: Equatable {
        let id: String
        let centered: Bool
        let token = UUID()
    }

    private var isTranslationMode: Bool {
        editor == nil && model.playerMode == .translation
    }

    private var currentMediaID: String? {
        editor == nil ? model.mediaURL?.diskFreeFileURL.path(percentEncoded: false) : nil
    }

    /// 숨은 편집 화면의 단축키가 감상·번역 모드의 같은 단축키를 가로채지 않게 합니다.
    private var shortcutsEnabled: Bool { editor?.isOffScreen != true }

    @State private var filterTask: Task<Void,Never>?
    private enum PendingScroll { case top, center, nearest }
    /// 다음 목록 계산이 끝나면 맨 위나 선택한 줄로 스크롤합니다.
    @State private var pendingScroll: PendingScroll? = .center
    private func recomputeVisibleItems() {
        filterTask?.cancel()
        let folder = model.playerFolderPath
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        let query = searchText
        let items = library.items
        let selected = editor == nil ? currentMediaID : highlighted
        let sort = sort
        let durations = sort.key == .duration ? mediaInfo.durations(for: items) : [:]
        filterTask = Task {
            let work = Task.detached(priority: .userInitiated) { () -> ([MediaLibraryItem], Int, [String: Date]) in
                var positions: [String:Int] = [:]
                var rows: [MediaLibraryItem] = []
                var count = 0
                for item in items {
                    if Task.isCancelled { break }
                    guard folder.isEmpty || item.id.hasPrefix(prefix) else { continue }
                    guard query.isEmpty || item.id.localizedCaseInsensitiveContains(query) ||
                        item.resultSummary.translationLanguages.contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { continue }
                    count += 1
                    if let index = positions[item.canonicalFilenameKey] {
                        if item.id == selected { rows[index] = item }
                    } else {
                        positions[item.canonicalFilenameKey] = rows.count
                        rows.append(item)
                    }
                }
                let recorded = sort.key == .downloaded
                    ? YouTubeDownloadHistoryStore.defaultHistoryFileURL().map {
                        LibraryDownloadDate.recorded(in: YouTubeDownloadHistoryStore.load(from: $0))
                    } ?? [:] : [:]
                var dates: [String: Date] = [:]
                if sort.key == .downloaded {
                    for item in rows {
                        dates[item.id] = LibraryDownloadDate.resolve(
                            recorded: recorded[item.id], added: item.addedAt, created: item.createdAt)
                    }
                }
                let sorted = sort.sorted(rows) {
                    .init(path: $0.id, name: $0.title, size: $0.size, downloadedAt: dates[$0.id], modifiedAt: $0.modifiedAt,
                          duration: durations[$0.id])
                }
                return (sorted, count, dates)
            }
            let output = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            cachedVisibleItems = output.0
            if editor == nil { model.libraryOrder = output.0.map(\.videoURL) }
            cachedMatchingCount = output.1
            downloadDates = output.2
            // 라이브러리를 아직 읽는 중이면 목록이 채워질 때까지 요청을 남겨 둡니다.
            if let request = pendingScroll, let top = output.0.first {
                pendingScroll = nil
                if request == .top {
                    scrollRequest = ScrollRequest(id: top.id, centered: false)
                } else if let id = highlighted ?? selected, output.0.contains(where: { $0.id == id }) {
                    scrollRequest = ScrollRequest(id: id, centered: request == .center)
                }
            }
        }
    }

    private var isViewingMultiView: Bool {
        editor == nil && model.playerMode == .viewing && model.isViewingMultiView
    }

    /// 클릭하면 재생을 바꾸지 않고 바로 작업을 실행하는 상태(백그라운드 번역·멀티 뷰)인지
    private var clickRunsAction: Bool {
        (isTranslationMode && clickToBackgroundTranslate) || isViewingMultiView
    }

    private var listSelection: Binding<String?> {
        Binding(
            get: { highlighted ?? (clickRunsAction ? nil : currentMediaID) },
            set: { selected in
                guard let selected else { return }
                let clicked = [.leftMouseDown, .leftMouseUp, .leftMouseDragged].contains(NSApp.currentEvent?.type)
                // 같은 줄을 다시 클릭해도 실행되도록 이 상태에서는 강조를 남기지 않습니다.
                highlighted = clicked && clickRunsAction ? nil : selected
                if clicked && editor == nil { open(selected) }
            }
        )
    }

    private func open(_ id: String) {
        guard let item = cachedVisibleItems.first(where: { $0.id == id }) else { return }
        if let editor {
            editor.addClips([item.videoURL])
        } else if isViewingMultiView {
            model.multiView.addVideos([item.videoURL], autoPlay: true)
        } else if isTranslationMode && clickToBackgroundTranslate {
            startBackgroundTranslation(for: item)
        } else {
            model.playLibraryVideo(item.videoURL)
        }
    }

    private func handleKey(_ key: LibraryListKeys.Key) -> Bool {
        guard !isTrashing, pendingDeleteItem == nil, let focus else { return false }
        let items = cachedVisibleItems
        if focus == .search {
            switch key {
            case .down, .open:
                guard let first = items.first else { return true }
                self.focus = .list
                let current = highlighted ?? currentMediaID
                if searchText.isEmpty, let current, items.contains(where: { $0.id == current }) {
                    highlight(current)
                } else {
                    highlight(first.id)
                }
                return true
            case .leave where !searchText.isEmpty:
                searchText = ""
                return true
            case .up: return true
            default: return false
            }
        }
        if key == .leave {
            self.focus = nil
            highlighted = nil
            return true
        }
        guard !items.isEmpty else { return false }
        let position = (highlighted ?? currentMediaID).flatMap { id in items.firstIndex { $0.id == id } }
        let page = isCompact ? 20 : 10
        let target: Int
        switch key {
        case .open:
            guard let position else { return false }
            open(items[position].id)
            return true
        case .up: target = (position ?? items.count) - 1
        case .down: target = (position ?? -1) + 1
        case .pageUp: target = (position ?? 0) - page
        case .pageDown: target = (position ?? 0) + page
        case .home: target = 0
        case .end: target = items.count - 1
        case .leave: return false
        }
        highlight(items[min(max(target, 0), items.count - 1)].id)
        return true
    }

    private func highlight(_ id: String) {
        highlighted = id
        scrollRequest = ScrollRequest(id: id, centered: false)
    }

    /// 재생 중인 영상이 검색이나 폴더에 가려져 있으면 그 조건을 풀고 보여줍니다.
    private func revealCurrent() {
        let clipPath = editor.flatMap { $0.selectedClip?.sourcePath ?? $0.primarySourceURL?.path(percentEncoded: false) }
        guard let id = currentMediaID ?? clipPath.map({ URL(filePath: $0).diskFreeFileURL.path(percentEncoded: false) }) else { return }
        highlighted = editor == nil ? nil : id
        if cachedVisibleItems.contains(where: { $0.id == id }) {
            scrollRequest = ScrollRequest(id: id, centered: true)
            return
        }
        pendingScroll = .center
        searchText = ""
        let folder = LibraryFolderPath.normalized(model.playerFolderPath)
        if !folder.isEmpty, !id.hasPrefix(folder + "/") { model.playerFolderPath = "" }
    }

    private var folderPaths: [String] {
        library.folders.map { $0.diskFreeFileURL.path(percentEncoded: false) }
    }

    private func openFolder(_ path: String) {
        pendingScroll = .center
        // 등록한 폴더는 선택 메뉴와 같은 경로 표기를 씁니다.
        let key = LibraryFolderPath.normalized(path)
        model.playerFolderPath = folderPaths.first { LibraryFolderPath.normalized($0) == key } ?? key
    }

    private var subfolderTitle: String? {
        let path = LibraryFolderPath.normalized(model.playerFolderPath)
        guard let root = LibraryFolderPath.root(of: path, in: folderPaths).map(LibraryFolderPath.normalized), root != path else { return nil }
        return (root as NSString).lastPathComponent + " › " + path.dropFirst(root.count + 1).split(separator: "/").joined(separator: " › ")
    }

    var body: some View {
        @Bindable var model = model
        let items = cachedVisibleItems
        let currentMediaID = currentMediaID
        let selectedItem = (highlighted ?? currentMediaID).flatMap { id in items.first { $0.id == id } }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Picker("영상 폴더", selection: $model.playerFolderPath) {
                    Text("모든 폴더").tag("")
                    ForEach(library.folders, id: \.path) { folder in
                        Text(verbatim: "\(folder.lastPathComponent) (\(library.videoCount(in: folder)))")
                            .tag(folder.diskFreeFileURL.path(percentEncoded: false))
                    }
                    if !model.playerFolderPath.isEmpty, !folderPaths.contains(model.playerFolderPath) {
                        if let subfolderTitle {
                            Text(verbatim: subfolderTitle).tag(model.playerFolderPath)
                        } else {
                            Text("선택한 폴더 (사용 불가)").tag(model.playerFolderPath)
                        }
                    }
                }
                .labelsHidden()
                .help(model.playerFolderPath.isEmpty ? String(localized: "영상 폴더") : model.playerFolderPath)
                Button("상위 폴더", systemImage: "arrow.up") {
                    openFolder(LibraryFolderPath.parent(of: model.playerFolderPath, in: folderPaths))
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut(shortcutsEnabled ? KeyboardShortcut(.upArrow, modifiers: .command) : nil)
                .disabled(model.playerFolderPath.isEmpty)
                .help("상위 폴더로 이동 (⌘↑)")
            }
            HStack(spacing: 8) {
                TextField("영상 검색", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .focused($focus, equals: .search)
                    .background {
                        Button("영상 검색") { focus = .search }
                            .keyboardShortcut(shortcutsEnabled ? KeyboardShortcut("f", modifiers: .command) : nil)
                            .opacity(0)
                            .accessibilityHidden(true)
                    }
                    .help("이름·경로·번역 언어로 검색 (⌘F) · ↓로 목록 이동")
                Button("새로 고침", systemImage: "arrow.clockwise") { library.refresh() }
                    .labelStyle(.iconOnly)
                    .disabled(library.isScanning || library.folders.isEmpty)
                    .help("등록한 모든 폴더 다시 검색")
                LibrarySharingButton(selection: items.map(\.videoURL)).labelStyle(.iconOnly)
                Menu("라이브러리 폴더", systemImage: "folder") {
                    Button("영상 폴더 열기…", systemImage: "folder.badge.plus") { model.openVideoFolder() }
                    UnplayableVideosButton()
                    ForEach(library.folders, id: \.path) { folder in
                        Menu(folder.lastPathComponent) {
                            Button("Finder에서 보기", systemImage: "finder") { NSWorkspace.shared.open(folder) }
                            Button("라이브러리에서 제거", systemImage: "minus.circle") {
                                if model.playerFolderPath == folder.diskFreeFileURL.path(percentEncoded: false) { model.playerFolderPath = "" }
                                library.removeFolder(folder)
                            }
                        }
                    }
                }
                .labelStyle(.iconOnly)
                .help("라이브러리 폴더 관리")
            }

            if isTranslationMode {
                Toggle("클릭 시 백그라운드 STT·번역", isOn: $clickToBackgroundTranslate)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .help("켜면 목록에서 영상을 클릭할 때 재생을 바꾸지 않고 바로 대량 번역 대기열에 넣습니다. 꺼져 있어도 각 항목 오른쪽 버튼으로 넣을 수 있습니다.")
            }

            if library.isScanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(library.statusMessage).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("취소", role: .cancel) { library.cancelScan() }.controlSize(.small)
                }
            }
            if !library.folders.isEmpty {
                LibraryListHeader(sort: $sort, isCompact: $isCompact, canReveal: editor != nil || currentMediaID != nil,
                                  revealsClip: editor != nil, shortcutEnabled: shortcutsEnabled, onReveal: revealCurrent)
            }
            if library.folders.isEmpty {
                ContentUnavailableView {
                    Label("영상 폴더를 추가하세요", systemImage: "folder.badge.plus")
                } description: {
                    Text(editor == nil
                        ? "폴더와 하위 폴더의 영상을 목록에서 선택해 재생하거나 백그라운드 번역할 수 있습니다."
                        : "폴더와 하위 폴더의 영상을 목록에서 골라 타임라인에 추가할 수 있습니다.")
                } actions: {
                    Button("영상 폴더 열기…") { model.openVideoFolder() }
                        .buttonStyle(.borderedProminent)
                }
            } else if items.isEmpty, !library.isScanning {
                if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ContentUnavailableView("영상이 없습니다", systemImage: "film.stack", description: Text("폴더가 연결되어 있는지 확인하거나 다른 폴더를 선택하세요."))
                }
            } else {
                ScrollViewReader { proxy in
                    List(selection: listSelection) {
                        ForEach(items) { item in
                            LibraryQueueReader(url: item.videoURL) { job in
                                libraryRow(item, isPlayingThis: item.id == currentMediaID, bgJob: job)
                                    .modifier(TimelineFileDrag(url: editor == nil ? nil : item.videoURL))
                            }
                                .tag(item.id)
                                .listRowInsets(EdgeInsets(top: isCompact ? 0 : 4, leading: 4, bottom: isCompact ? 0 : 4, trailing: 4))
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .environment(\.defaultMinListRowHeight, isCompact ? 20 : 36)
                    .focused($focus, equals: .list)
                    .contextMenu(forSelectionType: String.self) { ids in
                        if let item = items.first(where: { ids.contains($0.id) }) { rowMenu(item) }
                    } primaryAction: { ids in
                        // 키보드로 이미 선택한 줄은 한 번 클릭해도 선택이 바뀌지 않으므로 두 번 클릭으로 엽니다.
                        if let id = ids.first { open(id) }
                    }
                    // 목록이 처음 붙는 순간의 요청도 받도록 initial을 켜고, 줄이 만들어진 다음에 옮깁니다.
                    .onChange(of: scrollRequest, initial: true) { _, request in
                        guard let request else { return }
                        Task {
                            proxy.scrollTo(request.id, anchor: request.centered ? .center : nil)
                            if scrollRequest == request { scrollRequest = nil }
                        }
                    }
                }
                .frame(minHeight: 100, maxHeight: .infinity)
                .scrollIndicators(.visible)
                .disabled(isTrashing)
                .help(editor == nil
                    ? "↑↓ 이동 · Return 재생 · Esc 목록에서 나가기"
                    : "두 번 클릭하거나 Return으로 V1 끝에 추가 · 타임라인으로 끌어 놓기 · Esc 목록에서 나가기")
            }

            LibraryQueueBar()

            HStack(spacing: 8) {
                Text("영상 \(items.count)개 · 동명 파일 \(max(0, cachedMatchingCount - items.count))개 숨김")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Spacer(minLength: 0)
                if isTrashing { ProgressView().controlSize(.small) }
                Button("삭제…", systemImage: "trash", role: .destructive) {
                    if let selectedItem { requestDelete(selectedItem, mode: .moveToTrash) }
                }
                .labelStyle(.titleAndIcon)
                .disabled(isTrashing || selectedItem == nil || selectedItem.map { AppModel.videoIsBeingProcessed($0.videoURL) } == true)
                .help("선택한 실제 영상 파일 하나를 휴지통으로 이동합니다. 번역 중인 영상은 이동할 수 없습니다.")
            }
        }
        .background { LibraryListKeys(handle: handleKey) }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 380 } action: { isWide = $0 }
        .onAppear {
            mediaInfo.update(items: library.items)
            recomputeVisibleItems()
        }
        .onChange(of: mediaInfo.version) { _, _ in
            if sort.key == .duration { recomputeVisibleItems() }
        }
        .onChange(of: sort) { _, _ in
            pendingScroll = .top
            recomputeVisibleItems()
        }
        .onChange(of: isCompact) { _, _ in
            if let id = highlighted ?? currentMediaID { scrollRequest = ScrollRequest(id: id, centered: true) }
        }
        .onChange(of: library.itemsVersion) { _, _ in
            mediaInfo.update(items: library.items)
            recomputeVisibleItems()
        }
        .onChange(of: searchText) { _, _ in recomputeVisibleItems() }
        .onChange(of: focus) { _, focus in editor?.fileListHasFocus = focus == .list }
        .onDisappear { editor?.fileListHasFocus = false }
        .onChange(of: model.mediaURL) { _, _ in
            guard editor == nil else { return }
            // 다른 곳에서 연 영상도 목록에서 따라가되, 이미 보이는 줄이면 스크롤 위치를 바꾸지 않습니다.
            highlighted = nil
            pendingScroll = .nearest
            recomputeVisibleItems()
        }
        .onChange(of: model.playerFolderPath) { _, _ in
            // 편집에서는 ⌘L로 찾은 줄의 강조를 폴더가 바뀐 뒤에도 남깁니다.
            if editor == nil { highlighted = nil }
            pendingScroll = .center
            searchText = ""
            recomputeVisibleItems()
        }
        .confirmationDialog(
            pendingDeleteMode == .permanentlyDelete
                ? "영상 파일을 디스크에서 영구 삭제할까요?"
                : "영상 파일을 휴지통으로 이동할까요?",
            isPresented: Binding(
                get: { pendingDeleteItem != nil },
                set: { if !$0 { pendingDeleteItem = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteItem
        ) { item in
            Button(
                pendingDeleteMode == .permanentlyDelete ? "디스크에서 영구 삭제" : "휴지통으로 이동",
                role: .destructive
            ) {
                deleteItem(item, mode: pendingDeleteMode)
            }
            Button("취소", role: .cancel) {}
        } message: { item in
            if pendingDeleteMode == .permanentlyDelete {
                Text("\(item.videoURL.path)\n\n선택한 파일 하나를 휴지통을 거치지 않고 디스크에서 즉시 영구 삭제합니다. 이 작업은 되돌릴 수 없습니다.")
            } else {
                Text("\(item.videoURL.path)\n\n선택한 파일 하나만 이동합니다. 숨겨진 동명 파일과 STT·번역 결과는 유지됩니다. Finder의 휴지통에서 복구할 수 있습니다.")
            }
        }
        .alert("영상 파일 정리", isPresented: Binding(
            get: { !trashMessage.isEmpty },
            set: { if !$0 { trashMessage = "" } }
        )) { Button("확인", role: .cancel) { trashMessage = "" } } message: { Text(trashMessage) }
    }

    @ViewBuilder
    private func libraryRow(_ item: MediaLibraryItem, isPlayingThis: Bool, bgJob: BatchProcessor.QueueState?) -> some View {
        HStack(spacing: isCompact ? 4 : 8) {
            rowStatus(item, job: bgJob)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.videoURL.lastPathComponent)
                    .font(isCompact ? .callout : .body)
                    .fontWeight(isPlayingThis ? .semibold : .regular)
                    // 선택한 줄의 배경도 강조색이라 그때는 기본 글자색을 씁니다.
                    .foregroundStyle(isPlayingThis && listSelection.wrappedValue != item.id ? Color.accentColor : Color.primary)
                    .accessibilityValue(isPlayingThis ? Text("재생 중") : Text(verbatim: ""))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isCompact {
                    EmptyView()
                } else if let bgJob, bgJob.isActive {
                    HStack(spacing: 6) {
                        ProgressView(value: bgJob.progress)
                            .frame(width: 56)
                        Text("\(Int((bgJob.progress * 100).rounded()))%")
                            .monospacedDigit()
                        Text(bgJob.message)
                            .lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(Color.accentColor)
                } else if let failure = bgJob?.failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else {
                    HStack(spacing: 6) {
                        Text(verbatim: (basicInfo(item) + statusInfo(item)).joined(separator: " · "))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if isCompact {
                compactInfo(item)
            } else if let date = sortDateText(item) {
                Text(verbatim: date).font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            }
            if let editor {
                Button("V1 끝에 추가", systemImage: "plus.circle") { editor.addClips([item.videoURL]) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("이 영상을 V1 끝에 추가 (⌘Z로 되돌리기)")
            } else if isViewingMultiView {
                if let slot = model.multiView.slotNumber(for: item.videoURL) {
                    HStack(spacing: 4) {
                        Text("#\(slot)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                        Button {
                            if let tile = model.multiView.tiles.first(where: { $0.url == item.videoURL.diskFreeFileURL }) {
                                model.multiView.removeTile(tile.id)
                            }
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("멀티 뷰에서 제외")
                        .buttonStyle(.borderless)
                        .help("멀티 뷰에서 제외")
                    }
                } else {
                    Button {
                        model.multiView.addVideos([item.videoURL], autoPlay: true)
                    } label: {
                        Image(systemName: "plus.rectangle.on.rectangle")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!model.multiView.canAddMore)
                    .help(model.multiView.canAddMore ? "멀티 뷰에 추가" : "최대 \(ViewingMultiViewController.maxTiles)개 영상이 열려 있습니다")
                }
            } else if isTranslationMode {
                rowBackgroundAction(for: item, job: bgJob)
            }
        }
        .help(rowHelp(item, job: bgJob))
        .onAppear { mediaInfo.prioritize(item) }
    }

    @ViewBuilder
    private func rowMenu(_ item: MediaLibraryItem) -> some View {
        let bgJob = batch.queueState(for: item.videoURL)
        if let editor {
            Button("V1 끝에 추가", systemImage: "plus.circle") { editor.addClips([item.videoURL]) }
            Button("재생 위치에 삽입", systemImage: "arrow.down.to.line") { editor.addClips([item.videoURL], at: editor.currentTime) }
            Button("미디어 빈에 추가", systemImage: "tray.and.arrow.down") { editor.importURLsToMediaBin([item.videoURL]) }
            Divider()
            Button("이 영상으로 새 프로젝트", systemImage: "plus.square.on.square") {
                model.requestProject(.newFromVideo(item.videoURL.standardizedFileURL))
            }
            Divider()
        } else {
            playbackMenu(item)
        }
        if let bgJob, bgJob.isActive {
            Button("이 영상의 STT·번역 중지", systemImage: "stop.circle", role: .destructive) {
                batch.stop(url: item.videoURL)
            }
        } else {
            Button("백그라운드에서 STT·번역 시작", systemImage: "waveform.badge.plus") {
                startBackgroundTranslation(for: item)
            }
            .disabled(AppModel.windowIsProcessing(item.videoURL))
        }
        Divider()
        Button("이 영상의 폴더만 보기", systemImage: "folder") {
            openFolder(item.videoURL.deletingLastPathComponent().path(percentEncoded: false))
        }
        Button("Finder에서 영상 보기", systemImage: "finder") { library.revealVideo(item) }
        Button("번역 결과 폴더 열기", systemImage: "captions.bubble") { library.revealResults(item) }
            .disabled(!item.hasResults)
        Divider()
        Button("영상 파일 휴지통 이동…", systemImage: "trash", role: .destructive) {
            requestDelete(item, mode: .moveToTrash)
        }
        .disabled(isTrashing || AppModel.videoIsBeingProcessed(item.videoURL))
        Button("영상 파일 영구 삭제…", systemImage: "trash.slash.fill", role: .destructive) {
            requestDelete(item, mode: .permanentlyDelete)
        }
        .disabled(isTrashing || AppModel.videoIsBeingProcessed(item.videoURL))
    }

    @ViewBuilder
    private func playbackMenu(_ item: MediaLibraryItem) -> some View {
        Button("재생", systemImage: "play.fill") { model.playLibraryVideo(item.videoURL) }
        if let existingTile = model.multiView.tiles.first(where: { $0.url == item.videoURL.diskFreeFileURL }) {
            Button("멀티 뷰에서 제외", systemImage: "minus.circle", role: .destructive) {
                model.multiView.removeTile(existingTile.id)
            }
        } else {
            Button("멀티 뷰에 추가 (1~\(ViewingMultiViewController.maxTiles))", systemImage: "rectangle.grid.2x2") {
                model.setViewingMultiView(true)
                model.multiView.addVideos([item.videoURL], autoPlay: true)
            }
            .disabled(!model.multiView.canAddMore)
        }
    }

    /// 줄 맨 앞의 STT·번역 여부. 촘촘한 목록에서는 진행 중이거나 실패한 대량 번역 작업을 그 자리에 보여줍니다.
    @ViewBuilder
    private func rowStatus(_ item: MediaLibraryItem, job: BatchProcessor.QueueState?) -> some View {
        if isCompact, let job, job.isActive {
            ProgressView(value: job.progress)
                .progressViewStyle(.circular)
                .controlSize(.mini)
        } else if isCompact, job?.failure != nil {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityLabel("STT·번역 실패")
        } else {
            switch LibraryResultStatus(item.resultSummary) {
            case .translated: statusBadge(String(localized: "library.badge.translated", defaultValue: "번역"), tint: .green)
            case .transcribed: statusBadge("STT", tint: .orange)
            case .none: Color.clear.frame(height: 1).accessibilityHidden(true)
            }
        }
    }

    private func statusBadge(_ title: String, tint: Color) -> some View {
        Text(verbatim: title)
            .font(.caption2.weight(.medium))
            .fixedSize()
            .frame(width: 28)
            .padding(.vertical, 1)
            .background(tint.opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
    }

    private func sizeText(_ item: MediaLibraryItem) -> String {
        item.size > 0 ? ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file) : "–"
    }

    /// 날짜로 정렬했을 때만 그 날짜를 보여줍니다.
    private func sortDateText(_ item: MediaLibraryItem) -> String? {
        let date: Date?
        switch sort.key {
        case .downloaded: date = downloadDates[item.id]
        case .modified: date = item.modifiedAt
        case .name, .size, .duration: return nil
        }
        // 한국어 날짜("26. 12. 23.")는 좁은 열에 맞게 붙여 씁니다.
        return date?.formatted(.dateTime.year(.twoDigits).month(.twoDigits).day(.twoDigits))
            .replacingOccurrences(of: ". ", with: ".").trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? "–"
    }

    /// 촘촘한 목록의 오른쪽 열. 좁으면 포맷은 파일 이름의 확장자로 대신하고, 날짜로 정렬한 동안은 크기 자리에 날짜를 둡니다.
    @ViewBuilder
    private func compactInfo(_ item: MediaLibraryItem) -> some View {
        let date = sortDateText(item)
        HStack(spacing: 6) {
            if isWide {
                Text(verbatim: LibraryMediaInfo.formatText(path: item.id) ?? "–").frame(width: 32, alignment: .leading)
            }
            Text(verbatim: mediaInfo.info(for: item)?.durationText ?? "–").frame(width: 42, alignment: .trailing)
            if isWide || date == nil { Text(verbatim: sizeText(item)).frame(width: 52, alignment: .trailing) }
            if let date { Text(verbatim: date).frame(width: 48, alignment: .trailing) }
        }
        .font(.caption)
        .monospacedDigit()
        .lineLimit(1)
        .foregroundStyle(.secondary)
    }

    private func basicInfo(_ item: MediaLibraryItem) -> [String] {
        let info = mediaInfo.info(for: item)
        return [LibraryMediaInfo.formatText(path: item.id), info?.durationText, sizeText(item), info?.resolutionText, info?.codecText]
            .compactMap(\.self)
    }

    private func statusInfo(_ item: MediaLibraryItem) -> [String] {
        var parts = [item.directoryName]
        if item.resultSummary.hasTranscript { parts.append("STT \(item.resultSummary.transcriptSegmentCount)") }
        if !item.resultSummary.translationLanguages.isEmpty {
            parts.append(item.resultSummary.translationLanguages.map { $0.uppercased() }.joined(separator: ", "))
        }
        return parts
    }

    private func rowHelp(_ item: MediaLibraryItem, job: BatchProcessor.QueueState?) -> String {
        var lines = [item.id, basicInfo(item).joined(separator: " · ")]
        if let date = sortDateText(item) { lines.append(date) }
        let summary = item.resultSummary
        lines.append(summary.hasTranscript
            ? String(localized: "STT: \(summary.transcriptSegmentCount)개 구간") : String(localized: "STT: 없음"))
        lines.append(summary.translationFileCount > 0
            ? String(localized: "번역: \(summary.translationLanguages.map { $0.uppercased() }.joined(separator: ", "))")
            : String(localized: "번역: 없음"))
        if let job, job.isActive { lines.append("\(Int((job.progress * 100).rounded()))% · \(job.message)") }
        if let failure = job?.failure { lines.append(failure) }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private func rowBackgroundAction(
        for item: MediaLibraryItem,
        job: BatchProcessor.QueueState?
    ) -> some View {
        if let job, job.isActive {
            Button {
                batch.stop(url: item.videoURL)
            } label: {
                Image(systemName: "stop.circle.fill")
                    .foregroundStyle(.red)
            }
            .accessibilityLabel("이 영상의 STT·번역 중지")
            .buttonStyle(.borderless)
            .help("이 영상만 중지 · 다른 대량 번역은 계속됩니다")
        } else if job?.failure != nil {
            Button {
                startBackgroundTranslation(for: item)
            } label: {
                Image(systemName: "arrow.clockwise.circle")
                    .foregroundStyle(.orange)
            }
            .accessibilityLabel("STT·번역 다시 시도")
            .buttonStyle(.borderless)
            .help("대량 번역 대기열에 다시 넣기")
        } else {
            let busyElsewhere = AppModel.windowIsProcessing(item.videoURL)
            Button {
                startBackgroundTranslation(for: item)
            } label: {
                Image(systemName: "waveform.badge.plus")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(busyElsewhere)
            .help(busyElsewhere ? "열려 있는 창에서 처리 중입니다." : "재생을 유지한 채 대량 번역 대기열에 넣기")
        }
    }

    private func startBackgroundTranslation(for item: MediaLibraryItem) {
        batch.enqueue(item.videoURL, options: model.currentProcessingOptions(forNewVideos: true))
    }

    /// 지금 편집 중인 프로젝트가 쓰는 파일은 지우면 타임라인이 비므로 묻지 않고 막습니다.
    private func requestDelete(_ item: MediaLibraryItem, mode: MediaLibrary.VideoDeleteMode) {
        if let editor, editor.usesSourceFile(item.videoURL) {
            trashMessage = String(localized: "지금 프로젝트에서 쓰는 영상이라 삭제할 수 없습니다. 타임라인과 미디어 빈에서 먼저 빼 주세요.")
            return
        }
        pendingDeleteMode = mode
        pendingDeleteItem = item
    }

    private func deleteItem(_ item: MediaLibraryItem, mode: MediaLibrary.VideoDeleteMode) {
        guard !isTrashing else { return }
        guard !AppModel.videoIsBeingProcessed(item.videoURL) else {
            trashMessage = String(localized: "번역 처리 중인 영상은 삭제할 수 없습니다.")
            return
        }
        isTrashing = true
        // 지운 줄에 남은 강조가 이어서 재생하는 영상을 가리지 않게 합니다.
        if highlighted == item.id { highlighted = nil }
        Task {
            defer { isTrashing = false }
            let outcome = await library.deleteVideos(urls: [item.videoURL], mode: mode)
            trashMessage = outcome.summaryMessage
        }
    }

}

struct BatchMediaLibraryView: View {
    @Environment(BatchProcessor.self) private var processor
    var onAddedToBatch: (Int) -> Void = { _ in }
    @State private var library = MediaLibrary.shared
    @State private var selection: Set<String> = []
    @State private var searchText = ""
    @State private var filter: MediaLibraryResultFilter = .all
    @State private var sourceSelection = "smart:all"
    @State private var directorySelection = "directory:all"
    @State private var sortOrder: LibrarySortOrder = .name
    @State private var presentation: LibraryPresentation = .list
    @State private var multiViewItems: [MediaLibraryItem] = []
    @State private var pendingFolderRemoval: URL?
    @State private var showingFolderManager = false
    @State private var pendingBatchDeleteMode: MediaLibrary.VideoDeleteMode?
    @State private var isTrashingFiles = false
    @State private var fileActionMessage = ""

    private enum LibraryPresentation: String, CaseIterable, Identifiable {
        case list, multiView
        var id: Self { self }
        var title: String { self == .list ? "목록" : "멀티뷰" }
        var symbol: String { self == .list ? "list.bullet" : "rectangle.grid.2x2" }
    }

    private enum LibrarySortOrder: String, CaseIterable, Identifiable {
        case name, modified, size, folder
        var id: Self { self }
        var title: String {
            switch self {
            case .name: "이름"
            case .modified: "최근 수정"
            case .size: "파일 크기"
            case .folder: "폴더"
            }
        }
    }

    private var visibleItems: [MediaLibraryItem] {
        let duplicateIDs = duplicateItemIDs
        return library.items.filter { item in
            let matchesSource: Bool
            switch sourceSelection {
            case "smart:translated": matchesSource = item.hasResults
            case "smart:untranslated": matchesSource = !item.hasResults
            case "smart:recent":
                matchesSource = item.modifiedAt.map { $0 >= Date.now.addingTimeInterval(-30 * 86_400) } ?? false
            case "smart:duplicates": matchesSource = duplicateIDs.contains(item.id)
            case "smart:large": matchesSource = item.size >= 1_000_000_000
            case let value where value.hasPrefix("folder:"):
                matchesSource = item.rootURL.diskFreeFileURL.path(percentEncoded: false) == String(value.dropFirst(7))
            default: matchesSource = true
            }
            let matchesDirectory = directorySelection == "directory:all"
                || item.videoURL.deletingLastPathComponent().diskFreeFileURL.path(percentEncoded: false)
                    == String(directorySelection.dropFirst("directory:".count))
            let matchesFilter = switch filter {
            case .all: true
            case .translated: item.hasResults
            case .untranslated: !item.hasResults
            }
            let matchesSearch = searchText.isEmpty
                || item.title.localizedCaseInsensitiveContains(searchText)
                || item.videoURL.path.localizedCaseInsensitiveContains(searchText)
                || item.resultSummary.translationLanguages.contains { $0.localizedCaseInsensitiveContains(searchText) }
            return matchesSource && matchesDirectory && matchesFilter && matchesSearch
        }
        .sorted(by: sortItems)
    }

    private var duplicateItemIDs: Set<String> {
        let groups = Dictionary(grouping: library.items) {
            $0.videoURL.lastPathComponent.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }
        return Set(groups.values.filter { $0.count > 1 }.flatMap { $0.map(\.id) })
    }

    private var availableDirectories: [URL] {
        guard let selectedFolder else { return [] }
        let unique = Dictionary(grouping: library.items.filter {
            $0.rootURL.diskFreeFileURL == selectedFolder.diskFreeFileURL
        }) { $0.videoURL.deletingLastPathComponent().diskFreeFileURL }
        return unique.keys.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private var selectedItems: [MediaLibraryItem] {
        library.items.filter { selection.contains($0.id) }
    }

    var body: some View {
        NavigationSplitView {
            librarySidebar
                .navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
        } detail: {
            VStack(spacing: 0) {
                libraryToolbar
                Divider()
                libraryContent
                Divider()
                libraryFooter
            }
        }
        .confirmationDialog(
            "라이브러리에서 이 폴더를 제거할까요?",
            isPresented: Binding(
                get: { pendingFolderRemoval != nil },
                set: { if !$0 { pendingFolderRemoval = nil } }
            ),
            presenting: pendingFolderRemoval
        ) { folder in
            Button("라이브러리에서 제거", role: .destructive) {
                library.removeFolder(folder)
                sourceSelection = "smart:all"
                selection.removeAll()
                pendingFolderRemoval = nil
            }
            Button("취소", role: .cancel) { pendingFolderRemoval = nil }
        } message: { folder in
            Text("‘\(folder.lastPathComponent)’ 폴더의 실제 파일은 삭제되지 않습니다.")
        }
        .sheet(isPresented: $showingFolderManager) {
            LibraryFolderManagerView()
        }
        .confirmationDialog(
            pendingBatchDeleteMode == .permanentlyDelete
                ? "선택한 영상을 디스크에서 영구 삭제할까요?"
                : "선택한 영상을 휴지통으로 이동할까요?",
            isPresented: Binding(
                get: { pendingBatchDeleteMode != nil },
                set: { if !$0 { pendingBatchDeleteMode = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingBatchDeleteMode
        ) { mode in
            Button(
                mode == .permanentlyDelete
                    ? "영상 \(selectedItems.count)개 영구 삭제"
                    : "영상 \(selectedItems.count)개를 휴지통으로 이동",
                role: .destructive
            ) {
                deleteSelectedVideos(mode: mode)
            }
            Button("취소", role: .cancel) {}
        } message: { mode in
            if mode == .permanentlyDelete {
                Text("선택한 \(selectedItems.count)개 파일이 휴지통을 거치지 않고 디스크에서 즉시 영구 삭제됩니다. 이 작업은 되돌릴 수 없습니다.")
            } else {
                Text("STT·번역 결과 파일은 유지됩니다. 영상은 Finder의 휴지통에서 복구할 수 있습니다.")
            }
        }
        .onChange(of: sourceSelection) { _, _ in
            selection.removeAll()
            directorySelection = "directory:all"
        }
        .onChange(of: Set(library.items.map(\.id))) { _, availableIDs in
            selection.formIntersection(availableIDs)
            multiViewItems.removeAll { !availableIDs.contains($0.id) }
        }
    }

    private var librarySidebar: some View {
        List(selection: $sourceSelection) {
            Section("분류") {
                librarySourceRow("전체 영상", symbol: "film.stack", count: library.items.count, tag: "smart:all")
                librarySourceRow("번역 결과 있음", symbol: "checkmark.circle", count: library.items.filter(\.hasResults).count, tag: "smart:translated")
                librarySourceRow("미처리", symbol: "circle.dashed", count: library.items.filter { !$0.hasResults }.count, tag: "smart:untranslated")
                librarySourceRow("최근 30일", symbol: "clock", count: library.items.filter { $0.modifiedAt.map { $0 >= Date.now.addingTimeInterval(-30 * 86_400) } ?? false }.count, tag: "smart:recent")
                librarySourceRow("중복 파일명", symbol: "square.on.square", count: duplicateItemIDs.count, tag: "smart:duplicates")
                librarySourceRow("1GB 이상", symbol: "externaldrive", count: library.items.filter { $0.size >= 1_000_000_000 }.count, tag: "smart:large")
            }
            Section("라이브러리 폴더") {
                ForEach(library.folders, id: \.path) { folder in
                    HStack(spacing: 8) {
                        Label(
                            folder.lastPathComponent,
                            systemImage: !library.isFolderAvailable(folder)
                                ? "folder.badge.questionmark"
                                : (library.isFolderEnabled(folder) ? "folder" : "folder.fill.badge.minus")
                        )
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(library.videoCount(in: folder))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(library.isFolderEnabled(folder) && library.isFolderAvailable(folder) ? .primary : .secondary)
                    .tag("folder:\(folder.diskFreeFileURL.path(percentEncoded: false))")
                    .contextMenu {
                        Button(library.isFolderEnabled(folder) ? "검색에서 제외" : "검색에 포함",
                               systemImage: library.isFolderEnabled(folder) ? "pause.circle" : "play.circle") {
                            library.setFolder(folder, enabled: !library.isFolderEnabled(folder))
                        }
                        .disabled(!library.isFolderAvailable(folder))
                        Button("Finder에서 보기", systemImage: "finder") { NSWorkspace.shared.open(folder) }
                            .disabled(!library.isFolderAvailable(folder))
                        Divider()
                        Button("라이브러리에서 제거", systemImage: "minus.circle", role: .destructive) {
                            pendingFolderRemoval = folder
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                Button("폴더 추가…", systemImage: "folder.badge.plus") { library.chooseFolders() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("폴더 관리…", systemImage: "slider.horizontal.3") {
                    showingFolderManager = true
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Button("새로 고침", systemImage: "arrow.clockwise") { library.refresh() }
                        .disabled(library.isScanning || library.folders.isEmpty)
                    Spacer()
                    if let selectedFolder {
                        Button("제거", systemImage: "minus.circle", role: .destructive) {
                            pendingFolderRemoval = selectedFolder
                        }
                        .help("선택한 폴더 등록만 제거하고 파일은 유지")
                    }
                }
                .controlSize(.small)
            }
            .padding(12)
            .background(.bar)
        }
    }

    private var libraryToolbar: some View {
        HStack(spacing: 12) {
            TextField("영상·경로·번역 언어 검색", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
            if selectedFolder != nil {
                Picker("하위 디렉터리", selection: $directorySelection) {
                    Text("모든 하위 디렉터리").tag("directory:all")
                    ForEach(availableDirectories, id: \.path) { directory in
                        Text(directoryLabel(directory)).tag("directory:\(directory.path(percentEncoded: false))")
                    }
                }
                .frame(maxWidth: 190)
                .help("선택한 라이브러리 폴더 안에서 디렉터리별로 영상 보기")
            }
            Picker("결과", selection: $filter) {
                ForEach(MediaLibraryResultFilter.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 220)
            Picker("정렬", selection: $sortOrder) {
                ForEach(LibrarySortOrder.allCases) { Text($0.title).tag($0) }
            }
            .frame(width: 130)
            Spacer(minLength: 8)
            LibrarySharingButton(selection: (selection.isEmpty ? visibleItems : selectedItems).map(\.videoURL)).labelStyle(.iconOnly)
            UnplayableVideosButton().labelStyle(.iconOnly)
            if library.isScanning { ProgressView().controlSize(.small) }
            Picker("보기", selection: $presentation) {
                ForEach(LibraryPresentation.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 110)
        }
        .padding(12)
    }

    @ViewBuilder private var libraryContent: some View {
        if library.folders.isEmpty {
            ContentUnavailableView {
                Label("공용 영상 라이브러리", systemImage: "rectangle.stack.badge.plus")
            } description: {
                Text("여러 폴더를 등록하고 영상과 STT·번역 결과를 한곳에서 분류해 볼 수 있습니다.")
            } actions: {
                Button("폴더 추가…") { library.chooseFolders() }.buttonStyle(.borderedProminent)
            }
        } else if visibleItems.isEmpty && !library.isScanning {
            ContentUnavailableView(
                searchText.isEmpty ? "이 분류에 영상이 없습니다" : "검색 결과가 없습니다",
                systemImage: "film.stack",
                description: Text(searchText.isEmpty ? "다른 분류나 폴더를 선택하세요." : "다른 검색어를 입력해 보세요.")
            )
        } else if presentation == .multiView {
            LibraryMultiView(
                items: multiViewItems,
                onDeleteFile: { item, mode in
                    Task {
                        let outcome = await library.deleteVideos(urls: [item.videoURL], mode: mode)
                        fileActionMessage = outcome.summaryMessage
                    }
                }
            )
        } else {
            List(selection: $selection) {
                ForEach(visibleItems) { item in
                    libraryRow(item)
                        .tag(item.id)
                        .contextMenu { libraryContextMenu(item) }
                }
            }
        }
    }

    private var libraryFooter: some View {
        VStack(spacing: 8) {
            if !fileActionMessage.isEmpty {
                HStack {
                    Label(fileActionMessage, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("닫기", systemImage: "xmark") { fileActionMessage = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
            }
            HStack(spacing: 12) {
                Text(library.statusMessage).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button(selection.count == visibleItems.count && !visibleItems.isEmpty ? "선택 해제" : "보이는 파일 전체 선택",
                       systemImage: selection.count == visibleItems.count && !visibleItems.isEmpty ? "checkmark.square.fill" : "square.stack") {
                    if selection.count == visibleItems.count && !visibleItems.isEmpty {
                        selection.removeAll()
                    } else {
                        selection = Set(visibleItems.map(\.id))
                    }
                }
                .disabled(visibleItems.isEmpty || presentation == .multiView)
                Text("\(selection.count)개 선택").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Menu("파일 작업", systemImage: "ellipsis.circle") {
                    Button("Finder에서 선택 파일 보기", systemImage: "finder") { library.revealVideos(selectedItems) }
                    Button("파일 경로 복사", systemImage: "doc.on.doc") { copySelectedPaths() }
                    Divider()
                    Button("휴지통으로 이동…", systemImage: "trash", role: .destructive) {
                        pendingBatchDeleteMode = .moveToTrash
                    }
                    Button("영구 삭제 (복구 불가)…", systemImage: "trash.slash.fill", role: .destructive) {
                        pendingBatchDeleteMode = .permanentlyDelete
                    }
                }
                .disabled(selection.isEmpty || isTrashingFiles)
                Button("멀티뷰로 보기", systemImage: "rectangle.grid.2x2") {
                    multiViewItems = selectedItems
                    presentation = .multiView
                }
                .disabled(selection.isEmpty)
                .help(selection.isEmpty ? "먼저 재생할 영상을 선택하세요" : "선택한 영상을 멀티뷰에서 열기")
                Button("대량번역 목록에 추가", systemImage: "text.badge.plus") {
                    let count = selectedItems.count
                    _ = processor.add(selectedItems.map(\.videoURL))
                    selection.removeAll()
                    onAddedToBatch(count)
                }
                .buttonStyle(.borderedProminent)
                .disabled(selection.isEmpty)
            }
        }
        .padding(12)
        .background(.bar)
    }

    private func librarySourceRow(_ title: String, symbol: String, count: Int, tag: String) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .tag(tag)
    }

    private func libraryRow(_ item: MediaLibraryItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.hasResults ? "checkmark.circle.fill" : "film")
                .foregroundStyle(item.hasResults ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.callout.weight(.semibold)).lineLimit(1)
                Text(item.videoURL.deletingLastPathComponent().path(percentEncoded: false))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if item.resultSummary.hasTranscript {
                Label("STT \(item.resultSummary.transcriptSegmentCount)", systemImage: "waveform")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !item.resultSummary.translationLanguages.isEmpty {
                Text(item.resultSummary.translationLanguages.map { $0.uppercased() }.joined(separator: ", "))
                    .font(.caption.weight(.semibold)).foregroundStyle(.green)
            }
            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func libraryContextMenu(_ item: MediaLibraryItem) -> some View {
        Button("멀티뷰 선택에 추가", systemImage: "rectangle.grid.2x2") {
            selection.insert(item.id)
            multiViewItems = library.items.filter { selection.contains($0.id) }
        }
        Button("대량번역 목록에 추가", systemImage: "text.badge.plus") {
            _ = processor.add([item.videoURL])
            onAddedToBatch(1)
        }
        Divider()
        Button("Finder에서 영상 보기", systemImage: "finder") { library.revealVideo(item) }
        Button("번역 결과 폴더 열기", systemImage: "captions.bubble") { library.revealResults(item) }
            .disabled(!item.hasResults)
    }

    private var selectedFolder: URL? {
        guard sourceSelection.hasPrefix("folder:") else { return nil }
        let path = String(sourceSelection.dropFirst(7))
        return library.folders.first { $0.diskFreeFileURL.path(percentEncoded: false) == path }
    }

    private func sortItems(_ lhs: MediaLibraryItem, _ rhs: MediaLibraryItem) -> Bool {
        switch sortOrder {
        case .name: return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        case .modified: return (lhs.modifiedAt ?? .distantPast) > (rhs.modifiedAt ?? .distantPast)
        case .size: return lhs.size > rhs.size
        case .folder:
            let result = lhs.directoryName.localizedStandardCompare(rhs.directoryName)
            return result == .orderedSame
                ? lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
                : result == .orderedAscending
        }
    }

    private func directoryLabel(_ directory: URL) -> String {
        guard let selectedFolder else { return directory.lastPathComponent }
        let rootPath = selectedFolder.diskFreeFileURL.path(percentEncoded: false)
        let path = directory.path(percentEncoded: false)
        if path == rootPath { return "폴더 바로 아래" }
        return String(path.dropFirst(min(path.count, rootPath.count + 1)))
    }

    private func copySelectedPaths() {
        let paths = selectedItems.map { $0.videoURL.path(percentEncoded: false) }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths, forType: .string)
        fileActionMessage = "선택한 영상 \(selectedItems.count)개의 경로를 복사했습니다."
    }

    private func deleteSelectedVideos(mode: MediaLibrary.VideoDeleteMode) {
        let items = selectedItems
        guard !items.isEmpty, !isTrashingFiles else { return }
        isTrashingFiles = true
        Task {
            let outcome = await library.deleteVideos(urls: items.map(\.videoURL), mode: mode)
            fileActionMessage = outcome.summaryMessage
            selection.removeAll()
            isTrashingFiles = false
        }
    }
}

private struct LibraryFolderManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var library = MediaLibrary.shared
    @State private var selection: Set<String> = []
    @State private var searchText = ""
    @State private var showingRemovalConfirmation = false

    private var visibleFolders: [URL] {
        guard !searchText.isEmpty else { return library.folders }
        return library.folders.filter {
            $0.lastPathComponent.localizedCaseInsensitiveContains(searchText)
                || $0.path.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var selectedFolders: [URL] {
        library.folders.filter { selection.contains(folderKey($0)) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("영상 라이브러리 폴더")
                        .font(.title2.weight(.semibold))
                    Text("검색에 포함할 폴더를 선택하고 연결 상태와 영상 수를 관리합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("폴더 추가…", systemImage: "folder.badge.plus") { library.chooseFolders() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(16)

            HStack(spacing: 12) {
                TextField("폴더 이름 또는 경로 검색", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                if library.isScanning {
                    ProgressView().controlSize(.small)
                    Button("검색 취소", role: .cancel) { library.cancelScan() }
                        .controlSize(.small)
                } else {
                    Button("전체 다시 검색", systemImage: "arrow.clockwise") { library.refresh() }
                        .disabled(library.folders.isEmpty)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)

            Divider()

            if library.folders.isEmpty {
                ContentUnavailableView {
                    Label("등록된 폴더가 없습니다", systemImage: "folder.badge.plus")
                } description: {
                    Text("영상이 있는 폴더를 하나 이상 추가하세요.")
                } actions: {
                    Button("폴더 추가…") { library.chooseFolders() }
                        .buttonStyle(.borderedProminent)
                }
            } else if visibleFolders.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                List(selection: $selection) {
                    ForEach(visibleFolders, id: \.path) { folder in
                        HStack(spacing: 12) {
                            Toggle("검색 포함", isOn: Binding(
                                get: { library.isFolderEnabled(folder) },
                                set: { library.setFolder(folder, enabled: $0) }
                            ))
                            .labelsHidden()
                            .disabled(!library.isFolderAvailable(folder))

                            Image(systemName: folderSymbol(folder))
                                .foregroundStyle(folderColor(folder))
                                .frame(width: 20)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(folder.lastPathComponent)
                                    .font(.callout.weight(.semibold))
                                    .lineLimit(1)
                                Text(folder.path(percentEncoded: false))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Text(folderStatus(folder))
                                .font(.caption)
                                .foregroundStyle(folderColor(folder))
                            Label("\(library.videoCount(in: folder))", systemImage: "film")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 52, alignment: .trailing)
                        }
                        .tag(folderKey(folder))
                        .contextMenu {
                            Button("Finder에서 보기", systemImage: "finder") { NSWorkspace.shared.open(folder) }
                                .disabled(!library.isFolderAvailable(folder))
                            Button(library.isFolderEnabled(folder) ? "검색에서 제외" : "검색에 포함",
                                   systemImage: library.isFolderEnabled(folder) ? "pause.circle" : "play.circle") {
                                library.setFolder(folder, enabled: !library.isFolderEnabled(folder))
                            }
                            .disabled(!library.isFolderAvailable(folder))
                            Divider()
                            Button("라이브러리에서 제거", systemImage: "trash", role: .destructive) {
                                selection = [folderKey(folder)]
                                showingRemovalConfirmation = true
                            }
                        }
                    }
                }
            }

            Divider()
            HStack(spacing: 12) {
                Label("활성 \(library.enabledFolders.count)/\(library.folders.count)", systemImage: "folder")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if library.unavailableFolderCount > 0 {
                    Label("연결 끊김 \(library.unavailableFolderCount)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("누락 폴더 정리", systemImage: "folder.badge.minus") {
                    selection = Set(library.folders.filter { !library.isFolderAvailable($0) }.map(folderKey))
                    showingRemovalConfirmation = !selection.isEmpty
                }
                .disabled(library.unavailableFolderCount == 0)
                Button("선택 제거", systemImage: "trash", role: .destructive) {
                    showingRemovalConfirmation = true
                }
                .disabled(selection.isEmpty)
                Button("완료") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
            .background(.bar)
        }
        .frame(width: 760, height: 560)
        .confirmationDialog(
            "선택한 폴더를 라이브러리에서 제거할까요?",
            isPresented: $showingRemovalConfirmation
        ) {
            Button("\(selectedFolders.count)개 폴더 제거", role: .destructive) {
                library.removeFolders(selectedFolders)
                selection.removeAll()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("등록 정보만 제거하며 폴더와 영상 파일은 삭제하지 않습니다.")
        }
        .onChange(of: Set(library.folders.map(folderKey))) { _, availableKeys in
            selection.formIntersection(availableKeys)
        }
    }

    private func folderKey(_ folder: URL) -> String {
        folder.diskFreeFileURL.path(percentEncoded: false)
    }

    private func folderSymbol(_ folder: URL) -> String {
        if !library.isFolderAvailable(folder) { return "folder.badge.questionmark" }
        return library.isFolderEnabled(folder) ? "folder.fill" : "folder.fill.badge.minus"
    }

    private func folderColor(_ folder: URL) -> Color {
        if !library.isFolderAvailable(folder) { return .orange }
        return library.isFolderEnabled(folder) ? .accentColor : .secondary
    }

    private func folderStatus(_ folder: URL) -> String {
        if !library.isFolderAvailable(folder) { return "연결 끊김" }
        return library.isFolderEnabled(folder) ? "검색 중" : "제외됨"
    }
}

private struct LibraryMultiView: View {
    let items: [MediaLibraryItem]
    var onDeleteFile: (MediaLibraryItem, MediaLibrary.VideoDeleteMode) -> Void = { _, _ in }
    @AppStorage("libraryMultiViewColumns") private var columnCount = 2
    @State private var playingItems: Set<String> = []

    var body: some View {
        if items.isEmpty {
            ContentUnavailableView(
                "멀티뷰에 영상이 없습니다",
                systemImage: "rectangle.grid.2x2",
                description: Text("목록 보기에서 영상을 여러 개 선택한 다음 ‘멀티뷰로 보기’를 누르세요.")
            )
        } else {
            VStack(spacing: 0) {
                HStack {
                    Text("선택 영상 \(items.count)개")
                        .font(.headline).monospacedDigit()
                    Text("재생할 영상만 체크하면 시스템 부하를 줄일 수 있습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("2개 크게", systemImage: "rectangle.split.2x1") {
                        columnCount = 2
                    }
                    .buttonStyle(.bordered)
                    .tint(columnCount == 2 ? Color.accentColor : nil)
                    .help("두 영상을 나란히 크게 비교합니다")
                    Button(playingItems.isEmpty ? "전체 재생" : "전체 정지",
                           systemImage: playingItems.isEmpty ? "play.fill" : "stop.fill") {
                        playingItems = playingItems.isEmpty ? Set(items.map(\.id)) : []
                    }
                    Stepper(value: $columnCount, in: 1...4) {
                        Text("\(columnCount)열").monospacedDigit()
                    }
                    .fixedSize()
                }
                .controlSize(.small)
                .padding(12)
                Divider()
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columnCount), spacing: 12) {
                        ForEach(items) { item in
                            LibraryMultiViewTile(
                                item: item,
                                playsVideo: Binding(
                                    get: { playingItems.contains(item.id) },
                                    set: { shouldPlay in
                                        if shouldPlay {
                                            playingItems.insert(item.id)
                                        } else {
                                            playingItems.remove(item.id)
                                        }
                                    }
                                ),
                                onDeleteFile: { mode in
                                    playingItems.remove(item.id)
                                    onDeleteFile(item, mode)
                                }
                            )
                        }
                    }
                    .padding(12)
                }
            }
        }
    }
}

private struct LibraryMultiViewTile: View {
    let item: MediaLibraryItem
    @Binding var playsVideo: Bool
    var onDeleteFile: (MediaLibrary.VideoDeleteMode) -> Void = { _ in }
    @State private var player: AVPlayer?
    @State private var isMuted = true
    @State private var pendingDeleteMode: MediaLibrary.VideoDeleteMode?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ZStack {
                        Color.black
                        Image(systemName: "play.rectangle")
                            .font(.largeTitle)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .background(.black)
            HStack(spacing: 8) {
                Toggle("재생", isOn: $playsVideo).toggleStyle(.checkbox)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(.callout.weight(.semibold)).lineLimit(1)
                    Text("\(item.directoryName) · \(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button(isMuted ? "소리 켜기" : "소리 끄기", systemImage: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                    isMuted.toggle()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(isMuted ? "이 영상의 소리 켜기" : "이 영상 음소거")

                Menu {
                    Button("Finder에서 보기", systemImage: "finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([item.videoURL])
                    }
                    Divider()
                    Button("휴지통으로 이동…", systemImage: "trash", role: .destructive) {
                        pendingDeleteMode = .moveToTrash
                    }
                    Button("영구 삭제 (복구 불가)…", systemImage: "trash.slash.fill", role: .destructive) {
                        pendingDeleteMode = .permanentlyDelete
                    }
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("이 영상 파일 휴지통 이동 또는 디스크에서 영구 삭제")
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(AppModel.videoIsBeingProcessed(item.videoURL))
                .help("이 영상 파일 휴지통 이동 또는 디스크에서 영구 삭제")
            }
            .padding(10)
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(playsVideo ? Color.accentColor : Color.secondary.opacity(0.2))
        }
        .confirmationDialog(
            pendingDeleteMode == .permanentlyDelete
                ? "이 영상 파일을 디스크에서 영구 삭제할까요?"
                : "이 영상 파일을 휴지통으로 이동할까요?",
            isPresented: Binding(
                get: { pendingDeleteMode != nil },
                set: { if !$0 { pendingDeleteMode = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteMode
        ) { mode in
            Button(
                mode == .permanentlyDelete ? "디스크에서 영구 삭제" : "휴지통으로 이동",
                role: .destructive
            ) {
                releasePlayer()
                onDeleteFile(mode)
            }
            Button("취소", role: .cancel) {}
        } message: { mode in
            let sizeStr = ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)
            if mode == .permanentlyDelete {
                Text("\(item.videoURL.path(percentEncoded: false)) (\(sizeStr))\n\n휴지통을 거치지 않고 디스크에서 즉시 영구 삭제됩니다. 이 작업은 되돌릴 수 없습니다.")
            } else {
                Text("\(item.videoURL.path(percentEncoded: false)) (\(sizeStr))\n\nFinder의 휴지통으로 이동하며 복구할 수 있습니다.")
            }
        }
        .onAppear { updatePlayback() }
        .onDisappear { releasePlayer() }
        .onChange(of: playsVideo) { _, _ in updatePlayback() }
        .onChange(of: isMuted) { _, value in player?.isMuted = value }
    }

    private func updatePlayback() {
        guard playsVideo else {
            player?.pause()
            return
        }
        if player == nil { player = AVPlayer(url: item.videoURL) }
        player?.isMuted = isMuted
        player?.play()
    }

    private func releasePlayer() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}


/// 편집 화면의 파일 줄만 타임라인으로 끌 수 있게 합니다.
private struct TimelineFileDrag: ViewModifier {
    let url: URL?

    func body(content: Content) -> some View {
        if let url { content.draggable(url) } else { content }
    }
}

struct EditorFolderImportButton: View {
    let editor: VideoEditorModel
    var toTimeline = false
    @State private var presented = false
    var body: some View {
        Button("폴더 탐색", systemImage: "folder") { presented = true }
            .help("라이브러리 폴더에서 영상 한 개 또는 여러 개 선택")
            .sheet(isPresented: $presented) {
                EditorFolderBrowser(editor: editor, toTimeline: toTimeline)
            }
    }
}

private struct EditorFolderBrowser: View {
    let editor: VideoEditorModel
    @State var toTimeline: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var library = MediaLibrary.shared
    @State private var folder: String? = ""
    @State private var query = ""
    @State private var selected = Set<String>()
    @State private var rows: [MediaLibraryItem] = []
    @State private var directories: [String] = []
    @State private var visibleIDs = Set<String>()
    @State private var videos: [MediaLibraryItem] = []
    @State private var filtering = false
    private var exceedsLimit: Bool {
        toTimeline && selected.count > (editor.remainingTimelineVideoSlots ?? Int.max)
    }
    private struct Filter: Hashable {
        let version: Int
        let folder: String
        let text: String
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("폴더에서 영상 가져오기").font(.headline)
                if library.isScanning || filtering { ProgressView().controlSize(.small) }
                Spacer()
                Button("라이브러리 폴더 추가…", systemImage: "folder.badge.plus") { library.chooseFolders() }
                Button("새로 고침", systemImage: "arrow.clockwise") { library.refresh() }
                    .labelStyle(.iconOnly).disabled(library.isScanning || library.folders.isEmpty)
            }
            HSplitView {
                List(selection: $folder) {
                    Label("모든 영상", systemImage: "film.stack").tag("")
                    ForEach(directories, id: \.self) { path in
                        VStack(alignment: .leading) {
                            Label((path as NSString).lastPathComponent, systemImage: "folder")
                            Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }.tag(path).help(path)
                    }
                }.frame(minWidth: 170, idealWidth: 210, maxWidth: 330)
                VStack(alignment: .leading, spacing: 6) {
                    TextField("영상 이름 또는 경로 검색", text: $query).textFieldStyle(.roundedBorder)
                    Table(rows, selection: Binding(get: { selected.intersection(visibleIDs) },
                        set: { selected.subtract(visibleIDs); selected.formUnion($0) })) {
                        TableColumn("파일 이름") { item in
                            Text(item.videoURL.lastPathComponent).lineLimit(1).truncationMode(.middle).help(item.id)
                        }
                        TableColumn("폴더") { item in Text(item.directoryName).help(item.id) }.width(min: 70, ideal: 110)
                        TableColumn("크기") { item in
                            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                        }.width(85)
                    }
                    .overlay {
                        if rows.isEmpty && !filtering && !library.isScanning {
                            ContentUnavailableView("영상이 없습니다", systemImage: "film",
                                description: Text("검색어를 바꾸거나 영상 폴더를 라이브러리에 추가하세요."))
                        }
                    }
                    HStack {
                        Button("표시된 \(rows.count)개 선택") { selected.formUnion(visibleIDs) }.disabled(rows.isEmpty)
                        Button("선택 해제") { selected.removeAll() }.disabled(selected.isEmpty)
                        Spacer()
                        Text("⌘ 개별 선택 · ⇧ 범위 선택").font(.caption).foregroundStyle(.secondary)
                    }
                    if exceedsLimit {
                        Text("V1에 추가할 수 있는 영상은 최대 \(editor.remainingTimelineVideoSlots ?? 0)개입니다. 선택을 줄이거나 미디어 빈으로 가져오세요.")
                            .font(.caption).foregroundStyle(.orange)
                    } else if !selected.isSubset(of: visibleIDs) {
                        Text("다른 폴더와 이전 검색에서 선택한 영상 \(selected.subtracting(visibleIDs).count)개도 함께 가져옵니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.leading, 10).frame(minWidth: 420)
            }
            Divider()
            HStack {
                Picker("가져올 위치", selection: $toTimeline) {
                    Text("미디어 빈").tag(false)
                    Text("V1 끝에 추가").tag(true)
                }.fixedSize()
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("\(selected.count)개 가져오기") {
                    let urls = videos.filter { selected.contains($0.id) }.map(\.videoURL)
                    if toTimeline { editor.addClips(urls) }
                    else { editor.importURLsToMediaBin(urls) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(selected.isEmpty || filtering || exceedsLimit)
            }
        }
        .padding(18).frame(minWidth: 750, idealWidth: 850, minHeight: 470, idealHeight: 540)
        .task(id: Filter(version: library.itemsVersion, folder: folder ?? "", text: query)) {
            filtering = true
            let input = library.items, key = folder ?? "", text = query
            let roots = library.folders.filter { library.isFolderEnabled($0) }.map { $0.path }
            let work = Task.detached(priority: .userInitiated) {
                var all: [MediaLibraryItem] = [], filtered: [MediaLibraryItem] = []
                var folders = Set(roots)
                for item in input {
                    if Task.isCancelled { break }
                    guard UTType(filenameExtension: item.videoURL.pathExtension)?.conforms(to: .audio) != true else { continue }
                    all.append(item)
                    let parent = (item.id as NSString).deletingLastPathComponent
                    var directory = parent
                    while directory != "/", !directory.isEmpty, folders.insert(directory).inserted {
                        if directory == item.rootURL.path { break }
                        directory = (directory as NSString).deletingLastPathComponent
                    }
                    if (key.isEmpty || key == "/" || parent == key || parent.hasPrefix(key + "/")) &&
                        (text.isEmpty || item.id.localizedCaseInsensitiveContains(text)) { filtered.append(item) }
                }
                return (all, filtered, folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                        Set(filtered.map(\.id)), Set(all.map(\.id)))
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            videos = result.0
            rows = result.1
            directories = result.2
            visibleIDs = result.3
            selected.formIntersection(result.4)
            if !key.isEmpty && !directories.contains(key) { folder = "" }
            filtering = false
        }
    }
}

/// 진행률이 바뀔 때 목록 전체가 아니라 해당 줄만 다시 그리도록, 줄마다 대기열 상태를 읽습니다.
private struct LibraryQueueReader<Content: View>: View {
    let url: URL
    @ViewBuilder let content: (BatchProcessor.QueueState?) -> Content

    var body: some View { content(BatchProcessor.shared.queueState(for: url)) }
}

/// 대량 번역이 도는 동안 미디어 목록 아래에 보이는 요약입니다.
private struct LibraryQueueBar: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let batch = BatchProcessor.shared
        let counts = batch.activeQueueCounts
        if counts.running + counts.waiting > 0 {
            HStack(spacing: 8) {
                if batch.isHeld {
                    Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(batch.isPaused
                    ? "대량 번역 일시 정지 · 대기 \(counts.waiting)개"
                    : batch.isHeld ? "맥을 쓰지 않으면 대량 번역 · 대기 \(counts.waiting + counts.running)개"
                    : "대량 번역 \(counts.running)개 처리 중 · 대기 \(counts.waiting)개")
                    .font(.caption)
                    .monospacedDigit()
                Spacer(minLength: 4)
                Button("대기열 보기") { openWindow(id: "batch") }
                    .controlSize(.mini)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
