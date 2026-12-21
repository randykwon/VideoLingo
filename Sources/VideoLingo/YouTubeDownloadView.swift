import AppKit
import SwiftUI
import VideoLingoCore

extension Notification.Name {
    static let vautolangOpenDownloadedVideo = Notification.Name("com.vvv.VideoLingo.openDownloadedVideo")
}

/// 스트리밍 영상 주소를 입력해 MP4로 다운로드하고, 다운로드 기록과 실제 파일을 기억·검색·관리할 수 있는 전용 툴 창입니다.
struct YouTubeDownloadView: View {
    @State private var manager = YouTubeDownloadManager.shared
    @FocusState private var isURLFocused: Bool

    @State private var editingItem: YouTubeDownloadItem?
    @State private var pendingTrashItem: YouTubeDownloadItem?
    @State private var showRemoveMissingConfirm = false

    var body: some View {
        @Bindable var manager = manager
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            inputSection

            if !manager.isYtdlpAvailable {
                missingToolBanner
            }

            if let err = manager.inputError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let notice = manager.statusBannerMessage {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("닫기", systemImage: "xmark") {
                        manager.statusBannerMessage = nil
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            Divider()

            libraryToolbar
            queueSection
            footerStatusBar
        }
        .padding(16)
        .frame(minWidth: 680, minHeight: 540)
        .onAppear {
            manager.refreshTools()
            manager.syncLibraryWithDisk(scanOutputFolder: true)
            isURLFocused = true
        }
        .sheet(item: $editingItem) { item in
            YouTubeItemEditSheet(
                item: item,
                fileExists: manager.fileExists(for: item)
            ) { newTitle, newNote, renameDiskFile in
                if let err = manager.updateMetadata(
                    id: item.id,
                    newTitle: newTitle,
                    newNote: newNote,
                    renameDiskFile: renameDiskFile
                ) {
                    manager.inputError = err
                } else {
                    manager.statusBannerMessage = renameDiskFile
                        ? "제목·메모 및 파일 이름을 업데이트했습니다."
                        : "제목과 메모를 저장했습니다."
                }
            }
        }
        .confirmationDialog(
            "다운로드 파일을 휴지통으로 옮길까요?",
            isPresented: Binding(
                get: { pendingTrashItem != nil },
                set: { if !$0 { pendingTrashItem = nil } }
            ),
            presenting: pendingTrashItem
        ) { item in
            Button("휴지통으로 이동 및 기록 삭제", role: .destructive) {
                if let err = manager.trashDownloadedFile(id: item.id, alsoRemoveFromHistory: true) {
                    manager.inputError = err
                }
                pendingTrashItem = nil
            }
            Button("파일만 휴지통으로 이동 (기록 유지)", role: .destructive) {
                if let err = manager.trashDownloadedFile(id: item.id, alsoRemoveFromHistory: false) {
                    manager.inputError = err
                }
                pendingTrashItem = nil
            }
            Button("취소", role: .cancel) {
                pendingTrashItem = nil
            }
        } message: { item in
            let subCount = item.subtitleFilePaths.count
            if subCount > 0 {
                Text("'\(item.title)' 파일과 함께 저장된 자막 \(subCount)개가 휴지통으로 이동됩니다.")
            } else {
                Text("'\(item.title)' 파일이 휴지통으로 이동됩니다.")
            }
        }
        .confirmationDialog(
            "디스크에 파일이 없는 기록 \(manager.missingCount)개를 정리할까요?",
            isPresented: $showRemoveMissingConfirm
        ) {
            Button("파일 없는 기록 정리", role: .destructive) {
                manager.removeMissingItems()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("실제 파일은 이미 없으며, 다운로드 목록에서만 해당 기록이 제거됩니다.")
        }
    }

    // MARK: - 상단 헤더

    private var headerSection: some View {
        HStack(spacing: 10) {
            Label("스트리밍 영상 다운로드", systemImage: "arrow.down.circle.fill")
                .font(.title3.weight(.semibold))
            Spacer()
            if manager.isYtdlpAvailable {
                Label(manager.ffmpegPath != nil ? "yt-dlp · FFmpeg 준비됨" : "yt-dlp 준비됨", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                Label("yt-dlp 미설치", systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button {
                manager.openOutputFolderInFinder()
            } label: {
                Label("폴더 열기", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("저장 폴더를 Finder에서 열기: \(manager.outputDirectory.path)")
        }
    }

    // MARK: - URI 입력 및 옵션

    private var inputSection: some View {
        @Bindable var manager = manager
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("영상 페이지 URL · MP4 · m3u8 · YouTube ID", text: $manager.urlInput)
                    .textFieldStyle(.roundedBorder)
                    .focused($isURLFocused)
                    .onSubmit {
                        manager.startDownloadFromInput()
                    }

                Button("붙여넣기", systemImage: "doc.on.clipboard") {
                    manager.pasteFromClipboard()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .help("클립보드에서 영상 URL 붙여넣기")

                Button {
                    manager.startDownloadFromInput()
                } label: {
                    Label(manager.selectedQuality == .audioOnly ? "M4A 다운로드" : "MP4 다운로드", systemImage: "arrow.down.to.line")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(manager.urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !manager.isYtdlpAvailable)
            }

            Text("YouTube · Instagram 릴스 · Vimeo · 네이버TV · TikTok 등 yt-dlp 지원 사이트의 영상 한 편을 저장합니다. 로그인 또는 DRM이 필요한 영상은 제한될 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Picker("화질", selection: $manager.selectedQuality) {
                    ForEach(YouTubeDownloadQuality.allCases) { q in
                        Text(q.title).tag(q)
                    }
                }
                .frame(maxWidth: 220)
                .controlSize(.small)

                Toggle("자막(.srt) 함께 받기", isOn: $manager.downloadSubtitles)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Spacer()

            }
            DownloadFolderControls()
        }
    }

    private var missingToolBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("`yt-dlp` 도구가 필요합니다")
                    .font(.caption.weight(.semibold))
                Text("터미널에서 `brew install yt-dlp ffmpeg` 실행 후 새로고침하세요.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("명령 복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("brew install yt-dlp ffmpeg", forType: .string)
            }
            .controlSize(.small)
            Button("다시 확인") {
                manager.refreshTools()
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - 라이브러리 검색 · 필터 · 정렬 · 관리 바

    private var libraryToolbar: some View {
        @Bindable var manager = manager
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("제목, URL, 메모 검색…", text: $manager.searchText)
                        .textFieldStyle(.plain)
                    if !manager.searchText.isEmpty {
                        Button("검색어 지우기", systemImage: "xmark.circle.fill") {
                            manager.searchText = ""
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                Picker("정렬", selection: $manager.sortOrder) {
                    ForEach(YouTubeDownloadSortOrder.allCases) { order in
                        Text(order.title).tag(order)
                    }
                }
                .labelsHidden()
                .frame(width: 112)
                .controlSize(.small)
                .help("목록 정렬 기준")

                Button {
                    let discovered = manager.syncLibraryWithDisk(scanOutputFolder: true)
                    manager.statusBannerMessage = discovered > 0
                        ? "저장 폴더에서 새 파일 \(discovered)개를 찾아 목록에 추가했습니다."
                        : "저장 폴더와 파일 상태를 최신으로 동기화했습니다."
                } label: {
                    Label("폴더 스캔", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("저장 폴더를 다시 스캔하고 파일 존재 여부를 확인합니다")

                Menu {
                    Button("실패·취소 기록 비우기 (\(manager.failedCount))", systemImage: "trash") {
                        manager.clearFailedAndCancelled()
                    }
                    .disabled(manager.failedCount == 0)

                    Button("파일 없는 기록 정리 (\(manager.missingCount))", systemImage: "doc.badge.ellipsis") {
                        showRemoveMissingConfirm = true
                    }
                    .disabled(manager.missingCount == 0)

                    Divider()

                    Button("저장 폴더 Finder에서 열기", systemImage: "folder") {
                        manager.openOutputFolderInFinder()
                    }
                } label: {
                    Label("관리", systemImage: "slider.horizontal.3")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("다운로드 기록 일괄 관리")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(YouTubeDownloadFilter.allCases) { filter in
                        let count = manager.count(for: filter)
                        let isSelected = manager.selectedFilter == filter
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                manager.selectedFilter = filter
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(filter.title)
                                Text("\(count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                            }
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                isSelected ? Color.accentColor : Color.secondary.opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(isSelected ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - 다운로드 대기열 & 기억된 파일 목록

    private var queueSection: some View {
        let visibleItems = manager.filteredItems
        return Group {
            if manager.items.isEmpty {
                ContentUnavailableView(
                    "다운로드된 파일이 없습니다",
                    systemImage: "play.rectangle.on.rectangle",
                    description: Text("상단에 영상 주소를 붙여넣고 다운로드하면 파일과 기록이 자동으로 기억됩니다.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleItems.isEmpty {
                ContentUnavailableView(
                    "조건에 맞는 항목이 없습니다",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("검색어나 필터를 변경해 다른 다운로드 항목을 확인하세요.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(visibleItems) { item in
                        downloadRow(item)
                            .contextMenu {
                                rowContextMenu(item)
                            }
                    }
                }
                .listStyle(.bordered)
            }
        }
    }

    // MARK: - 하단 요약 바

    private var footerStatusBar: some View {
        HStack(spacing: 12) {
            Text("전체 \(manager.items.count)개 · 완료 \(manager.completedCount)개")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            if manager.pinnedCount > 0 {
                Label("\(manager.pinnedCount)", systemImage: "star.fill")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.orange)
            }

            if manager.missingCount > 0 {
                Label("파일 없음 \(manager.missingCount)", systemImage: "exclamationmark.triangle")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.orange)
            }

            Spacer()

            Label("저장 용량 \(manager.formattedTotalDiskUsage)", systemImage: "internaldrive")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.top, 2)
    }

    // MARK: - 개별 행

    @ViewBuilder
    private func downloadRow(_ item: YouTubeDownloadItem) -> some View {
        let exists = manager.fileExists(for: item)
        let isMissingCompleted = item.status == .completed && !exists

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    manager.togglePin(id: item.id)
                } label: {
                    Image(systemName: item.isPinned ? "star.fill" : "star")
                        .foregroundStyle(item.isPinned ? .orange : .secondary.opacity(0.45))
                }
                .buttonStyle(.plain)
                .help(item.isPinned ? "즐겨찾기 해제" : "즐겨찾기 고정")

                statusIcon(item.status, missing: isMissingCompleted)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(item.title)

                        if isMissingCompleted {
                            Text("파일 없음")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(.orange)
                        } else if !item.subtitleFilePaths.isEmpty {
                            Text("자막 \(item.subtitleFilePaths.count)")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    HStack(spacing: 6) {
                        if let site = StreamingMediaURL.site(item.sourceURL) {
                            Text(site).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 128, alignment: .leading)
                        }
                        Text(item.quality.shortTitle)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))

                        Text(item.status.label)
                            .font(.caption2)
                            .foregroundStyle(statusColor(item.status))

                        let displaySize = item.formattedFileSize
                        if !displaySize.isEmpty {
                            Text("· \(displaySize)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        if item.status.isActive {
                            if !item.speedText.isEmpty {
                                Text("· \(item.speedText)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if !item.etaText.isEmpty {
                                Text("· 남은 시간 \(item.etaText)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            let date = item.completedAt ?? item.createdAt
                            Text("· \(date.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !item.note.isEmpty {
                        Text(item.note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 8)

                rowActions(item, fileExists: exists)
            }

            if item.status.isActive {
                HStack(spacing: 8) {
                    if item.status == .fetchingInfo {
                        ProgressView()
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView(value: item.progress)
                            .progressViewStyle(.linear)
                        Text("\(Int((item.progress * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            }

            if let err = item.errorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(item.status == .completed ? .orange : .red)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func rowActions(_ item: YouTubeDownloadItem, fileExists: Bool) -> some View {
        HStack(spacing: 4) {
            switch item.status {
            case .queued, .fetchingInfo, .downloading, .merging:
                Button("취소", systemImage: "xmark.circle") {
                    manager.cancel(id: item.id)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("다운로드 취소")

            case .completed:
                if fileExists, let fileURL = item.outputFileURL {
                    Button("열기", systemImage: "play.fill") {
                        openInPlayer(fileURL, editMode: false)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help("VAutoLang 플레이어에서 바로 재생")

                    Button("편집", systemImage: "scissors") {
                        openInPlayer(fileURL, editMode: true)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help("VAutoLang 편집 모드에 바로 불러오기")

                    Button("Finder", systemImage: "folder") {
                        manager.revealInFinder(id: item.id)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Finder에서 파일 위치 열기")
                } else {
                    Button("다시 받기", systemImage: "arrow.clockwise") {
                        manager.retry(id: item.id)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .disabled(StreamingMediaURL.normalize(item.sourceURL) == nil)
                    .help("원본 영상 주소로 다시 다운로드")
                }

                Menu {
                    rowContextMenu(item)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("더 보기 및 파일 관리")
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("더 보기 및 파일 관리")

            case .failed, .cancelled:
                Button("재시도", systemImage: "arrow.clockwise") {
                    manager.retry(id: item.id)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)

                Button("삭제", systemImage: "trash") {
                    manager.remove(id: item.id)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("목록에서 기록 삭제")
            }
        }
    }

    @ViewBuilder
    private func rowContextMenu(_ item: YouTubeDownloadItem) -> some View {
        let exists = manager.fileExists(for: item)

        if exists, let fileURL = item.outputFileURL {
            Button("플레이어에서 열기", systemImage: "play.fill") {
                openInPlayer(fileURL, editMode: false)
            }
            Button("편집 모드에서 열기", systemImage: "scissors") {
                openInPlayer(fileURL, editMode: true)
            }
            Button("Finder에서 보기", systemImage: "folder") {
                manager.revealInFinder(id: item.id)
            }
            Divider()
        }

        Button(item.isPinned ? "즐겨찾기 해제" : "즐겨찾기 고정", systemImage: item.isPinned ? "star.slash" : "star") {
            manager.togglePin(id: item.id)
        }

        Button("이름·메모 편집…", systemImage: "pencil") {
            editingItem = item
        }

        Divider()

        Button("영상 URL 복사", systemImage: "link") {
            manager.copySourceURL(id: item.id)
        }

        if item.outputFilePath != nil {
            Button("파일 경로 복사", systemImage: "doc.on.doc") {
                manager.copyFilePath(id: item.id)
            }
        }

        if !item.status.isActive, StreamingMediaURL.normalize(item.sourceURL) != nil {
            Button("다시 다운로드", systemImage: "arrow.clockwise") {
                manager.retry(id: item.id)
            }
        }

        Divider()

        Button("목록에서 기록만 제거", systemImage: "minus.circle") {
            manager.remove(id: item.id)
        }

        if exists {
            Button("파일을 휴지통으로 이동…", systemImage: "trash", role: .destructive) {
                pendingTrashItem = item
            }
        }
    }

    private func openInPlayer(_ url: URL, editMode: Bool) {
        NotificationCenter.default.post(
            name: .vautolangOpenDownloadedVideo,
            object: nil,
            userInfo: ["url": url, "edit": editMode]
        )
        NSApp.activate(ignoringOtherApps: true)
    }

    private func statusIcon(_ status: YouTubeDownloadStatus, missing: Bool) -> some View {
        if missing {
            return Image(systemName: "questionmark.folder.fill").foregroundStyle(.orange)
        }
        let (symbol, color): (String, Color) = switch status {
        case .queued: ("clock", .secondary)
        case .fetchingInfo, .downloading: ("arrow.down.circle.fill", .accentColor)
        case .merging: ("film.stack", .orange)
        case .completed: ("checkmark.circle.fill", .green)
        case .failed: ("exclamationmark.triangle.fill", .red)
        case .cancelled: ("slash.circle", .secondary)
        }
        return Image(systemName: symbol).foregroundStyle(color)
    }

    private func statusColor(_ status: YouTubeDownloadStatus) -> Color {
        switch status {
        case .completed: .green
        case .failed: .red
        case .merging: .orange
        case .downloading, .fetchingInfo: .accentColor
        case .queued, .cancelled: .secondary
        }
    }
}

// MARK: - 제목 · 메모 · 파일명 편집 시트

private struct YouTubeItemEditSheet: View {
    let item: YouTubeDownloadItem
    let fileExists: Bool
    let onSave: (String, String, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var note: String
    @State private var renameDiskFile: Bool

    init(
        item: YouTubeDownloadItem,
        fileExists: Bool,
        onSave: @escaping (String, String, Bool) -> Void
    ) {
        self.item = item
        self.fileExists = fileExists
        self.onSave = onSave
        _title = State(initialValue: item.title)
        _note = State(initialValue: item.note)
        _renameDiskFile = State(initialValue: fileExists)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("다운로드 항목 편집")
                .font(.headline)

            Form {
                TextField("표시 제목", text: $title)
                TextField("메모 (검색 가능)", text: $note, axis: .vertical)
                    .lineLimit(2...4)

                if fileExists {
                    Toggle("디스크의 실제 파일 이름도 함께 변경", isOn: $renameDiskFile)
                }

                if let path = item.outputFilePath {
                    LabeledContent("파일 위치") {
                        Text(path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("취소", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("저장") {
                    onSave(title, note, renameDiskFile && fileExists)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480)
    }
}

/// Settings can show the saved path without loading the entire download history.
struct DownloadFolderControls: View {
    @AppStorage(YouTubeDownloadManager.outputDirKey) private var savedPath = ""
    @State private var folderError: String?

    var body: some View {
        let defaultURL = YouTubeDownloadManager.defaultOutputDirectory
        let path = savedPath.isEmpty ? defaultURL.path : savedPath
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Label("저장 폴더", systemImage: "folder").fixedSize()
                Text(path)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(path)
                Spacer(minLength: 0)
                Button("폴더 변경…") {
                    do { try YouTubeDownloadManager.shared.chooseOutputDirectory() }
                    catch { folderError = error.localizedDescription }
                }
                Button("기본값 복원") {
                    do { try YouTubeDownloadManager.shared.setOutputDirectory(defaultURL) }
                    catch { folderError = error.localizedDescription }
                }
                .disabled(path == defaultURL.path)
                .help(defaultURL.path)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Text("새 다운로드와 다시 다운로드에 적용됩니다. 기존 파일과 진행 중인 작업은 그대로 유지됩니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .alert("저장 폴더를 변경할 수 없습니다", isPresented: Binding(
            get: { folderError != nil }, set: { if !$0 { folderError = nil } }
        )) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(folderError ?? "")
        }
    }
}
