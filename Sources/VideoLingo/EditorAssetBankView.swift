import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VideoLingoCore

// MARK: - 편집용 영상뱅크 · BGM 뱅크 영구 소재 라이브러리 사이드바 뷰

struct EditorAssetBankSidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var bank = EditorAssetBankManager.shared
    @State private var selectedKind: EditorBankKind = .video
    @State private var videoCategory: VideoBankCategory = .all
    @State private var bgmCategory: BGMBankCategory = .all
    @State private var favoritesOnly = false
    @State private var searchText = ""
    @State private var isDropTargeted = false

    private var editor: VideoEditorModel { model.editor }

    private var filteredItems: [EditorBankItem] {
        let catRaw = selectedKind == .video ? videoCategory.rawValue : bgmCategory.rawValue
        return EditorAssetBankEngine.filter(
            items: bank.items,
            kind: selectedKind,
            categoryRaw: catRaw,
            favoritesOnly: favoritesOnly,
            searchQuery: searchText
        )
    }

    var body: some View {
        let videoCount = bank.items.filter { $0.kind == .video }.count
        let bgmCount = bank.items.filter { $0.kind == .bgm }.count

        VStack(spacing: 0) {
            // 상단 영상뱅크 / BGM 뱅크 전환 + 액션 바
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 2) {
                    ForEach(EditorBankKind.allCases) { kind in
                        let isSelected = selectedKind == kind
                        let count = kind == .video ? videoCount : bgmCount
                        Button {
                            withAnimation(.snappy(duration: 0.16)) {
                                selectedKind = kind
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: kind.symbol)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                Text("\(kind.title) (\(count))")
                                    .font(.caption.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? Color.accentColor : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                HStack(spacing: 6) {
                    Button(selectedKind == .video ? "영상 추가…" : "BGM 추가…", systemImage: "plus.circle.fill") {
                        bank.importWithPanel(kind: selectedKind)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help(selectedKind == .video ? "영상뱅크에 영구 보관할 영상·이미지·폴더 추가" : "BGM 뱅크에 보관할 음악·효과음·폴더 추가")

                    if selectedKind == .bgm {
                        Button {
                            bank.generateStarterBGMPack()
                        } label: {
                            if bank.isGeneratingStarterBGM {
                                ProgressView().controlSize(.mini)
                            } else {
                                Label("기본 BGM", systemImage: "wand.and.stars")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(bank.isGeneratingStarterBGM)
                        .help("무저작권 루프형 기본 BGM 4곡을 로컬에 즉시 생성")
                    }

                    Spacer(minLength: 0)

                    Button {
                        favoritesOnly.toggle()
                    } label: {
                        Image(systemName: favoritesOnly ? "star.fill" : "star")
                            .foregroundStyle(favoritesOnly ? .yellow : .secondary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("즐겨찾기 소재만 보기")
                }

                TextField(selectedKind == .video ? "영상뱅크 검색" : "BGM 뱅크 검색", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                // 카테고리 필터 칩
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if selectedKind == .video {
                            ForEach(VideoBankCategory.allCases) { cat in
                                categoryChip(title: cat.title, isSelected: videoCategory == cat) {
                                    videoCategory = cat
                                }
                            }
                        } else {
                            ForEach(BGMBankCategory.allCases) { cat in
                                categoryChip(title: cat.title, isSelected: bgmCategory == cat) {
                                    bgmCategory = cat
                                }
                            }
                        }
                    }
                }

                if !bank.statusMessage.isEmpty {
                    Text(bank.statusMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(10)

            Divider()

            // 소재 리스트
            let list = filteredItems
            if list.isEmpty {
                ContentUnavailableView {
                    Label(
                        selectedKind == .video ? "영상뱅크가 비어 있습니다" : "BGM 뱅크가 비어 있습니다",
                        systemImage: selectedKind.symbol
                    )
                } description: {
                    Text(
                        selectedKind == .video
                            ? "자주 쓰는 인트로·아웃트로·B-Roll·로고 파일을 끌어다 놓으면 모든 프로젝트에서 바로 재사용할 수 있습니다."
                            : "MP3·M4A·WAV 음악이나 효과음을 끌어다 놓거나 '기본 BGM' 버튼으로 무저작권 기본 4곡을 바로 생성해 보세요."
                    )
                } actions: {
                    if selectedKind == .bgm {
                        Button("기본 무저작권 BGM 4곡 생성") {
                            bank.generateStarterBGMPack()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("영상·폴더 추가…") {
                            bank.importWithPanel(kind: .video)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(list) { item in
                            if selectedKind == .video {
                                VideoBankItemCard(
                                    item: item,
                                    thumbnail: bank.thumbnails[item.id],
                                    isMissing: bank.missingItemIDs.contains(item.id),
                                    onPrependIntro: { editor.applyVideoBankItem(item, mode: .prependIntro) },
                                    onAppendV1: { editor.applyVideoBankItem(item, mode: .appendV1) },
                                    onInsertPlayhead: { editor.applyVideoBankItem(item, mode: .insertAtPlayhead) },
                                    onOverlayV2: { layout in editor.applyVideoBankItem(item, mode: .overlayV2(layout)) },
                                    onCopyToBin: { editor.applyVideoBankItem(item, mode: .copyToMediaBin) },
                                    onToggleFavorite: { bank.toggleFavorite(id: item.id) },
                                    onChangeCategory: { cat in bank.updateCategory(id: item.id, categoryRaw: cat.rawValue) },
                                    onDelete: { bank.removeItem(id: item.id) }
                                )
                                .draggable(item.sourceURL)
                            } else {
                                BGMBankItemRow(
                                    item: item,
                                    isMissing: bank.missingItemIDs.contains(item.id),
                                    isPreviewing: bank.previewingItemID == item.id,
                                    isActiveOnTimeline: editor.project.bgmTrack?.sourcePath == item.sourcePath,
                                    onTogglePreview: { bank.togglePreview(for: item) },
                                    onApplyBGM: { editor.applyBGMBankItem(item) },
                                    onToggleFavorite: { bank.toggleFavorite(id: item.id) },
                                    onChangeCategory: { cat in bank.updateCategory(id: item.id, categoryRaw: cat.rawValue) },
                                    onDelete: { bank.removeItem(id: item.id) }
                                )
                                .draggable(item.sourceURL)
                            }
                        }
                    }
                    .padding(8)
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                .padding(4)
                .opacity(isDropTargeted ? 1 : 0)
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .onDisappear {
            bank.stopPreview()
        }
    }

    private func categoryChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.14))
                )
                .foregroundStyle(isSelected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        var matched = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            matched = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let u = item as? URL {
                    url = u
                } else {
                    url = nil
                }
                if let url {
                    Task { @MainActor in
                        bank.importURLs([url], preferredKind: nil)
                    }
                }
            }
        }
        return matched
    }
}

private struct VideoBankItemCard: View {
    let item: EditorBankItem
    let thumbnail: NSImage?
    let isMissing: Bool
    let onPrependIntro: () -> Void
    let onAppendV1: () -> Void
    let onInsertPlayhead: () -> Void
    let onOverlayV2: (VideoOverlayLayout) -> Void
    let onCopyToBin: () -> Void
    let onToggleFavorite: () -> Void
    let onChangeCategory: (VideoBankCategory) -> Void
    let onDelete: () -> Void

    var body: some View {
        let missing = isMissing
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Color.black.opacity(0.45)
                            .overlay(Image(systemName: item.isImage ? "photo" : "film").foregroundStyle(.secondary))
                    }
                    if !item.resolutionBadge.isEmpty {
                        Text(item.resolutionBadge)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(.white)
                            .padding(2)
                    }
                }
                .frame(width: 64, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 5))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(item.displayName)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 2)
                        Button(action: onToggleFavorite) {
                            Image(systemName: item.isFavorite ? "star.fill" : "star")
                                .font(.caption2)
                                .foregroundStyle(item.isFavorite ? .yellow : .secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 4) {
                        Text(item.isImage ? "이미지" : VideoEditorModel.formatTimestamp(item.duration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(item.categoryTitle)
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                        if item.useCount > 0 {
                            Text("\(item.useCount)회")
                                .font(.system(size: 9).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        if missing {
                            Text("파일 없음")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.red)
                        }
                    }
                }
            }

            HStack(spacing: 4) {
                if !item.isImage {
                    Button("인트로", action: onPrependIntro)
                        .help("타임라인 맨 앞에 인트로로 붙이기")
                    Button("+ V1", action: onAppendV1)
                        .help("타임라인 끝에 추가 (아웃트로·클립)")
                }
                Menu("+ V2") {
                    Button("B-Roll 전체 덮기") { onOverlayV2(.fullCutaway) }
                    Button("PiP 우상단") { onOverlayV2(.pipTopRight) }
                    Button("PiP 우하단") { onOverlayV2(.pipBottomRight) }
                    Button("PiP 좌상단") { onOverlayV2(.pipTopLeft) }
                    Button("PiP 좌하단") { onOverlayV2(.pipBottomLeft) }
                    Divider()
                    Button("좌우 2분할") { onOverlayV2(.splitLeftRight) }
                    Button("상하 2분할") { onOverlayV2(.splitTopBottom) }
                }
                .help("현재 재생 위치에 V2 오버레이로 얹기")
                Spacer(minLength: 0)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(missing)
        }
        .padding(7)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.secondary.opacity(0.18)))
        .contextMenu {
            if !item.isImage {
                Button("타임라인 맨 앞(인트로)에 추가", systemImage: "arrow.left.to.line", action: onPrependIntro)
                Button("타임라인 현재 위치에 삽입", systemImage: "arrow.down.to.line", action: onInsertPlayhead)
                Button("타임라인 끝(아웃트로)에 추가", systemImage: "arrow.right.to.line", action: onAppendV1)
            }
            Button("V2 B-Roll로 얹기", systemImage: "rectangle.inset.filled") { onOverlayV2(.fullCutaway) }
            Button("현재 프로젝트 미디어 빈으로 복사", systemImage: "tray.and.arrow.down", action: onCopyToBin)
            Divider()
            Menu("카테고리 변경") {
                ForEach(VideoBankCategory.allCases.filter { $0 != .all }) { cat in
                    Button(cat.title) { onChangeCategory(cat) }
                }
            }
            Button(item.isFavorite ? "즐겨찾기 해제" : "즐겨찾기 추가", systemImage: "star", action: onToggleFavorite)
            Button("Finder에서 보기", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.sourceURL])
            }
            Divider()
            Button("영상뱅크에서 삭제", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }
}

private struct BGMBankItemRow: View {
    let item: EditorBankItem
    let isMissing: Bool
    let isPreviewing: Bool
    let isActiveOnTimeline: Bool
    let onTogglePreview: () -> Void
    let onApplyBGM: () -> Void
    let onToggleFavorite: () -> Void
    let onChangeCategory: (BGMBankCategory) -> Void
    let onDelete: () -> Void

    var body: some View {
        let missing = isMissing
        HStack(spacing: 8) {
            Button(action: onTogglePreview) {
                Image(systemName: isPreviewing ? "stop.circle.fill" : "play.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(isPreviewing ? .purple : Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(missing)
            .help(isPreviewing ? "미리듣기 정지" : "BGM 미리듣기")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(item.displayName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if isActiveOnTimeline {
                        Text("적용 중")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.purple.opacity(0.22), in: Capsule())
                            .foregroundStyle(.purple)
                    }
                }

                HStack(spacing: 5) {
                    Text(VideoEditorModel.formatTimestamp(item.duration))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(item.categoryTitle)
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.purple.opacity(0.14), in: Capsule())
                        .foregroundStyle(.purple)
                    if missing {
                        Text("파일 없음")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.red)
                    }
                }
            }

            Spacer(minLength: 2)

            Button(action: onToggleFavorite) {
                Image(systemName: item.isFavorite ? "star.fill" : "star")
                    .font(.caption2)
                    .foregroundStyle(item.isFavorite ? .yellow : .secondary)
            }
            .buttonStyle(.plain)

            Button("적용", action: onApplyBGM)
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .controlSize(.mini)
                .disabled(missing)
                .help("현재 타임라인의 BGM 트랙으로 즉시 적용 (자동 반복·페이드·자막 덕킹 포함)")
        }
        .padding(7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isActiveOnTimeline ? Color.purple.opacity(0.10) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isActiveOnTimeline ? Color.purple.opacity(0.55) : Color.secondary.opacity(0.18))
        )
        .contextMenu {
            Button(isPreviewing ? "미리듣기 정지" : "미리듣기", systemImage: isPreviewing ? "stop.fill" : "play.fill", action: onTogglePreview)
            Button("타임라인 BGM으로 적용", systemImage: "music.note", action: onApplyBGM)
            Divider()
            Menu("카테고리 변경") {
                ForEach(BGMBankCategory.allCases.filter { $0 != .all }) { cat in
                    Button(cat.title) { onChangeCategory(cat) }
                }
            }
            Button(item.isFavorite ? "즐겨찾기 해제" : "즐겨찾기 추가", systemImage: "star", action: onToggleFavorite)
            Button("Finder에서 보기", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.sourceURL])
            }
            Divider()
            Button("BGM 뱅크에서 삭제", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }
}

// MARK: - 오른쪽 효과·BGM 인스펙터용 빠른 BGM 뱅크 팝오버

struct BGMBankQuickPickerPopover: View {
    let editor: VideoEditorModel
    @State private var bank = EditorAssetBankManager.shared
    @State private var category: BGMBankCategory = .all
    @State private var searchText = ""

    var body: some View {
        let filtered = EditorAssetBankEngine.filter(
            items: bank.items,
            kind: .bgm,
            categoryRaw: category.rawValue,
            searchQuery: searchText
        )

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("BGM 뱅크", systemImage: "music.note.list")
                    .font(.headline)
                Spacer()
                Button("추가…", systemImage: "plus") {
                    bank.importWithPanel(kind: .bgm)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("기본 4곡") {
                    bank.generateStarterBGMPack()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(bank.isGeneratingStarterBGM)
            }

            TextField("BGM 검색", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            if filtered.isEmpty {
                ContentUnavailableView {
                    Label("저장된 BGM이 없습니다", systemImage: "music.note")
                } description: {
                    Text("로컬 음악 파일을 추가하거나 '기본 4곡'을 눌러 무저작권 루프 BGM을 바로 만들어 보세요.")
                } actions: {
                    Button("기본 무저작권 BGM 4곡 생성") {
                        bank.generateStarterBGMPack()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(height: 180)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filtered) { item in
                            BGMBankItemRow(
                                item: item,
                                isMissing: bank.missingItemIDs.contains(item.id),
                                isPreviewing: bank.previewingItemID == item.id,
                                isActiveOnTimeline: editor.project.bgmTrack?.sourcePath == item.sourcePath,
                                onTogglePreview: { bank.togglePreview(for: item) },
                                onApplyBGM: { editor.applyBGMBankItem(item) },
                                onToggleFavorite: { bank.toggleFavorite(id: item.id) },
                                onChangeCategory: { cat in bank.updateCategory(id: item.id, categoryRaw: cat.rawValue) },
                                onDelete: { bank.removeItem(id: item.id) }
                            )
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onDisappear {
            bank.stopPreview()
        }
    }
}
