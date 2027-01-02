import AppKit
import AVFoundation
import SwiftUI
import Translation
import UniformTypeIdentifiers
import VideoLingoCore

enum EditorFileDropHelper {
    static func handle(_ providers: [NSItemProvider], onURL: @escaping @MainActor (URL) -> Void) -> Bool {
        var matched = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            matched = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url = (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? (item as? URL)
                if let url { Task { @MainActor in onURL(url) } }
            }
        }
        return matched
    }
}

extension Color {
    init(subtitleHex hex: String) {
        let rgb = SubtitleRenderStyle.parseHexRGB(hex)
        self.init(.sRGB, red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255)
    }
}

// MARK: - 편집 모드 왼쪽 사이드바

struct EditorSidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var sidebarTab: SidebarTab = .subtitles
    @State private var cueSearchText = ""
    @State private var isSubtitleDropTargeted = false
    @State private var isClipListDropTargeted = false
    @State private var showClipIntroSheet = false
    @State private var showClipSTTSheet = false
    @State private var showScreenCaptionSheet = false
    @SettingStorage(EditorPerspective.storageKey) private var perspectiveRaw = EditorPerspective.defaultValue.rawValue

    private var perspective: EditorPerspective { EditorPerspective(storedValue: perspectiveRaw) }
    private var visibleSidebarTabs: [SidebarTab] { SidebarTab.allCases.filter { perspective.shows($0.minimumPerspective) } }

    private enum SidebarTab: String, CaseIterable, Identifiable {
        case files = "파일"
        case subtitles = "자막"
        case clips = "클립"
        case mediaBin = "빈"
        case assetBank = "뱅크"
        case people = "인물"
        case aiEdit = "AI"
        var id: Self { self }

        var symbol: String {
            switch self {
            case .files: "folder"
            case .subtitles: "captions.bubble"
            case .clips: "film"
            case .mediaBin: "tray.full"
            case .assetBank: "archivebox"
            case .people: "person.2.crop.square.stack"
            case .aiEdit: "sparkles"
            }
        }

        /// 이 탭이 보이기 시작하는 퍼스펙티브.
        var minimumPerspective: EditorPerspective {
            switch self {
            case .files, .subtitles, .clips, .aiEdit: .simple
            case .mediaBin, .assetBank: .standard
            case .people: .pro
            }
        }
    }

    private var editor: VideoEditorModel { model.editor }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                PlayerModePicker(selection: $model.playerMode)

                HStack(spacing: 2) {
                    ForEach(visibleSidebarTabs) { tab in
                        let isSelected = sidebarTab == tab
                        Button {
                            withAnimation(.snappy(duration: 0.16)) {
                                sidebarTab = tab
                            }
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: tab.symbol)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                Text(tab.rawValue)
                                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .padding(.horizontal, 2)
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
                .padding(3)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .padding(12)

            Divider()

            switch sidebarTab {
            case .files:
                PlayerMediaLibraryView(editor: editor)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .subtitles:
                subtitlesSidebarContent
            case .clips:
                clipsSidebarContent
            case .mediaBin:
                MediaBinSidebarView()
            case .assetBank:
                EditorAssetBankSidebarView()
            case .people:
                PersonStorySidebarView()
            case .aiEdit:
                AIEditAssistantSidebarView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            model.syncEditor()
            requestAutoProxy()
        }
        .onChange(of: editor.screenEntries) { requestAutoProxy() }
        .onChange(of: perspectiveRaw) {
            if !visibleSidebarTabs.contains(sidebarTab) { sidebarTab = .subtitles }
        }
        .onChange(of:editor.project.mediaBin){editor.deskMedia.requestProxy(editor)}
        .onChange(of:editor.proxyProgressByAssetID.count){editor.deskMedia.requestProxy(editor)}
        .onChange(of:editor.project.clips.map(\.sourcePath)){if editor.deskMedia.autoProxy {editor.ensurePrimaryClipInMediaBin()}}
        .sheet(isPresented: $showClipIntroSheet) {
            ClipIntroSubtitleSheetView().backgroundWhenStarted(editor.isGeneratingClipIntroSubtitles)
                .environment(model)
        }
        .sheet(isPresented: $showScreenCaptionSheet) {
            ScreenCaptionSheet().backgroundWhenStarted(editor.screenCaptions.running)
                .environment(model)
        }
        .sheet(isPresented: $showClipSTTSheet) {
            EditorClipSTTSheetView().backgroundWhenStarted(editor.isGeneratingClipSTT)
                .environment(model)
        }
    }

    private func requestAutoProxy() {
        if editor.deskMedia.autoProxy {editor.ensurePrimaryClipInMediaBin();editor.deskMedia.requestProxy(editor)}
    }

    private var subtitlesSidebarContent: some View {
        let tracks = editor.project.subtitleTracks
        let activeTrack = editor.selectedTrack
        let overlappingIDs = activeTrack.map { editor.overlappingCueIDs(for: $0) } ?? []
        let filteredCues: [EditableSubtitleCue] = {
            guard let track = activeTrack else { return [] }
            guard !cueSearchText.isEmpty else { return track.cues }
            return track.cues.filter { $0.text.localizedCaseInsensitiveContains(cueSearchText) }
        }()

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Picker("트랙", selection: Binding(
                        get: { editor.selectedTrack?.id ?? UUID() },
                        set: { newID in
                            editor.selectedTrackID = newID
                            editor.selectedCueID = nil
                        }
                    )) {
                        ForEach(tracks) { track in
                            Text("\(track.name) (\(track.cues.count))").tag(track.id)
                        }
                    }
                    .labelsHidden()

                    Button("트랙 추가", systemImage: "plus") {
                        editor.addSubtitleTrack()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("새 자막 트랙 추가")
                }

                HStack(spacing: 6) {
                    Button("자막 추가", systemImage: "plus.bubble") {
                        editor.addCueAtPlayhead()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("현재 재생 위치에 새 자막 추가")

                    Menu("자막 파일", systemImage: "square.and.arrow.down") {
                        Button(".videolingo 번역을 편집 대사로 사용", systemImage: "captions.bubble") {
                            editor.importSubtitlesForClips(editor.project.clips, translationOnly: true)
                        }.disabled(editor.project.clips.isEmpty)
                        Button("번역 모드 AI 자막 불러오기", systemImage: "sparkles") {
                            editor.importSubtitlesFromAppModel(model)
                        }
                        Button("SRT / VTT / .videolingo 불러오기…", systemImage: "doc.text") {
                            editor.importSubtitleFileWithPanel()
                        }
                        Divider()
                        Button("선택 트랙 SRT로 저장…", systemImage: "square.and.arrow.up") {
                            editor.exportSelectedTrackSRT()
                        }.disabled(editor.selectedTrack?.cues.isEmpty != false)
                    }
                    .controlSize(.small)
                }

                Button {
                    showClipIntroSheet = true
                } label: {
                    HStack(spacing: 5) {
                        if editor.isGeneratingClipIntroSubtitles {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "sparkles.rectangle.stack")
                        }
                        Text(editor.isGeneratingClipIntroSubtitles ? "AI 소개 자막 생성 중…" : "AI 클립 소개 자막 (테마별)…")
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(editor.project.clips.isEmpty)
                .help("각 클립 화면을 Apple Vision으로 분석하고 선택한 테마에 맞는 클립 소개 자막을 AI로 자동 생성")

                Button {
                    showClipSTTSheet = true
                } label: {
                    HStack(spacing: 5) {
                        if editor.isGeneratingClipSTT {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "waveform.badge.mic")
                        }
                        Text(editor.isGeneratingClipSTT ? "클립 STT 생성 중 (\(Int((editor.clipSTTProgress * 100).rounded()))%)…" : "클립 새 STT · 번역 자막 생성…")
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(editor.project.clips.isEmpty)
                .help("편집 타임라인 클립(전체 또는 선택 클립)의 음성을 새로 인식해 STT 원문 및 번역 자막 생성")

                Button {
                    showScreenCaptionSheet = true
                } label: {
                    HStack(spacing: 5) {
                        if editor.screenCaptions.running {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "text.viewfinder")
                        }
                        Text(editor.screenCaptions.running ? "화면 글자 번역 중 (\(Int((editor.screenCaptions.progress * 100).rounded()))%)…" : "화면 글자 번역 자막…")
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(editor.project.clips.isEmpty)
                .help("영상 화면에 보이는 간판·안내문·글자를 읽어 번역하고, 보이는 동안 자막으로 띄웁니다")

                EditorSpeakerMatchButton(editor: editor, fills: true, alignment: .leading)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                // 일괄 싱크 보정 + 겹침 경고
                if activeTrack != nil {
                    HStack(spacing: 4) {
                        Text("싱크")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("-0.5s") { editor.shiftSelectedTrack(by: -0.5) }
                        Button("-0.1s") { editor.shiftSelectedTrack(by: -0.1) }
                        Button("+0.1s") { editor.shiftSelectedTrack(by: 0.1) }
                        Button("+0.5s") { editor.shiftSelectedTrack(by: 0.5) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("선택한 자막 트랙의 모든 자막 시간을 일괄 이동")

                    if !overlappingIDs.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.caption)
                            Text("겹침 \(overlappingIDs.count)개")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("겹침 정리") {
                                editor.resolveOverlapsInSelectedTrack()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }

                TextField("자막 검색", text: $cueSearchText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            }
            .padding(12)

            Divider()

            if filteredCues.isEmpty {
                ContentUnavailableView {
                    Label(cueSearchText.isEmpty ? "자막이 없습니다" : "검색 결과 없음", systemImage: "captions.bubble")
                } description: {
                    Text(cueSearchText.isEmpty ? "위 '자막 추가' 버튼으로 직접 입력하거나 AI/SRT 자막을 불러오세요." : "다른 검색어를 입력해 보세요.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredCues, selection: Binding(
                    get: { editor.selectedCueID },
                    set: { newID in
                        editor.selectedCueID = newID
                        if let cue = filteredCues.first(where: { $0.id == newID }) {
                            editor.seek(to: cue.startTime)
                        }
                    }
                )) { cue in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            if overlappingIDs.contains(cue.id) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .help("다른 자막과 표시 시간이 겹칩니다")
                            }
                            Text("\(VideoEditorModel.formatTimestamp(cue.startTime)) – \(VideoEditorModel.formatTimestamp(cue.endTime))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.1fs", cue.duration))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            if let trackID = activeTrack?.id {
                                Button {
                                    editor.cutVideoForCue(trackID: trackID, cueID: cue.id)
                                } label: {
                                    Image(systemName: "scissors")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .accessibilityLabel("텍스트 기반 컷 편집")
                                .buttonStyle(.borderless)
                                .help("텍스트 기반 컷 편집: 이 대사 구간의 영상까지 함께 잘라내기 (⌘Z로 복구)")
                            }
                        }
                        Text(cue.text.isEmpty ? "(빈 자막)" : cue.text)
                            .font(.callout)
                            .lineLimit(2)
                    }
                    .padding(.vertical, 2)
                    .tag(cue.id)
                    .contextMenu {
                        Button("이 위치로 이동", systemImage: "play") {
                            editor.selectedCueID = cue.id
                            editor.seek(to: cue.startTime)
                        }
                        if let trackID = activeTrack?.id {
                            Button("이 대사 구간 영상까지 잘라내기 (텍스트 컷)", systemImage: "scissors") {
                                editor.cutVideoForCue(trackID: trackID, cueID: cue.id)
                            }
                        }
                        Divider()
                        Button("자막 분할", systemImage: "rectangle.split.2x1") {
                            editor.selectedCueID = cue.id
                            editor.splitSelectedCue()
                        }
                        Button("다음 자막과 병합", systemImage: "arrow.triangle.merge") {
                            editor.selectedCueID = cue.id
                            editor.mergeSelectedCueWithNext()
                        }
                        Divider()
                        Button("자막만 삭제", systemImage: "trash", role: .destructive) {
                            editor.selectedCueID = cue.id
                            editor.deleteSelectedCue()
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .overlay(EditorDropZoneOverlay(isTargeted: isSubtitleDropTargeted, label: "여기에 놓아 자막(.srt/.vtt/.videolingo) 가져오기", accent: .teal))
        .dropDestination(for: URL.self) { urls, _ in
            editor.importSubtitleFiles(urls)
        } isTargeted: { targeted in
            isSubtitleDropTargeted = targeted
        }
    }

    private var clipsSidebarContent: some View {
        let placements = editor.clipPlacements
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Button("클립 추가…", systemImage: "plus.rectangle.on.rectangle") {
                        editor.addClipsWithPanel()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    if let mediaURL = model.mediaURL {
                        Button("현재 영상으로 새 프로젝트", systemImage: "plus.square.on.square") {
                            model.requestProject(.newFromVideo(mediaURL.standardizedFileURL))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("‘\(mediaURL.lastPathComponent)’로 처음부터 새 프로젝트를 만듭니다. 지금 프로젝트는 그대로 남습니다")
                    }
                }
                HStack(spacing: 5) {
                    Button {
                        editor.generateFullSubtitlesForAllClips(appModel: model)
                    } label: {
                        HStack(spacing: 5) {
                            if editor.isGeneratingClipSTT {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("전체 자막 생성 중 (\(Int((editor.clipSTTProgress * 100).rounded()))%)…")
                                    .lineLimit(1)
                            } else {
                                Image(systemName: "captions.bubble.fill")
                                Text("전체 클립 자막 생성")
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.accentColor)
                    .controlSize(.small)
                    .disabled(placements.isEmpty || editor.isGeneratingClipSTT)
                    .help("타임라인에 생성된 모든 클립 전체의 새 STT 원문 및 번역 자막을 원클릭으로 생성합니다")

                    Button {
                        showClipSTTSheet = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .accessibilityLabel("STT 언어")
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(placements.isEmpty)
                    .help("STT 언어 · 선택 클립 전용 · 번역 세부 옵션 열기")
                }

                if editor.isGeneratingClipSTT {
                    HStack(spacing: 6) {
                        ProgressView(value: editor.clipSTTProgress, total: 1.0)
                            .progressViewStyle(.linear)
                        Button("중지") {
                            editor.cancelClipSTTGeneration()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                    }
                }

                Button {
                    editor.isShowingSceneCutSheet = true
                } label: {
                    HStack(spacing: 5) {
                        if editor.isDetectingSceneCuts {
                            ProgressView().controlSize(.mini)
                            Text("화면 컷 분석 중 (\(Int((editor.sceneCutProgress * 100).rounded()))%)…")
                                .lineLimit(1)
                        } else {
                            Image(systemName: "scissors.badge.ellipsis")
                            Text("화면 분석 자동 컷 인식…")
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(placements.isEmpty)
                .help("영상 화면의 장면 전환을 자동 분석해 컷 지점을 탐지하고 타임라인을 일괄 분할합니다")

                Text("클립 \(placements.count)개 · 전체 \(VideoEditorModel.formatTimestamp(editor.duration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(12)

            Divider()

            if placements.isEmpty {
                ContentUnavailableView {
                    Label("편집할 클립이 없습니다", systemImage: "film.stack")
                } description: {
                    Text("영상을 열거나 '클립 추가…'로 타임라인에 추가하세요.")
                } actions: {
                    Button("영상 클립 추가…") { editor.addClipsWithPanel() }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: Binding(
                    get: { editor.selectedClipIDs },
                    set: { editor.selectClipRows($0) }
                )) {
                    ForEach(placements, id: \.clip.id) { placement in
                        HStack(spacing: 8) {
                            Text("#\(placement.clipIndex + 1)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(placement.clip.displayName)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                HStack(spacing: 6) {
                                    Text("\(VideoEditorModel.formatTimestamp(placement.clip.sourceStart))–\(VideoEditorModel.formatTimestamp(placement.clip.sourceEnd))")
                                    if abs(placement.clip.playbackRate - 1.0) > 0.01 {
                                        Text(String(format: "%.2g×", placement.clip.playbackRate))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    if placement.clip.isMuted {
                                        Image(systemName: "speaker.slash.fill")
                                            .foregroundStyle(.orange)
                                    }
                                }
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(String(format: "%.1fs", placement.clip.effectiveDuration))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        .tag(placement.clip.id)
                        .contextMenu {
                            ClipSelectionActions(editor: editor, id: placement.clip.id)
                            ClipAudioAction(editor: editor, clipID: placement.clip.id, detachedID: placement.clip.detachedAudioID)
                            Divider()
                            Button("위로 이동", systemImage: "arrow.up") {
                                editor.moveClip(id: placement.clip.id, by: -1)
                            }
                            .disabled(placement.clipIndex == 0)
                            Button("아래로 이동", systemImage: "arrow.down") {
                                editor.moveClip(id: placement.clip.id, by: 1)
                            }
                            .disabled(placement.clipIndex >= placements.count - 1)
                            Divider()
                            Button("삭제", systemImage: "trash", role: .destructive) {
                                editor.deleteClip(id: placement.clip.id)
                            }
                            .disabled(placements.count <= 1)
                        }
                    }
                    .onMove { from, to in
                        editor.moveClips(fromOffsets: from, toOffset: to)
                    }
                }
                .listStyle(.inset)
            }
        }
        .overlay(EditorDropZoneOverlay(isTargeted: isClipListDropTargeted, label: "여기에 놓아 V1 클립 추가", accent: .accentColor))
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            editor.addClips(files)
            return true
        } isTargeted: { targeted in
            isClipListDropTargeted = targeted
        }
    }
}

// MARK: - 편집 모드 메인 작업 공간

private struct EditorTranslationSessionBox: @unchecked Sendable {
    let session: TranslationSession
}

struct VideoEditorWorkspaceView: View {
    @Environment(AppModel.self) private var model
    @State private var inspectorTab: InspectorTab = .subtitle
    @State private var appleTranslationConfig: TranslationSession.Configuration?
    @State private var isEmptyDropTargeted = false
    @State private var isPreviewDropTargeted = false
    @SettingStorage(EditorPerspective.storageKey) private var perspectiveRaw = EditorPerspective.defaultValue.rawValue
    /// 처음 들어올 때 여기까지 만들었습니다. 한 번에 다 만들면 앱이 1초쯤 멈추므로 나눠서 채웁니다.
    @State private var built = BuildStep.frame

    private enum BuildStep: Int, CaseIterable {
        case frame, preview, tracks, trackMenus, trackTools, clipTools, inspector, project, menus, clipButtons, toolbar
    }

    private func has(_ step: BuildStep) -> Bool { built.rawValue >= step.rawValue }

    private var perspective: EditorPerspective { EditorPerspective(storedValue: perspectiveRaw) }

    /// 퍼스펙티브에 맞는 프리뷰 배치. 지금 쓰고 있는 배치는 숨기지 않습니다.
    private var visibleLayoutModes: [EditorPreviewLayoutMode] {
        EditorPreviewLayoutMode.allCases.filter { mode in
            mode == editor.previewLayoutMode || {
                switch mode {
                case .single: true
                case .multiView: perspective.shows(.standard)
                case .multicam: perspective.shows(.pro)
                }
            }()
        }
    }

    /// 퍼스펙티브를 바꿀 때 화면을 그 역할에 맞는 상태로 정리합니다.
    private func applyPerspective(_ next: EditorPerspective) {
        if next == .simple {
            editor.desk = .basic
            editor.timelineOnly = false
            editor.showInspector = true
            if editor.previewLayoutMode != .single { editor.setPreviewLayoutMode(.single) }
        } else if next == .standard {
            if !next.shows(editor.desk.minimumPerspective) { editor.desk = .basic }
            if editor.previewLayoutMode == .multicam { editor.setPreviewLayoutMode(.single) }
        }
        editor.statusMessage = "\(next.title) 퍼스펙티브 · \(next.summary)"
    }

    enum InspectorTab: String, CaseIterable, Identifiable {
        case subtitle = "자막"
        case clip = "클립"
        case effects = "효과·BGM·더빙"
        case style = "스타일"
        case screenText = "화면 글자"
        case export = "내보내기"
        var id: Self { self }

        var symbol: String {
            switch self {
            case .subtitle: return "captions.bubble"
            case .clip: return "film"
            case .effects: return "wand.and.stars"
            case .style: return "textformat"
            case .screenText: return "text.viewfinder"
            case .export: return "square.and.arrow.up"
            }
        }
    }

    private var editor: VideoEditorModel { model.editor }

    var body: some View {
        @Bindable var editor = editor
        VStack(spacing: 0) {
            HStack(spacing:4) {
            if has(.project) {
            EditProjectMenu(model: model).padding(.leading, 12)
            }
            if has(.menus) {
            ViewThatFits(in:.horizontal){
                editorTopToolbar
                editorTopToolbar.labelStyle(.iconOnly)
                ScrollView(.horizontal){editorTopToolbar.labelStyle(.iconOnly)}.scrollIndicators(.hidden).frame(height:42)
            }
            EditorJobsButton(editor: editor).padding(.trailing, 8)
            } else {
                Color.clear.frame(height: 42)
            }
            }
            Divider()

            if editor.project.clips.isEmpty && editor.desk == .chat && editor.showInspector {
                EditChatPane(editor: editor).frame(maxWidth: 560).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if editor.project.clips.isEmpty {
                emptyEditorState
                    .overlay(EditorDropZoneOverlay(isTargeted: isEmptyDropTargeted, label: "여기에 영상 파일을 놓아 편집 시작", accent: .accentColor))
                    .dropDestination(for: URL.self) { urls, _ in
                        editor.addClips(urls.filter(\.isFileURL))
                        return true
                    } isTargeted: { targeted in
                        isEmptyDropTargeted = targeted
                    }
            } else {
                VSplitView {
                    if !editor.timelineOnly {
                    InspectorSplit(visible:editor.showInspector) {
                        Group {
                            if has(.preview) { editorPreviewArea } else { Color.black }
                        }
                            .overlay(EditorDropZoneOverlay(isTargeted: isPreviewDropTargeted, label: "여기에 놓아 V2 오버레이 · 자막 · 오디오 추가", accent: .teal))
                            .dropDestination(for: URL.self) { urls, _ in
                                if editor.importSubtitleFiles(urls) { return true }
                                return editor.acceptFiles(urls, at: editor.currentTime, lane: .overlay)
                            } isTargeted: { targeted in
                                isPreviewDropTargeted = targeted
                            }
                    } panel: {
                        if has(.inspector) { inspectorPanel } else { Color.clear }
                    }
                    .frame(minHeight: 220,idealHeight:440)
                    }

                    Group {
                        if has(.tracks) {
                            EditorTimelineView(editor: editor, showsMenus: has(.trackMenus), showsTools: has(.trackTools),
                                               showsClipTools: has(.clipTools), onSelectCue: {
                                inspectorTab = .subtitle
                            }, onSelectClip: {
                                inspectorTab = .clip
                            }, onSelectBGM: {
                                inspectorTab = .effects
                            })
                        } else {
                            Color.clear
                        }
                    }
                    .frame(minHeight: 190, idealHeight: 275, maxHeight: .infinity)
                }
            }
        }
        .onAppear {
            model.syncEditor()
            // 편집 화면은 트랙 동시 보기로 시작합니다(앱을 켠 뒤 처음 한 번만, 심플 퍼스펙티브는 단일 화면).
            if !editor.didApplyDefaultLayout {
                editor.didApplyDefaultLayout = true
                if perspective.shows(.standard), editor.previewLayoutMode == .single, !editor.showsTrackMonitor {
                    editor.showsTrackMonitor = true
                }
            }
        }
        .task {
            // 한 부분이 화면에 나온 뒤 다음 부분을 만듭니다. 그 사이에 클릭과 재생이 처리됩니다.
            while let next = BuildStep(rawValue: built.rawValue + 1) {
                try? await Task.sleep(for: .milliseconds(10))
                if Task.isCancelled { return }
                built = next
            }
        }
        .onChange(of: perspectiveRaw) {
            withAnimation(.snappy(duration: 0.2)) { applyPerspective(perspective) }
        }
        .onChange(of: model.mediaURL) { _, _ in
            if model.playerMode == .editing {
                model.syncEditor()
            }
        }
        .onChange(of: editor.pendingAppleCueTranslation?.id) { _, _ in
            guard let request = editor.pendingAppleCueTranslation else { return }
            let sourceLang = request.sourceLanguageCode.map { Locale.Language(identifier: VideoLingoLanguageCatalog.appleTranslationCode(for: $0)) }
            let targetLang = Locale.Language(identifier: VideoLingoLanguageCatalog.appleTranslationCode(for: request.targetLanguageCode))
            if let existing = appleTranslationConfig, existing.source == sourceLang, existing.target == targetLang {
                appleTranslationConfig?.invalidate()
            } else {
                appleTranslationConfig = TranslationSession.Configuration(source: sourceLang, target: targetLang)
            }
        }
        .translationTask(appleTranslationConfig) { session in
            let box = EditorTranslationSessionBox(session: session)
            let editor = editor // 번역하는 동안 프로젝트를 바꿔도 결과는 요청한 편집기로만 갑니다.
            guard let request = editor.pendingAppleCueTranslation else { return }
            do {
                let response = try await box.session.translate(request.text)
                guard !Task.isCancelled else { return }
                editor.applyTranslatedCueResult(request: request, translatedText: response.targetText)
            } catch {
                guard !Task.isCancelled else { return }
                editor.failAppleCueTranslation("온디바이스 번역 실패: \(error.localizedDescription)")
            }
        }
        .alert("편집 오류", isPresented: Binding(
            get: { editor.errorMessage != nil },
            set: { if !$0 { editor.errorMessage = nil } }
        )) {
            Button("확인", role: .cancel) { editor.errorMessage = nil }
        } message: {
            Text(editor.errorMessage ?? "")
        }
        .modifier(EditorKeyboardMonitorModifier(editor: editor) { tab in
            inspectorTab = tab
        })
        .sheet(isPresented: Binding(
            get: { editor.isShowingSceneCutSheet },
            set: { editor.isShowingSceneCutSheet = $0 }
        )) {
            SceneCutDetectionSheetView(editor: editor)
                .backgroundWhenStarted(editor.isDetectingSceneCuts)
        }
        .sheet(isPresented: $editor.isShowingMultimodalAgentSheet) {
            MultimodalThemeAgentSheetView(editor: editor)
                .backgroundWhenStarted(editor.isRunningMultimodalAgent)
        }
        .sheet(isPresented: Binding(
            get: { editor.isShowingMergeSheet },
            set: { editor.isShowingMergeSheet = $0 }
        )) {
            MergeVideosSheet(editor: editor)
        }
        .sheet(isPresented: $editor.isShowingEditHistory) {
            EditHistorySheet(editor: editor)
        }
    }

    @ViewBuilder private var inspectorPanel: some View {
        switch editor.desk {
        case .graphics: GraphicDesk(editor: editor)
        case .ai: AIEditAssistantSidebarView()
        case .chat: EditChatPane(editor:editor)
        case .effects: EffectShelf(editor:editor)
        case .audio: DeskMixer(editor:editor)
        default: EditorInspectorPane(editor:editor, appModel:model, selectedTab:$inspectorTab)
        }
    }

    private var editorTopToolbar: some View {
        @Bindable var editor = editor
        return HStack(spacing: 8) {
            EditorPerspectivePicker()
            DeskMenu(editor:editor, tab:$inspectorTab)
            CreationMenu(editor: editor)

            if has(.clipButtons) {
            Divider().frame(height: 18)

            Group {
                Button("클립 추가", systemImage: "plus.rectangle.on.rectangle") {
                    editor.addClipsWithPanel()
                }
                .help("타임라인 끝에 새 영상 클립 추가")

                EditorFolderImportButton(editor: editor, toTimeline: true)

                Button("영상 합치기", systemImage: "rectangle.stack.badge.plus") {
                    editor.openMergeSheet()
                }
                .help("여러 영상을 골라 순서를 정하고 한 편으로 이어 붙이기 (크기·방향이 달라도 한 화면에 맞춤)")
                .editorPerspective(atLeast: .standard)

                Menu("V2 추가", systemImage: "square.on.square") {
                    Button("B-Roll 전체 덮기…", systemImage: "rectangle.inset.filled") {
                        editor.addOverlayClipWithPanel(layout: .fullCutaway)
                        inspectorTab = .clip
                    }
                    Button("PiP (우하단)…", systemImage: "pip.fill") {
                        editor.addOverlayClipWithPanel(layout: .pipBottomRight)
                        inspectorTab = .clip
                    }
                    Button("좌우 2분할…", systemImage: "rectangle.split.2x1") {
                        editor.addOverlayClipWithPanel(layout: .splitLeftRight)
                        inspectorTab = .clip
                    }
                    Button("상하 2분할…", systemImage: "rectangle.split.1x2") {
                        editor.addOverlayClipWithPanel(layout: .splitTopBottom)
                        inspectorTab = .clip
                    }
                }
                .help("현재 위치에 V2 오버레이(B-Roll · PiP · 분할 화면) 추가")
                .editorPerspective(atLeast: .standard)

                Button {
                    editor.generateFullSubtitlesForAllClips(appModel: model)
                } label: {
                    if editor.isGeneratingClipSTT {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("자막 \(Int((editor.clipSTTProgress * 100).rounded()))%")
                                .monospacedDigit()
                        }
                    } else {
                        Label("전체 자막 생성", systemImage: "captions.bubble.fill")
                    }
                }
                .disabled(editor.project.clips.isEmpty || editor.isGeneratingClipSTT)
                .help("타임라인에 생성된 모든 클립 전체에 대해 새 STT · 번역 자막을 원클릭으로 생성합니다")

                if visibleLayoutModes.count > 1 {
                HStack(spacing: 2) {
                    ForEach(visibleLayoutModes) { mode in
                        let selected = editor.previewLayoutMode == mode
                        Button {
                            withAnimation(.snappy(duration: 0.16)) {
                                editor.setPreviewLayoutMode(mode)
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: mode.symbol)
                                    .font(.system(size: 10, weight: selected ? .semibold : .regular))
                                Text(mode.rawValue)
                                    .font(.caption.weight(selected ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(selected ? Color.accentColor : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .help("단일 프리뷰 / 멀티 보기(최대 8영상 동시 보며 편집) / 멀티캠(2~4대 오디오 싱크·라이브 스위칭)")
                }

                Button("단축키 안내", systemImage: "keyboard") {
                    editor.isShowingEditorShortcutsPopover.toggle()
                }
                .labelStyle(.iconOnly)
                .help("편집 모드 키보드 · 마우스 조작 안내 (?)")
                .popover(isPresented: $editor.isShowingEditorShortcutsPopover, arrowEdge: .bottom) {
                    EditorShortcutsCheatSheetView()
                }
                .editorPerspective(atLeast: .standard)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            }

            if has(.toolbar) {
            Divider().frame(height: 18)

            HStack(spacing: 4) {
                Button("실행 취소", systemImage: "arrow.uturn.backward") {
                    editor.undo()
                }
                .labelStyle(.iconOnly)
                .editorShortcut(editor, "z", modifiers: .command)
                .disabled(!editor.canUndo)
                .help("실행 취소 (⌘Z)")

                Button("다시 실행", systemImage: "arrow.uturn.forward") {
                    editor.redo()
                }
                .labelStyle(.iconOnly)
                .editorShortcut(editor, "z", modifiers: [.command, .shift])
                .disabled(!editor.canRedo)
                .help("다시 실행 (⇧⌘Z)")

                Button("편집 기록", systemImage: "clock.arrow.circlepath") {
                    editor.isShowingEditHistory = true
                }
                .labelStyle(.iconOnly)
                .editorShortcut(editor, "z", modifiers: [.command, .option])
                .disabled(editor.projectFile == nil)
                .help("편집 기록 보기 · 이전 시점으로 복원 (⌥⌘Z)")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Toggle("자막 연동", isOn: $editor.rippleSubtitles)
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("켜면 클립을 트림·삭제할 때 뒤쪽 자막 타임코드도 자동으로 함께 당겨집니다")
                .editorPerspective(atLeast: .standard)
            }

            Spacer(minLength: 8)

            if has(.toolbar) {
            if editor.detachingClipID != nil {
                ProgressView().controlSize(.small)
                Button("분리 취소") { editor.cancelAudioSeparation() }.controlSize(.small)
            }
            if !editor.statusMessage.isEmpty && !editor.isExporting {
                Text(editor.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if editor.isExporting {
                HStack(spacing: 8) {
                    ProgressView(value: editor.exportProgress)
                        .frame(width: 90)
                    Text("\(Int((editor.exportProgress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("취소", role: .cancel) {
                        editor.cancelExport()
                    }
                    .controlSize(.small)
                }
            } else {
                let formatConverter = VideoFormatConverterModel.shared
                if formatConverter.isConverting {
                    Button {
                        model.isShowingFormatConverterSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            ProgressView(value: formatConverter.overallProgress)
                                .frame(width: 48)
                            Text("변환 \(Int((formatConverter.overallProgress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("백그라운드 포맷 변환 진행 중 · 클릭해 상세 창 열기")
                } else {
                    Button("포맷 변환…", systemImage: "arrow.triangle.2.circlepath") {
                        model.isShowingFormatConverterSheet = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("영상을 MP4·MOV·MKV·WebM·GIF·오디오로 변환하거나 hev1→hvc1 무손실 리먹스")
                    .editorPerspective(atLeast: .standard)
                }

                Button("내보내기…", systemImage: "square.and.arrow.up") {
                    inspectorTab = .export
                    editor.exportWithSavePanel()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(editor.project.clips.isEmpty && editor.project.exportOptions.mode != .subtitleOnly)
            }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var editorPreviewArea: some View {
        VStack(spacing: 0) {
            switch editor.previewLayoutMode {
            case .multicam:
                MulticamMonitorView(editor: editor)
            case .multiView:
                EditorMultiViewWorkspace(editor: editor) { overlayID in
                    editor.selectedOverlayID = overlayID
                    inspectorTab = .clip
                }
            case .single:
                ZStack {
                    Color.black
                    if editor.showsTrackMonitor {
                        // 격자가 화면을 다 덮으므로 아래 미리보기 레이어는 그리지 않습니다(같은 영상을 두 번 그리던 부담 제거).
                        EditorTrackMonitorGrid(editor: editor)
                    } else {
                    EditorVideoSurface(editor: editor)
                    EditorOverlayPreviewLayer(editor: editor) { overlayID in
                        editor.selectedOverlayID = overlayID
                        inspectorTab = .clip
                    }
                    EditorTransitionPreviewOverlay(editor: editor)
                    EditorPrivacyBlurPreviewOverlay(editor: editor)
                    EditorMotionTrackingPreviewOverlay(editor: editor)
                    EditorSubtitlePreviewOverlay(editor: editor)
                    GraphicCanvas(editor: editor)
                    }
                    SkimPreview(skimmer: editor.skimmer)
                    if editor.showsSafeAreaGuides && !editor.showsTrackMonitor {
                        SafeAreaGuidesOverlay()
                    }
                    if editor.isBuildingPreview {
                        ProgressView("프리뷰 준비 중…")
                            .padding(12)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .sheet(isPresented: Binding(
                    get: { editor.showsBroadcastQC && editor.broadcastQCReport != nil },
                    set: { editor.showsBroadcastQC = $0 }
                )) {
                    if let report = editor.broadcastQCReport {
                        BroadcastQCReportView(editor: editor, report: report)
                    }
                }
                .overlay(alignment: .topLeading) {
                    EditorSubtitleLanguageMenu(editor: editor)
                        .padding(10)
                }
                .overlay(alignment: .topTrailing) {
                    // 두 표시가 같은 자리에 겹치지 않도록 세로로 쌓습니다.
                    VStack(alignment: .trailing, spacing: 8) {
                    if editor.isUsingMPVEngine {
                        Button {
                            editor.setMPVEngineEnabled(false)
                        } label: {
                            Label("리얼 코덱 (mpv)", systemImage: "cpu.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.cyan)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("편집 프리뷰에 libmpv 원본 화질 · VideoToolbox 하드웨어 디코딩이 자동 적용되었습니다 (클릭하여 기본 프리뷰로 전환)")
                    }
                    if !editor.showsTrackMonitor, let name = editor.soloVideoTrackName {
                        Button("\(name)만 보는 중 · 모두 보기", systemImage: "rectangle.stack") {
                            editor.soloVideoTrack = nil
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .help("트랙 하나만 보기를 끄고 모든 영상 트랙을 함께 봅니다")
                    }
                    }
                    .padding(10)
                }
                .contextMenu {
                    Button {
                        editor.setMPVEngineEnabled(!editor.isUsingMPVEngine)
                    } label: {
                        Label(
                            !MPVLibrary.isAvailable
                                ? "리얼 코덱 프리뷰 (mpv 필요: brew install mpv)"
                                : (editor.isUsingMPVEngine ? "리얼 코덱 (mpv) 프리뷰 끄기" : "리얼 코덱 (mpv) 원본 화질 프리뷰 켜기"),
                            systemImage: "cpu.fill"
                        )
                    }
                    .disabled(editor.project.clips.isEmpty || !MPVLibrary.isAvailable)
                    Divider()
                    Button("영상 포맷 변환…", systemImage: "arrow.triangle.2.circlepath") {
                        model.isShowingFormatConverterSheet = true
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTapGesture(count: 2) {
                    editor.togglePlayback()
                }
            }

            Divider()
            EditorTransportBar(editor: editor)
        }
    }

    private var emptyEditorState: some View {
        ContentUnavailableView {
            Label(editor.projectFile == nil ? String(localized: "영상 편집·생성") : editor.project.title, systemImage: "film.stack")
        } description: {
            Text("영상을 놓아 편집하거나 테마를 선택해 기획부터 시작하세요.")
        } actions: {
            HStack(spacing: 10) {
                CreationMenu(editor: editor)
                Button("영상 클립 추가…") {
                    editor.addClipsWithPanel()
                }
                .buttonStyle(.borderedProminent)
                if model.mediaURL != nil {
                    Button("현재 플레이어 영상 불러오기") {
                        editor.syncFromAppModel(model, forceReload: true)
                    }
                    .buttonStyle(.bordered)
                }
                Button("프로젝트 열기…") { model.isShowingProjects = true }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 격리된 실시간 자막 프리뷰 & 트랜스포트 바 (20Hz 틱 격리)

struct EditorSubtitlePreviewOverlay: View {
    let editor: VideoEditorModel
    @State private var draggingTrackID: UUID?
    @State private var dragOriginPositionY: Double?

    var body: some View {
        let active = editor.activeCuesAtPlayhead
        if !active.isEmpty {
            GeometryReader { geo in
                let scaleFactor = geo.size.height / 540.0
                ZStack {
                    // 드래그 중 수평 위치 가이드선 + 퍼센트 배지
                    if let trackID = draggingTrackID,
                       let track = editor.project.subtitleTracks.first(where: { $0.id == trackID }) {
                        let guideY = geo.size.height * CGFloat(track.style.positionY)
                        Path { path in
                            path.move(to: CGPoint(x: 0, y: guideY))
                            path.addLine(to: CGPoint(x: geo.size.width, y: guideY))
                        }
                        .stroke(Color.accentColor.opacity(0.75), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        .allowsHitTesting(false)

                        Text("세로 위치 \(Int((track.style.positionY * 100).rounded()))%")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.9), in: Capsule())
                            .position(x: min(geo.size.width - 60, max(60, geo.size.width - 70)), y: max(16, guideY - 16))
                            .allowsHitTesting(false)
                    }

                    // 같은 쪽·비슷한 높이에 동시에 뜨는 자막(예: 번역 + 원문)은 실제 높이대로 쌓아 겹치지 않게 합니다.
                    ForEach(Self.stackGroups(active)) { group in
                        let anchor = group.entries[0]
                        let anchorStyle = anchor.cue.styled(anchor.track.style)
                        let anchorFont = max(11, CGFloat(anchorStyle.fontSize) * scaleFactor)
                        let bottomY = min(geo.size.height - 8, geo.size.height * CGFloat(anchorStyle.positionY) + anchorFont * 0.9)
                        let zone = anchor.cue.zone
                        VStack(spacing: max(4, anchorFont * 0.3)) {
                            ForEach(group.entries.reversed(), id: \.cue.id) { entry in
                                cueView(entry: entry, geo: geo, scaleFactor: scaleFactor)
                            }
                        }
                        .frame(maxWidth: max(120, geo.size.width * (zone == nil ? 0.88 : 0.44)))
                        .frame(width: geo.size.width * (zone == nil ? 1 : 0.5), height: max(1, bottomY), alignment: .bottom)
                        .frame(maxWidth: .infinity, maxHeight: .infinity,
                               alignment: zone == .left ? .topLeading : (zone == .right ? .topTrailing : .top))
                    }
                }
            }
        }
    }

    private struct StackGroup: Identifiable {
        let id: UUID
        var entries: [(track: EditableSubtitleTrack, cue: EditableSubtitleCue)]
    }

    /// 같은 영역(zone)에 세로 위치가 12% 이내로 가까운 자막끼리 묶습니다. 묶음의 첫 항목이 가장 아래에 놓입니다.
    private static func stackGroups(_ active: [(track: EditableSubtitleTrack, cue: EditableSubtitleCue)]) -> [StackGroup] {
        var groups: [StackGroup] = []
        for entry in active {
            let y = entry.cue.styled(entry.track.style).positionY
            if let i = groups.firstIndex(where: { g in
                let first = g.entries[0]
                return first.cue.zone == entry.cue.zone
                    && abs(first.cue.styled(first.track.style).positionY - y) < 0.12
            }) {
                groups[i].entries.append(entry)
            } else {
                groups.append(StackGroup(id: entry.cue.id, entries: [entry]))
            }
        }
        return groups
    }

    @ViewBuilder
    private func cueView(entry: (track: EditableSubtitleTrack, cue: EditableSubtitleCue), geo: GeometryProxy, scaleFactor: CGFloat) -> some View {
        let style = entry.cue.styled(entry.track.style)
        let frameState = SubtitleEffectEvaluator.evaluate(
            cue: entry.cue,
            style: style,
            at: editor.currentTime
        )
        let fgColor = Color(subtitleHex: style.textColorHex)
        let outColor = Color(subtitleHex: style.outlineColorHex)
        let bgColor = Color(subtitleHex: style.backgroundColorHex)
        let accentColor = Color(subtitleHex: style.accentColorHex)
        let fontSize = max(11, CGFloat(style.fontSize) * scaleFactor)
        let font: Font = {
            let base = Font.custom(style.fontName, size: fontSize)
            let weighted = style.isBold ? base.weight(.bold) : base.weight(.medium)
            return style.isItalic ? weighted.italic() : weighted
        }()
        let animOffsetY = CGFloat(frameState.offsetYFraction) * geo.size.height
        let isDraggingThis = draggingTrackID == entry.track.id
        let cornerRadius = CGFloat(style.cornerRadius) * min(1.3, max(0.6, scaleFactor))

        let textView = styledPreviewText(
            frameState: frameState,
            keywords: entry.cue.highlightedKeywords,
            baseColor: fgColor,
            accentColor: accentColor
        )
        .font(font)
        .kerning(CGFloat(style.letterSpacing) * scaleFactor)
        .multilineTextAlignment(.center)

        styledSubtitleContainer(
            textView: textView,
            style: style,
            outColor: outColor,
            bgColor: bgColor,
            accentColor: accentColor,
            fontSize: fontSize,
            cornerRadius: cornerRadius,
            isDragging: isDraggingThis
        )
        .scaleEffect(CGFloat(frameState.scale))
        .opacity(frameState.opacity)
        .offset(y: animOffsetY)
        .help("위아래로 드래그해 자막 세로 위치를 직접 조절할 수 있습니다")
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    if draggingTrackID != entry.track.id {
                        draggingTrackID = entry.track.id
                        dragOriginPositionY = style.positionY
                        editor.selectedTrackID = entry.track.id
                        editor.selectedCueID = entry.cue.id
                        editor.pushUndoSnapshotBeforeDrag()
                    }
                    let baseY = dragOriginPositionY ?? style.positionY
                    let deltaNormalized = Double(value.translation.height / max(1, geo.size.height))
                    let nextY = min(0.94, max(0.12, baseY + deltaNormalized))
                    editor.updateTrack(id: entry.track.id, recordUndo: false) { $0.style.positionY = nextY }
                }
                .onEnded { _ in
                    draggingTrackID = nil
                    dragOriginPositionY = nil
                }
        )
    }

    @ViewBuilder
    private func styledSubtitleContainer<T: View>(
        textView: T,
        style: SubtitleRenderStyle,
        outColor: Color,
        bgColor: Color,
        accentColor: Color,
        fontSize: CGFloat,
        cornerRadius: CGFloat,
        isDragging: Bool
    ) -> some View {
        let padX = max(10, fontSize * 0.55)
        let padY = max(4, fontSize * 0.25)
        let shadowAlpha = min(1.0, max(0.0, style.shadowIntensity))

        Group {
            switch style.visualEffect {
            case .classic, .highlighterBox:
                textView
                    .shadow(color: outColor.opacity(shadowAlpha * 0.85), radius: max(1.0, CGFloat(style.outlineWidth)), x: 0, y: 1)
                    .padding(.horizontal, padX)
                    .padding(.vertical, padY)
                    .background(
                        bgColor.opacity(style.backgroundOpacity),
                        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    )

            case .youtubeOutline:
                // 4방향 고대비 외곽선 + 묵직한 드롭 섀도우
                let w = max(1.0, CGFloat(style.outlineWidth) * 0.75)
                textView
                    .shadow(color: outColor.opacity(0.95), radius: 0.6, x: w, y: w)
                    .shadow(color: outColor.opacity(0.95), radius: 0.6, x: -w, y: -w)
                    .shadow(color: outColor.opacity(0.95), radius: 0.6, x: w, y: -w)
                    .shadow(color: outColor.opacity(0.95), radius: 0.6, x: -w, y: w)
                    .shadow(color: .black.opacity(shadowAlpha * 0.85), radius: max(3, w * 2.2), x: 0, y: max(2, w))
                    .padding(.horizontal, padX)
                    .padding(.vertical, padY)
                    .background(
                        bgColor.opacity(style.backgroundOpacity),
                        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    )

            case .neonGlow:
                textView
                    .shadow(color: accentColor.opacity(0.95), radius: max(2, fontSize * 0.12))
                    .shadow(color: accentColor.opacity(0.75), radius: max(6, fontSize * 0.35))
                    .shadow(color: accentColor.opacity(0.45), radius: max(12, fontSize * 0.65))
                    .padding(.horizontal, padX)
                    .padding(.vertical, padY)
                    .background(
                        bgColor.opacity(style.backgroundOpacity),
                        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(accentColor.opacity(style.backgroundOpacity > 0.05 ? 0.55 : 0), lineWidth: 1)
                    )

            case .glassPill:
                textView
                    .shadow(color: .black.opacity(shadowAlpha * 0.5), radius: 2, x: 0, y: 1)
                    .padding(.horizontal, padX * 1.15)
                    .padding(.vertical, padY * 1.1)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: max(12, cornerRadius), style: .continuous))
                    .background(
                        bgColor.opacity(style.backgroundOpacity * 0.45),
                        in: RoundedRectangle(cornerRadius: max(12, cornerRadius), style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: max(12, cornerRadius), style: .continuous)
                            .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
                    )

            case .broadcastBar:
                HStack(spacing: 0) {
                    Rectangle()
                        .fill(accentColor)
                        .frame(width: max(4, fontSize * 0.2))
                    textView
                        .shadow(color: .black.opacity(shadowAlpha * 0.65), radius: 1.5, x: 0, y: 1)
                        .padding(.horizontal, padX)
                        .padding(.vertical, padY * 1.15)
                }
                .background(bgColor.opacity(max(0.75, style.backgroundOpacity)))
                .clipShape(RoundedRectangle(cornerRadius: max(2, cornerRadius), style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 6, x: 0, y: 3)

            case .cinemaLetterbox:
                textView
                    .shadow(color: .black.opacity(shadowAlpha * 0.9), radius: 3, x: 0, y: 1.5)
                    .padding(.horizontal, padX)
                    .padding(.vertical, padY)
            }
        }
        .compositingGroup()
        .overlay {
            if isDragging {
                RoundedRectangle(cornerRadius: max(4, cornerRadius), style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 1.5)
            }
        }
    }

    private func styledPreviewText(
        frameState: SubtitleFrameState,
        keywords: [String],
        baseColor: Color,
        accentColor: Color
    ) -> Text {
        // 노래방 단어 강조 모드: 현재 진행 중인 단어를 강조 컬러로 실시간 하이라이트
        if let activeWordIdx = frameState.activeWordIndex, !frameState.words.isEmpty {
            var attributed = AttributedString()
            for (idx, word) in frameState.words.enumerated() {
                if idx > 0 {
                    attributed.append(AttributedString(" "))
                }
                var part = AttributedString(word)
                if idx == activeWordIdx {
                    part.foregroundColor = accentColor
                    part.inlinePresentationIntent = .stronglyEmphasized
                } else if idx < activeWordIdx {
                    part.foregroundColor = baseColor
                } else {
                    part.foregroundColor = baseColor.opacity(0.65)
                }
                attributed.append(part)
            }
            return Text(attributed)
        }

        var attributed = AttributedString(frameState.displayText)
        attributed.foregroundColor = baseColor
        for kw in keywords where kw.count >= 2 {
            if let range = attributed.range(of: kw, options: [.caseInsensitive]) {
                attributed[range].foregroundColor = accentColor
                attributed[range].inlinePresentationIntent = .stronglyEmphasized
            }
        }
        return Text(attributed)
    }
}

private struct EditorVideoSurface: View {
    let editor: VideoEditorModel

    var body: some View {
        // AVFoundation already evaluates keyframes on each video frame.
        let kfTransform = editor.isUsingMPVEngine && editor.hasPreviewKeyframes ? editor.activePreviewKeyframeTransform : .identity
        GeometryReader { previewGeo in
            Group {
                if editor.isUsingMPVEngine, let mpv = editor.mpvEngine {
                    MPVPlayerSurface(engine: mpv)
                } else {
                    PlayerVideoSurface(player: editor.player)
                }
            }
            .scaleEffect(kfTransform.scale * editor.canvasScale)
            .rotationEffect(.degrees(kfTransform.rotationDegrees + editor.canvasRotation))
            .offset(
                x: previewGeo.size.width * kfTransform.offsetX + editor.canvasOffset.width,
                y: previewGeo.size.height * kfTransform.offsetY + editor.canvasOffset.height
            )
            .opacity(kfTransform.opacity)
        }
        .clipped()
    }
}

/// Keep time-label and scrubber layout local to the transport controls.
private struct EditorClockHost: NSViewRepresentable {
    let editor: VideoEditorModel

    func makeNSView(context: Context) -> NSHostingView<EditorPlaybackClock> {
        let view = NSHostingView(rootView: EditorPlaybackClock(editor: editor))
        view.sizingOptions = []
        return view
    }

    func updateNSView(_ view: NSHostingView<EditorPlaybackClock>, context: Context) {
        if view.rootView.editor !== editor { view.rootView = EditorPlaybackClock(editor: editor) }
    }
}

private struct EditorPlaybackClock: View {
    let editor: VideoEditorModel
    @State private var scrubbingTime: TimeInterval?

    var body: some View {
        HStack(spacing: 10) {
            Text(VideoEditorModel.formatTimestamp(scrubbingTime ?? editor.currentTime))
                .font(.caption.monospacedDigit())
                .frame(width: 64, alignment: .trailing)

            PrecisionSeekScrubber(
                currentTime: editor.currentTime,
                duration: editor.duration,
                darkOverlayStyle: false,
                compact: false,
                onScrubPreviewChanged: { scrubbingTime = $0 },
                onSeek: { target, exact in editor.seek(to: target, exact: exact) }
            )
        }
    }
}

private struct EditorTransportBar: View {
    @Bindable var editor: VideoEditorModel

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Button("이전 프레임", systemImage: "backward.frame.fill") {
                    editor.stepFrame(forward: false)
                }
                .labelStyle(.iconOnly)
                .editorShortcut(editor, ",", modifiers: [])
                .help("1프레임 뒤로 (,)")

                Button("5초 뒤로", systemImage: "gobackward.5") {
                    editor.seek(to: editor.currentTime - 5)
                }
                .labelStyle(.iconOnly)

                Button(editor.isPlaying ? "일시 정지" : "재생", systemImage: editor.isPlaying ? "pause.fill" : "play.fill") {
                    editor.togglePlayback()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderedProminent)
                .editorShortcut(editor, .space, modifiers: [])

                Button("5초 앞으로", systemImage: "goforward.5") {
                    editor.seek(to: editor.currentTime + 5)
                }
                .labelStyle(.iconOnly)

                Button("다음 프레임", systemImage: "forward.frame.fill") {
                    editor.stepFrame(forward: true)
                }
                .labelStyle(.iconOnly)
                .editorShortcut(editor, ".", modifiers: [])
                .help("1프레임 앞으로 (.)")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            EditorClockHost(editor: editor).frame(maxWidth: .infinity).frame(height: 22)

            Text(VideoEditorModel.formatTimestamp(editor.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)

            Divider()
                .frame(height: 16)

            EditorSubtitleToggle(editor: editor)

            PrecisionVolumeControl(
                volume: $editor.previewVolume,
                darkOverlayStyle: false,
                compact: true
            )
            .help("편집 미리보기 볼륨 (기본 묵음 · 최종 내보내기 음량에는 영향 없음)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

/// 편집 재생 화면의 자막을 켜고 끕니다. 화살표를 누르면 어떤 자막을 볼지 고릅니다.
struct EditorSubtitleToggle: View {
    let editor: VideoEditorModel

    var body: some View {
        let tracks = editor.project.subtitleTracks.filter { !$0.cues.isEmpty }
        let on = editor.showsSubtitles
        Menu {
            if tracks.isEmpty {
                Button("이미 뽑은 자막 불러오기", systemImage: "square.and.arrow.down") {
                    editor.showsSubtitles = true
                    editor.importSubtitlesForClips(editor.project.clips)
                }
                .disabled(editor.project.clips.isEmpty)
            } else {
                Section("보여 줄 자막 (내보내기에도 적용)") {
                    ForEach(tracks) { track in
                        Toggle(track.name, isOn: Binding(
                            get: { track.isVisible },
                            set: { visible in
                                editor.updateTrack(id: track.id) { $0.isVisible = visible }
                                if visible { editor.showsSubtitles = true }
                            }
                        ))
                    }
                }
            }
        } label: {
            Label(on ? "자막 끄기" : "자막 켜기", systemImage: on ? "captions.bubble.fill" : "captions.bubble")
                .labelStyle(.iconOnly)
                .foregroundStyle(on ? Color.accentColor : Color.secondary)
        } primaryAction: {
            editor.showsSubtitles.toggle()
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .help(on ? "재생 화면의 자막 끄기 (내보내기에는 영향 없음)" : "재생 화면의 자막 켜기")
        .accessibilityLabel(on ? "자막 끄기" : "자막 켜기")
    }
}

// MARK: - 오른쪽 인스펙터 (자막 · 클립 · 효과·BGM·더빙 · 스타일 · 화면 글자 · 내보내기)

private struct EditorInspectorPane: View {
    let editor: VideoEditorModel
    let appModel: AppModel
    @Binding var selectedTab: VideoEditorWorkspaceView.InspectorTab
    @State private var showBGMBankPopover = false
    @State private var transitionCategoryFilter: VideoTransitionCategory? = nil
    @State private var proEditingSheetTab: ProEditingInspectorSheetView.Tab? = nil
    @State private var studioSheetTab: ProEnhancementStudioSheetView.Tab? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(VideoEditorWorkspaceView.InspectorTab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        withAnimation(.snappy(duration: 0.16)) {
                            selectedTab = tab
                        }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            Text(tab.rawValue)
                                .font(.caption2.weight(isSelected ? .semibold : .regular))
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 2)
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? Color.accentColor : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(tab.rawValue)
                }
            }
            .padding(3)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 8)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .subtitle:
                        subtitleInspector
                    case .clip:
                        clipInspector
                    case .effects:
                        effectsAndBGMInspector
                    case .style:
                        styleInspector
                    case .screenText:
                        ScreenTextPane(editor: editor)
                    case .export:
                        exportInspector
                    }
                    EditorPerspectiveMoreToolsHint()
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 4)
                }
                .padding(12)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .sheet(item: $proEditingSheetTab) { tab in
            if let clipID = editor.selectedClip?.id ?? editor.project.clips.first?.id {
                ProEditingInspectorSheetView(editor: editor, clipID: clipID, initialTab: tab)
            }
        }
        .sheet(item: $studioSheetTab) { tab in
            ProEnhancementStudioSheetView(editor: editor, initialTab: tab).backgroundWhenStarted(editor.isRunningDynamicTracking)
        }
    }

    @ViewBuilder
    private var subtitleInspector: some View {
        if let track = editor.selectedTrack, let cue = editor.selectedCue {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("자막 편집", systemImage: "captions.bubble")
                        .font(.headline)
                    Spacer()
                    Button("삭제", systemImage: "trash", role: .destructive) {
                        editor.deleteSelectedCue()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("선택한 자막 삭제")
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("자막 내용")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: Binding(
                        get: { cue.text },
                        set: { editor.updateCue(trackID: track.id, cueID: cue.id, text: $0, recordUndo: false) }
                    ))
                    .font(.body)
                    .frame(height: 86)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                }

                VStack(alignment: .leading, spacing: 8) {
                    timeAdjustRow(
                        label: "시작",
                        value: cue.startTime,
                        onAdjust: { delta in
                            let next = max(0, min(cue.endTime - EditTimelineEngine.minimumCueDuration, cue.startTime + delta))
                            editor.updateCue(trackID: track.id, cueID: cue.id, startTime: next)
                        },
                        onSetToPlayhead: {
                            let next = min(cue.endTime - EditTimelineEngine.minimumCueDuration, editor.currentTime)
                            editor.updateCue(trackID: track.id, cueID: cue.id, startTime: max(0, next))
                        }
                    )
                    timeAdjustRow(
                        label: "종료",
                        value: cue.endTime,
                        onAdjust: { delta in
                            let next = max(cue.startTime + EditTimelineEngine.minimumCueDuration, cue.endTime + delta)
                            editor.updateCue(trackID: track.id, cueID: cue.id, endTime: next)
                        },
                        onSetToPlayhead: {
                            let next = max(cue.startTime + EditTimelineEngine.minimumCueDuration, editor.currentTime)
                            editor.updateCue(trackID: track.id, cueID: cue.id, endTime: next)
                        }
                    )
                    Text("표시 길이: \(String(format: "%.2f초", cue.duration))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Divider()

                HStack(spacing: 8) {
                    Button("분할", systemImage: "scissors") {
                        editor.splitSelectedCue()
                    }
                    Button("다음과 병합", systemImage: "arrow.triangle.merge") {
                        editor.mergeSelectedCueWithNext()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    let targetSpec = VideoLingoLanguageCatalog.spec(for: appModel.selectedLanguage)
                    let targetLabel = targetSpec?.koreanName ?? appModel.selectedLanguage
                    HStack(spacing: 8) {
                        if editor.isTranslatingCue {
                            ProgressView()
                                .controlSize(.small)
                            Text("번역 중…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Menu {
                                Button("이 자막을 \(targetLabel)로 번역 교체", systemImage: "sparkles") {
                                    editor.translateSelectedCue(using: appModel, applyMode: .replaceText)
                                }
                                Button("\(targetLabel) 번역 트랙에 새 자막 추가", systemImage: "text.badge.plus") {
                                    editor.translateSelectedCue(using: appModel, applyMode: .addToTranslationTrack)
                                }
                            } label: {
                                Label("AI 번역 (\(targetLabel))", systemImage: "sparkles")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    Text("현재 설정된 번역 엔진(\(appModel.activeTranslationDisplayName))으로 이 자막만 즉시 번역합니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            ContentUnavailableView {
                Label("자막을 선택하세요", systemImage: "captions.bubble")
            } description: {
                Text("타임라인이나 왼쪽 목록에서 자막을 클릭하거나 현재 위치에 새 자막을 추가하세요.")
            } actions: {
                Button("현재 위치에 자막 추가") {
                    editor.addCueAtPlayhead()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }

    private func timeAdjustRow(
        label: String,
        value: TimeInterval,
        onAdjust: @escaping (TimeInterval) -> Void,
        onSetToPlayhead: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)
            Text(VideoEditorModel.formatTimestamp(value))
                .font(.caption.monospacedDigit())
                .frame(width: 56, alignment: .leading)
            Button("-0.1") { onAdjust(-0.1) }
            Button("+0.1") { onAdjust(0.1) }
            Button("현재") { onSetToPlayhead() }
                .help("현재 플레이헤드 시각으로 맞춤")
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    @ViewBuilder
    private var clipInspector: some View {
        let snapshot = editor.clipPlacements
        if let clip = editor.selectedClip,
           let placement = snapshot.first(where: { $0.clip.id == clip.id }) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("클립 #\(placement.clipIndex + 1)", systemImage: "film")
                        .font(.headline)
                    Spacer()
                    Button("삭제", systemImage: "trash", role: .destructive) {
                        editor.deleteClip(id: clip.id)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(editor.project.clips.count <= 1)
                }

                Text(clip.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                GroupBox("트림 구간 (원본 기준)") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("시작: \(VideoEditorModel.formatTimestamp(clip.sourceStart))")
                            Spacer()
                            Text("종료: \(VideoEditorModel.formatTimestamp(clip.sourceEnd))")
                        }
                        .font(.caption.monospacedDigit())

                        HStack(spacing: 6) {
                            Button("앞 -0.5s") {
                                editor.trimClip(id: clip.id, newSourceStart: clip.sourceStart - 0.5, newSourceEnd: clip.sourceEnd)
                            }
                            Button("앞 +0.5s") {
                                editor.trimClip(id: clip.id, newSourceStart: clip.sourceStart + 0.5, newSourceEnd: clip.sourceEnd)
                            }
                            Spacer()
                            Button("뒤 -0.5s") {
                                editor.trimClip(id: clip.id, newSourceStart: clip.sourceStart, newSourceEnd: clip.sourceEnd - 0.5)
                            }
                            Button("뒤 +0.5s") {
                                editor.trimClip(id: clip.id, newSourceStart: clip.sourceStart, newSourceEnd: clip.sourceEnd + 0.5)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.vertical, 4)
                }

                GroupBox("속도 · 오디오") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("재생 배속", selection: Binding(
                            get: { clip.playbackRate },
                            set: { rate in editor.updateClip(id: clip.id) { $0.playbackRate = rate } }
                        )) {
                            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                                Text(String(format: "%.2g×", rate)).tag(rate)
                            }
                        }
                        .controlSize(.small)

                        ClipAudioAction(editor: editor, clipID: clip.id, detachedID: clip.detachedAudioID)
                            .controlSize(.small)
                        if clip.detachedAudioID != nil {
                            Text("분리된 음성은 오디오 트랙의 … 메뉴에서 편집하세요.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Toggle("음소거", isOn: Binding(
                                get: { clip.isMuted },
                                set: { muted in editor.updateClip(id: clip.id) { $0.isMuted = muted } }
                            ))
                            .controlSize(.small)

                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("음량")
                                    Spacer()
                                    Text("\(Int((clip.volume * 100).rounded()))%")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                                .font(.caption)
                                Slider(
                                    value: Binding(
                                        get: { clip.volume },
                                        set: { vol in editor.updateClip(id: clip.id) { $0.volume = vol } }
                                    ),
                                    in: 0...1.5,
                                    step: 0.05
                                )
                                .controlSize(.small)
                                .disabled(clip.isMuted)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("페이드 인 / 아웃")
                                    Spacer()
                                    Text(String(format: "%.1fs / %.1fs", clip.fadeInDuration, clip.fadeOutDuration))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                                .font(.caption)
                                HStack(spacing: 8) {
                                    Slider(
                                        value: Binding(
                                            get: { clip.fadeInDuration },
                                            set: { v in editor.updateClip(id: clip.id) { $0.fadeInDuration = v; $0.fadeInFloor = nil } }
                                        ),
                                        in: 0...3.0,
                                        step: 0.2
                                    )
                                    Slider(
                                        value: Binding(
                                            get: { clip.fadeOutDuration },
                                            set: { v in editor.updateClip(id: clip.id) { $0.fadeOutDuration = v; $0.fadeOutFloor = nil } }
                                        ),
                                        in: 0...3.0,
                                        step: 0.2
                                    )
                                }
                                .controlSize(.mini)
                                .disabled(clip.isMuted)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                HStack(spacing: 8) {
                    Button("앞으로", systemImage: "arrow.left") {
                        editor.moveClip(id: clip.id, by: -1)
                    }
                    .disabled(placement.clipIndex == 0)
                    Button("뒤로", systemImage: "arrow.right") {
                        editor.moveClip(id: clip.id, by: 1)
                    }
                    .disabled(placement.clipIndex >= editor.project.clips.count - 1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let left = EditTimelineEngine.precedingClip(for: placement, in: snapshot) {
                    AudioJoinInspector(editor: editor, placement: placement, left: left).id(clip.id)
                }

                // 영상 전환 효과 (클립 진입 / 클립 간 xfade)
                GroupBox("영상 전환 효과 · \(clip.transitionIn.type.title)") {
                    VStack(alignment: .leading, spacing: 8) {
                        // 카테고리 필터 바 (전체 · 페이드 · 와이프 · 밀기 · 도형 · 특수)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                Button("전체") { transitionCategoryFilter = nil }
                                    .buttonStyle(.bordered)
                                    .tint(transitionCategoryFilter == nil ? .accentColor : .secondary)
                                    .controlSize(.mini)
                                ForEach(VideoTransitionCategory.allCases) { cat in
                                    Button(cat.title) { transitionCategoryFilter = cat }
                                        .buttonStyle(.bordered)
                                        .tint(transitionCategoryFilter == cat ? .accentColor : .secondary)
                                        .controlSize(.mini)
                                }
                            }
                        }

                        let visibleTransitions: [VideoTransitionType] = {
                            guard let filter = transitionCategoryFilter else { return VideoTransitionType.allCases }
                            return VideoTransitionType.allCases.filter { $0 == .none || $0.category == filter }
                        }()

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                            ForEach(visibleTransitions) { tType in
                                let isSelected = clip.transitionIn.type == tType
                                Button {
                                    editor.updateClip(id: clip.id) { $0.transitionIn.type = tType }
                                } label: {
                                    Label(tType.shortTitle, systemImage: tType.symbol)
                                        .font(.caption2.weight(isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 4)
                                }
                                .buttonStyle(.bordered)
                                .tint(isSelected ? .accentColor : .secondary)
                                .controlSize(.mini)
                                .draggable("vautolang:transition:\(tType.rawValue)")
                                .help("\(tType.title) — 클릭해 적용하거나 타임라인의 원하는 V1 클립 위로 드래그하세요")
                            }
                        }

                        if clip.transitionIn.isActive {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("전환 길이")
                                    Spacer()
                                    Text(String(format: "%.2fs", clip.transitionIn.duration))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                                .font(.caption)
                                Slider(
                                    value: Binding(
                                        get: { clip.transitionIn.duration },
                                        set: { d in editor.updateClip(id: clip.id) { $0.transitionIn.duration = d } }
                                    ),
                                    in: 0.2...2.0,
                                    step: 0.1
                                )
                                .controlSize(.mini)
                            }

                            HStack(spacing: 6) {
                                Button("전환 미리보기", systemImage: "play.circle") {
                                    let previewStart = max(0, placement.timelineStart - max(0.8, clip.transitionIn.duration))
                                    editor.seek(to: previewStart)
                                    editor.play()
                                }
                                Button("모든 클립에 적용") {
                                    editor.applyTransitionToAllClips(clip.transitionIn)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        } else if editor.project.clips.count > 1 {
                            Text("클립과 클립 사이에 디졸브·암전·와이프·밀기·원형·줌 전환을 적용할 수 있습니다.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .editorPerspective(atLeast: .standard)

                GroupBox("전문 수동 편집 (키프레임 · 속도 · 마스크 · 안정화)") {
                    VStack(alignment: .leading, spacing: 8) {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                            Button {
                                proEditingSheetTab = .keyframes
                            } label: {
                                Label(clip.keyframes.isEmpty ? "키프레임" : "키프레임 (\(clip.keyframes.count))", systemImage: "diamond.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(clip.keyframes.isEmpty ? nil : Color.accentColor)
                            .controlSize(.small)

                            Button {
                                proEditingSheetTab = .speedCurve
                            } label: {
                                Label(clip.speedCurve?.isActive == true ? "속도 곡선 ON" : "속도 곡선", systemImage: "waveform.path.ecg")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(clip.speedCurve?.isActive == true ? Color.accentColor : nil)
                            .controlSize(.small)

                            Button {
                                proEditingSheetTab = .maskAndBlend
                            } label: {
                                Label((clip.mask?.isActive == true || clip.blendMode != .normal) ? "마스크·블렌드 ON" : "마스크·블렌드", systemImage: "circle.lefthalf.filled")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint((clip.mask?.isActive == true || clip.blendMode != .normal) ? Color.accentColor : nil)
                            .controlSize(.small)

                            Button {
                                proEditingSheetTab = .timeAndStab
                            } label: {
                                Label("역재생·안정화", systemImage: "gyroscope")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint((clip.isReversed || clip.stabilization?.isActive == true) ? Color.accentColor : nil)
                            .controlSize(.small)
                        }

                        HStack(spacing: 6) {
                            Button {
                                editor.insertFreezeFrameAtPlayhead(duration: 3.0)
                            } label: {
                                Label("프리즈 3초", systemImage: "snowflake")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help("현재 플레이헤드 화면을 3초 정지 클립으로 삽입")

                            Button {
                                editor.toggleClipReverse(clipID: clip.id)
                            } label: {
                                Label(clip.isReversed ? "역재생 ON" : "역재생", systemImage: "arrow.uturn.backward")
                            }
                            .buttonStyle(.bordered)
                            .tint(clip.isReversed ? Color.orange : nil)
                            .controlSize(.mini)

                            Button {
                                let nextEnabled = !(clip.stabilization?.isActive == true)
                                editor.updateClipStabilization(clipID: clip.id, isEnabled: nextEnabled, strength: clip.stabilization?.strength ?? .medium)
                            } label: {
                                Label(clip.stabilization?.isActive == true ? "안정화 ON" : "흔들림 보정", systemImage: "video.badge.checkmark")
                            }
                            .buttonStyle(.bordered)
                            .tint(clip.stabilization?.isActive == true ? Color.green : nil)
                            .controlSize(.mini)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .editorPerspective(atLeast: .standard)

                Divider()
                EditorOverlayInspectorSection(editor: editor)
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                EditorOverlayInspectorSection(editor: editor)
                if editor.project.overlayClips.isEmpty {
                    ContentUnavailableView("클립을 선택하세요", systemImage: "film", description: Text("타임라인에서 클립을 클릭하면 트림·배속·오디오를 조절할 수 있습니다."))
                }
            }
        }
    }

    private var effectsAndBGMInspector: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox { EditorDubbingSection().padding(4) }

            GroupBox("고급 편집 스튜디오 (LUT · AI음성 · 추적 · 템플릿 · SFX)") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    Button { studioSheetTab = .colorGrading } label: {
                        Label("LUT · HSL · 휠", systemImage: "paintpalette.fill").frame(maxWidth: .infinity)
                    }
                    Button { studioSheetTab = .audioMixer } label: {
                        Label("AI음성 · EQ믹서", systemImage: "waveform.and.mic").frame(maxWidth: .infinity)
                    }
                    Button { studioSheetTab = .tracking } label: {
                        Label("리프레임 · 추적", systemImage: "viewfinder.circle").frame(maxWidth: .infinity)
                    }
                    Button { studioSheetTab = .templates } label: {
                        Label("디자인 템플릿", systemImage: "rectangle.3.group.fill").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)

                Button { studioSheetTab = .stockMedia } label: {
                    Label("프로 효과음(SFX) · 온라인 스톡 영상 검색", systemImage: "music.note.list")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.top, 4)
            }
            .editorPerspective(atLeast: .pro)

            GroupBox("화면 비율 · 숏폼 크롭") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("화면 비율", selection: Binding(
                        get: { editor.project.aspectPreset },
                        set: { editor.updateAspectPreset($0) }
                    )) {
                        ForEach(VideoEditAspectPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .controlSize(.small)

                    if editor.project.aspectPreset == .shortForm9x16 || editor.project.aspectPreset == .square1x1 {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("크롭 가로 위치")
                                Spacer()
                                Text("\(Int((editor.project.cropFocusX * 100).rounded()))%")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            Slider(
                                value: Binding(
                                    get: { editor.project.cropFocusX },
                                    set: { editor.updateCropFocusX($0) }
                                ),
                                in: 0...1,
                                step: 0.05
                            )
                            .controlSize(.small)
                        }
                    }

                    Picker("출력 해상도", selection: Binding(
                        get: { editor.project.resolutionPreset },
                        set: { editor.updateResolutionPreset($0) }
                    )) {
                        ForEach(VideoEditResolutionPreset.allCases) { res in
                            Text(res.title).tag(res)
                        }
                    }

                    Picker("프레임레이트", selection: Binding(
                        get: { editor.project.exportOptions.frameRate },
                        set: { fps in editor.mutateProject(rebuildComposition: false) { $0.exportOptions.frameRate = fps } }
                    )) {
                        ForEach(VideoEditFrameRatePreset.allCases) { fps in
                            Text(fps.title).tag(fps)
                        }
                    }
                    .controlSize(.small)
                }
                .padding(.vertical, 4)
            }
            .editorPerspective(atLeast: .standard)

            MasterAudioButton(editor: editor)
            StudioButton(editor: editor)

            GroupBox("화면 색감 · 효과") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Toggle("색감 효과 적용", isOn: Binding(
                            get: { editor.project.colorEffect.isEnabled },
                            set: { enabled in editor.updateColorEffect { $0.isEnabled = enabled } }
                        ))
                        .controlSize(.small)
                        Spacer()
                        Button("초기화") {
                            editor.updateColorEffect { $0 = VideoEditColorEffect() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(editor.project.colorEffect.isIdentity)
                    }

                    HStack(spacing: 4) {
                        Button("선명") { editor.updateColorEffect { $0 = .vivid } }
                        Button("따뜻함") { editor.updateColorEffect { $0 = .warm } }
                        Button("시네마") { editor.updateColorEffect { $0 = .cinema } }
                        Button("흑백") { editor.updateColorEffect { $0 = .monochrome } }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!editor.project.colorEffect.isEnabled)

                    colorSlider("밝기", value: Binding(
                        get: { editor.project.colorEffect.brightness },
                        set: { v in editor.updateColorEffect { $0.brightness = v } }
                    ), range: -0.3...0.3)
                    colorSlider("명암", value: Binding(
                        get: { editor.project.colorEffect.contrast },
                        set: { v in editor.updateColorEffect { $0.contrast = v } }
                    ), range: 0.5...1.8)
                    colorSlider("채도", value: Binding(
                        get: { editor.project.colorEffect.saturation },
                        set: { v in editor.updateColorEffect { $0.saturation = v } }
                    ), range: 0...2.0)
                    colorSlider("색온도", value: Binding(
                        get: { editor.project.colorEffect.warmth },
                        set: { v in editor.updateColorEffect { $0.warmth = v } }
                    ), range: -1...1)
                    colorSlider("선명도", value: Binding(
                        get: { editor.project.colorEffect.sharpness },
                        set: { v in editor.updateColorEffect { $0.sharpness = v } }
                    ), range: 0...1.5)

                    Button("플레이어 화면 조정 가져오기", systemImage: "slider.horizontal.3") {
                        editor.importColorEffectFromAppModel(appModel)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .disabled(!editor.project.colorEffect.isEnabled)
                .padding(.vertical, 4)
            }
            .editorPerspective(atLeast: .standard)

            GroupBox("배경 음악 (BGM)") {
                VStack(alignment: .leading, spacing: 8) {
                    if let bgm = editor.project.bgmTrack {
                        HStack(spacing: 6) {
                            Image(systemName: "music.note")
                                .foregroundStyle(.purple)
                            if bgm.linkedVideoID != nil { Image(systemName: "link").font(.caption2) }
            Text(bgm.displayName)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("제거", systemImage: "trash", role: .destructive) {
                                editor.removeBGMTrack()
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        }

                        HStack(spacing: 10) {
                            Toggle("음소거", isOn: Binding(
                                get: { bgm.isMuted },
                                set: { v in editor.updateBGMTrack { $0.isMuted = v } }
                            ))
                            Toggle("끝까지 반복", isOn: Binding(
                                get: { bgm.isLooping },
                                set: { v in editor.updateBGMTrack { $0.isLooping = v } }
                            ))
                        }
                        .controlSize(.small)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("BGM 음량")
                                Spacer()
                                Text("\(Int((bgm.volume * 100).rounded()))%")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            Slider(
                                value: Binding(
                                    get: { bgm.volume },
                                    set: { v in editor.updateBGMTrack { $0.volume = v } }
                                ),
                                in: 0...1.0,
                                step: 0.05
                            )
                            .controlSize(.small)
                            .disabled(bgm.isMuted)
                        }

                        Toggle("자막 구간 자동 음량 낮춤 (덕킹)", isOn: Binding(
                            get: { bgm.duckDuringSubtitles },
                            set: { v in editor.updateBGMTrack { $0.duckDuringSubtitles = v } }
                        ))
                        .controlSize(.small)
                        .disabled(bgm.isMuted)

                        if bgm.duckDuringSubtitles && !bgm.isMuted {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("덕킹 시 음량 비율")
                                    Spacer()
                                    Text("\(Int((bgm.duckingFactor * 100).rounded()))%")
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                                .font(.caption)
                                Slider(
                                    value: Binding(
                                        get: { bgm.duckingFactor },
                                        set: { v in editor.updateBGMTrack { $0.duckingFactor = v } }
                                    ),
                                    in: 0.15...0.85,
                                    step: 0.05
                                )
                                .controlSize(.mini)
                            }
                        }

                        HStack(spacing: 6) {
                            Button("BGM 뱅크…", systemImage: "archivebox") {
                                showBGMBankPopover.toggle()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.purple)
                            .controlSize(.small)
                            .popover(isPresented: $showBGMBankPopover, arrowEdge: .leading) {
                                BGMBankQuickPickerPopover(editor: editor)
                            }

                            Button("파일 교체…", systemImage: "folder") {
                                editor.chooseBGMTrackWithPanel()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("뱅크 보관", systemImage: "star.badge.plus") {
                                EditorAssetBankManager.shared.registerBGMTrack(bgm)
                                editor.statusMessage = "'\(bgm.displayName)'을(를) BGM 뱅크에 영구 보관했습니다."
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    } else {
                        Text("MP3, M4A, WAV 배경 음악을 추가하면 페이드·자동 반복·자막 구간 오디오 덕킹까지 한 번에 적용됩니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Button("BGM 뱅크에서 선택…", systemImage: "archivebox") {
                                showBGMBankPopover.toggle()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.purple)
                            .controlSize(.small)
                            .popover(isPresented: $showBGMBankPopover, arrowEdge: .leading) {
                                BGMBankQuickPickerPopover(editor: editor)
                            }

                            Button("파일 추가…", systemImage: "music.note.list") {
                                editor.chooseBGMTrackWithPanel()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func colorSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(value.wrappedValue, format: .number.precision(.fractionLength(2)))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.caption)
            Slider(value: value, in: range, step: 0.02)
                .controlSize(.mini)
        }
    }

    @ViewBuilder
    private var styleInspector: some View {
        if let track = editor.selectedTrack {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("자막 스타일 · 효과", systemImage: "textformat")
                        .font(.headline)
                    Spacer()
                    Toggle("표시", isOn: Binding(
                        get: { track.isVisible },
                        set: { visible in editor.updateTrack(id: track.id) { $0.isVisible = visible } }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                }

                // 1) 원클릭 자막 효과 프리셋 8종
                GroupBox("원클릭 자막 효과 프리셋") {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        ForEach(SubtitleStylePreset.allCases) { preset in
                            let ps = preset.style
                            let isCurrent = track.style.visualEffect == ps.visualEffect
                                && track.style.animation == ps.animation
                                && track.style.textColorHex.caseInsensitiveCompare(ps.textColorHex) == .orderedSame
                            Button {
                                editor.updateTrack(id: track.id) {
                                    var next = ps
                                    next.positionY = $0.style.positionY
                                    $0.style = next
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(Color(subtitleHex: ps.accentColorHex))
                                            .frame(width: 7, height: 7)
                                        Text(preset.title)
                                            .font(.caption2.weight(.semibold))
                                            .lineLimit(1)
                                    }
                                    Text(preset.subtitle)
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isCurrent ? Color.accentColor.opacity(0.18) : Color(nsColor: .textBackgroundColor).opacity(0.6))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(isCurrent ? Color.accentColor : Color.secondary.opacity(0.22), lineWidth: isCurrent ? 1.4 : 0.8)
                                )
                            }
                            .buttonStyle(.plain)
                            .draggable("vautolang:subpreset:\(preset.rawValue)")
                            .help("클릭해 적용하거나 타임라인의 자막 트랙 위로 드래그하세요")
                        }
                    }
                    .padding(.vertical, 4)
                }

                // 2) 등장 · 진행 애니메이션 효과
                GroupBox("등장 · 진행 애니메이션") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("애니메이션", selection: Binding(
                            get: { track.style.animation },
                            set: { anim in editor.updateTrack(id: track.id) { $0.style.animation = anim } }
                        )) {
                            ForEach(SubtitleAnimationEffect.allCases) { anim in
                                Label(anim.title, systemImage: anim.symbol).tag(anim)
                            }
                        }
                        .controlSize(.small)

                        if track.style.animation != .none {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("전환 속도")
                                    Spacer()
                                    Text(String(format: "%.2fs", track.style.animationDuration))
                                        .monospacedDigit().foregroundStyle(.secondary)
                                }
                                .font(.caption)
                                Slider(
                                    value: Binding(
                                        get: { track.style.animationDuration },
                                        set: { v in editor.updateTrack(id: track.id) { $0.style.animationDuration = v } }
                                    ),
                                    in: 0.08...0.80,
                                    step: 0.02
                                )
                                .controlSize(.mini)
                            }

                            Button("현재 자막에서 애니메이션 재생", systemImage: "play.circle") {
                                if let cue = editor.selectedCue ?? track.cues.first {
                                    editor.seek(to: max(0, cue.startTime - 0.05))
                                    editor.play()
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .editorPerspective(atLeast: .standard)

                // 3) 비주얼 스타일 & 장식 효과
                GroupBox("비주얼 스타일 · 장식") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("비주얼 효과", selection: Binding(
                            get: { track.style.visualEffect },
                            set: { vis in editor.updateTrack(id: track.id) { $0.style.visualEffect = vis } }
                        )) {
                            ForEach(SubtitleVisualEffect.allCases) { vis in
                                Label(vis.title, systemImage: vis.symbol).tag(vis)
                            }
                        }
                        .controlSize(.small)

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            ColorPicker("글자색", selection: hexColorBinding(
                                get: { track.style.textColorHex },
                                set: { hex in editor.updateTrack(id: track.id) { $0.style.textColorHex = hex } }
                            ), supportsOpacity: false)

                            ColorPicker("외곽선", selection: hexColorBinding(
                                get: { track.style.outlineColorHex },
                                set: { hex in editor.updateTrack(id: track.id) { $0.style.outlineColorHex = hex } }
                            ), supportsOpacity: false)

                            ColorPicker("강조·네온", selection: hexColorBinding(
                                get: { track.style.accentColorHex },
                                set: { hex in editor.updateTrack(id: track.id) { $0.style.accentColorHex = hex } }
                            ), supportsOpacity: false)

                            ColorPicker("배경색", selection: hexColorBinding(
                                get: { track.style.backgroundColorHex },
                                set: { hex in editor.updateTrack(id: track.id) { $0.style.backgroundColorHex = hex } }
                            ), supportsOpacity: false)
                        }
                        .font(.caption)

                        styleSlider("외곽선 두께", valueText: String(format: "%.1f pt", track.style.outlineWidth), value: Binding(get: { track.style.outlineWidth }, set: { v in editor.updateTrack(id: track.id) { $0.style.outlineWidth = v } }), range: 0...6, step: 0.25)
                        styleSlider("그림자 강도", valueText: "\(Int((track.style.shadowIntensity * 100).rounded()))%", value: Binding(get: { track.style.shadowIntensity }, set: { v in editor.updateTrack(id: track.id) { $0.style.shadowIntensity = v } }), range: 0...1, step: 0.05)
                        styleSlider("배경 불투명도", valueText: "\(Int((track.style.backgroundOpacity * 100).rounded()))%", value: Binding(get: { track.style.backgroundOpacity }, set: { op in editor.updateTrack(id: track.id) { $0.style.backgroundOpacity = op } }), range: 0...1, step: 0.05)
                        styleSlider("자간 (글자 간격)", valueText: String(format: "%.1f pt", track.style.letterSpacing), value: Binding(get: { track.style.letterSpacing }, set: { v in editor.updateTrack(id: track.id) { $0.style.letterSpacing = v } }), range: -1...6, step: 0.2)
                        styleSlider("모서리 둥글기", valueText: "\(Int(track.style.cornerRadius.rounded())) pt", value: Binding(get: { track.style.cornerRadius }, set: { v in editor.updateTrack(id: track.id) { $0.style.cornerRadius = v } }), range: 0...28, step: 1)
                    }
                    .padding(.vertical, 4)
                }
                .editorPerspective(atLeast: .standard)

                // 4) 폰트 · 크기 · 위치
                GroupBox("폰트 · 크기 · 위치") {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("트랙 이름", text: Binding(
                            get: { track.name },
                            set: { name in editor.updateTrack(id: track.id) { $0.name = name } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)

                        Picker("폰트", selection: Binding(
                            get: { track.style.fontName },
                            set: { font in editor.updateTrack(id: track.id) { $0.style.fontName = font } }
                        )) {
                            Text("Apple SD Gothic Neo").tag("Apple SD Gothic Neo")
                            Text("AppleMyungjo").tag("AppleMyungjo")
                            Text("Helvetica Neue").tag("Helvetica Neue")
                            Text("Avenir Next").tag("Avenir Next")
                            Text("Hiragino Sans").tag("Hiragino Sans")
                            Text("Menlo").tag("Menlo")
                        }
                        .controlSize(.small)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("글자 크기")
                                Spacer()
                                Text("\(Int(track.style.fontSize.rounded())) pt")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            Slider(
                                value: Binding(
                                    get: { track.style.fontSize },
                                    set: { size in editor.updateTrack(id: track.id) { $0.style.fontSize = size } }
                                ),
                                in: 12...64,
                                step: 1
                            )
                            .controlSize(.mini)
                        }

                        HStack(spacing: 12) {
                            Toggle("굵게", isOn: Binding(
                                get: { track.style.isBold },
                                set: { b in editor.updateTrack(id: track.id) { $0.style.isBold = b } }
                            ))
                            Toggle("기울임", isOn: Binding(
                                get: { track.style.isItalic },
                                set: { i in editor.updateTrack(id: track.id) { $0.style.isItalic = i } }
                            ))
                        }
                        .controlSize(.small)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("세로 위치")
                                Spacer()
                                Text("\(Int((track.style.positionY * 100).rounded()))%")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            Slider(
                                value: Binding(
                                    get: { track.style.positionY },
                                    set: { pos in editor.updateTrack(id: track.id) { $0.style.positionY = pos } }
                                ),
                                in: 0.12...0.94,
                                step: 0.01
                            )
                            .controlSize(.mini)
                        }
                    }
                    .padding(.vertical, 4)
                }

                HStack(spacing: 8) {
                    Button("기본 스타일 복원") {
                        editor.updateTrack(id: track.id) { $0.style = SubtitleRenderStyle() }
                    }
                    .controlSize(.small)
                    if editor.project.subtitleTracks.count > 1 {
                        Button("트랙 삭제", role: .destructive) {
                            editor.deleteSubtitleTrack(id: track.id)
                        }
                        .controlSize(.small)
                    }
                }
                .buttonStyle(.bordered)
            }
        } else {
            ContentUnavailableView("자막 트랙 없음", systemImage: "textformat")
        }
    }

    private func styleSlider(_ title: String, valueText: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text(valueText).monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.caption)
            Slider(value: value, in: range, step: step).controlSize(.mini)
        }
    }

    private var exportInspector: some View {
        @Bindable var editor = editor
        return VStack(alignment: .leading, spacing: 12) {
            Label("내보내기 설정", systemImage: "square.and.arrow.up")
                .font(.headline)

            Picker("출력 방식", selection: $editor.project.exportOptions.mode) {
                ForEach(VideoEditExportMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .controlSize(.small)

            if editor.project.exportOptions.mode == .subtitleOnly {
                Picker("자막 형식", selection: $editor.project.exportOptions.subtitleFileFormat) {
                    ForEach(VideoEditSubtitleFileFormat.allCases) { fmt in
                        Text(fmt.title).tag(fmt)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
            } else {
                if editor.project.exportOptions.mode != .losslessCopyMP4 {
                    Picker("비디오 코덱", selection: $editor.project.exportOptions.codec) {
                        ForEach(VideoEditCodec.allCases) { codec in
                            Text(codec.title).tag(codec)
                        }
                    }
                    .controlSize(.small)
                }
                Toggle("SRT 자막 파일 함께 저장", isOn: $editor.project.exportOptions.alsoSaveSRTSidecar)
                if !editor.project.exportOptions.broadcast.isEnabled {
                    Toggle("대사 음량 자동 정규화 (-16 LUFS)", isOn: $editor.project.exportOptions.normalizeLoudness)
                        .font(.caption)
                        .help("유튜브 기준(-16 LUFS, True Peak -1.5 dBTP)으로 대사 음량을 일정하게 맞춥니다. 방송 규격은 아래 '방송 납품 마스터'를 쓰세요.")
                        .controlSize(.small)
                }
                Group {
                    Divider()
                    BroadcastDeliverySection(editor: editor)
                }
                .editorPerspective(atLeast: .pro)
            }

            Group {
                Divider()
                BroadcastToolsSection(editor: editor)
            }
            .editorPerspective(atLeast: .pro)

            Text(exportModeDescription(editor.project.exportOptions.mode))
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            if editor.isExporting {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: editor.exportProgress)
                    HStack {
                        Text(editor.exportStatusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((editor.exportProgress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                    }
                    Button("내보내기 취소", role: .cancel) {
                        editor.cancelExport()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else {
                Button {
                    editor.exportWithSavePanel()
                } label: {
                    Label("내보내기 시작…", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(editor.project.clips.isEmpty && editor.project.exportOptions.mode != .subtitleOnly)
            }

            if let outputURL = editor.lastExportedURL {
                GroupBox("최근 내보낸 파일") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(outputURL.lastPathComponent)
                            .font(.caption.weight(.medium))
                            .lineLimit(2)
                        HStack(spacing: 8) {
                            Button("Finder에서 보기", systemImage: "finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([outputURL])
                            }
                            if outputURL.pathExtension.lowercased() == "mp4" {
                                Button("감상 모드에서 재생", systemImage: "play.fill") {
                                    appModel.openLibraryVideo(outputURL)
                                    appModel.playLibraryVideo(outputURL)
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func exportModeDescription(_ mode: VideoEditExportMode) -> String {
        switch mode {
        case .burnInMP4:
            "설정한 폰트·크기·색상·배경 그대로 영상 프레임에 자막을 영구 합성합니다. Apple Silicon 하드웨어 가속을 사용합니다."
        case .softSubtitleMP4:
            "플레이어에서 자막을 켜고 끌 수 있는 내장 자막 트랙(mov_text)으로 MP4를 저장합니다."
        case .losslessCopyMP4:
            "속도/음량 변경이 없는 컷·병합을 재인코딩 없이 빠르게 내보냅니다. (배속·페이드 적용 시 자동 인코딩)"
        case .subtitleOnly:
            "편집한 자막 트랙만 SRT, WebVTT 또는 스타일 포함 ASS 파일로 저장합니다."
        }
    }

    private func hexColorBinding(get: @escaping () -> String, set: @escaping (String) -> Void) -> Binding<Color> {
        Binding(
            get: {
                let rgb = SubtitleRenderStyle.parseHexRGB(get())
                return Color(.sRGB, red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255)
            },
            set: { color in
                guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                let r = Int((rgb.redComponent * 255).rounded())
                let g = Int((rgb.greenComponent * 255).rounded())
                let b = Int((rgb.blueComponent * 255).rounded())
                set(String(format: "#%02X%02X%02X", r, g, b))
            }
        )
    }
}

// MARK: - 비주얼 멀티트랙 타임라인

private struct MasterAudioButton: View {
    let editor: VideoEditorModel
    @State private var presented = false

    var body: some View {
        Button("EQ · 음향 효과", systemImage: "slider.vertical.3") {
            editor.pause()
            presented = true
        }
        .help("마스터 믹스 이퀄라이저와 음향 효과 · 원음 비교")
        .sheet(isPresented: $presented) { MasterAudioPanel(editor: editor, effects: editor.project.exportOptions.masterAudio) }
    }
}

private struct MasterAudioPanel: View {
    let editor: VideoEditorModel
    @State var effects: MasterAudioEffects
    @Environment(\.dismiss) private var dismiss
    @State private var sample: AVAudioPlayer?
    @State private var task: Task<Void, Never>?
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("마스터 EQ · 음향 효과", systemImage: "waveform").font(.title2.bold())
                Spacer()
                Menu("프리셋") {
                    ForEach(MasterAudioEffects.Preset.allCases, id: \.rawValue) { preset in
                        Button(preset.rawValue) { effects = MasterAudioEffects(preset) }
                    }
                }.fixedSize()
                Button("초기화") { effects = MasterAudioEffects() }
            }
            Text("전체 믹스에 적용됩니다. 재생 헤드부터 최대 8초를 비교해 듣고, 영상 내보내기에 반영하세요.")
                .foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 20) {
                GroupBox("10밴드 이퀄라이저") {
                    VStack(spacing: 6) {
                        ForEach(MasterAudioEffects.frequencies.indices, id: \.self) { i in
                            let hz = MasterAudioEffects.frequencies[i]
                            level(hz < 1000 ? "\(hz) Hz" : "\(hz/1000) kHz", $effects.bands[i])
                        }
                    }.padding(8)
                }
                VStack(alignment: .leading, spacing: 12) {
                    GroupBox("효과") {
                        VStack(alignment: .leading, spacing: 12) {
                            Toggle("저역 차단 (80 Hz)", isOn: $effects.highPass)
                            Toggle("배경 잡음 감소", isOn: $effects.noiseReduction)
                            Toggle("컴프레서", isOn: $effects.compressor)
                            Toggle("에코", isOn: $effects.echo)
                            Toggle("피크 리미터 (−1 dB)", isOn: $effects.limiter)
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    level("출력", $effects.gain)
                    Text("일반 타임라인 재생은 원음입니다. 효과를 바꾸면 다시 미리 듣기를 눌러 주세요.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.frame(width: 260)
            }
            Divider()
            HStack {
                Button("원음 듣기") { listen(bypass: true) }
                Button("효과 미리 듣기") { listen(bypass: false) }
                Button("정지") { stop() }.disabled(task == nil && sample == nil)
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("적용") {
                    if effects != editor.project.exportOptions.masterAudio {
                        editor.mutateProject { $0.exportOptions.masterAudio = effects }
                        editor.statusMessage = "마스터 음향 설정 저장 · 내보내기에 반영됩니다."
                    }
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary).font(.caption) }
        }
        .padding(20).frame(width: 680)
        .onChange(of: effects) { _, _ in stop() }
        .onDisappear { stop() }
    }

    private func level(_ title: String, _ value: Binding<Double>) -> some View {
        HStack {
            Text(title).frame(width: 48, alignment: .trailing)
            Slider(value: value, in: -12...12, step: 0.5).accessibilityLabel(title)
            Text(String(format: "%+.1f dB", value.wrappedValue)).monospacedDigit().frame(width: 66, alignment: .trailing)
        }.font(.caption)
    }

    private func stop() {
        task?.cancel()
        task = nil
        sample?.stop()
        sample = nil
        message = ""
    }

    private func listen(bypass: Bool) {
        stop()
        message = "믹스 준비 중…"
        var draft = editor.project
        draft.exportOptions.masterAudio = effects
        let time = editor.currentTime
        task = Task {
            let exporter = VideoEditExporter()
            do {
                let data = try await withTaskCancellationHandler {
                    try await exporter.previewMasterAudio(project: draft, at: time, bypass: bypass)
                } onCancel: { Task { await exporter.cancel() } }
                try Task.checkCancellation()
                let player = try AVAudioPlayer(data: data)
                guard player.play() else { throw VideoLingoError.mediaHasNoAudio }
                sample = player
                message = bypass ? "원음 재생 중" : "효과 적용 재생 중"
                try await Task.sleep(for: .seconds(player.duration))
                try Task.checkCancellation()
                stop()
            } catch {
                if !Task.isCancelled { message = error.localizedDescription; task = nil }
            }
        }
    }
}

private struct AITransitionControls: View {
    @Environment(AppModel.self) private var model
    @Bindable var editor: VideoEditorModel
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("LLM 자동 전환", systemImage: "wand.and.stars").font(.headline)
            Group {
                HStack {
                    Toggle("영상 FX", isOn: $editor.aiTransitionOptions.video)
                    Toggle("음향 전환", isOn: $editor.aiTransitionOptions.audio)
                }
                Toggle("기존 전환 유지", isOn: $editor.aiTransitionOptions.preserve)
                Toggle("AI 계획 적용 후 자동 실행", isOn: $editor.aiTransitionsAfterPlan)
                Text("편집용 LLM에 컷 길이, 대본 발췌, 분석된 장면 정보와 브리프를 보내 V1 전환을 결정합니다. 분리 음성은 제외됩니다.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("전체 자동 적용") { editor.applyAITransitions(appModel: model) }
                        .buttonStyle(.borderedProminent)
                    Button("선택 구간") { editor.applyAITransitions(appModel: model, selectedOnly: true) }
                        .disabled(EditTimelineEngine.selectedRange(in: editor.project.clips, ids: editor.selectedClipIDs) == nil)
                }
                .disabled(editor.project.clips.count < 2 || (!editor.aiTransitionOptions.video && !editor.aiTransitionOptions.audio) || editor.pendingAIPlan != nil)
                if editor.pendingAIPlan != nil {
                    Text("계획을 먼저 적용하거나 닫아 주세요.").foregroundStyle(.secondary)
                }
            }.disabled(editor.isRunningAIEdit)
            if compact && editor.isRunningAIEdit {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(editor.aiEditStatusMessage)
                    Button("취소") { editor.cancelAIEdit() }
                }
            }
            if compact, let error = editor.aiEditErrorMessage {
                Text(error).foregroundStyle(.orange).textSelection(.enabled)
            }
            if !editor.aiTransitionReport.isEmpty { Text(editor.aiTransitionReport).foregroundStyle(.secondary) }
        }.font(.caption).controlSize(.small)
    }
}

private extension SourceMark.Rating {
    var color: Color {
        switch self {
        case .favorite: .green
        case .rejected: .red
        case .keyword: .cyan
        }
    }

    var icon: String {
        switch self {
        case .favorite: "star.fill"
        case .rejected: "xmark.circle"
        case .keyword: "tag.fill"
        }
    }
}

private struct SkimPreview: View {
    let skimmer: SourceSkimmer
    var body: some View {
        if let time = skimmer.time, let image = skimmer.frame {
            ZStack(alignment: .bottomLeading) {
                Color.black
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text("V1 원본 · \(VideoEditorModel.formatTimestamp(time))")
                    .font(.caption.monospacedDigit()).padding(6).background(.regularMaterial, in: Capsule()).padding()
            }.allowsHitTesting(false)
        }
    }
}

private struct ReviewRangeOverlay: View {
    let editor: VideoEditorModel
    let pps: CGFloat

    var body: some View {
        ZStack(alignment: .leading) {
            if let range = editor.markedInterval {
                Rectangle().fill(.yellow.opacity(0.14)).overlay { Rectangle().strokeBorder(.yellow, lineWidth: 2) }
                    .frame(width: (range.upperBound - range.lowerBound) * pps).offset(x: range.lowerBound * pps)
            }
            if let a = editor.selectionIn { Rectangle().fill(.yellow).frame(width: 2).offset(x: a * pps) }
            if let b = editor.selectionOut { Rectangle().fill(.yellow).frame(width: 2).offset(x: b * pps) }
            if let time = editor.skimmer.time { Rectangle().fill(.white).frame(width: 2).offset(x: time * pps) }
        }.allowsHitTesting(false)
    }
}

private struct SourceReviewPanel: View {
    let editor: VideoEditorModel
    @State private var tags = ""
    @State private var search = ""
    @State private var rating: SourceMark.Rating?
    @State private var keyword: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let collections = Set(editor.project.sourceMarks.flatMap(\.tags)).sorted()
        let marks = editor.project.sourceMarks.filter { mark in
            (keyword.map { mark.tags.contains($0) } ?? true) &&
            (rating == nil || mark.rating == rating) && (search.isEmpty ||
                URL(fileURLWithPath: mark.path).lastPathComponent.localizedCaseInsensitiveContains(search) ||
                mark.tags.contains(where: { $0.localizedCaseInsensitiveContains(search) }))
        }
        let complete = editor.markedInterval != nil || (editor.selectionIn == nil && editor.selectionOut == nil && !editor.selectedClipIDs.isEmpty)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("구간 선별", systemImage: "star.square").font(.headline)
                Spacer()
                Text("V1 · \(editor.selectedClipIDs.count)개 선택").foregroundStyle(.secondary)
            }
            HStack {
                Button("시작  \(editor.selectionIn.map(VideoEditorModel.formatTimestamp) ?? "⌥I")") { editor.setReviewPoint(start: true) }
                Button("끝  \(editor.selectionOut.map(VideoEditorModel.formatTimestamp) ?? "⌥O")") { editor.setReviewPoint(start: false) }
                Button("구간 해제") { editor.selectionIn = nil; editor.selectionOut = nil }
            }
            TextField("키워드 입력 (쉼표로 구분)", text: $tags).textFieldStyle(.roundedBorder)
            HStack {
                ForEach(SourceMark.Rating.allCases, id: \.self) { value in
                    Button(value.rawValue, systemImage: value.icon) {
                        editor.markSource(value, keywords: tags)
                        tags = ""
                    }.disabled(value == .keyword && tags.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.disabled(!complete)
            Text("구간 미지정 시 선택한 클립 전체에 표시합니다. 겹치는 표시는 교체되며 제외 후보도 재생과 출력에 포함됩니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Picker("필터", selection: $rating) {
                Text("전체").tag(nil as SourceMark.Rating?)
                ForEach(SourceMark.Rating.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                TextField("파일명 또는 키워드로 검색", text: $search).textFieldStyle(.roundedBorder)
                if !collections.isEmpty {
                    Picker("키워드 모음", selection: $keyword) {
                        Text("모든 키워드").tag(nil as String?)
                        ForEach(collections, id: \.self) { tag in Text("#" + tag).tag(Optional(tag)) }
                    }.labelsHidden().frame(width: 125)
                }
                Text("\(marks.count)개").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .onChange(of: collections) { _, tags in
                if let keyword, !tags.contains(keyword) { self.keyword = nil }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if marks.isEmpty { Text("일치하는 구간이 없습니다.").foregroundStyle(.secondary) }
                    ForEach(marks) { mark in
                        HStack {
                            Image(systemName: mark.rating.icon).foregroundStyle(mark.rating.color)
                            VStack(alignment: .leading) {
                                Text(URL(fileURLWithPath: mark.path).lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Text("\(VideoEditorModel.formatTimestamp(mark.start)) – \(VideoEditorModel.formatTimestamp(mark.end))")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                if !mark.tags.isEmpty {
                                    Text(mark.tags.map { "#" + $0 }.joined(separator: " ")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if let p = editor.clipPlacements.first(where: { mark.interval(in: $0) != nil }),
                               let span = mark.interval(in: p) {
                                Button("이동") {
                                    editor.selectClip(p.clip.id, extending: false)
                                    editor.seek(to: span.lowerBound)
                                    dismiss()
                                }
                            } else { Text("V1 밖").font(.caption).foregroundStyle(.secondary) }
                            Button("표시 제거", systemImage: "xmark") {
                                editor.mutateProject { $0.sourceMarks.removeAll { $0.id == mark.id } }
                            }.labelStyle(.iconOnly).help("원본 구간 표시만 제거")
                        }
                        Divider()
                    }
                }
            }.frame(height: 192)
        }.padding(14).controlSize(.small).frame(width: 400)
    }
}

struct TimelineClipTools: View {
    @State private var moreTools=false
    @State private var review = false
    @State private var showAITransitions = false
    let editor: VideoEditorModel
    let onSelectCue: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls.labelStyle(.titleAndIcon)
            controls.labelStyle(.iconOnly)
            HStack(spacing:4) {
                Button("분할",systemImage:"scissors"){editor.splitAtPlayhead()}.help("재생 헤드에서 분할")
                Button("편집 도구 더 보기",systemImage:"ellipsis.circle"){moreTools.toggle()}
                    .help("트림 · 정밀 편집 · 병합 · 자막 · AI 전환")
                    .popover(isPresented:$moreTools) {
                        VStack(alignment:.leading,spacing:8) {
                            Text("클립 편집 도구").font(.headline)
                            controls.labelStyle(.iconOnly)
                        }.padding(12)
                    }
            }.labelStyle(.iconOnly).controlSize(.small)
        }
    }

    private var controls: some View {
        HStack(spacing: 5) {
            Button("분할", systemImage: "scissors") {
                editor.splitAtPlayhead()
            }
            .editorShortcut(editor, "b", modifiers: .command)
            .disabled(editor.project.clips.isEmpty)
            .help("현재 재생 위치에서 클립 분할 (⌘B)")

            Button("자동 컷", systemImage: "scissors.badge.ellipsis") {
                editor.isShowingSceneCutSheet = true
            }
            .disabled(editor.project.clips.isEmpty)
            .help("영상 화면의 장면 전환을 자동 분석해 컷 지점 일괄 분할")
            .editorPerspective(atLeast: .standard)

            Button("구간 선별", systemImage: "star.square") { review.toggle() }
                .popover(isPresented: $review) { SourceReviewPanel(editor: editor) }
                .help("⌥I·⌥O로 구간 지정 · F 즐겨찾기 · X 제외 후보 · U 표시 해제")
                .editorPerspective(atLeast: .pro)
            MasterAudioButton(editor: editor)
                .editorPerspective(atLeast: .standard)
            StudioButton(editor: editor)
                .editorPerspective(atLeast: .pro)
            Button("AI 전환", systemImage: "wand.and.stars") { showAITransitions.toggle() }
                .help("편집용 LLM으로 영상 FX와 음향 전환 자동 적용")
                .popover(isPresented: $showAITransitions) {
                    AITransitionControls(editor: editor, compact: true).padding().frame(width: 310)
                }
                .editorPerspective(atLeast: .standard)

            Menu("정밀 편집", systemImage: "slider.horizontal.3") {
                if let id = editor.selectedClipID { PrecisionEditControls(editor: editor, id: id) }
            }
            .disabled(editor.selectedClipIDs.count != 1)
            .help("클립 하나를 선택해 롤링·슬립·슬라이드 편집")
            .editorPerspective(atLeast: .pro)

            TimelineManualEditTools(editor: editor)
                .editorPerspective(atLeast: .standard)
            // 아이콘만으로는 뜻을 알기 어려워 이름을 늘 보여 줍니다.
            EditorSpeakerMatchButton(editor: editor, title: "화자 맞추기")
                .labelStyle(.titleAndIcon)
                .fixedSize()

            Menu(editor.selectedClipIDs.count > 1 ? "\(editor.selectedClipIDs.count)개 선택" : "컷 붙이기", systemImage: "link") {
                if let selected = editor.selectedClipID,
                   let index = editor.project.clips.firstIndex(where: { $0.id == selected }) {
                    if editor.selectedClipIDs.count > 1 { ClipSelectionActions(editor: editor, id: selected) }
                    CutJoinActions(editor: editor, index: index)
                    Divider()
                }
                Button("자동 컷 모두 붙이기") { editor.rejoinCuts(.automatic) }
                Button("연속된 컷 모두 붙이기") { editor.rejoinCuts(.continuous) }
            }
            .fixedSize()
            .disabled(editor.project.clips.count < 2)
            .help("Shift+클릭으로 범위를 선택한 뒤 우클릭해 병합할 수 있습니다. 자동 컷을 붙이면 함께 생성한 전환도 제거됩니다.")
            .editorPerspective(atLeast: .standard)

            Button("앞 자르기", systemImage: "arrow.right.to.line") {
                editor.trimStartToPlayhead()
            }
            .editorShortcut(editor, "[", modifiers: .command)
            .disabled(editor.project.clips.isEmpty)
            .help("현재 위치 이전 구간을 트림해 제거 (⌘[)")

            Button("뒤 자르기", systemImage: "arrow.left.to.line") {
                editor.trimEndToPlayhead()
            }
            .editorShortcut(editor, "]", modifiers: .command)
            .disabled(editor.project.clips.isEmpty)
            .help("현재 위치 이후 구간을 트림해 제거 (⌘])")

            Button("자막 추가", systemImage: "plus.bubble") {
                editor.addCueAtPlayhead()
                onSelectCue()
            }
            .editorShortcut(editor, "t", modifiers: [.command, .shift])
            .help("현재 재생 위치에 자막 추가 (⌘⇧T)")

            Button("선택 삭제", systemImage: "trash") {
                editor.deleteSelectedItem()
            }
            .labelStyle(.iconOnly)
            .editorShortcut(editor, .delete, modifiers: .command)
            .disabled(
                editor.selectedCueID == nil &&
                editor.selectedOverlayID == nil &&
                editor.selectedAudioTrackID == nil &&
                (editor.selectedClipID == nil || editor.project.clips.count <= 1)
            )
            .help("선택한 자막·오버레이·오디오·클립 삭제 (⌫ / ⌘⌫)")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }
}

private struct EditorTimelineView: View {
    let editor: VideoEditorModel
    /// 처음 들어올 때는 트랙부터 보이고 도구 막대는 나눠서 채웁니다.
    let showsMenus: Bool
    let showsTools: Bool
    let showsClipTools: Bool
    let onSelectCue: () -> Void
    let onSelectClip: () -> Void
    let onSelectBGM: () -> Void

    @State private var showChannels = false
    @State private var showAudioMixer = false
    @SettingStorage(TimelinePlayheadFollower.storageKey) private var followPlayhead = true
    @State private var visiblePixels: ClosedRange<CGFloat> = 0...2048
    @State private var isBGMDropTargeted = false
    /// 눈금자에서 구간을 끌기 시작한 시각입니다.
    @State private var rangeAnchor: Double?
    @State private var targetedAudioLaneID: UUID?
    @State private var targetedSubtitleTrackID: UUID?
    private let trackHeaderWidth: CGFloat = 132

    /// 이 영상 트랙만 미리보기에 보이기(다시 누르면 모두 보기).
    private func soloButton(_ track: EditorFocusedTrack, name: String) -> some View {
        let on = editor.soloVideoTrack == track && editor.soloVideoTrackName != nil
        return Button(on ? "\(name)만 보기 끄기" : "\(name)만 보기", systemImage: on ? "s.square.fill" : "s.square") {
            editor.toggleSoloVideoTrack(track)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(on ? Color.yellow : Color.secondary)
        .help(on ? "\(name)만 보기 끄기 — 모든 영상 트랙 보기" : "미리보기에서 \(name)만 보기(솔로) · 내보내기에는 영향 없음")
    }
    private let rulerHeight: CGFloat = 24
    @SettingStorage("desk.v1Height") private var rowHeight = 56.0
    private var videoLaneHeight: CGFloat { rowHeight }
    private let subtitleLaneHeight: CGFloat = 34
    @SettingStorage("desk.audioHeight") private var bgmLaneHeight = 36.0

    var body: some View {
        @Bindable var editor = editor
        let layers = Array(editor.displayedVideoLanes.enumerated().reversed())
        let audio = Array(editor.displayedAudioLanes.enumerated())
        let totalDuration = max(10, editor.duration)
        let minPPS = editor.minPixelsPerSecond
        // Metal/CoreAnimation 최대 텍스처 한도(16,384px) 이내로 안전하게 제한해 장시간 영상에서도 60fps 유지
        let maxSafePPS = max(minPPS, 15_000.0 / totalDuration)
        let effectivePPS = CGFloat(min(maxSafePPS, max(minPPS, editor.pixelsPerSecond)))
        let contentWidth = max(600, min(15_600, CGFloat(totalDuration) * effectivePPS + 80))

        VStack(spacing: 0) {
            // 트랙과 함께 스크롤되지 않는 편집 도구 및 확대·축소 바
            HStack(spacing: 10) {
                if showsMenus {
                Button("채널 관리", systemImage: "slider.horizontal.3") { showChannels = true }
                Toggle(isOn: Binding(get: { editor.showsTrackMonitor }, set: { _ in editor.toggleTrackMonitor() })) {
                    Label("트랙 동시 보기", systemImage: "square.grid.2x2")
                }
                .toggleStyle(.button)
                .help("미리보기를 V1·V2·V3… 트랙별 칸으로 나눠 동시에 보기 · 칸을 누르면 그 트랙만 크게")
                Button("오디오 믹서", systemImage: "slider.vertical.3") { showAudioMixer.toggle() }
                MediaReadCacheBadge()
                    .help("여러 영상(V1·V2·V3…) 소리를 트랙별로 섞기 — 볼륨·음소거·솔로·프리셋")
                    .popover(isPresented: $showAudioMixer, arrowEdge: .bottom) { VideoAudioMixerPanel(editor: editor) }
                    .controlSize(.small)
                    .help("영상 V2 이상과 오디오 A2 이상 채널을 추가하고 개별 조절합니다.")
                    .sheet(isPresented: $showChannels) { EditorChannelManager(editor: editor) }

                Divider().frame(height: 14)

                Menu("트랙 추가", systemImage: "plus") {
                    Button("빈 영상 트랙 추가 (V2/V3…)") { editor.addEmptyVideoLane() }
                    Button("빈 오디오 트랙 추가 (A2/A3…)") { editor.addEmptyAudioLane() }
                    Divider()
                    Button("영상 파일 바로 올리기…") { editor.addOverlayClipWithPanel() }
                    Button("오디오 파일 바로 올리기…") { editor.chooseAudioLayers() }
                    Button("자막 파일…") { editor.importSubtitleFileWithPanel() }
                }
                .fixedSize()
                .controlSize(.small)
                .help("V2/V3 영상 트랙과 A2/A3 오디오 트랙을 추가하거나 파일을 바로 올립니다.")

                Button("+V") { editor.addEmptyVideoLane() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("타임라인에 새 영상 트랙(V2, V3…) 추가")

                Button("+A") { editor.addEmptyAudioLane() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("타임라인에 새 오디오 트랙(A2, A3…) 추가")

                Menu {
                    Section("타임라인 최대 영상 수 (기본 24개 · 무제한 가능)") {
                        ForEach([12, 24, 48, 96, 0], id: \.self) { limit in
                            let label = limit == 0 ? "무제한 (∞ · 사실상 제한 없음)" : (limit == 24 ? "24개 (기본값)" : "\(limit)개")
                            Button {
                                editor.timelineMaxVideoLimit = limit
                                editor.statusMessage = limit == 0
                                    ? "타임라인 최대 영상 수를 무제한(∞)으로 변경했습니다."
                                    : "타임라인 최대 영상 수를 \(limit)개로 설정했습니다."
                            } label: {
                                if editor.timelineMaxVideoLimit == limit {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("채널 관리에서 직접 숫자 지정…") { showChannels = true }
                } label: {
                    Text(editor.timelineVideoLimitBadge)
                        .font(.caption2.monospacedDigit())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("현재 타임라인 영상 수 / 최대 허용 수 (클릭해 24개 기본값 ↔ 무제한 전환)")
                }

                if showsTools {
                Toggle("스키밍", systemImage: "cursorarrow.motionlines", isOn: Binding(
                    get: { editor.skimmer.enabled }, set: { editor.skimmer.enabled = $0 }
                ))
                .toggleStyle(.button).controlSize(.small).labelStyle(.iconOnly)
                .disabled(editor.previewLayoutMode != .single)
                .help("스키밍 · 일시 정지 후 V1 위에서 마우스를 움직여 원본 화면 미리 보기")

                Toggle(isOn: $editor.snapEnabled) {
                    Label("스냅", systemImage: "magnet")
                        .font(.caption)
                }
                .toggleStyle(.button)
                .controlSize(.mini)
                .help("클립 경계·플레이헤드·인접 자막에 자석 정렬")

                Divider().frame(height: 14)
                LaneLocks(editor:editor)
                Toggle("범위 선택",systemImage:"rectangle.dashed",isOn:$editor.sweepMode).toggleStyle(.button).labelStyle(.iconOnly).help("V1 위를 드래그해 여러 클립 선택 · ⇧로 추가")
                Group {
                    if showsClipTools { ContextTools(editor:editor,onSelectCue:onSelectCue) }
                }
                // 오른쪽 빈칸(Spacer)보다 먼저 폭을 받아야 편집 아이콘이 '더 보기'로 접히지 않습니다.
                .layoutPriority(1)
                Menu {
                    Toggle("키프레임 표시",isOn:$editor.showKeys)
                    Toggle("구간 표시·분석한 박자에 스냅",isOn:$editor.snapToAnalysis)
                    ForEach([30,48,76],id:\.self){ h in Button("오디오 높이 · "+String(h)) {bgmLaneHeight=Double(h)} }
                    ForEach([46,72,106],id:\.self){ h in Button("V1 높이 · "+String(h)) {rowHeight=Double(h)} }
                    Divider()
                    Text("핀치 / ⌥ 휠 · 포인터 중심 확대")
                    Text("⇧ 휠 / 가운데 버튼 드래그 · 이동")
                    Text("⌥ 드래그 · V1 복제")
                    Text("⌘ 클릭 · 개별 선택")
                    Text("⇧ 눈금자 클릭 · 박자와 경계 스냅")
                } label:{Image(systemName:"computermouse")}.fixedSize().help("타임라인 표시와 제스처")
                Divider().frame(height: 14)
                Spacer()
                HStack(spacing: 4) {
                    Toggle(isOn: $followPlayhead) {
                        Label("재생 따라가기", systemImage: "arrow.right.to.line.compact")
                    }
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .controlSize(.mini)
                    .help(followPlayhead ? "재생 중 빨간 선을 화면 가운데쯤에 유지(켜짐)" : "재생 중 타임라인 자동 스크롤 끔")
                    Button("전체 맞춤") {
                        editor.fitTimelineToView()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("영상 전체 길이가 타임라인에 한눈에 들어오도록 자동 맞춤")

                    Button("축소", systemImage: "minus.magnifyingglass") {
                        editor.zoomTimeline(byFactor: 0.72)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .editorShortcut(editor, "-", modifiers: .command)
                    .help("타임라인 축소 (⌘-)")

                    Slider(value: $editor.pixelsPerSecond, in: minPPS...max(minPPS + 0.1, min(140, maxSafePPS)))
                        .frame(minWidth:55,idealWidth:95,maxWidth:110)
                        .controlSize(.mini)

                    Button("확대", systemImage: "plus.magnifyingglass") {
                        editor.zoomTimeline(byFactor: 1.35)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .editorShortcut(editor, "=", modifiers: .command)
                    .help("타임라인 확대 (⌘+)")
                }
                } else {
                    Spacer()
                }
            }
            .frame(minHeight: 22)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)

            Divider()

            ScrollView(.vertical) {
                HStack(alignment: .top, spacing: 0) {
                    // 왼쪽 트랙 라벨 고정 열
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: rulerHeight)
                        Divider()
                        ForEach(layers, id: \.element.id) { index, layer in
                            let isHidden = !layer.items.isEmpty && layer.items.allSatisfy { $0.videoHidden == true }
                            HStack(spacing: 4) {
                                Button(isHidden ? "영상 표시" : "영상 숨기기", systemImage: isHidden ? "eye.slash" : "eye") {
                                    editor.toggleVideoLane(layer)
                                }
                                .buttonStyle(.borderless).labelStyle(.iconOnly).controlSize(.small)
                                .disabled(layer.items.isEmpty)
                                Text("V\(index + 2)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.teal)
                                    .fixedSize()
                                soloButton(.videoOverlay(layer.id), name: "V\(index + 2)")
                                Spacer(minLength: 0)
                                Button("영상 추가", systemImage: "plus.circle") {
                                    editor.addOverlayClipWithPanel(lane: layer.id)
                                }
                                .buttonStyle(.borderless).labelStyle(.iconOnly).controlSize(.small)
                                .help("V\(index + 2) 트랙에 영상·이미지 추가")
                                Menu {
                                    Button("V\(index + 2)에 영상·이미지 추가…") { editor.addOverlayClipWithPanel(lane: layer.id) }
                                    if !layer.items.isEmpty {
                                        VideoLaneActions(editor: editor, lane: layer)
                                    }
                                    Divider()
                                    Button("트랙 삭제", role: .destructive) { editor.removeVideoLaneIncludingEmpty(layer.id) }
                                } label: { Image(systemName: "ellipsis.circle") }
                                    .menuIndicator(.hidden).buttonStyle(.borderless).controlSize(.small).fixedSize()
                            }
                            .padding(.horizontal, 8)
                            .frame(width: trackHeaderWidth, height: 34, alignment: .leading)
                            .background(editor.focusedTrack == .videoOverlay(layer.id) ? Color.accentColor.opacity(0.14) : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                editor.focusedTrack = .videoOverlay(layer.id)
                                editor.selectedOverlayID = layer.items.first?.id
                                onSelectClip()
                            }
                            .contextMenu {
                                Button("V\(index + 2) 트랙에 영상·이미지 추가…") { editor.addOverlayClipWithPanel(lane: layer.id) }
                                if !layer.items.isEmpty {
                                    Button("표시 / 숨김 (V)") { editor.toggleVideoLane(layer) }
                                }
                                Divider()
                                Button("트랙 삭제", role: .destructive) { editor.removeVideoLaneIncludingEmpty(layer.id) }
                            }
                            .help(layer.items.map(\.displayName).joined(separator: "\n"))
                            Divider()
                        }
                        if !editor.project.graphicLayers.isEmpty || editor.desk == .graphics {
                            Button("G1 · 그래픽") { editor.desk = .graphics; editor.showInspector = true }
                                .buttonStyle(.plain).font(.caption.bold()).foregroundStyle(.teal).frame(height: GraphicRows(editor.project.graphicLayers).height)
                            Divider()
                        }
                        // FX · 화면 전환 효과 전용 트랙 헤더
                        let activeTransitionCount = editor.project.clips.filter { $0.transitionIn.isActive }.count
                        HStack(spacing: 5) {
                            Image(systemName: "wand.and.stars")
                                .font(.caption2)
                                .foregroundStyle(editor.focusedTrack == .transitionTrack ? Color.indigo : (activeTransitionCount > 0 ? Color.purple : .secondary))
                            Text("FX · 전환")
                                .font(.caption2.weight(editor.focusedTrack == .transitionTrack ? .semibold : .medium))
                            Spacer(minLength: 2)
                            if activeTransitionCount > 0 {
                                Text("\(activeTransitionCount)")
                                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.indigo.opacity(0.22), in: Capsule())
                                    .foregroundStyle(Color.indigo)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(width: trackHeaderWidth, height: 30, alignment: .leading)
                        .background(editor.focusedTrack == .transitionTrack ? Color.indigo.opacity(0.16) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editor.focusedTrack = .transitionTrack
                            if editor.selectedClipID == nil {
                                editor.selectedClipID = editor.project.clips.first?.id
                            }
                            onSelectClip()
                        }
                        .contextMenu {
                            AudioJoinMenu(editor: editor, id: nil).disabled(editor.project.clips.count < 2)
                            Divider()
                            Button("모든 경계에 크로스 디졸브 적용", systemImage: "circle.lefthalf.filled") {
                                editor.applyTransitionToAllClips(VideoClipTransition(type: .crossDissolve, duration: 0.6))
                            }
                            Button("모든 경계에 암전(블랙) 적용", systemImage: "moon.fill") {
                                editor.applyTransitionToAllClips(VideoClipTransition(type: .fadeToBlack, duration: 0.6))
                            }
                            Button("모든 경계에 화이트 플래시 적용", systemImage: "sun.max.fill") {
                                editor.applyTransitionToAllClips(VideoClipTransition(type: .fadeToWhite, duration: 0.5))
                            }
                            Button("모든 경계에 모션 블러 적용", systemImage: "wind") {
                                editor.applyTransitionToAllClips(VideoClipTransition(type: .hBlur, duration: 0.5))
                            }
                            Divider()
                            Button("모든 전환 효과 해제", systemImage: "trash", role: .destructive) {
                                editor.applyTransitionToAllClips(VideoClipTransition(type: .none))
                            }
                        }
                        .help("영상·음향 전환 — 경계의 + 또는 전환 블록을 우클릭하세요. 청록색 표시는 음향 전환입니다.")
                        Divider()
                        HStack(spacing: 5) {
                            Image(systemName: editor.lockedLanes.contains(.mainVideo) ? "lock.fill":"film")
                                .foregroundStyle(editor.focusedTrack == .mainVideo ? Color.accentColor : .secondary)
                            Text("V1 · A1")
                                .font(.caption.weight(editor.focusedTrack == .mainVideo ? .semibold : .medium))
                                .fixedSize()
                            soloButton(.mainVideo, name: "V1")
                            Spacer(minLength: 2)
                            Button {
                                editor.toggleAllV1Mute()
                            } label: {
                                Image(systemName: editor.isAllV1Muted ? "speaker.slash.fill" : "speaker.wave.2")
                                    .font(.caption2)
                                    .foregroundStyle(editor.isAllV1Muted ? Color.orange : Color.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(editor.isAllV1Muted ? "V1 원본 오디오 음소거 해제 (M)" : "V1 원본 오디오 전체 음소거 (M)")
                        }
                        .padding(.horizontal, 10)
                        .frame(width: trackHeaderWidth, height: videoLaneHeight, alignment: .leading)
                        .background(editor.focusedTrack == .mainVideo ? Color.accentColor.opacity(0.14) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editor.focusedTrack = .mainVideo
                            if editor.selectedClipID == nil { editor.selectedClipID = editor.project.clips.first?.id }
                            onSelectClip()
                        }
                        .contextMenu {
                            Button("클립 추가…", systemImage: "plus.rectangle.on.rectangle") { editor.addClipsWithPanel() }
                            Button("현재 위치에서 분할 (B)", systemImage: "scissors") { editor.splitAtPlayhead() }
                                .disabled(editor.project.clips.isEmpty)
                            Button(editor.isAllV1Muted ? "V1 오디오 음소거 해제 (M)" : "V1 오디오 전체 음소거 (M)",
                                   systemImage: editor.isAllV1Muted ? "speaker.wave.2" : "speaker.slash") {
                                editor.toggleAllV1Mute()
                            }
                            Divider()
                            Button("타임라인 전체 맞추기 (0)", systemImage: "arrow.up.left.and.arrow.down.right") {
                                editor.fitTimelineToView()
                            }
                        }
                        Divider()
                        ForEach(audio, id: \.element.id) { index, track in
                            HStack(spacing: 2) {
                                AudioTrackHeader(editor: editor, index: index, lane: track)
                                Button("오디오 추가", systemImage: "plus.circle") {
                                    editor.chooseAudioLayers(lane: track.id)
                                }
                                .buttonStyle(.borderless).labelStyle(.iconOnly).controlSize(.small)
                                .help("A\(index + 2) 트랙에 오디오·효과음 추가")
                                .padding(.trailing, 6)
                            }
                            .frame(width: trackHeaderWidth, height: bgmLaneHeight)
                            .background(editor.focusedTrack == .audioLane(track.id) ? Color.accentColor.opacity(0.14) : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                editor.focusedTrack = .audioLane(track.id)
                                editor.selectedAudioTrackID = track.items.first?.id
                                onSelectBGM()
                            }
                            .contextMenu {
                                Button("A\(index + 2) 트랙에 오디오 추가…") { editor.chooseAudioLayers(lane: track.id) }
                                Divider()
                                Button("트랙 삭제", role: .destructive) { editor.removeAudioLaneIncludingEmpty(track.id) }
                            }
                            Divider()
                        }
                        ForEach(editor.project.subtitleTracks) { track in
                            let isSubFocused = editor.focusedTrack == .subtitleTrack(track.id) || editor.selectedTrack?.id == track.id
                            HStack(spacing: 4) {
                                Button {
                                    editor.updateTrack(id: track.id) { $0.isVisible.toggle() }
                                } label: {
                                    Image(systemName: track.isVisible ? "eye.fill" : "eye.slash")
                                        .font(.caption2)
                                        .foregroundStyle(track.isVisible ? Color.accentColor : Color.secondary)
                                }
                                .buttonStyle(.plain)
                                Text(track.name)
                                    .font(.caption2.weight(isSubFocused ? .semibold : .regular))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .padding(.horizontal, 8)
                            .frame(width: trackHeaderWidth, height: subtitleLaneHeight, alignment: .leading)
                            .background(isSubFocused ? Color.accentColor.opacity(0.14) : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                editor.focusedTrack = .subtitleTrack(track.id)
                                editor.selectedTrackID = track.id
                            }
                            .contextMenu {
                                Button("현재 위치에 자막 추가 (C)", systemImage: "plus.bubble") {
                                    editor.selectedTrackID = track.id
                                    editor.addCueAtPlayhead()
                                }
                                Button(track.isVisible ? "트랙 숨기기 (V)" : "트랙 표시 (V)", systemImage: track.isVisible ? "eye.slash" : "eye") {
                                    editor.updateTrack(id: track.id) { $0.isVisible.toggle() }
                                }
                                Divider()
                                Button("싱크 +0.1초 이동") {
                                    editor.selectedTrackID = track.id
                                    editor.shiftSelectedTrack(by: 0.1)
                                }
                                Button("싱크 -0.1초 이동") {
                                    editor.selectedTrackID = track.id
                                    editor.shiftSelectedTrack(by: -0.1)
                                }
                                Button("겹침 자동 정리") {
                                    editor.selectedTrackID = track.id
                                    editor.resolveOverlapsInSelectedTrack()
                                }
                                Divider()
                                Button("트랙 복제", systemImage: "plus.square.on.square") {
                                    editor.duplicateSubtitleTrack(id: track.id)
                                }
                                Button("트랙 삭제", systemImage: "trash", role: .destructive) {
                                    editor.deleteSubtitleTrack(id: track.id)
                                }
                                .disabled(editor.project.subtitleTracks.count <= 1)
                            }
                            Divider()
                        }
                        HStack(spacing: 4) {
                            Image(systemName: "music.note")
                                .font(.caption2)
                                .foregroundStyle(editor.project.bgmTrack != nil ? .purple : .secondary)
                            Text("BGM")
                                .font(.caption2.weight(editor.focusedTrack == .bgm ? .semibold : .medium))
                                .foregroundStyle(editor.project.bgmTrack != nil ? .primary : .secondary)
                            Spacer(minLength: 2)
                            if let bgm = editor.project.bgmTrack {
                                Button {
                                    editor.mutateProject(rebuildComposition: true) { $0.bgmTrack?.isMuted.toggle() }
                                } label: {
                                    Image(systemName: bgm.isMuted ? "speaker.slash.fill" : "speaker.wave.2")
                                        .font(.caption2)
                                        .foregroundStyle(bgm.isMuted ? Color.orange : Color.secondary)
                                }
                                .buttonStyle(.plain)
                                .help(bgm.isMuted ? "BGM 음소거 해제 (M)" : "BGM 음소거 (M)")
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(width: trackHeaderWidth, height: bgmLaneHeight, alignment: .leading)
                        .background(editor.focusedTrack == .bgm ? Color.accentColor.opacity(0.14) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editor.focusedTrack = .bgm
                            onSelectBGM()
                        }
                        .contextMenu {
                            Button("BGM 파일 선택…", systemImage: "music.note.list") {
                                editor.chooseBGMTrackWithPanel()
                                onSelectBGM()
                            }
                            if editor.project.bgmTrack != nil {
                                Button(editor.project.bgmTrack?.isMuted == true ? "BGM 음소거 해제 (M)" : "BGM 음소거 (M)",
                                       systemImage: editor.project.bgmTrack?.isMuted == true ? "speaker.wave.2" : "speaker.slash") {
                                    editor.mutateProject(rebuildComposition: true) { $0.bgmTrack?.isMuted.toggle() }
                                }
                                Divider()
                                Button("BGM 제거", systemImage: "trash", role: .destructive) {
                                    editor.mutateProject(rebuildComposition: true) { $0.bgmTrack = nil }
                                    editor.statusMessage = "BGM 트랙을 제거했습니다."
                                }
                            }
                        }
                        Divider()
                        Spacer(minLength: 0)
                    }
                    .frame(width: trackHeaderWidth)
                    .background(Color(nsColor: .controlBackgroundColor))

                    Divider()

                    // 오른쪽 스크롤 가능한 타임라인 캔버스
                    ScrollView(.horizontal) {
                        ZStack(alignment: .topLeading) {
                            VStack(alignment: .leading, spacing: 0) {
                                timelineRuler(totalDuration: totalDuration, pps: effectivePPS, width: contentWidth)
                                    .dropDestination(for: URL.self) { urls, point in
                                        editor.acceptFiles(urls, at: point.x / effectivePPS, lane: .overlay)
                                    }
                                Divider()
                                ForEach(layers, id: \.element.id) { index, layer in
                                    EditorOverlayTimelineLane(
                                        editor: editor,
                                        pixelsPerSecond: Double(effectivePPS),
                                        contentWidth: contentWidth,
                                        onSelectOverlay: { _ in onSelectClip() },
                                        visiblePixels: visiblePixels,
                                        lane: layer
                                    )
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                                        editor.videoRowFrames[layer.id] = frame
                                    }
                                    .onDisappear { editor.videoRowFrames[layer.id] = nil }
                                    .overlay {
                                        if editor.hoveredVideoRow == layer.id {
                                            Rectangle().strokeBorder(Color.accentColor, lineWidth: 2)
                                                .background(Color.accentColor.opacity(0.18)).allowsHitTesting(false)
                                        }
                                    }
                                    .modifier(TimelineVideoDestination(editor: editor, lane: layer.id, number: index + 2, pps: effectivePPS))
                                    Divider()
                                }
                                if !editor.project.graphicLayers.isEmpty || editor.desk == .graphics {
                                    GraphicLane(editor: editor, pps: effectivePPS, width: contentWidth)
                                    Divider()
                                }
                                EditorTransitionTimelineLane(
                                    editor: editor,
                                    pps: effectivePPS,
                                    width: contentWidth,
                                    height: 30,
                                    visiblePixels:visiblePixels,
                                    onSelectClip: onSelectClip
                                )
                                Divider()
                                videoClipLane(pps: effectivePPS, width: contentWidth)
                                Divider()
                                ForEach(audio, id: \.element.id) { _, track in
                                    audioLane(track, pps: effectivePPS, width: contentWidth)
                                    Divider()
                                }
                                ForEach(editor.project.subtitleTracks) { track in
                                    subtitleLane(track: track, pps: effectivePPS, width: contentWidth)
                                    Divider()
                                }
                                bgmLane(pps: effectivePPS, width: contentWidth)
                                Divider()
                                Spacer(minLength: 8)
                            }
                            .frame(width: contentWidth, alignment: .topLeading)

                            // 자석 스냅 가이드선
                            if let snapTime = editor.activeSnapGuideTime {
                                Rectangle()
                                    .fill(Color.yellow)
                                    .frame(width: 1.5)
                                    .frame(maxHeight: .infinity)
                                    .offset(x: CGFloat(snapTime) * effectivePPS)
                                    .allowsHitTesting(false)
                            }

                            TimelinePlayheadFollower(editor: editor, pps: effectivePPS)
                                .frame(width: 2)
                                .frame(maxHeight: .infinity)
                                .allowsHitTesting(false)
                        }
                        .background(TimelinePointer(editor:editor,pps:effectivePPS,maximum:min(140,maxSafePPS)))
                    }
                    .onScrollGeometryChange(for: ClosedRange<CGFloat>.self) { geometry in
                        // Prefetch adjacent clips and update only when crossing a 256 pt boundary.
                        let rect = geometry.visibleRect
                        guard !rect.isEmpty, rect.minX.isFinite, rect.maxX.isFinite else { return 0...2048 }
                        let left = floor(rect.minX / 256) * 256 - 256
                        let right = ceil(rect.maxX / 256) * 256 + 256
                        return left...right
                    } action: { _, range in
                        visiblePixels = range
                    }
                }
            }
        }
    }

    private func timelineRuler(totalDuration: TimeInterval, pps: CGFloat, width: CGFloat) -> some View {
        // 최소 68pt 이상 간격을 확보하도록 동적 눈금 간격 계산 (1초 ~ 20분)
        let candidates: [TimeInterval] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1200]
        let stepSeconds = candidates.first { CGFloat($0) * pps >= 68 } ?? 1200
        let visRange = visiblePixels

        return Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(nsColor: .controlBackgroundColor).opacity(0.6)))
            let ticks = EditTimelineEngine.rulerTicks(
                duration: totalDuration, step: stepSeconds, pixelsPerSecond: Double(pps), visibleFrom: Double(visRange.lowerBound))
            let tickColor = Color.secondary.opacity(0.42)
            for i in ticks {
                let sec = Double(i) * stepSeconds
                let x = CGFloat(sec) * pps
                if x > min(size.width, visRange.upperBound + 80) { break }
                context.fill(Path(CGRect(x: x, y: size.height - 6, width: 1, height: 6)), with: .color(tickColor))
                let label = Text(VideoEditorModel.formatTimestamp(sec))
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.secondary)
                context.draw(label, at: CGPoint(x: x + 3, y: 2), anchor: .topLeading)
            }
        }
        .frame(width: width, height: rulerHeight, alignment: .leading)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let target = max(0, Double(value.location.x / pps))
                    // ⌥를 누르고 끌면 재생 위치 대신 구간을 정합니다.
                    if rangeAnchor != nil || (abs(value.translation.width) > 2 && NSEvent.modifierFlags.contains(.option)) {
                        let anchor = rangeAnchor ?? max(0, Double(value.startLocation.x / pps))
                        rangeAnchor = anchor
                        editor.selectionIn = min(anchor, target)
                        editor.selectionOut = min(editor.duration, max(anchor, target))
                        return
                    }
                    editor.seek(to: target, exact: false)
                }
                .onEnded { value in
                    if rangeAnchor != nil { rangeAnchor = nil; return }
                    let target = max(0, Double(value.location.x / pps))
                    let snapped = NSEvent.modifierFlags.contains(.shift) ? editor.snapTimelineTime(target,includePlayhead:false) : target
                    editor.seek(to:snapped,exact:true)
                    editor.clearSnapGuide()
                }
        )
        .overlay(alignment: .leading) { TimelineRangeBand(editor: editor, pps: pps) }
        .help("끌어서 재생 위치 이동 · ⌥ 누르고 끌어 구간 지정")
    }

    private func videoClipLane(pps: CGFloat, width: CGFloat) -> some View {
        let scale = max(pps, 0.001)
        let placements = EditTimelineEngine.visiblePlacements(editor.clipPlacements,
            in: (visiblePixels.lowerBound / scale)...(visiblePixels.upperBound / scale))
        return ZStack(alignment: .leading) {
            Color(nsColor: .underPageBackgroundColor).opacity(0.5)
            ForEach(placements, id: \.clip.id) { placement in
                VideoClipBlockView(
                    editor: editor,
                    placement: placement,
                    pps: pps,
                    laneHeight: videoLaneHeight,
                    onSelectClip: onSelectClip
                )
            }
        }
        .frame(width: width, height: videoLaneHeight, alignment: .leading)
        .overlay { PlanGhost(editor:editor,pps:pps) }
        .overlay { if editor.sweepMode {RangeSweep(editor:editor,pps:pps)} }
        .overlay(alignment: .leading) { ReviewRangeOverlay(editor: editor, pps: pps) }
        .onContinuousHover { phase in
            guard editor.skimmer.enabled else { return }
            if case .active(let point) = phase, !editor.isPlaying, editor.previewLayoutMode == .single,
               NSEvent.pressedMouseButtons == 0 {
                editor.skimmer.hover(point.x / pps, placements: editor.clipPlacements)
            } else { editor.skimmer.stop() }
        }
        .onDisappear { editor.skimmer.stop() }
        .modifier(TimelineVideoDestination(editor: editor, lane: nil, number: 1, pps: pps))
    }

    private func subtitleLane(track: EditableSubtitleTrack, pps: CGFloat, width: CGFloat) -> some View {
        let overlappingIDs = editor.overlappingCueIDs(for: track)
        let isSelectedTrack = editor.selectedTrack?.id == track.id
        let selectedCue = isSelectedTrack ? track.cues.first(where: { $0.id == editor.selectedCueID }) : nil
        let visRange = visiblePixels

        return ZStack(alignment: .leading) {
            // 뷰포트 범위(visiblePixels) 안의 자막만 단일 Canvas로 렌더링해 수천 개 자막에서도 60fps를 유지합니다.
            Canvas { context, size in
                context.fill(
                    Path(CGRect(origin: .zero, size: size)),
                    with: .color(Color(nsColor: .underPageBackgroundColor).opacity(0.25))
                )
                let blockH = max(14, size.height - 8)
                let blockY: CGFloat = 4
                let normalColor = Color.teal.opacity(0.68)
                let overlapColor = Color.red.opacity(0.72)

                for cue in track.cues {
                    if cue.id == selectedCue?.id { continue }
                    let x = CGFloat(cue.startTime) * pps
                    if x > min(size.width, visRange.upperBound + 80) { break }
                    let w = max(2, CGFloat(cue.duration) * pps - 1)
                    if x + w < visRange.lowerBound - 80 { continue }
                    let rect = CGRect(x: x, y: blockY, width: w, height: blockH)
                    let radius = min(4, w * 0.25)
                    let path = Path(roundedRect: rect, cornerRadius: radius)
                    context.fill(path, with: .color(overlappingIDs.contains(cue.id) ? overlapColor : normalColor))

                    if w >= 42 {
                        let clippedRect = CGRect(x: x + 5, y: blockY + 4, width: w - 10, height: blockH - 6)
                        context.drawLayer { layerCtx in
                            layerCtx.clip(to: Path(clippedRect))
                            let text = Text(cue.text)
                                .font(.caption2)
                                .foregroundStyle(.white)
                            layerCtx.draw(text, at: CGPoint(x: clippedRect.minX, y: clippedRect.midY), anchor: .leading)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                let tapTime = max(0, Double(location.x / pps))
                editor.selectedTrackID = track.id
                if let hit = track.cues.first(where: { tapTime >= $0.startTime && tapTime <= $0.endTime })
                    ?? track.cues.min(by: { abs($0.startTime - tapTime) < abs($1.startTime - tapTime) }) {
                    editor.selectedCueID = hit.id
                    editor.seek(to: hit.startTime, exact: true)
                    onSelectCue()
                }
            }

            // 드래그·리사이즈 핸들은 현재 선택된 자막 1개에만 마운트해 레이아웃 비용을 O(1)로 유지합니다.
            if let selectedCue {
                TimelineSubtitleBlock(
                    editor: editor,
                    trackID: track.id,
                    cue: selectedCue,
                    pps: pps,
                    laneHeight: subtitleLaneHeight,
                    isSelected: true,
                    isOverlapping: overlappingIDs.contains(selectedCue.id),
                    onSelect: {
                        editor.selectedTrackID = track.id
                        editor.selectedCueID = selectedCue.id
                        onSelectCue()
                    }
                )
            }
        }
        .frame(width: width, height: subtitleLaneHeight, alignment: .leading)
        .overlay(EditorDropZoneOverlay(isTargeted: targetedSubtitleTrackID == track.id, label: "자막 파일(.srt/.vtt/.videolingo) 또는 자막 효과 프리셋 적용", accent: .teal, compact: true))
        .dropDestination(for: String.self) { payloads, _ in
            for payload in payloads where payload.hasPrefix("vautolang:subpreset:") {
                let raw = String(payload.dropFirst("vautolang:subpreset:".count))
                if let preset = SubtitleStylePreset(rawValue: raw) {
                    editor.updateTrack(id: track.id) {
                        var next = preset.style
                        next.positionY = $0.style.positionY
                        $0.style = next
                    }
                    editor.selectedTrackID = track.id
                    editor.statusMessage = "자막 트랙 '\(track.name)'에 '\(preset.title)' 효과를 적용했습니다."
                    return true
                }
            }
            return false
        } isTargeted: { targeted in
            targetedSubtitleTrackID = targeted ? track.id : (targetedSubtitleTrackID == track.id ? nil : targetedSubtitleTrackID)
        }
        .dropDestination(for: URL.self) { urls, point in
            if editor.importSubtitleFiles(urls) { return true }
            return editor.acceptFiles(urls, at: point.x / pps, lane: .overlay)
        } isTargeted: { targeted in
            targetedSubtitleTrackID = targeted ? track.id : (targetedSubtitleTrackID == track.id ? nil : targetedSubtitleTrackID)
        }
    }

    private func audioLane(_ lane: TimelineLane<AudioBGMTrack>, pps: CGFloat, width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Color(nsColor: .underPageBackgroundColor).opacity(0.18)
            if lane.items.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.badge.plus")
                        .font(.caption2)
                        .foregroundStyle(.purple.opacity(0.7))
                    Text("오디오 · 효과음을 드래그하거나 더블클릭해 이 트랙에 올리세요")
                        .font(.caption2)
                        .foregroundStyle(.secondary.opacity(0.8))
                }
                .padding(.horizontal, 12)
                .allowsHitTesting(false)
            }
            let visible = lane.items.filter { track in
                track.timelineStart * pps <= visiblePixels.upperBound &&
                    (track.isLooping || track.timelineEnd * pps >= visiblePixels.lowerBound)
            }
            // 축소하면 더빙 수백 줄이 한꺼번에 보입니다. 잡을 수 없을 만큼 좁은 것은 그림으로만 그립니다.
            let small = visible.filter { $0.dub != nil && $0.effectiveDuration * pps < 14 }
            if !small.isEmpty {
                Canvas { context, size in
                    for track in small {
                        let rect = CGRect(x: track.timelineStart * pps, y: 3, width: max(1.5, track.effectiveDuration * pps - 0.5), height: size.height - 6)
                        context.fill(Path(rect), with: .color((track.isMuted ? Color.gray : Color.purple).opacity(0.72)))
                    }
                }
                .allowsHitTesting(false)
            }
            ForEach(visible.filter { $0.dub == nil || $0.effectiveDuration * pps >= 14 }) { audioBlock($0, pps: pps, minWidth: lane.items.count > 1 ? 6 : 36, additional: $0) }
        }
        .frame(width: width, height: bgmLaneHeight, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if lane.items.isEmpty {
                editor.chooseAudioLayers(lane: lane.id)
            }
        }
        .overlay(EditorDropZoneOverlay(isTargeted: targetedAudioLaneID == lane.id, label: "오디오 트랙에 추가", accent: .purple, compact: true))
        .dropDestination(for: URL.self) { urls, point in
            editor.acceptFiles(urls, at: point.x / pps, lane: .audio, track: lane.id)
        } isTargeted: { targeted in
            targetedAudioLaneID = targeted ? lane.id : (targetedAudioLaneID == lane.id ? nil : targetedAudioLaneID)
        }
    }

    private func audioBlock(_ bgm: AudioBGMTrack, pps: CGFloat, minWidth: CGFloat, additional: AudioBGMTrack?) -> some View {
        let span = bgm.isLooping ? max(0, editor.duration - bgm.timelineStart) : min(bgm.effectiveDuration, max(0, editor.duration - bgm.timelineStart))
        let w = max(minWidth, CGFloat(span) * pps)
        return HStack(spacing: 6) {
            Image(systemName: bgm.isMuted ? "speaker.slash.fill" : bgm.dub != nil ? "person.wave.2" : (bgm.segment?.detachedID != nil ? "waveform" : "music.note"))
                .font(.caption2)
            Text(bgm.dub?.text ?? bgm.displayName)
                .font(.caption2)
                .lineLimit(1)
                .truncationMode(bgm.dub == nil ? .middle : .tail)
            if bgm.isLooping {
                Image(systemName: "repeat")
                    .font(.caption2)
            }
            if bgm.duckDuringSubtitles {
                Text("덕킹")
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.22), in: Capsule())
            }
            Spacer(minLength: 0)
            // 더빙 클립은 짧아서 대사가 먼저 보이게 합니다.
            if bgm.dub == nil || (w > 140 && bgm.volume != 1) {
                Text("\(Int((bgm.volume * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .frame(width: w, height: bgmLaneHeight - 6, alignment: .leading)
        .clipped()
        .background(
            (bgm.isMuted ? Color.gray : Color.purple).opacity(0.72),
            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
        )
        .overlay {
            if bgm.segment != nil, !bgm.isLooping, span > 0 {
                AudioSegmentWaveform(editor: editor, track: bgm, span: span, buckets: Int(w / 3))
                    .allowsHitTesting(false)
            }
        }
        .onTapGesture { if additional == nil { onSelectBGM() } }
        .contextMenu {
            if let additional { AudioTrackActions(editor: editor, track: additional) }
            else { Button("BGM 설정") { onSelectBGM() } }
        }
        .modifier(AudioTrackDrag(editor: editor, track: bgm, pps: pps, additional: additional != nil))
        .help(additional == nil ? "BGM 설정" : "\(bgm.displayName)\n좌우·다른 트랙으로 드래그해 이동 · 우클릭으로 자르기, 음량 조절 및 음성 저장")
    }

    private func bgmLane(pps: CGFloat, width: CGFloat) -> some View {
        ZStack(alignment: .leading) {
            Color(nsColor: .underPageBackgroundColor).opacity(0.18)
            if let bgm = editor.project.bgmTrack {
                audioBlock(bgm, pps: pps, minWidth: 36, additional: nil)
            } else {
                Button("+ BGM 오디오 추가…") {
                    editor.chooseBGMTrackWithPanel()
                    onSelectBGM()
                }
                .buttonStyle(.borderless)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
            }
        }
        .frame(width: width, height: bgmLaneHeight, alignment: .leading)
        .overlay(EditorDropZoneOverlay(isTargeted: isBGMDropTargeted, label: "여기에 놓아 BGM · 오디오 추가", accent: .purple, compact: true))
        .dropDestination(for: URL.self) { urls, point in
            editor.acceptFiles(urls, at: point.x / pps, lane: .audio)
        } isTargeted: { targeted in
            isBGMDropTargeted = targeted
        }
    }
}

// MARK: - 격리된 V1 클립 블록 (독립 드래그 재배치 · 좌/우 트림 핸들 · 전환 효과 드롭 타겟)

private struct ClipSelectionActions: View {
    @Bindable var editor: VideoEditorModel
    let id: UUID

    var body: some View {
        Button(editor.markedInterval != nil ? "표시한 구간을 클립 뱅크에 담기" : (editor.selectedClipIDs.count > 1 && editor.selectedClipIDs.contains(id) ? "선택한 \(editor.selectedClipIDs.count)개를 클립 뱅크에 담기" : "클립 뱅크에 담기"),
               systemImage: "tray.and.arrow.down") {
            if editor.markedInterval == nil && !editor.selectedClipIDs.contains(id) {
                editor.selectClip(id, extending: false)
            }
            editor.addTimelineSelectionToClipBank()
        }
        Menu("원본 구간 선별", systemImage: "star.square") {
            Button("즐겨찾기  F") { editor.markSource(.favorite, clipID: id) }
            Button("제외 후보  X") { editor.markSource(.rejected, clipID: id) }
            Button("표시 해제  U") { editor.markSource(nil, clipID: id) }
        }
        let ids = editor.selectedClipIDs
        if ids.count > 1 && ids.contains(id) {
            if let range = EditTimelineEngine.selectedRange(in: editor.project.clips, ids: ids) {
                let render = EditTimelineEngine.mergedSegment(editor.project.clips[range]) == nil
                Button(render ? "선택한 \(ids.count)개 병합 (새 영상 생성)" : "선택한 \(ids.count)개 병합", systemImage: "link") {
                    editor.mergeSelectedClips()
                }
                .disabled(editor.isExporting)
            } else {
                Text("연속된 클립만 병합할 수 있습니다")
            }
            Button("선택한 \(ids.count)개 리플 삭제", systemImage: "trash", role: .destructive) {
                editor.deleteClipSelection()
            }.disabled(ids.count >= editor.project.clips.count)
            Divider()
        } else {
            Menu("정밀 편집", systemImage: "slider.horizontal.3") {
                PrecisionEditControls(editor: editor, id: id)
            }
        }
    }
}

private struct PrecisionEditControls: View {
    @Bindable var editor: VideoEditorModel
    let id: UUID

    var body: some View {
        Text("⇧, / ⇧.  ·  \(editor.precisionTool.rawValue) ±\(editor.editFrames)프레임")
        Picker("기준 프레임률", selection: $editor.editFPS) {
            ForEach([24000.0/1001, 24, 25, 30000.0/1001, 30, 50, 60000.0/1001, 60], id: \.self) { fps in
                Text("\(fps.formatted(.number.precision(.fractionLength(0...3)))) fps").tag(fps)
            }
        }.pickerStyle(.menu)
        Picker("이동 폭", selection: $editor.editFrames) {
            ForEach([1, 5, 10, 30], id: \.self) { Text("\($0)프레임").tag($0) }
        }.pickerStyle(.menu)
        Divider()
        ForEach(EditTimelineEngine.PrecisionEdit.allCases, id: \.rawValue) { tool in
            Menu(tool.rawValue) {
                switch tool {
                case .rollIn, .rollOut: Text("인접한 두 클립의 경계 이동")
                case .slip: Text("위치와 길이를 유지하고 원본 구간 이동")
                case .slide: Text("양옆을 트림하며 클립 위치 이동")
                }
                Button("−\(editor.editFrames)프레임", systemImage: "arrow.left") {
                    editor.precisionEdit(tool, id: id, forward: false)
                }
                Button("+\(editor.editFrames)프레임", systemImage: "arrow.right") {
                    editor.precisionEdit(tool, id: id, forward: true)
                }
            }
        }
    }
}

private struct CutJoinActions: View {
    let editor: VideoEditorModel
    let index: Int

    var body: some View {
        let clips = editor.project.clips
        if index > 0, clips.indices.contains(index) {
            Button("앞 클립과 붙이기", systemImage: "link") { editor.rejoinCuts(.before(clips[index].id)) }
        }
        if clips.indices.contains(index + 1) {
            Button("뒤 클립과 붙이기", systemImage: "link") { editor.rejoinCuts(.before(clips[index + 1].id)) }
        }
    }
}

/// 드래그 중에는 표시 위치만 공유하고 드롭할 때 한 번만 프로젝트를 변경합니다.
struct LinkedClipDragPreview: ViewModifier {
    let editor: VideoEditorModel
    let owner: UUID
    let video: UUID?
    let dx: CGFloat
    var group = false

    func body(content: Content) -> some View {
        let shared = video.flatMap { id in editor.linkedDrag.flatMap { $0.videos.contains(id) ? $0.dx : nil } }
        let offset = dx == 0 ? (shared ?? 0) : dx
        content.offset(x: offset)
            .zIndex(offset == 0 ? 0 : 1)
            .onChange(of: dx) { _, value in
                guard let video else { return }
                if value == 0 {
                    clear()
                } else {
                    editor.linkedDrag = (owner, group ? editor.selectedClipIDs : [video], value)
                }
            }
            .onDisappear { clear() }
    }

    private func clear() {
        if editor.linkedDrag?.owner == owner { editor.linkedDrag = nil }
    }
}

private struct VideoClipBlockView: View {
    let editor: VideoEditorModel
    let placement: TimelineClipPlacement
    let pps: CGFloat
    let laneHeight: CGFloat
    let onSelectClip: () -> Void

    @GestureState private var dragOffsetX: CGFloat = 0
    @GestureState private var rowDrag: CGPoint?
    @State private var isTransitionDropTargeted = false

    var body: some View {
        let clip = placement.clip
        let isSelected = editor.selectedClipIDs.contains(clip.id)
        let x = CGFloat(placement.timelineStart) * pps
        let w = max(0, CGFloat(placement.timelineEnd) * pps - x)
        let thumbCount = max(1, min(12, Int(ceil(w / 68))))
        let thumbs = editor.clipThumbnails[clip.id] ?? []
        let waveBuckets = max(24, min(280, Int(ceil(w / 3.5))))
        let waveform = editor.clipWaveforms[clip.id] ?? []

        ZStack(alignment: .leading) {
            Rectangle()
                .fill(isSelected ? Color.accentColor.opacity(0.85) : Color.blue.opacity(0.55))

            if !thumbs.isEmpty {
                HStack(spacing: 0) {
                    ForEach(Array(thumbs.enumerated()), id: \.offset) { _, nsImage in
                        Image(nsImage: nsImage)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                    }
                }
                .clipShape(Rectangle())
                .overlay {
                    LinearGradient(
                        colors: [Color.black.opacity(0.55), Color.black.opacity(0.18), Color.black.opacity(0.52)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .clipShape(Rectangle())
                }
            }

            if clip.detachedAudioID == nil && !waveform.isEmpty {
                EditorClipWaveformOverlay(peaks: waveform)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(Rectangle())
                    .allowsHitTesting(false)
            }

            if let signals = editor.lastSignalProfile, signals.sourcePath == clip.sourcePath, !signals.silences.isEmpty {
                EditorClipSilenceShadingOverlay(clip: clip, silences: signals.silences)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(Rectangle())
                    .allowsHitTesting(false)
            }

            HStack(spacing: 4) {
                if clip.isMuted {
                    Image(systemName: "speaker.slash.fill").font(.caption2).foregroundStyle(.white)
                }
                if clip.transitionIn.isActive {
                    Label(clip.transitionIn.type.shortTitle, systemImage: clip.transitionIn.type.symbol)
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.purple.opacity(0.85), in: Capsule())
                        .foregroundStyle(.white)
                }
                Text("#\(placement.clipIndex + 1)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.45), in: Capsule())
                Text(clip.displayName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.8), radius: 1.5)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if abs(clip.playbackRate - 1.0) > 0.01 {
                    Text(String(format: "%.2g×", clip.playbackRate))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.55), in: Capsule())
                }
            }
            .padding(.horizontal, 8)
            .allowsHitTesting(false)

            // 선택된 V1 클립 좌/우 끝점 드래그 트림 핸들
            if isSelected && editor.selectedClipIDs.count == 1 && w >= 32 {
                HStack(spacing: 0) {
                    TrimGrip(editor:editor,clip:clip,pps:pps,leading:true)
                    Spacer(minLength:8)
                    TrimGrip(editor:editor,clip:clip,pps:pps,leading:false)
                }
                .clipShape(Rectangle())
            }
        }
        .frame(width: w, height: laneHeight - 8, alignment: .leading)
        .clipped()
        .overlay {
            Rectangle()
                .strokeBorder(
                    isTransitionDropTargeted ? Color.purple : (isSelected ? Color.white : Color.white.opacity(0.28)),
                    lineWidth: isTransitionDropTargeted ? 2.5 : (isSelected ? 2 : 0.75)
                )
        }
        .overlay(alignment:.top){
            if let label=clip.timelineLabel.flatMap(DeskLabel.init(rawValue:)) {
                Rectangle().fill(label.color).frame(height:5).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            ForEach(editor.project.sourceMarks) { mark in
                if let interval = mark.interval(in: placement) {
                    Rectangle().fill(mark.rating.color)
                        .frame(width: (interval.upperBound - interval.lowerBound) * pps, height: 4)
                        .offset(x: (interval.lowerBound - placement.timelineStart) * pps)
                        .allowsHitTesting(false)
                }
            }
        }
        .overlay(alignment:.bottomLeading) {
            if editor.showKeys { KeyStrip(editor:editor,clip:clip,width:w) }
        }
        .offset(x: x)
        .modifier(LinkedClipDragPreview(editor: editor, owner: clip.id, video: clip.id,
            dx: dragOffsetX, group: isSelected && editor.selectedClipIDs.count > 1))
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .updating($rowDrag) { value, state, _ in state = value.location }
                .updating($dragOffsetX) { value, state, _ in state = value.translation.width }
                .onEnded { value in
                    let start = placement.timelineStart + value.translation.width / pps
                    if let lane = editor.videoRow(at: value.location) {
                        let t = abs(value.translation.width) < 4 ? placement.timelineStart : editor.layerStart(start)
                        editor.placeTimelineVideo(clip.id, at: t, in: lane)
                        return
                    }
                    if NSEvent.modifierFlags.contains(.option) {
                        editor.duplicateMain(clip.id, at:start + clip.effectiveDuration/2)
                    } else if isSelected && editor.selectedClipIDs.count > 1 {
                        let target = editor.insertionIndex(at: start + clip.effectiveDuration / 2)
                        let indices = editor.project.clips.indices.filter { editor.selectedClipIDs.contains(editor.project.clips[$0].id) }
                        editor.moveClips(fromOffsets: IndexSet(indices), toOffset: target)
                    } else {
                        editor.moveMainVideo(clip.id, to: start)
                    }
                }
        )
        .onChange(of: rowDrag) { _, point in
            let target = point.flatMap { editor.videoRow(at: $0) }
            if target != editor.hoveredVideoRow { editor.hoveredVideoRow = target }
        }
        .dropDestination(for: String.self) { payloads, _ in
            if payloads.contains("desk:motion") {
                return MotionSlot.apply(editor,to:clip.id)
            }
            for payload in payloads where payload.hasPrefix("desk:key:") {
                if let preset = ClipKeyframePreset(rawValue:String(payload.dropFirst(9))) {
                    editor.applyKeyframePreset(preset,to:clip.id)
                    editor.showKeys=true
                    return true
                }
            }
            for payload in payloads where payload.hasPrefix("vautolang:transition:") {
                let raw = String(payload.dropFirst("vautolang:transition:".count))
                if let tType = VideoTransitionType(rawValue: raw) {
                    editor.updateClip(id: clip.id) { $0.transitionIn.type = tType }
                    editor.selectedClipID = clip.id
                    editor.statusMessage = "클립 #\(placement.clipIndex + 1)에 '\(tType.title)' 전환 효과를 적용했습니다."
                    return true
                }
            }
            return false
        } isTargeted: { targeted in
            isTransitionDropTargeted = targeted
        }
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.command) {
                editor.selectClipRows(editor.selectedClipIDs.symmetricDifference([clip.id]))
            } else { editor.selectClip(clip.id, extending: NSEvent.modifierFlags.contains(.shift)) }
            onSelectClip()
        }
        .contextMenu {
            Button("키프레임 프리셋 저장"){MotionSlot.save(clip)}.disabled(clip.keyframes.isEmpty)
            Menu("클립 색상") {
                ForEach(DeskLabel.allCases,id:\.self) { label in
                    Button(label.rawValue) {
                        let ids=editor.selectedClipIDs.contains(clip.id) ? editor.selectedClipIDs : [clip.id]
                        editor.mutateProject{ project in
                            for i in project.clips.indices where ids.contains(project.clips[i].id) {
                                project.clips[i].timelineLabel=label.rawValue
                            }
                        }
                    }
                }
            }
            Button("복제") { editor.duplicateMain(clip.id,at:placement.timelineEnd) }
            ClipSelectionActions(editor: editor, id: clip.id)
            CutJoinActions(editor: editor, index: placement.clipIndex)
            if placement.clipIndex > 0 {
                AudioJoinMenu(editor: editor, id: clip.id)
                Button("앞 접합부 미리듣기", systemImage: "play.circle") { editor.auditionJoin(placement) }
                Divider()
            }
            ClipAudioAction(editor: editor, clipID: clip.id, detachedID: clip.detachedAudioID)
        }
        .onChange(of: clip, initial: true) { _, _ in
            editor.ensureThumbnails(for: clip, desiredCount: thumbCount)
            if clip.detachedAudioID == nil { editor.ensureWaveform(for: clip, desiredBuckets: waveBuckets) }
        }
        .onChange(of:editor.cacheEpoch){
            editor.ensureThumbnails(for:clip,desiredCount:thumbCount)
            if clip.detachedAudioID == nil {editor.ensureWaveform(for:clip,desiredBuckets:waveBuckets)}
        }
        .onChange(of: thumbCount) { _, newCount in
            editor.ensureThumbnails(for: clip, desiredCount: newCount)
        }
        .onChange(of: waveBuckets) { _, newBuckets in
            if clip.detachedAudioID == nil { editor.ensureWaveform(for: clip, desiredBuckets: newBuckets) }
        }
    }
}

// MARK: - 편집 모드 공용 드래그 앤 드롭 시각 피드백 오버레이

struct EditorDropZoneOverlay: View {
    let isTargeted: Bool
    let label: String
    var accent: Color = .accentColor
    var compact: Bool = false

    var body: some View {
        if isTargeted {
            ZStack {
                RoundedRectangle(cornerRadius: compact ? 4 : 8, style: .continuous)
                    .fill(accent.opacity(0.14))
                RoundedRectangle(cornerRadius: compact ? 4 : 8, style: .continuous)
                    .strokeBorder(accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                Label(label, systemImage: "arrow.down.circle.fill")
                    .font(compact ? .caption2.weight(.semibold) : .callout.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, compact ? 8 : 12)
                    .padding(.vertical, compact ? 3 : 6)
                    .background(accent.opacity(0.92), in: Capsule())
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}

/// 타임라인 위 개별 자막 블록입니다. 본체 드래그(이동) 및 좌/우 끝 핸들 드래그(시작/종료 시간 조절)를 지원합니다.
private struct TimelineSubtitleBlock: View {
    let editor: VideoEditorModel
    let trackID: UUID
    let cue: EditableSubtitleCue
    let pps: CGFloat
    let laneHeight: CGFloat
    let isSelected: Bool
    let isOverlapping: Bool
    let onSelect: () -> Void

    @State private var dragOrigin: (start: TimeInterval, end: TimeInterval)?

    var body: some View {
        let x = CGFloat(cue.startTime) * pps
        let w = max(20, CGFloat(cue.duration) * pps)
        let fillColor: Color = {
            if isSelected { return Color.orange.opacity(0.9) }
            if isOverlapping { return Color.red.opacity(0.72) }
            return Color.teal.opacity(0.68)
        }()
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(fillColor)
            HStack(spacing: 3) {
                if isOverlapping {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.yellow)
                }
                Text(cue.text)
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .allowsHitTesting(false)

            // 좌/우 끝점 리사이즈 핸들
            HStack(spacing: 0) {
                Color.white.opacity(isSelected ? 0.35 : 0.001)
                    .frame(width: 6)
                    .contentShape(Rectangle())
                    .gesture(leftResizeGesture)
                Spacer(minLength: 4)
                Color.white.opacity(isSelected ? 0.35 : 0.001)
                    .frame(width: 6)
                    .contentShape(Rectangle())
                    .gesture(rightResizeGesture)
            }
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .frame(width: w, height: laneHeight - 6)
        .overlay {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.white : (isOverlapping ? Color.yellow.opacity(0.85) : Color.white.opacity(0.25)),
                    lineWidth: isSelected ? 1.5 : (isOverlapping ? 1.0 : 0.5)
                )
                .allowsHitTesting(false)
        }
        .offset(x: x)
        .onTapGesture {
            onSelect()
            editor.seek(to: cue.startTime)
        }
        .gesture(moveGesture)
        .help("\(VideoEditorModel.formatTimestamp(cue.startTime)) – \(VideoEditorModel.formatTimestamp(cue.endTime))\(isOverlapping ? " (시간 겹침)" : "")\n\(cue.text)")
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                if dragOrigin == nil {
                    dragOrigin = (cue.startTime, cue.endTime)
                    onSelect()
                    editor.pushUndoSnapshotBeforeDrag()
                }
                guard let origin = dragOrigin else { return }
                let dt = Double(value.translation.width / pps)
                let dur = origin.end - origin.start
                let rawStart = max(0, origin.start + dt)
                let snappedStart = editor.snapTimelineTime(rawStart, excludingCueID: cue.id)
                editor.updateCue(trackID: trackID, cueID: cue.id, startTime: snappedStart, endTime: snappedStart + dur, recordUndo: false)
            }
            .onEnded { _ in
                dragOrigin = nil
                editor.clearSnapGuide()
            }
    }

    private var leftResizeGesture: some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if dragOrigin == nil {
                    dragOrigin = (cue.startTime, cue.endTime)
                    onSelect()
                    editor.pushUndoSnapshotBeforeDrag()
                }
                guard let origin = dragOrigin else { return }
                let dt = Double(value.translation.width / pps)
                let rawStart = max(0, origin.start + dt)
                let snappedStart = editor.snapTimelineTime(rawStart, excludingCueID: cue.id)
                let clampedStart = min(origin.end - EditTimelineEngine.minimumCueDuration, snappedStart)
                editor.updateCue(trackID: trackID, cueID: cue.id, startTime: clampedStart, recordUndo: false)
            }
            .onEnded { _ in
                dragOrigin = nil
                editor.clearSnapGuide()
            }
    }

    private var rightResizeGesture: some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if dragOrigin == nil {
                    dragOrigin = (cue.startTime, cue.endTime)
                    onSelect()
                    editor.pushUndoSnapshotBeforeDrag()
                }
                guard let origin = dragOrigin else { return }
                let dt = Double(value.translation.width / pps)
                let rawEnd = origin.end + dt
                let snappedEnd = editor.snapTimelineTime(rawEnd, excludingCueID: cue.id)
                let clampedEnd = max(origin.start + EditTimelineEngine.minimumCueDuration, snappedEnd)
                editor.updateCue(trackID: trackID, cueID: cue.id, endTime: clampedEnd, recordUndo: false)
            }
            .onEnded { _ in
                dragOrigin = nil
                editor.clearSnapGuide()
            }
    }
}

// MARK: - AI 자동 편집 사이드바 (Descript Underlord · OpusClip 스타일 Co-Editor)

private struct AIEditAssistantSidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var showLLMSettings = false
    @State private var showStyleManager = false
    @State private var showSilenceOptions = false
    @State private var reviewPresented = false
    @State private var randomTarget: Double?
    @State private var briefExpanded = false

    private var editor: VideoEditorModel { model.editor }

    var body: some View {
        @Bindable var editor = model.editor
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerSection
                PlanAudition(editor:editor)
                styleProfileSection
                DisclosureGroup("편집 브리프 · 기준 대본", isExpanded: $briefExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("대본", selection: $editor.aiTranscriptID) {
                            Text("자동 · 표시 자막 우선").tag(nil as UUID?)
                            ForEach(editor.project.subtitleTracks) { track in
                                Text("\(track.name) · \(track.cues.count)문장").tag(Optional(track.id))
                            }
                        }
                        TextField("예: 결론을 먼저 배치하고 인터뷰 답변의 맥락 유지", text: $editor.aiBrief, axis: .vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(2...5)
                        Text("선택한 대본과 브리프를 LLM 편집 지시에 포함합니다. 무음 컷과 오디오 마스터링은 로컬에서 처리합니다.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }.padding(.top, 6).disabled(editor.isRunningAIEdit)
                }
                .font(.caption).controlSize(.small)
                promptComposerSection
                AITransitionControls(editor: editor)
                HStack {
                    Button("랜덤 자동 생성", systemImage: "dice") {
                        do {
                            let plan = try AIEditPlanBuilder.randomPlan(project: editor.project, target: randomTarget)
                            editor.stageAIPlan(plan, for: editor.project, target: randomTarget, cues: editor.aiTranscript?.cues)
                        } catch { editor.aiEditErrorMessage = error.localizedDescription }
                    }
                    .help("현재 타임라인의 장면을 무작위로 섞습니다. 적용 전에 편집 계획을 검토할 수 있습니다.")
                    Spacer()
                    Picker("랜덤 편집 길이", selection: $randomTarget) {
                        Text("전체 길이").tag(nil as Double?)
                        ForEach([15.0,30.0,60.0], id: \.self) { duration in
                            Text("\(Int(duration))초").tag(Optional(duration))
                        }
                    }.labelsHidden().fixedSize()
                }
                .controlSize(.small)
                .disabled(editor.isRunningAIEdit || editor.project.clips.isEmpty)

                if editor.isRunningAIEdit {
                    runningProgressCard
                }

                if let error = editor.aiEditErrorMessage, !error.isEmpty {
                    errorBanner(error)
                }

                if let plan = editor.pendingAIPlan {
                    pendingPlanDiffSection(plan)
                }

                Divider()
                recipesSection
                Divider()
                DisclosureGroup("macOS 음성으로 더빙(이전 방식)") { aiDubbingSection.padding(.top, 6) }
                    .font(.caption).controlSize(.small)
                Divider()
                privacyBlurSection
                Divider()
                EditChatSection(editor: editor)
                Divider()
                CreatorToolsSection(editor: editor)
                Divider()
                FootageStorySection(editor: editor)
                Divider()
                visualSceneSearchSection
                Divider()
                savedVariantsSection
                Divider()
                autoFramingQuickSection
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            editor.loadAvailableDubbingVoices()
        }
    }

    private var styleProfileSection: some View {
        @Bindable var editor = model.editor
        return HStack(spacing: 6) {
            Image(systemName: "slider.horizontal.2.rectangle.and.arrow.trianglehead.2.clockwise.rotate.90")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("편집 스타일", selection: $editor.selectedStyleProfileID) {
                ForEach(editor.allStyleProfiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .help("선택한 스타일 가이드가 AI 편집 지시에 자동 반영됩니다")

            Button {
                showStyleManager.toggle()
            } label: {
                Image(systemName: "plus.circle")
            }
            .accessibilityLabel("커스텀 편집 스타일 프로필 추가·관리")
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("커스텀 편집 스타일 프로필 추가·관리")
            .popover(isPresented: $showStyleManager, arrowEdge: .trailing) {
                AIEditStyleManagerPopover()
                    .environment(model)
            }
        }
    }

    private var headerSection: some View {
        let runtime = ManagedRuntimeManager.shared
        let badgeText: String = {
            switch editor.aiEditPreference.mode {
            case .managedLocal:
                let target = runtime.selected(.editing)
                let phase = runtime.servers[.editing]?.phase ?? .stopped
                let stateTag = phase == .ready ? "실행 중" : (phase == .starting ? "로딩 중" : "자동 시작")
                return "자체 LLM · \(target?.name ?? "모델 미설치") (\(stateTag))"
            case .inheritApp:
                if model.translationEngine == .managedLlama {
                    return "앱 공유 · 자체 LLM (\(runtime.selected(.translation)?.name ?? "llama.cpp"))"
                }
                if !model.externalServerModel.isEmpty {
                    return "앱 공유 · \(model.externalServerModel)"
                }
                return "앱 공유 · 자체 LLM / Ollama 자동"
            case .remoteWorker:
                let worker = EditLLMPool.shared.editingWorkers.first
                return "분산 워커 · \(worker.map { "\($0.worker.displayName) (\(EditLLMPool.modelTitle($0.model)))" } ?? "연결 안 됨")"
            case .customEndpoint:
                let name = editor.aiEditPreference.customModel.trimmingCharacters(in: .whitespacesAndNewlines)
                return "외부 LLM · \(name.isEmpty ? "미지정" : name)"
            }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("AI 자동 편집", systemImage: "sparkles")
                        .font(.headline)
                    Text("컷 경계와 순서를 검토하고 가편집본을 별도 버전으로 저장할 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button {
                    showLLMSettings.toggle()
                } label: {
                    Label("LLM 연결 설정", systemImage: "gearshape")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("AI 편집에 사용할 LLM 연결 설정 (자체 llama.cpp 서버 / 외부 API)")
                .popover(isPresented: $showLLMSettings, arrowEdge: .trailing) {
                    AIEditLLMSettingsPopover()
                        .environment(model)
                }
            }

            Button {
                showLLMSettings = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: editor.aiEditPreference.mode == .managedLocal ? "cpu" : "server.rack")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                    Text(badgeText)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    Text("변경")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("클릭하여 자체 LLM 서버(llama.cpp) 또는 외부 LLM으로 전환")
        }
    }

    private var promptComposerSection: some View {
        @Bindable var editor = model.editor
        return VStack(alignment: .leading, spacing: 8) {
            TextField(
                "예: 앞 잡담 자르고 핵심만 60초 9:16 숏폼으로 만들어줘",
                text: $editor.aiPromptText,
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .lineLimit(2...5)
            .disabled(editor.isRunningAIEdit || editor.project.clips.isEmpty)
            .onSubmit {
                submitCustomPrompt()
            }

            HStack(spacing: 8) {
                if editor.project.totalCueCount == 0 {
                    Label("자막 없음 · 무음 컷 가능", systemImage: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Label("대본 \(editor.aiTranscript?.cues.count ?? 0)문장 연동", systemImage: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                Spacer()
                Button {
                    submitCustomPrompt()
                } label: {
                    Label("계획 생성", systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(
                    editor.isRunningAIEdit
                        || editor.project.clips.isEmpty
                        || editor.aiPromptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
    }

    private func submitCustomPrompt() {
        let trimmed = editor.aiPromptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !editor.isRunningAIEdit else { return }
        editor.runCustomAIEditPrompt(trimmed, appModel: model)
    }

    private var runningProgressCard: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(editor.aiEditStatusMessage.isEmpty ? "AI 편집 계획을 생성하는 중…" : editor.aiEditStatusMessage)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                Text("작업 중에도 타임라인을 탐색할 수 있습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button("취소") {
                editor.cancelAIEdit()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                editor.aiEditErrorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .accessibilityLabel("오류 닫기")
            .buttonStyle(.borderless)
            .help("오류 닫기")
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - 적용 전 Diff 미리보기 & 하이라이트 카드

    private func pendingPlanDiffSection(_ plan: AIEditPlan) -> some View {
        let beforeDur = editor.project.totalDuration
        let conform = AIEditConform(plan, project: editor.project)
        let afterDur = conform.issue == nil ? conform.duration : beforeDur
        let delta = afterDur - beforeDur
        let pct = beforeDur > 0 ? Int(((delta / beforeDur) * 100).rounded()) : 0

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Label("편집 계획 미리보기", systemImage: "checklist")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(plan.engineLabel)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                    .foregroundStyle(.secondary)
            }

            Text(plan.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // 전/후 길이 변화 요약
            HStack(spacing: 6) {
                Text(VideoEditorModel.formatTimestamp(beforeDur))
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(VideoEditorModel.formatTimestamp(afterDur))
                    .fontWeight(.semibold)
                    .foregroundStyle(abs(delta) > 0.2 ? Color.accentColor : .primary)
                if abs(delta) > 0.2 {
                    Text(String(format: "(%+d%%)", pct))
                        .foregroundStyle(delta < 0 ? .green : .orange)
                }
                Spacer()
            }
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))

            if editor.aiPlanIsStale {
                Label("타임라인이 바뀌었습니다. 되돌리거나 새 계획을 생성하세요.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            } else if let issue = conform.issue {
                Label(issue, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            if !plan.operations.isEmpty {
                Button("정밀 검토 · 가편집 재생", systemImage: "play.rectangle") { reviewPresented = true }
                    .controlSize(.regular)
                    .disabled(editor.aiPlanIsStale || editor.isRunningAIEdit)
                    .sheet(isPresented: $reviewPresented) { AIEditReviewSheet(editor: editor, plan: plan) }
                if !conform.warnings.isEmpty {
                    Text(conform.warnings.joined(separator: " ")).font(.caption2).foregroundStyle(.orange)
                }
            }

            // 숏폼 / 하이라이트 후보 카드 (Phase 2: OpusClip 스타일)
            if !plan.highlights.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("하이라이트 후보 (\(plan.highlights.count))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Toggle("후킹 오프닝", isOn: Bindable(editor).aiIncludeHookIntro)
                            .toggleStyle(.checkbox)
                            .controlSize(.mini)
                            .font(.caption2)
                            .help("가장 강한 2~4초 구간을 영상 맨 앞에 티저로 선배치합니다")
                    }

                    if plan.highlights.count >= 2 {
                        Button {
                            editor.batchExportHighlights(plan.highlights, aspectPreset: .shortForm9x16)
                        } label: {
                            Label("후보 \(plan.highlights.count)개 9:16 숏폼 일괄 내보내기…", systemImage: "square.and.arrow.up.on.square")
                                .font(.caption2.weight(.medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(editor.isExporting || editor.isRunningAIEdit || editor.aiPlanIsStale)
                    }

                    ForEach(plan.highlights) { candidate in
                        highlightCandidateCard(candidate).disabled(editor.aiPlanIsStale)
                    }
                }
            }

            // 개별 편집 연산 체크리스트
            if !plan.operations.isEmpty {
                HStack {
                    Text("제안 작업 (\(plan.enabledOperationCount)/\(plan.operations.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(plan.enabledOperationCount == plan.operations.count ? "모두 해제" : "모두 선택") {
                        editor.setAllAIOperationsEnabled(plan.enabledOperationCount != plan.operations.count)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }

                LazyVStack(spacing: 6) {
                    ForEach(plan.operations) { op in
                        operationRow(op)
                    }
                }
            }

            // 적용 / 폐기 버튼
            HStack(spacing: 8) {
                Button {
                    editor.applyPendingAIPlan(appModel: model)
                } label: {
                    Label("타임라인에 적용 (\(plan.enabledOperationCount))", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(plan.enabledOperationCount == 0 || editor.isRunningAIEdit || editor.aiPlanIsStale || conform.issue != nil)

                Button("폐기") {
                    editor.discardPendingAIPlan()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Text("단일 실행으로 반영되며 ⌘Z로 한 번에 되돌릴 수 있습니다.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
        )
    }

    private func highlightCandidateCard(_ candidate: AIHighlightCandidate) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(candidate.hookScore)점")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (candidate.hookScore >= 85 ? Color.green : Color.accentColor).opacity(0.18),
                        in: Capsule()
                    )
                    .foregroundStyle(candidate.hookScore >= 85 ? .green : Color.accentColor)

                Text(candidate.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                Text("\(VideoEditorModel.formatTimestamp(candidate.start))–\(VideoEditorModel.formatTimestamp(candidate.end))")
                Text("(\(Int(candidate.duration.rounded()))초)")
                    .foregroundStyle(.secondary)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)

            Text(candidate.reason)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            HStack(spacing: 6) {
                Button {
                    editor.previewTimeRange(start: candidate.start)
                } label: {
                    Label("미리보기", systemImage: "play.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button {
                    editor.applyHighlightCandidate(candidate, aspectPreset: .shortForm9x16)
                } label: {
                    Label("9:16 숏폼", systemImage: "rectangle.portrait")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .disabled(editor.isRunningAIEdit)

                Button("원본 비율") {
                    editor.applyHighlightCandidate(candidate, aspectPreset: .original)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(editor.isRunningAIEdit)

                Button {
                    editor.saveHighlightAsVariant(candidate, aspectPreset: .shortForm9x16)
                } label: {
                    Image(systemName: "bookmark.fill")
                }
                .accessibilityLabel("메인 타임라인을 유지한 채 별도 숏폼 변형 프로젝트로 저장")
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(editor.isRunningAIEdit)
                .help("메인 타임라인을 유지한 채 별도 숏폼 변형 프로젝트로 저장")
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func operationRow(_ op: AIEditOperation) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Toggle(isOn: Binding(
                get: { op.isEnabled },
                set: { _ in editor.toggleAIOperation(id: op.id) }
            )) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: op.symbol)
                        .font(.caption2)
                        .foregroundStyle(op.isEnabled ? Color.accentColor : .secondary)
                    Text(op.badgeTitle)
                        .font(.caption2.weight(.semibold))
                    if let rangeText = operationRangeLabel(op) {
                        Text(rangeText)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Text(op.reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .opacity(op.isEnabled ? 1 : 0.45)

            Spacer(minLength: 4)

            if let t = op.previewTime {
                Button {
                    editor.previewTimeRange(start: t)
                } label: {
                    Image(systemName: "play.circle")
                        .font(.callout)
                }
                .accessibilityLabel("이 구간으로 이동해 미리보기 재생")
                .buttonStyle(.borderless)
                .help("이 구간으로 이동해 미리보기 재생")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
    }

    private func operationRangeLabel(_ op: AIEditOperation) -> String? {
        switch op.kind {
        case .cutRange(let s, let e):
            return "\(VideoEditorModel.formatTimestamp(s))–\(VideoEditorModel.formatTimestamp(e))"
        case .keepRanges(let ranges):
            let total = ranges.reduce(0) { $0 + $1.duration }
            return "\(ranges.count)개 구간 · \(Int(total.rounded()))초"
        case .setSpeed(let s, let e, _):
            return "\(VideoEditorModel.formatTimestamp(s))–\(VideoEditorModel.formatTimestamp(e))"
        case .refineSubtitle(_, _, let newText):
            return "→ \(newText.prefix(18))"
        case .highlightKeywords(_, let kws):
            return kws.joined(separator: ", ")
        case .splitLongSubtitles(let maxChars):
            return "\(maxChars)자 기준"
        case .setAspectAndCrop(_, let focusX):
            return focusX.map { String(format: "중심 %.0f%%", $0 * 100) }
        case .setColorEffect, .configureBGM, .configureAudio:
            return nil
        }
    }

    // MARK: - 원클릭 AI 레시피

    private var recipesSection: some View {
        @Bindable var editor = model.editor
        return VStack(alignment: .leading, spacing: 8) {
            Text("원클릭 자동 편집 레시피")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(AIEditRecipe.allCases) { recipe in
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        editor.runAIEditRecipe(recipe, appModel: model)
                    } label: {
                        HStack(alignment: .center, spacing: 8) {
                            Image(systemName: recipe.symbol)
                                .frame(width: 18)
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Text(recipe.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    if !recipe.requiresLLM {
                                        Text("로컬 즉시")
                                            .font(.caption2)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.green.opacity(0.16), in: Capsule())
                                            .foregroundStyle(.green)
                                    }
                                }
                                Text(recipe.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .disabled(editor.isRunningAIEdit || editor.project.clips.isEmpty)

                    if recipe == .removeSilences {
                        DisclosureGroup("무음 감지 세부 기준", isExpanded: $showSilenceOptions) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("최소 무음 길이")
                                    Spacer()
                                    Text(String(format: "%.1f초", editor.aiMinSilenceDuration))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                Slider(value: $editor.aiMinSilenceDuration, in: 0.4...3.0, step: 0.1)

                                HStack {
                                    Text("무음 음량 기준")
                                    Spacer()
                                    Text(String(format: "%.0f dB", editor.aiSilenceThresholdDB))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                Slider(value: $editor.aiSilenceThresholdDB, in: -50...(-20), step: 1)
                                Stepper("앞뒤 여백 \(Int((editor.aiSilencePadding * 1000).rounded()))ms",
                                    value: $editor.aiSilencePadding, in: 0...0.8, step: 0.02)
                                Toggle("대본과 겹치는 무음은 기본 해제", isOn: $editor.aiProtectSpeech)
                                    .toggleStyle(.checkbox)
                            }
                            .font(.caption2)
                            .padding(.top, 4)
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    } else if recipe == .summaryRoughCut {
                        HStack(spacing: 4) {
                            TextField("초", value: $editor.aiSummaryTargetSeconds, format: .number)
                                .frame(width: 50).monospacedDigit()
                                .help("요약 목표 길이(초)")
                            Text("초").font(.caption)
                            Spacer()
                            ForEach([30.0, 60.0, 180.0], id: \.self) { sec in
                                Button(sec < 60 ? "\(Int(sec))초" : "\(Int(sec / 60))분") {
                                    editor.aiSummaryTargetSeconds = sec
                                }
                                .buttonStyle(.bordered)
                                .tint(abs(editor.aiSummaryTargetSeconds - sec) < 1 ? .accentColor : nil)
                                .controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                }
            }
        }
    }

    // MARK: - 기능 #1: AI 다국어 더빙 트랙 섹션

    private var aiDubbingSection: some View {
        @Bindable var editor = model.editor
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("AI 다국어 더빙 트랙", systemImage: "waveform.and.person.filled")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if editor.project.dubbingTrack != nil {
                    Button("제거", role: .destructive) {
                        editor.removeDubbingTrack()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }
            }

            if !editor.availableDubbingVoices.isEmpty {
                Picker("음성", selection: $editor.selectedDubbingVoice) {
                    Text("자동 (자막 언어 맞춤)").tag("")
                    ForEach(editor.availableDubbingVoices) { voice in
                        Text(voice.displayLabel).tag(voice.name)
                    }
                }
                .controlSize(.small)
                .disabled(editor.isSynthesizingDubbing)
            }

            if editor.isSynthesizingDubbing {
                HStack(spacing: 8) {
                    ProgressView(value: editor.dubbingProgress)
                    Text("\(Int((editor.dubbingProgress * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                    Button("취소") {
                        editor.cancelDubbingSynthesis()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                if !editor.dubbingStatusMessage.isEmpty {
                    Text(editor.dubbingStatusMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Button {
                    editor.generateDubbingFromSelectedTrack()
                } label: {
                    Label(
                        editor.project.dubbingTrack == nil ? "선택 자막으로 AI 더빙 생성" : "AI 더빙 다시 생성",
                        systemImage: "mic.badge.plus"
                    )
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(editor.project.totalCueCount == 0 || editor.project.clips.isEmpty)
                .help("선택한 번역/원문 자막 트랙의 타임코드에 맞춰 AI 더빙 음성을 합성하고 원본 음성을 자동 덕킹합니다")
            }

            if let dub = editor.project.dubbingTrack {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(dub.name) · \(dub.segments.count)문장")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        Toggle("음소거", isOn: Binding(
                            get: { dub.isMuted },
                            set: { v in editor.updateDubbingTrack { $0.isMuted = v } }
                        ))
                        .toggleStyle(.checkbox)
                        .controlSize(.mini)
                        .font(.caption2)
                    }

                    HStack {
                        Text("더빙 음량")
                        Spacer()
                        Text("\(Int((dub.volume * 100).rounded()))%")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.caption2)
                    Slider(
                        value: Binding(
                            get: { dub.volume },
                            set: { v in editor.updateDubbingTrack { $0.volume = v } }
                        ),
                        in: 0...1.5,
                        step: 0.05
                    )
                    .controlSize(.mini)

                    Toggle("더빙 중 원본 음성 완전 음소거", isOn: Binding(
                        get: { dub.muteOriginalDuringDub },
                        set: { v in editor.updateDubbingTrack { $0.muteOriginalDuringDub = v } }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.mini)
                    .font(.caption2)

                    if !dub.muteOriginalDuringDub {
                        HStack {
                            Text("원본 음성 덕킹")
                            Spacer()
                            Text("\(Int((dub.originalAudioDuckingFactor * 100).rounded()))%")
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                        .font(.caption2)
                        Slider(
                            value: Binding(
                                get: { dub.originalAudioDuckingFactor },
                                set: { v in editor.updateDubbingTrack { $0.originalAudioDuckingFactor = v } }
                            ),
                            in: 0...0.6,
                            step: 0.05
                        )
                        .controlSize(.mini)
                    }
                }
                .padding(8)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    // MARK: - 기능 #3: Apple Vision 프라이버시 블러 / 모자이크 자동 추적 섹션

    private var privacyBlurSection: some View {
        let cfg = editor.project.privacyBlur
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("AI 프라이버시 블러 · 모자이크", systemImage: "eye.slash.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !cfg.boxes.isEmpty {
                    Toggle("", isOn: Binding(
                        get: { cfg.isEnabled },
                        set: { v in editor.updatePrivacyBlur { $0.isEnabled = v } }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("얼굴 자동 추적 가리기", isOn: Binding(
                    get: { cfg.blurFaces },
                    set: { v in editor.updatePrivacyBlur { $0.blurFaces = v } }
                ))
                if cfg.blurFaces {
                    Toggle("대표 화자(중앙 인물) 제외 · 행인만 가리기", isOn: Binding(
                        get: { cfg.excludePrimarySpeaker },
                        set: { v in editor.updatePrivacyBlur { $0.excludePrimarySpeaker = v } }
                    ))
                    .padding(.leading, 14)
                }
                Toggle("화면 속 개인정보 텍스트 (전화·이메일·번호판)", isOn: Binding(
                    get: { cfg.blurScreenText },
                    set: { v in editor.updatePrivacyBlur { $0.blurScreenText = v } }
                ))
            }
            .toggleStyle(.checkbox)
            .controlSize(.mini)
            .font(.caption2)

            HStack(spacing: 8) {
                Picker("스타일", selection: Binding(
                    get: { cfg.style },
                    set: { v in editor.updatePrivacyBlur { $0.style = v } }
                )) {
                    ForEach(PrivacyBlurStyle.allCases) { st in
                        Text(st.title).tag(st)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
            }

            HStack {
                Text("강도")
                    .font(.caption2)
                Slider(
                    value: Binding(
                        get: { cfg.intensity },
                        set: { v in editor.updatePrivacyBlur { $0.intensity = v } }
                    ),
                    in: 0.25...1.0,
                    step: 0.05
                )
                .controlSize(.mini)
                Text("\(Int((cfg.intensity * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if editor.isTrackingPrivacy {
                HStack(spacing: 8) {
                    ProgressView(value: editor.privacyProgress)
                    Text("\(Int((editor.privacyProgress * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                    Button("취소") {
                        editor.cancelPrivacyTracking()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                if !editor.privacyStatusMessage.isEmpty {
                    Text(editor.privacyStatusMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 6) {
                    Button {
                        editor.runPrivacyTracking()
                    } label: {
                        Label(
                            cfg.boxes.isEmpty ? "Vision 자동 추적 실행" : "다시 추적 (\(cfg.boxes.count)개)",
                            systemImage: "face.dashed.fill"
                        )
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(editor.project.clips.isEmpty || (!cfg.blurFaces && !cfg.blurScreenText))

                    if !cfg.boxes.isEmpty {
                        Button("초기화") {
                            editor.clearPrivacyBoxes()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: - Phase 3: 시맨틱 비주얼 장면 검색 (Premiere Media Intelligence 스타일)

    private var visualSceneSearchSection: some View {
        @Bindable var editor = model.editor
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("시맨틱 장면 검색 (Vision)", systemImage: "eye.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(editor.visualScenes.isEmpty ? "장면 인덱싱" : "다시 분석") {
                    editor.runVisualSceneIndexing()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(editor.isRunningAIEdit || editor.project.clips.isEmpty)
                .help("Apple Vision으로 키프레임 장면을 로컬 분류해 자연어 검색·AI 편집에 반영합니다")
            }

            if !editor.visualScenes.isEmpty {
                TextField("장면 검색 (예: 인물, 야외, 화면, 음식…)", text: $editor.visualSceneSearchQuery)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                let matched = editor.filteredVisualScenes
                if matched.isEmpty {
                    Text("일치하는 장면이 없습니다.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    VStack(spacing: 4) {
                        ForEach(matched.prefix(8)) { scene in
                            Button {
                                editor.previewTimeRange(start: scene.time)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(VideoEditorModel.formatTimestamp(scene.time))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(Color.accentColor)
                                    Text(scene.description)
                                        .font(.caption2)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Image(systemName: "play.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                Text("장면을 인덱싱하면 '야외 장면만 남겨줘', '화면 공유 구간 2배속' 같은 시각 기반 AI 편집이 가능합니다.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Phase 2: 숏폼 / 편집 변형 프로젝트 관리

    private var savedVariantsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("편집 변형 (\(editor.savedVariants.count))", systemImage: "square.stack.3d.up")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("현재 저장") {
                    editor.saveCurrentAsVariant()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(editor.project.clips.isEmpty)
                .help("현재 타임라인을 별도 변형 프로젝트로 스냅샷 저장합니다")
            }

            if editor.savedVariants.isEmpty {
                Text("하이라이트나 요약본을 별도 변형으로 저장해 두고 메인 타임라인과 자유롭게 전환할 수 있습니다.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 5) {
                    ForEach(editor.savedVariants) { variant in
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text(variant.name)
                                        .font(.caption2.weight(.semibold))
                                        .lineLimit(1)
                                    if let score = variant.hookScore {
                                        Text("\(score)점")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.green)
                                    }
                                }
                                Text("\(VideoEditorModel.formatTimestamp(variant.project.totalDuration)) · \(variant.project.aspectPreset.title)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Button("불러오기") {
                                editor.loadVariant(variant)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            Button {
                                editor.deleteVariant(id: variant.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityLabel("변형 삭제")
                            .buttonStyle(.borderless)
                            .help("변형 삭제")
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }

    private var autoFramingQuickSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("스마트 숏폼 도구")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Button {
                editor.autoFrameFaceForCurrentProject()
            } label: {
                Label("화자 얼굴 중심 9:16 자동 프레이밍 (Vision)", systemImage: "face.dashed")
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(editor.isRunningAIEdit || editor.project.clips.isEmpty)
            .help("Apple Vision 얼굴 인식으로 화자가 9:16 세로 화면 중앙에 오도록 크롭 중심점을 자동 설정합니다")
        }
    }
}

struct EditingLLMSettingsTab: View {
    var body: some View {
        ScrollView {
            EditingLLMControls()
                .padding(20)
                .background(.background, in: RoundedRectangle(cornerRadius: 12))
                .padding(20)
        }
    }
}

struct AIEditLLMSettingsPopover: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var editor = model.editor
        VStack(alignment: .leading, spacing: 12) {
            EditingLLMControls()
            Divider()
            Toggle("영상 분석 LLM 사용", isOn: $editor.aiUseVisionLLM)
            if editor.aiUseVisionLLM {
                Picker("채팅 영상 분석", selection: $editor.agentUsesVLMServer) {
                    Text("편집용 서버").tag(false)
                    Text("인물 탭의 VLM 설정").tag(true)
                }.pickerStyle(.segmented)
                if !editor.agentUsesVLMServer {
                    TextField("비전 모델 이름 (비우면 편집용 모델)", text: $editor.aiVisionModel)
                        .textFieldStyle(.roundedBorder)
                } else {
                    Text(editor.vlmSettings.useEditingLLM ? "편집용 모델 사용" : editor.vlmSettings.modelName)
                        .font(.caption)
                }
                Text("‘영상 LLM 분석’을 실행하면 V1 원본의 장면별 대표 이미지와 대사 일부를 선택한 서버로 보냅니다. 이후 편집 요청에는 분석 결과를 글로 전달합니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()

            // Phase 4: 외부 AI 에이전트(MCP / REST) 타임라인 연동
            let apiServer = EmbeddedAPIServer.shared
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("외부 에이전트 MCP · REST API", systemImage: "network")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { apiServer.isEnabled },
                        set: { enabled in
                            apiServer.isEnabled = enabled
                            Task { await apiServer.apply() }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                Text(apiServer.state == .running
                     ? "실행 중: http://127.0.0.1:\(apiServer.port)/mcp"
                     : "켜면 Claude·Antigravity 등 외부 에이전트가 로컬 MCP/REST로 타임라인을 직접 편집할 수 있습니다.")
                    .font(.caption2)
                    .foregroundStyle(apiServer.state == .running ? .green : .secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("MCP 연결 설정 JSON 복사", systemImage: "doc.on.doc") {
                    let config = """
                    {
                      "mcpServers": {
                        "vautolang-editor": {
                          "url": "http://127.0.0.1:\(apiServer.port)/mcp"
                        }
                      }
                    }
                    """
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(config, forType: .string)
                    editor.statusMessage = "MCP 연결 설정 JSON을 클립보드에 복사했습니다."
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

private struct EditingLLMControls: View {
    @Environment(AppModel.self) private var model
    @State private var runtime = ManagedRuntimeManager.shared
    @State private var isShowingManagedModels = false
    @State private var isTogglingServer = false
    @State private var startError: String?

    var body: some View {
        @Bindable var editor = model.editor
        let busy = AppModel.isEditingLLMBusy
        let installedModels = runtime.models(for: .editing).filter { runtime.installed.contains($0.id) }
        let serverStatus = runtime.servers[.editing] ?? ManagedRuntimeServerStatus()

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("편집·생성 LLM").font(.headline)
                Spacer()
                Button("자체 모델 · 서버 관리…", systemImage: "cpu") {
                    isShowingManagedModels = true
                }
                .controlSize(.small)
                .help("편집용 LLM 탭에서 모델과 컨텍스트를 관리합니다.")
            }

            HStack {
                CloudModelButton().disabled(busy)
                Text("OpenAI · Claude · Gemini · OpenRouter").font(.caption).foregroundStyle(.secondary)
            }
            Text(busy ? "AI 편집이 진행 중입니다. 작업이 끝나면 연결 설정을 변경할 수 있습니다." : "모든 편집 창에 자동으로 적용됩니다. 번역용 모델은 별도로 설정할 수 있습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Picker("연결 방식", selection: $editor.aiEditPreference.mode) {
                ForEach(AIEditLLMMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.radioGroup)
            .disabled(busy || isTogglingServer)

            switch editor.aiEditPreference.mode {
            case .managedLocal:
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(serverStatusColor(serverStatus.phase))
                            .frame(width: 8, height: 8)
                        Text("자체 llama.cpp 서버 (127.0.0.1:\(ManagedRuntimeRole.editing.port))")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text(serverStatus.phase.rawValue)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if installedModels.isEmpty {
                        Text("설치된 GGUF 모델이 없습니다. '자체 모델 · 서버 관리…'에서 모델을 다운로드하면 인터넷 없이 로컬 Metal GPU로 AI 편집을 실행할 수 있습니다.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Picker("사용 모델", selection: Binding(
                            get: { runtime.selected(.editing)?.id ?? installedModels[0].id },
                            set: { newID in
                                if let chosen = installedModels.first(where: { $0.id == newID }) {
                                    isTogglingServer = true
                                    Task {
                                        await runtime.select(chosen, for: .editing)
                                        isTogglingServer = false
                                    }
                                }
                            }
                        )) {
                            ForEach(installedModels) { m in
                                Text("\(m.name) (\(ByteCountFormatter.string(fromByteCount: m.bytes, countStyle: .file)))").tag(m.id)
                            }
                        }
                        .controlSize(.small)
                        .disabled(isTogglingServer || busy)
                    }

                    HStack(spacing: 6) {
                        Button(serverStatus.phase == .ready ? "서버 중지" : "서버 미리 시작") {
                            startError = nil
                            isTogglingServer = true
                            Task {
                                if serverStatus.phase == .ready {
                                    await runtime.stop(.editing)
                                } else {
                                    do { try await runtime.ensureReady(.editing) }
                                    catch { startError = error.localizedDescription }
                                }
                                isTogglingServer = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(installedModels.isEmpty || isTogglingServer || busy)
                        Picker("컨텍스트", selection: Binding(
                            get: { runtime.editingContext },
                            set: { size in
                                isTogglingServer = true
                                startError = nil
                                Task {
                                    defer { isTogglingServer = false }
                                    do { try await runtime.setEditingContext(size) }
                                    catch { startError = error.localizedDescription }
                                }
                            }
                        )) {
                            ForEach(ManagedRuntimeManager.contextOptions, id: \.self) { size in
                                Text("\(size.formatted()) 토큰").tag(size)
                            }
                        }
                        .fixedSize()
                        .controlSize(.small)
                        .disabled(isTogglingServer || busy)
                        .help("값이 클수록 메모리를 더 사용합니다. 변경하면 실행 중인 편집 서버가 재시작됩니다.")
                    }

                    if let err = serverStatus.error ?? startError, !err.isEmpty {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }
                .padding(10)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))

            case .inheritApp:
                VStack(alignment: .leading, spacing: 6) {
                    Text("앱의 현재 번역 엔진 설정을 우선 따릅니다. 자체 llama.cpp 서버가 설정되었거나 GGUF 모델이 설치되어 있으면 자동 기동해 사용하며, 없으면 외부 LLM 서버 → 로컬 Ollama 순으로 연결합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                }

            case .remoteWorker:
                EditRemoteModelStatus()

            case .customEndpoint:
                VStack(alignment: .leading, spacing: 6) {
                    Text(editor.aiEditPreference.customEndpoint).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    TextField("모델 이름", text: $editor.aiEditPreference.customModel).textFieldStyle(.roundedBorder)
                    EditorModelCatalog(preference: $editor.aiEditPreference)
                        .id(editor.aiEditPreference.customEndpoint)
                }
                .disabled(busy)
            }

            // 직접 고른 외부 모델은 나누지 않습니다.
            if editor.aiEditPreference.mode != .customEndpoint, editor.aiEditPreference.mode != .remoteWorker {
                Divider()
                EditLLMWorkerSection()
            }

            if let error = EditingLLMSettings.shared.saveError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).font(.caption)
            }
        }
        .onAppear {
            runtime.refreshInstalled()
        }
        .sheet(isPresented: $isShowingManagedModels) {
            ManagedRuntimeModelsSheet(openEditing: true)
                .environment(model)
        }
    }

    private func serverStatusColor(_ phase: ManagedRuntimeServerPhase) -> Color {
        switch phase {
        case .ready: .green
        case .starting, .stopping: .orange
        case .failed, .unresponsive: .red
        case .stopped: .secondary
        }
    }
}

private struct AIEditStyleManagerPopover: View {
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var instructions = ""
    @State private var aspect: VideoEditAspectPreset = .original
    @State private var colorPreset = "original"
    @State private var maxChars = 20
    @State private var normalizeLoudness = true

    private var editor: VideoEditorModel { model.editor }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("커스텀 편집 스타일 프로필")
                .font(.headline)

            Form {
                Section("새 스타일 추가") {
                    TextField("스타일 이름 (예: 테크 리뷰 쇼츠)", text: $name)
                    TextField("AI 편집 지시문", text: $instructions, axis: .vertical)
                        .lineLimit(2...4)
                    Picker("기본 비율", selection: $aspect) {
                        ForEach(VideoEditAspectPreset.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    Picker("기본 색감", selection: $colorPreset) {
                        Text("원본").tag("original")
                        Text("선명 (Vivid)").tag("vivid")
                        Text("따뜻함 (Warm)").tag("warm")
                        Text("시네마 (Cinema)").tag("cinema")
                        Text("흑백").tag("monochrome")
                    }
                    Stepper("자막 줄 길이: \(maxChars)자", value: $maxChars, in: 12...36, step: 2)
                    Toggle("-16 LUFS 음량 정규화 선호", isOn: $normalizeLoudness)
                }

                if !editor.customStyleProfiles.isEmpty {
                    Section("저장된 사용자 스타일") {
                        ForEach(editor.customStyleProfiles) { profile in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.name).font(.caption.weight(.semibold))
                                    Text(profile.instructions).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    editor.deleteCustomStyleProfile(id: profile.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("스타일 저장") {
                    editor.addCustomStyleProfile(
                        name: name,
                        instructions: instructions,
                        preferredAspect: aspect,
                        preferredColorPreset: colorPreset,
                        maxCharsPerLine: maxChars,
                        normalizeLoudness: normalizeLoudness
                    )
                    name = ""
                    instructions = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 400, height: 460)
    }
}

// MARK: - 기능 #2: 클립 내 오디오 파형(Waveform) & 무음 음영 오버레이

private struct EditorClipWaveformOverlay: View {
    let peaks: [Float]

    var body: some View {
        Canvas { context, size in
            guard !peaks.isEmpty, size.width > 4, size.height > 8 else { return }
            let barCount = peaks.count
            let stepX = size.width / CGFloat(barCount)
            let barWidth = max(1.0, stepX * 0.65)
            let maxBarHeight = size.height * 0.44
            let baselineY = size.height - 2

            var path = Path()
            for (idx, peak) in peaks.enumerated() {
                let h = max(1.5, CGFloat(peak) * maxBarHeight)
                let x = CGFloat(idx) * stepX
                path.addRoundedRect(
                    in: CGRect(x: x, y: baselineY - h, width: barWidth, height: h),
                    cornerSize: CGSize(width: 0.75, height: 0.75)
                )
            }
            context.fill(path, with: .color(.white.opacity(0.68)))
        }
    }
}

private struct EditorClipSilenceShadingOverlay: View {
    let clip: VideoClipSegment
    let silences: [DetectedSilenceRange]

    var body: some View {
        Canvas { context, size in
            let span = clip.trimmedSourceDuration
            guard span > 0.1, size.width > 4 else { return }
            for silence in silences where silence.duration >= 0.7 {
                let overlapStart = max(clip.sourceStart, silence.start)
                let overlapEnd = min(clip.sourceEnd, silence.end)
                guard overlapEnd > overlapStart else { continue }
                let x = CGFloat((overlapStart - clip.sourceStart) / span) * size.width
                let w = max(2, CGFloat((overlapEnd - overlapStart) / span) * size.width)
                let rect = CGRect(x: x, y: 0, width: w, height: size.height)
                context.fill(Path(rect), with: .color(.red.opacity(0.24)))
            }
        }
    }
}

// MARK: - 영상 클립 전환 효과 실시간 프리뷰 오버레이

struct EditorTransitionPreviewOverlay: View {
    let editor: VideoEditorModel

    var body: some View {
        if let state = editor.activeTransitionAtPlayhead { TransitionGraphic(state:state) }
    }
}

struct TransitionGraphic:View {
    let state:ActiveTransitionPreviewState
    var body:some View {
        Group {
            GeometryReader { geo in
                let p = state.progress
                let intensity = state.intensity
                ZStack {
                    switch state.type {
                    case .none:
                        EmptyView()
                    case .fadeToBlack:
                        Color.black.opacity(intensity)
                    case .fadeToWhite:
                        Color.white.opacity(intensity)
                    case .fadeGrays:
                        Color(white: 0.45).opacity(intensity * 0.72)
                    case .crossDissolve:
                        Color.black.opacity(intensity * 0.45)
                    case .distance:
                        LinearGradient(
                            colors: [Color.purple.opacity(0.35 * intensity), Color.cyan.opacity(0.35 * intensity)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    case .hBlur:
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.28 * intensity), .black.opacity(0.35 * intensity), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    case .wipeLeft, .smoothLeft:
                        let barX = geo.size.width * (1.0 - p)
                        let widthFactor: CGFloat = state.type == .smoothLeft ? 0.36 : 0.22
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.75 * intensity), .clear],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(24, geo.size.width * widthFactor), height: geo.size.height)
                            .position(x: barX, y: geo.size.height / 2)
                    case .wipeRight, .smoothRight:
                        let barX = geo.size.width * p
                        let widthFactor: CGFloat = state.type == .smoothRight ? 0.36 : 0.22
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.75 * intensity), .clear],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(24, geo.size.width * widthFactor), height: geo.size.height)
                            .position(x: barX, y: geo.size.height / 2)
                    case .wipeUp:
                        let barY = geo.size.height * (1.0 - p)
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.75 * intensity), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: geo.size.width, height: max(24, geo.size.height * 0.24))
                            .position(x: geo.size.width / 2, y: barY)
                    case .wipeDown:
                        let barY = geo.size.height * p
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.75 * intensity), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: geo.size.width, height: max(24, geo.size.height * 0.24))
                            .position(x: geo.size.width / 2, y: barY)
                    case .wipeDiagonalTL, .wipeDiagonalBR:
                        let prog = state.type == .wipeDiagonalTL ? (1.0 - p) : p
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.78 * intensity), .clear],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(28, geo.size.width * 0.24), height: hypot(geo.size.width, geo.size.height) * 1.2)
                            .rotationEffect(.degrees(-45))
                            .position(x: geo.size.width * prog, y: geo.size.height * prog)
                    case .slideLeft:
                        let barX = geo.size.width * (1.0 - p)
                        Rectangle()
                            .fill(Color.black.opacity(0.85 * intensity))
                            .frame(width: max(6, geo.size.width * 0.04), height: geo.size.height)
                            .position(x: barX, y: geo.size.height / 2)
                    case .slideRight:
                        let barX = geo.size.width * p
                        Rectangle()
                            .fill(Color.black.opacity(0.85 * intensity))
                            .frame(width: max(6, geo.size.width * 0.04), height: geo.size.height)
                            .position(x: barX, y: geo.size.height / 2)
                    case .slideUp:
                        let barY = geo.size.height * (1.0 - p)
                        Rectangle()
                            .fill(Color.black.opacity(0.85 * intensity))
                            .frame(width: geo.size.width, height: max(6, geo.size.height * 0.04))
                            .position(x: geo.size.width / 2, y: barY)
                    case .slideDown:
                        let barY = geo.size.height * p
                        Rectangle()
                            .fill(Color.black.opacity(0.85 * intensity))
                            .frame(width: geo.size.width, height: max(6, geo.size.height * 0.04))
                            .position(x: geo.size.width / 2, y: barY)
                    case .circleOpen, .circleClose, .circleCrop:
                        let maxR = hypot(geo.size.width, geo.size.height) * 0.6
                        let factor: Double = switch state.type {
                        case .circleOpen: p
                        case .circleClose: 1.0 - p
                        default: 1.0 - intensity
                        }
                        let holeR = max(0, maxR * CGFloat(factor))
                        Path { path in
                            path.addRect(CGRect(origin: .zero, size: geo.size))
                            let circleRect = CGRect(
                                x: geo.size.width / 2 - holeR,
                                y: geo.size.height / 2 - holeR,
                                width: holeR * 2,
                                height: holeR * 2
                            )
                            path.addEllipse(in: circleRect)
                        }
                        .fill(Color.black.opacity(0.92 * max(0.25, intensity)), style: FillStyle(eoFill: true))
                    case .rectCrop:
                        let factor = CGFloat(max(0.05, 1.0 - intensity))
                        let w = geo.size.width * factor
                        let h = geo.size.height * factor
                        Path { path in
                            path.addRect(CGRect(origin: .zero, size: geo.size))
                            path.addRect(CGRect(
                                x: (geo.size.width - w) / 2,
                                y: (geo.size.height - h) / 2,
                                width: w,
                                height: h
                            ))
                        }
                        .fill(Color.black.opacity(0.9 * max(0.25, intensity)), style: FillStyle(eoFill: true))
                    case .radial:
                        let angle = Angle.degrees(p * 360.0)
                        Path { path in
                            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                            let radius = hypot(geo.size.width, geo.size.height) * 0.7
                            path.move(to: center)
                            path.addArc(center: center, radius: radius, startAngle: .degrees(-90), endAngle: .degrees(-90) + angle, clockwise: false)
                            path.closeSubpath()
                        }
                        .fill(Color.black.opacity(0.45 * intensity))
                    case .horzOpen, .squeezeH:
                        let curtainW = geo.size.width * 0.5 * CGFloat(intensity)
                        HStack(spacing: 0) {
                            Color.black.opacity(0.88).frame(width: curtainW)
                            Spacer(minLength: 0)
                            Color.black.opacity(0.88).frame(width: curtainW)
                        }
                    case .vertOpen, .squeezeV:
                        let shutterH = geo.size.height * 0.5 * CGFloat(intensity)
                        VStack(spacing: 0) {
                            Color.black.opacity(0.88).frame(height: shutterH)
                            Spacer(minLength: 0)
                            Color.black.opacity(0.88).frame(height: shutterH)
                        }
                    case .zoomIn:
                        RadialGradient(
                            colors: [.clear, .black.opacity(0.7 * intensity)],
                            center: .center,
                            startRadius: geo.size.width * 0.15,
                            endRadius: geo.size.width * 0.65
                        )
                    case .pixelize:
                        Canvas { ctx, size in
                            let cols = 12
                            let rows = 7
                            let cw = size.width / CGFloat(cols)
                            let ch = size.height / CGFloat(rows)
                            for r in 0..<rows {
                                for c in 0..<cols {
                                    let checker = ((r + c) % 2 == 0) ? 0.36 : 0.14
                                    ctx.fill(
                                        Path(CGRect(x: CGFloat(c) * cw, y: CGFloat(r) * ch, width: cw - 1, height: ch - 1)),
                                        with: .color(.black.opacity(checker * intensity))
                                    )
                                }
                            }
                        }
                    case .dissolve:
                        RadialGradient(
                            colors: [.white.opacity(0.32 * intensity), .black.opacity(0.48 * intensity)],
                            center: .center,
                            startRadius: 4,
                            endRadius: max(geo.size.width, geo.size.height) * 0.65
                        )
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

// MARK: - 기능 #3: 프라이버시 블러 · 모자이크 실시간 프리뷰 오버레이 (AVPlayer · libmpv 공용)

struct EditorPrivacyBlurPreviewOverlay: View {
    let editor: VideoEditorModel

    var body: some View {
        let cfg = editor.project.privacyBlur
        let boxes = editor.activePrivacyBoxesAtPlayhead
        if cfg.isEnabled && !boxes.isEmpty {
            GeometryReader { geo in
                ZStack {
                    ForEach(boxes) { box in
                        let r = box.rect
                        let w = max(16, CGFloat(r.width) * geo.size.width)
                        let h = max(16, CGFloat(r.height) * geo.size.height)
                        let cx = (CGFloat(r.x) + CGFloat(r.width) * 0.5) * geo.size.width
                        let cy = (CGFloat(r.y) + CGFloat(r.height) * 0.5) * geo.size.height

                        Group {
                            if cfg.style == .mosaic {
                                ZStack {
                                    Rectangle()
                                        .fill(.ultraThinMaterial)
                                    Canvas { ctx, sz in
                                        let cell = max(6, CGFloat(14.0 * cfg.intensity))
                                        var row = 0
                                        var y: CGFloat = 0
                                        while y < sz.height {
                                            var col = 0
                                            var x: CGFloat = 0
                                            while x < sz.width {
                                                let dark = (row + col).isMultiple(of: 2)
                                                ctx.fill(
                                                    Path(CGRect(x: x, y: y, width: cell, height: cell)),
                                                    with: .color(dark ? .black.opacity(0.35) : .white.opacity(0.22))
                                                )
                                                x += cell
                                                col += 1
                                            }
                                            y += cell
                                            row += 1
                                        }
                                    }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            } else {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(.regularMaterial)
                                    .opacity(min(0.98, 0.72 + cfg.intensity * 0.26))
                            }
                        }
                        .overlay(
                            RoundedRectangle(cornerRadius: cfg.style == .mosaic ? 6 : 10, style: .continuous)
                                .strokeBorder(Color.yellow.opacity(0.55), lineWidth: 1)
                        )
                        .frame(width: w, height: h)
                        .position(x: cx, y: cy)
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

private struct AudioSegmentWaveform: View {
    let editor: VideoEditorModel
    let track: AudioBGMTrack
    let span: Double
    let buckets: Int

    var body: some View {
        let clip = VideoClipSegment(id: track.id, sourcePath: track.sourcePath,
            sourceDuration: track.sourceDuration, sourceStart: track.sourceStart,
            sourceEnd: min(track.sourceEnd, track.sourceStart + span * track.playbackRate))
        EditorClipWaveformOverlay(peaks: editor.clipWaveforms[track.id] ?? [])
            .opacity(0.55)
            .onChange(of: clip, initial: true) { _, _ in editor.ensureWaveform(for: clip, desiredBuckets: buckets) }
            .onChange(of:editor.cacheEpoch){editor.ensureWaveform(for:clip,desiredBuckets:buckets)}
            .onChange(of: buckets) { _, count in editor.ensureWaveform(for: clip, desiredBuckets: count) }
    }
}

private struct AudioTrackDrag: ViewModifier {
    let editor: VideoEditorModel
    let track: AudioBGMTrack
    let pps: CGFloat
    let additional: Bool
    @GestureState private var offset = CGSize.zero

    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .offset(x: track.timelineStart * pps, y: additional && track.linkedVideoID == nil ? offset.height : 0)
            .modifier(LinkedClipDragPreview(editor: editor, owner: track.id, video: track.linkedVideoID,
                dx: max(-track.timelineStart * pps, offset.width)))
            .gesture(DragGesture(minimumDistance: 3)
                .updating($offset) { drag, state, _ in state = drag.translation }
                .onEnded { drag in
                    let start = abs(drag.translation.width) < 3 ? track.timelineStart : editor.layerStart(track.timelineStart + drag.translation.width / pps)
                    if additional {
                        editor.moveAudio(track.id, to: start, by: Int((drag.translation.height / 31).rounded()))
                    } else {
                        editor.updateBGMTrack { $0.timelineStart = start }
                    }
                })
    }
}

private struct AudioTrackHeader: View {
    let editor: VideoEditorModel
    let index: Int
    let lane: TimelineLane<AudioBGMTrack>

    var body: some View {
        let isMuted = lane.items.allSatisfy(\.isMuted)
        HStack(spacing: 8) {
            Text("A\(index + 2)").font(.caption.weight(.medium))
                .foregroundStyle(lane.items.contains { $0.isSolo == true } ? Color.orange : Color.primary)
            Button(isMuted ? "음소거 해제" : "음소거", systemImage: isMuted ? "speaker.slash" : "speaker.wave.2") {
                editor.editAudioLane(lane.id) { $0.isMuted = !isMuted }
            }
            .labelStyle(.iconOnly)
            Menu {
                if lane.items.count == 1, let track = lane.items.first {
                    AudioTrackActions(editor: editor, track: track)
                    Divider()
                }
                AudioLaneActions(editor: editor, lane: lane)
            } label: { Image(systemName: "ellipsis.circle") }
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .help(lane.items.map(\.displayName).joined(separator: "\n"))
    }
}

/// 오디오 트랙 전체에 적용하는 메뉴입니다.
struct AudioLaneActions: View {
    let editor: VideoEditorModel
    let lane: TimelineLane<AudioBGMTrack>

    var body: some View {
        let lanes = editor.project.audioLanes
        let isSolo = lane.items.contains { $0.isSolo == true }
        Button("이 트랙에 클립 추가…", systemImage: "plus") { editor.chooseAudioLayers(lane: lane.id) }
        Button(isSolo ? "솔로 해제" : "보조 오디오 솔로") { editor.editAudioLane(lane.id) { $0.isSolo = !isSolo } }
        Button("트랙 위로") { editor.moveAudioLane(lane.id, by: -1) }.disabled(lanes.first?.id == lane.id)
        Button("트랙 아래로") { editor.moveAudioLane(lane.id, by: 1) }.disabled(lanes.last?.id == lane.id)
        Divider()
        Button("트랙 삭제", role: .destructive) { editor.deleteAudioLane(lane.id) }
    }
}

private struct EditorModelCatalog: View {
    @Binding var preference: AIEditLLMPreference
    @State private var ids: [String] = []
    @State private var search = ""
    @State private var message = ""
    @State private var request: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("웹 모델 목록 새로고침", systemImage: "arrow.clockwise") {
                    let endpoint = preference.customEndpoint
                    let key = preference.customAPIKey
                    message = ""
                    request = Task {
                        defer { request = nil }
                        do {
                            let result = try await ExternalLLMClient.fetchAvailableModels(endpoint: endpoint, apiKey: key)
                            try Task.checkCancellation()
                            ids = result
                            message = result.isEmpty ? "사용 가능한 모델이 없습니다." : ""
                        } catch is CancellationError {
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                }
                .disabled(request != nil || preference.customEndpoint.isEmpty)
                if let request {
                    ProgressView().controlSize(.small)
                    Button("취소") { request.cancel() }
                } else if !ids.isEmpty {
                    Text("\(ids.count)개 · 등록일이 있으면 최신순").foregroundStyle(.secondary)
                }
            }
            if !message.isEmpty { Text(message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            if !ids.isEmpty {
                TextField("모델 검색", text: $search).textFieldStyle(.roundedBorder)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(ids.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { id in
                            Button {
                                preference.customModel = id
                            } label: {
                                HStack {
                                    Image(systemName: preference.customModel == id ? "checkmark.circle.fill" : "circle")
                                    Text(id).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(id)
                        }
                    }
                }.frame(height: 104)
            }
            Text("채팅을 지원하는 모델을 선택하세요. 외부 모델로 편집을 실행하면 자막과 지시문이 해당 서버로 전송됩니다.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .controlSize(.small)
        .onChange(of: preference.customAPIKey) { request?.cancel(); ids = []; message = "" }
        .onDisappear { request?.cancel() }
    }
}

struct ClipAudioAction: View {
    let editor: VideoEditorModel
    let clipID: UUID
    let detachedID: UUID?

    var body: some View {
        if let detachedID, let track = editor.project.audioTracks.first(where: { $0.segment?.detachedID == detachedID }) {
            let groupAudio = editor.project.audioTracks.filter { $0.segment?.detachedID == detachedID }
            let groupVideo = EditTimelineEngine.detachedPlacements(in: editor.project).map(\.clip).filter { $0.detachedAudioID == detachedID }
            let audio = groupAudio.first { $0.id == clipID || $0.linkedVideoID == clipID }
                ?? groupAudio.first { item in
                    groupVideo.contains { $0.id == clipID && abs($0.sourceStart - item.sourceStart) < 0.001 }
                } ?? track
            if let video = groupVideo.first(where: { $0.id == clipID || $0.id == audio.linkedVideoID })
                ?? groupVideo.first(where: { abs($0.sourceStart - audio.sourceStart) < 0.001 })
                ?? groupVideo.first {
                let linked = audio.linkedVideoID == video.id
                Button(linked ? "영상·음성 연결 해제" : "영상·음성 연결", systemImage: linked ? "link.badge.plus" : "link") {
                    editor.setAudioLink(videoID: video.id, audioID: audio.id, linked: !linked)
                }
                .help("연결 시 음성을 영상 위치에 맞추고 분할·이동·삭제를 함께 적용합니다.")
            }
            Button("원본 음성 복원", systemImage: "arrow.uturn.backward") {
                editor.removeAudio(track.id, restoreOriginal: true)
            }
            .help("이 클립에서 분리·분할한 음성을 모두 제거하고 원본 음성을 복원합니다. ⌘Z로 되돌릴 수 있습니다.")
        } else {
            Button("음성 분리 · 영상과 함께 이동", systemImage: "link") { editor.detachAudio(from: clipID) }
                .disabled(editor.detachingClipID != nil)
                .help("별도 음성 트랙을 만들고 영상과 함께 분할·이동·삭제합니다.")
            Button("음성 분리 · 독립 편집", systemImage: "waveform") { editor.detachAudio(from: clipID, linked: false) }
                .disabled(editor.detachingClipID != nil)
                .help("영상과 따로 이동할 수 있는 음성 트랙을 만듭니다.")
        }
    }
}

struct AudioTrackActions: View {
    let editor: VideoEditorModel
    let track: AudioBGMTrack

    var body: some View {
        if let dub = track.dub {
            Menu("다른 목소리로 다시 더빙", systemImage: "person.wave.2") {
                ForEach([SpeechVoice.women, SpeechVoice.men], id: \.self) { voices in
                    Section {
                        ForEach(voices) { voice in
                            Button { editor.remakeDubbing(track, voice: voice) } label: {
                                if voice == dub.voice { Label(voice.title, systemImage: "checkmark") } else { Text(voice.title) }
                            }
                        }
                    }
                }
            }
            .disabled(editor.dubbingItem != nil)
            Button("고친 자막으로 다시 더빙") { editor.remakeDubbing(track, voice: dub.voice) }
                .disabled(editor.dubbingItem != nil)
            Button("이 화자의 더빙 모두 다시 만들기") { editor.remakeDubbingOfSpeaker(track) }
                .disabled(editor.dubbingItem != nil)
            Divider()
        }
        Section(track.isLooping ? "반복을 끄면 자를 수 있습니다" : "재생 헤드에서") {
            Button(track.linkedVideoID == nil ? "음성 분할" : "영상·음성 함께 분할", systemImage: "scissors") { editor.cutAudio(track.id, action: .split) }
            Button("앞부분 자르기") { editor.cutAudio(track.id, action: .trimStart) }
            Button("뒷부분 자르기") { editor.cutAudio(track.id, action: .trimEnd) }
        }
        .disabled(!track.canCut(at: editor.currentTime))
        if track.segment != nil && track.linkedVideoID == nil {
            Picker("음성 배속", selection: Binding(
                get: { track.playbackRate },
                set: { rate in editor.editAudio(track.id) { $0.segment?.rate = rate } }
            )) {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                    Text(String(format: "%.3g×", rate)).tag(rate)
                }
            }
            .pickerStyle(.menu)
        }
        Button(track.isMuted ? "클립 음소거 해제" : "클립 음소거") { editor.editAudio(track.id) { $0.isMuted.toggle() } }
        Menu("음량") {
            ForEach([10, 25, 50, 75, 100], id: \.self) { level in
                Button("\(level)%") { editor.editAudio(track.id) { $0.volume = Double(level) / 100 } }
            }
        }
        Menu("페이드 인 / 아웃") {
            ForEach([0.0, 0.5, 1.0, 2.0, 3.0], id: \.self) { seconds in
                Button(seconds == 0 ? "없음" : String(format: "%.1f초", seconds)) {
                    editor.editAudio(track.id) { $0.fadeInDuration = seconds; $0.fadeOutDuration = seconds }
                }
            }
        }
        Button(track.isLooping ? "반복 끄기" : "끝까지 반복") {
            editor.editAudio(track.id) { $0.isLooping.toggle() }
        }.disabled(track.linkedVideoID != nil)
        Divider()
        Button("음성만 저장…", systemImage: "square.and.arrow.up") { editor.saveAudio(track) }
            .disabled(editor.isExporting || track.volume <= 0)
            .help("음소거와 반복을 제외하고 편집한 구간을 M4A로 저장합니다.")
        if let group = track.segment?.detachedID,
           editor.project.clips.contains(where: { $0.detachedAudioID == group }) ||
           editor.project.overlayClips.contains(where: { $0.detachedAudioID == group }) {
            ClipAudioAction(editor: editor, clipID: track.id, detachedID: group)
        }
        Button(track.linkedVideoID == nil ? "클립 삭제" : "연결된 영상·음성 함께 삭제", role: .destructive) { editor.removeAudio(track.id) }
    }
}

/// 미리보기 왼쪽 위의 "자막 언어" 메뉴. 트랙이 2개 이상일 때만 보이며, 어떤 언어 자막을 화면·내보내기에 쓸지 한 번에 고릅니다.
struct EditorSubtitleLanguageMenu: View {
    let editor: VideoEditorModel

    var body: some View {
        let tracks = editor.project.subtitleTracks.filter { !$0.cues.isEmpty }
        // 트랙 동시 보기에서는 V1 이름을 가리므로 재생 막대의 자막 메뉴에서 고릅니다.
        if tracks.count > 1, editor.showsSubtitles, !editor.showsTrackMonitor {
            let visible = tracks.filter(\.isVisible)
            Menu {
                Section("하나만 보기") {
                    ForEach(tracks) { track in
                        Button {
                            for (i, other) in tracks.enumerated() {
                                editor.updateTrack(id: other.id, recordUndo: i == 0) { $0.isVisible = other.id == track.id }
                            }
                        } label: {
                            if visible.count == 1 && visible.first?.id == track.id {
                                Label(Self.title(track), systemImage: "checkmark")
                            } else {
                                Text(Self.title(track))
                            }
                        }
                    }
                }
                Section("함께 보기 (위아래로 쌓임)") {
                    ForEach(tracks) { track in
                        Toggle(Self.title(track), isOn: Binding(
                            get: { track.isVisible },
                            set: { on in editor.updateTrack(id: track.id) { $0.isVisible = on } }
                        ))
                    }
                }
            } label: {
                Label(visible.isEmpty ? "자막 끔" : visible.map(Self.title).joined(separator: " + "),
                      systemImage: "captions.bubble")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .fixedSize()
            .help("화면과 내보내기에 쓸 자막 언어 선택 · 여러 개를 켜면 겹치지 않게 위아래로 쌓입니다")
            .accessibilityLabel("자막 언어")
        }
    }

    private static func title(_ track: EditableSubtitleTrack) -> String {
        if ScreenCaptionModel.owns(track) { return track.name }
        let lang = track.language.isEmpty ? "" : track.language.uppercased()
        if track.name.localizedCaseInsensitiveContains("원문") { return lang.isEmpty ? "원문" : "원문 \(lang)" }
        return lang.isEmpty ? track.name : lang
    }
}

/// 타임라인 위 막대의 수동 편집 아이콘: 키프레임 · 속도 곡선 · 마스크 · 역재생/안정화 · 프리즈.
/// 선택한 V1 클립(없으면 재생 위치의 클립)에 적용합니다.
struct TimelineManualEditTools: View {
    let editor: VideoEditorModel
    @State private var sheetTab: ProEditingInspectorSheetView.Tab?
    @State private var sheetClipID: UUID?

    private var targetClip: VideoClipSegment? {
        if let clip = editor.selectedClip { return clip }
        return editor.playheadClip
    }

    var body: some View {
        let clip = targetClip
        HStack(spacing: 3) {
            Divider().frame(height: 14)
            sheetButton("키프레임", "diamond.fill", .keyframes, on: !(clip?.keyframes.isEmpty ?? true), clip)
            sheetButton("속도 곡선", "waveform.path.ecg", .speedCurve, on: clip?.speedCurve?.isActive == true, clip)
            sheetButton("마스크·블렌드", "circle.lefthalf.filled", .maskAndBlend,
                        on: clip?.mask?.isActive == true || (clip.map { $0.blendMode != .normal } ?? false), clip)
            Button("역재생", systemImage: "arrow.uturn.backward") {
                if let clip { editor.toggleClipReverse(clipID: clip.id) }
            }
            .tint(clip?.isReversed == true ? Color.orange : nil)
            .help(clip?.isReversed == true ? "역재생 끄기" : "선택한 클립 역재생")
            Button("흔들림 보정", systemImage: "video.badge.checkmark") {
                guard let clip else { return }
                editor.updateClipStabilization(clipID: clip.id, isEnabled: !(clip.stabilization?.isActive == true),
                                               strength: clip.stabilization?.strength ?? .medium)
            }
            .tint(clip?.stabilization?.isActive == true ? Color.green : nil)
            .help(clip?.stabilization?.isActive == true ? "흔들림 보정 끄기" : "선택한 클립 흔들림 보정")
            Button("프리즈 3초", systemImage: "snowflake") { editor.insertFreezeFrameAtPlayhead(duration: 3.0) }
                .help("현재 재생 위치 화면을 3초 정지 클립으로 삽입")
        }
        .labelStyle(.iconOnly)
        .disabled(clip == nil)
        .sheet(item: $sheetTab) { tab in
            if let id = sheetClipID {
                ProEditingInspectorSheetView(editor: editor, clipID: id, initialTab: tab)
            }
        }
    }

    private func sheetButton(_ title: String, _ symbol: String, _ tab: ProEditingInspectorSheetView.Tab,
                             on: Bool, _ clip: VideoClipSegment?) -> some View {
        Button(title, systemImage: symbol) {
            guard let clip else { return }
            sheetClipID = clip.id
            sheetTab = tab
        }
        .tint(on ? Color.accentColor : nil)
        .help(on ? "\(title) 편집 (적용됨)" : "\(title) 편집")
    }
}


private let timelineSourceType = "com.vautolang.editor.source-range"
/// 끌기 데이터가 드롭 쪽에 전해지지 않을 때를 대비한 표시(앱 안에서만 의미가 있음).
private let timelineSourceMarker = "vautolang-source-range:"

/// 지금 끌고 있는 타일 구간. 드래그 보드에서 전용 형식을 못 읽을 때 씁니다.
@MainActor enum TimelineDragSession {
    static var current: ClipBankEntry?
}

extension View {
    func timelineSource(_ entry: ClipBankEntry) -> some View {
        onDrag {
            TimelineDragSession.current = entry
            let provider = NSItemProvider()
            let data = try? JSONEncoder().encode(entry)
            // .ownProcess로 두면 macOS 드래그 보드에 실리지 않아 트랙이 받지 못했습니다.
            provider.registerDataRepresentation(forTypeIdentifier: timelineSourceType, visibility: .all) { completion in
                completion(data, nil)
                return nil
            }
            let marker = Data((timelineSourceMarker + entry.id.uuidString).utf8)
            provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
                completion(marker, nil)
                return nil
            }
            return provider
        } preview: {
            Label("\(entry.name) · \(VideoEditorModel.formatTimestamp(entry.duration))", systemImage: "film")
                .font(.caption).lineLimit(1).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
        }
        .help("영상 화면을 V1으로 드래그해 삽입하거나 V2 이상에 놓아 전체 화면으로 겹칩니다.")
    }
}

private struct TimelineVideoDestination: ViewModifier {
    let editor: VideoEditorModel
    let lane: UUID?
    let number: Int
    let pps: CGFloat
    @State private var marker: CGFloat?

    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .overlay(alignment: .leading) {
                if let marker {
                    let accent = lane == nil ? Color.accentColor : Color.teal
                    ZStack(alignment: .leading) {
                        accent.opacity(0.16)
                        Rectangle().fill(accent).frame(width: 2).offset(x: marker)
                        Text("V\(number) · \(VideoEditorModel.formatTimestamp(marker / max(0.001, pps)))")
                            .font(.caption.monospacedDigit().bold()).padding(4)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                            .offset(x: marker > 130 ? marker - 114 : marker + 5)
                    }.allowsHitTesting(false)
                }
            }
            .onDrop(of: TimelineVideoDrop.types, delegate: TimelineVideoDrop(editor: editor, lane: lane, pps: pps, marker: $marker))
    }
}

private struct TimelineVideoDrop: DropDelegate {
    static let types = [timelineSourceType, UTType.fileURL.identifier, UTType.url.identifier, UTType.utf8PlainText.identifier]
    let editor: VideoEditorModel
    let lane: UUID?
    let pps: CGFloat
    @Binding var marker: CGFloat?

    func validateDrop(info: DropInfo) -> Bool {
        // 글자 끌기는 타일에서 시작한 끌기일 때만 받습니다(다른 앱에서 끈 글자는 무시).
        let media = info.hasItemsConforming(to: [timelineSourceType, UTType.fileURL.identifier, UTType.url.identifier])
        let marker = TimelineDragSession.current != nil && info.hasItemsConforming(to: [UTType.utf8PlainText.identifier])
        return (media || marker) && !editor.lockedLanes.contains(lane.map(EditorFocusedTrack.videoOverlay) ?? .mainVideo)
    }
    func dropEntered(info: DropInfo) { marker = info.location.x }
    func dropExited(info: DropInfo) { marker = nil }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        marker = info.location.x
        return DropProposal(operation: .copy)
    }
    func performDrop(info: DropInfo) -> Bool {
        marker = nil
        guard validateDrop(info: info) else { return false }
        let time = max(0, info.location.x / max(0.001, pps))
        let projectID = editor.project.id
        if let provider = info.itemProviders(for: [timelineSourceType]).first {
            let fallback = TimelineDragSession.current
            provider.loadDataRepresentation(forTypeIdentifier: timelineSourceType) { data, _ in
                let decoded = data.flatMap { try? JSONDecoder().decode(ClipBankEntry.self, from: $0) }
                Task { @MainActor in
                    guard editor.project.id == projectID, let entry = decoded ?? fallback else { return }
                    TimelineDragSession.current = nil
                    editor.dropMultiViewVideo(entry, at: time, lane: lane)
                }
            }
            return true
        }
        // 전용 형식이 빠지고 표시 글자만 온 경우: 지금 끌고 있는 타일 구간으로 놓습니다.
        if info.hasItemsConforming(to: [UTType.utf8PlainText.identifier]), !info.hasItemsConforming(to: [UTType.fileURL.identifier]),
           let entry = TimelineDragSession.current {
            let provider = info.itemProviders(for: [UTType.utf8PlainText.identifier]).first
            provider?.loadDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier) { data, _ in
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                Task { @MainActor in
                    guard text == timelineSourceMarker + entry.id.uuidString, editor.project.id == projectID else { return }
                    TimelineDragSession.current = nil
                    editor.dropMultiViewVideo(entry, at: time, lane: lane)
                }
            }
            return provider != nil
        }
        // Keep Finder and media-bin URL drops in the order supplied by the drag session.
        let providers = info.itemProviders(for: Self.types)
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { continuation in
                    provider.loadObject(ofClass: NSURL.self) { value, _ in
                        continuation.resume(returning: value as? URL)
                    }
                }
                if let url, url.isFileURL { urls.append(url) }
            }
            guard editor.project.id == projectID else { return }
            if urls.count == 1, let url = urls.first,
               let asset = editor.project.mediaBin.first(where: { !$0.isImage && $0.sourceURL.standardizedFileURL == url.standardizedFileURL }) {
                let entry = ClipBankEntry(id: asset.id, sourcePath: asset.sourcePath, name: asset.displayName,
                                          start: asset.inPoint, end: asset.outPoint, sourceDuration: asset.duration)
                editor.dropMultiViewVideo(entry, at: time, lane: lane)
            } else {
                _ = editor.acceptFiles(urls, at: time, lane: lane == nil ? .main : .overlay, track: lane)
            }
        }
        return true
    }
}
