import AppKit
import AVFoundation
import AVKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import VideoLingoCore

// MARK: - 편집 프리뷰 보기 모드 (단일 · 멀티 보기 · 멀티캠)

enum EditorPreviewLayoutMode: String, CaseIterable, Identifiable {
    case single = "단일"
    case multiView = "멀티 보기"
    case multicam = "멀티캠"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .single: "rectangle"
        case .multiView: "square.grid.2x2"
        case .multicam: "video.badge.checkmark"
        }
    }
}

enum EditorMultiViewPlaybackMode: String, CaseIterable, Identifiable {
    case independent = "개별 탐색"
    case synced = "동기 재생"

    var id: Self { self }
}

// MARK: - 멀티 보기 개별 영상 슬롯 & 경량 컨트롤러 (최대 8영상 동시 재생·편집)

@MainActor
@Observable
final class EditorMultiViewSlot: Identifiable {
    let id: UUID
    let assetID: UUID
    let sourcePath: String
    let displayName: String
    let duration: TimeInterval
    let resolutionBadge: String
    let isUsingProxy: Bool
    let player: AVPlayer
    @ObservationIgnored let audioGate: PlayerAudioGate

    var currentTime: TimeInterval = 0
    var isPlaying: Bool = false
    var isAudioActive: Bool = false
    var inPoint: TimeInterval
    var outPoint: TimeInterval

    init(asset: MediaBinAsset, useProxy: Bool) {
        self.id = UUID()
        self.assetID = asset.id
        self.sourcePath = asset.sourcePath
        self.displayName = asset.displayName
        self.duration = max(0.5, asset.duration)
        self.resolutionBadge = asset.resolutionBadge
        let effectiveURL: URL
        if useProxy, let proxy = asset.proxyURL, FileManager.default.fileExists(atPath: proxy.path) {
            effectiveURL = proxy
            self.isUsingProxy = true
        } else {
            effectiveURL = MediaReadCache.resolvedURL(for: asset.sourceURL)
            self.isUsingProxy = false
        }
        let p = AVPlayer(url: effectiveURL)
        MediaReadCache.tuneForSlowSource(p.currentItem, sources: [asset.sourceURL])
        p.isMuted = true
        self.player = p
        self.audioGate = PlayerAudioGate(player: p, isSilent: true)
        audioGate.itemChanged()
        self.inPoint = asset.inPoint
        self.outPoint = asset.outPoint
    }

    var selectedDuration: TimeInterval {
        max(0.2, outPoint - inPoint)
    }

    func seek(to seconds: TimeInterval, exact: Bool = false) {
        let clamped = min(duration, max(0, seconds))
        currentTime = clamped
        let tol = exact ? CMTime.zero : CMTime(seconds: 0.12, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
    }

    func play() {
        if currentTime >= duration - 0.1 {
            seek(to: 0, exact: true)
        }
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }
}

@MainActor
@Observable
final class EditorMultiViewController {
    static let maxSlots = 8

    var slots: [EditorMultiViewSlot] = []
    var selectedSlotID: UUID?
    var playbackMode: EditorMultiViewPlaybackMode = .independent
    var showProgramMonitor: Bool = true
    /// 0 = 자동 열 수, 2/3/4 = 고정 열 수
    var forcedColumns: Int = 0
    var allPlaying: Bool = false

    @ObservationIgnored private var pollTask: Task<Void, Never>?

    var selectedSlot: EditorMultiViewSlot? {
        guard let id = selectedSlotID else { return slots.first }
        return slots.first { $0.id == id } ?? slots.first
    }

    /// 미디어 빈의 영상 에셋들을 멀티 보기 슬롯(최대 8개)에 동기화합니다.
    func syncSlots(with assets: [MediaBinAsset], useProxy: Bool) {
        let videoAssets = assets.filter { !$0.isImage }.prefix(Self.maxSlots)
        let validIDs = Set(videoAssets.map(\.id))

        // 제거된 에셋 정리
        for slot in slots where !validIDs.contains(slot.assetID) {
            slot.pause()
        }
        slots.removeAll { !validIDs.contains($0.assetID) }

        // 새 에셋 추가
        let existingAssetIDs = Set(slots.map(\.assetID))
        for asset in videoAssets where !existingAssetIDs.contains(asset.id) {
            let slot = EditorMultiViewSlot(asset: asset, useProxy: useProxy)
            slots.append(slot)
        }

        if selectedSlotID == nil || !slots.contains(where: { $0.id == selectedSlotID }) {
            selectedSlotID = slots.first?.id
        }
    }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self else { break }
                var anyPlaying = false
                for slot in self.slots {
                    let sec = slot.player.currentTime().seconds
                    if sec.isFinite && abs(slot.currentTime - sec) > 0.05 {
                        slot.currentTime = min(slot.duration, max(0, sec))
                    }
                    let running = slot.player.timeControlStatus == .playing
                    if slot.isPlaying != running { slot.isPlaying = running }
                    if running { anyPlaying = true }
                }
                if self.allPlaying != anyPlaying {
                    self.allPlaying = anyPlaying
                }
            }
        }
    }

    func stopPollingAndPauseAll() {
        pollTask?.cancel()
        pollTask = nil
        for slot in slots {
            slot.pause()
        }
        allPlaying = false
    }

    func removeSlot(id: UUID) {
        if let idx = slots.firstIndex(where: { $0.id == id }) {
            slots[idx].pause()
            slots.remove(at: idx)
        }
        if selectedSlotID == id {
            selectedSlotID = slots.first?.id
        }
    }

    /// 선택한 1개 타일만 오디오를 켜고 나머지는 음소거합니다 (동시 재생 시 소리 겹침 방지).
    func toggleSoloAudio(for slotID: UUID) {
        guard let target = slots.first(where: { $0.id == slotID }) else { return }
        let nextActive = !target.isAudioActive
        for slot in slots {
            let active = (slot.id == slotID) && nextActive
            slot.isAudioActive = active
            slot.player.isMuted = !active
            slot.audioGate.isSilent = !active
        }
    }

    func togglePlayAll() {
        if allPlaying {
            for slot in slots { slot.pause() }
            allPlaying = false
        } else {
            for slot in slots { slot.play() }
            allPlaying = true
        }
    }

    /// targets: 원본 경로별로 지금 보여야 할 원본 시각(플레이헤드 아래 클립 기준 + 멀티캠 오프셋).
    func syncAllSlots(playing: Bool, targets: [String: TimeInterval], forceSeek: Bool) {
        guard playbackMode == .synced else { return }
        for slot in slots {
            let target = min(slot.duration, max(0, targets[slot.sourcePath] ?? 0))
            // The tile label only refreshes every 200 ms. Compare the live clocks instead.
            let clock = slot.player.currentTime().seconds
            let state = slot.player.timeControlStatus
            let drift = abs(clock - target)
            if forceSeek || (state != .waitingToPlayAtSpecifiedRate && drift > 0.30) {
                slot.seek(to: target, exact: forceSeek)
            }
            if playing && target < slot.duration - 0.1 {
                if state == .paused { slot.play() }
            } else {
                if state != .paused { slot.pause() }
            }
        }
    }
}

// MARK: - 멀티 보기 편집 메인 뷰 (최대 8영상 동시 모니터링 + IN/OUT 구간 지정 + 편집 결과 동시 확인)

struct EditorMultiViewWorkspace: View {
    @Environment(AppModel.self) private var appModel
    let editor: VideoEditorModel
    let onSelectOverlay: (UUID) -> Void

    @State private var montageOpen = false
    @State private var isDropTargeted = false

    private var controller: EditorMultiViewController { editor.multiViewController }

    private var importableViewingMultiViewURLs: [URL] {
        let existingPaths = Set(editor.project.mediaBin.map(\.sourcePath))
        var seen: Set<String> = []
        return appModel.multiView.tiles.compactMap { tile in
            let std = tile.url.standardizedFileURL
            let path = std.path(percentEncoded: false)
            guard !existingPaths.contains(path), seen.insert(path).inserted else { return nil }
            return std
        }
    }

    var body: some View {
        @Bindable var controller = controller
        VStack(spacing: 0) {
            // 상단 멀티 보기 컨트롤 바
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    Button("영상 추가…", systemImage: "plus.rectangle.on.rectangle") {
                        editor.importToMediaBinWithPanel()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("여러 영상 파일 또는 폴더를 열어 동시에 비교·편집")

                    EditorFolderImportButton(editor: editor).controlSize(.small)

                    Button("AI 자동 편집", systemImage: "wand.and.stars") {
                        editor.pause()
                        controller.stopPollingAndPauseAll()
                        montageOpen = true
                    }
                    .controlSize(.small)
                    .disabled(controller.slots.count < 2)
                    .help("두 개 이상의 영상에서 장면을 골라 하나의 영상으로 합칩니다.")
                    .sheet(isPresented: $montageOpen, onDismiss: {
                        if editor.previewLayoutMode == .multiView { controller.startPolling() }
                    }) {
                        MultiViewMontageSheet(editor: editor, appModel: appModel)
                    }

                    if !MultiViewPicking.untouchedOriginalClipIDs(in: editor.project).isEmpty,
                       editor.project.clips.count > MultiViewPicking.untouchedOriginalClipIDs(in: editor.project).count {
                        Button("고른 장면만 남기기", systemImage: "scissors.badge.ellipsis") {
                            editor.keepOnlyPickedScenes()
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)
                        .controlSize(.small)
                        .help("처음 열 때 들어온 원본 통째 클립을 빼고, 여기서 고른 장면들만 타임라인에 남깁니다 (⌘Z로 되돌리기)")
                    }

                    let pendingFromViewing = importableViewingMultiViewURLs
                    if !pendingFromViewing.isEmpty {
                        Button("시청 멀티뷰 가져오기 (\(pendingFromViewing.count))", systemImage: "arrow.down.to.line") {
                            editor.importURLsToMediaBin(pendingFromViewing)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("시청 모드 멀티 뷰에 열려 있는 영상 \(pendingFromViewing.count)개를 편집 멀티 보기로 가져옵니다")
                    }

                    Picker("재생 방식", selection: $controller.playbackMode) {
                        ForEach(EditorMultiViewPlaybackMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                    .help("개별 탐색: 각 영상을 독립 재생·스크러빙 / 동기 재생: 메인 타임라인과 모든 영상을 동시 재생")

                    HStack(spacing: 3) {
                        Button {
                            editor.stepMultiViewSlots(by: -5)
                        } label: {
                            Image(systemName: "gobackward.5")
                        }
                        .accessibilityLabel("모든 슬롯 5초 뒤로")
                        .help("모든 슬롯 5초 뒤로")

                        Button {
                            if controller.playbackMode == .synced {
                                editor.togglePlayback()
                            } else {
                                controller.togglePlayAll()
                            }
                        } label: {
                            let running = controller.playbackMode == .synced ? editor.isPlaying : controller.allPlaying
                            Label(running ? "모두 정지" : "모두 재생", systemImage: running ? "pause.fill" : "play.fill")
                        }

                        Button {
                            editor.stepMultiViewSlots(by: 5)
                        } label: {
                            Image(systemName: "goforward.5")
                        }
                        .accessibilityLabel("모든 슬롯 5초 앞으로")
                        .help("모든 슬롯 5초 앞으로")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.slots.isEmpty)

                    Menu {
                        Button("좌우 2분할 일괄 배치 (1·2번)", systemImage: "rectangle.split.2x1") {
                            editor.composeSplitScreenFromMultiView(layout: .splitLeftRight)
                        }
                        Button("상하 2분할 일괄 배치 (1·2번)", systemImage: "rectangle.split.1x2") {
                            editor.composeSplitScreenFromMultiView(layout: .splitTopBottom)
                        }
                        Divider()
                        Button("4분할 그리드 일괄 배치 (1~\(min(4, max(2, controller.slots.count)))번)", systemImage: "square.grid.2x2") {
                            editor.composeSplitScreenFromMultiView(layout: .splitGridBottomRight)
                        }
                    } label: {
                        Label("분할 배치", systemImage: "rectangle.split.2x2")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .controlSize(.small)
                    .disabled(controller.slots.count < 2)
                    .help("현재 멀티 보기에 열린 2~4개 영상의 IN~OUT 구간을 한 번에 분할 화면으로 타임라인에 배치")

                    Spacer(minLength: 4)

                    Picker("열 수", selection: $controller.forcedColumns) {
                        Text("자동").tag(0)
                        Text("2열").tag(2)
                        Text("3열").tag(3)
                        Text("4열").tag(4)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.mini)
                    .fixedSize()
                    .help("동시 보기 그리드 열 개수")

                    Toggle("넓게", isOn: Binding(get: { !editor.showInspector }, set: { editor.showInspector = !$0 }))
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)
                        .help("오른쪽 속성 패널을 접어 영상 타일을 크게 봅니다")

                    Image(systemName: "keyboard")
                        .foregroundStyle(.secondary)
                        .help("단축키: 1~8 타일 선택(소리도 그 타일만) · Space 재생 · ←/→ 1초(⇧ 5초) · ,/. 한 프레임 · I/O 구간 · ⏎ 또는 E: V1 끝에 추가 · ⇧⏎: 현재 위치에 삽입 · B: 클립 뱅크에 담기")

                    Toggle("편집 결과 함께 보기", isOn: $controller.showProgramMonitor)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)
                        .help("오른쪽에 현재 타임라인(V1+V2+자막) 편집 결과 모니터를 실시간으로 나란히 표시")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .background(.bar)

            Divider()

            // 본문: 멀티 영상 그리드 + (옵션) 오른쪽 실시간 편집 결과 Program 모니터
            // HSplitView(AppKit)는 자식에게 실제 폭을 알려주지 않아 그리드가 화면보다 넓게 배치되고 잘렸습니다.
            // 폭을 직접 나눠 그리드가 언제나 보이는 영역 안에서 열 수와 타일 크기를 정하게 합니다.
            GeometryReader { body in
                let monitorWidth = controller.showProgramMonitor ? min(440, max(240, body.size.width * 0.34)) : 0
                HStack(spacing: 0) {
                    multiGridPane
                        .frame(width: body.size.width - monitorWidth - (controller.showProgramMonitor ? 1 : 0))
                    if controller.showProgramMonitor {
                        Divider()
                        programMonitorPane
                            .frame(width: monitorWidth)
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                .padding(4)
                .opacity(isDropTargeted ? 1 : 0)
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            EditorFileDropHelper.handle(providers) { editor.importURLsToMediaBin([$0]) }
        }
        .onAppear { startMultiView() }
        .onChange(of: editor.screenEntries) { startMultiView() }
        .onChange(of: editor.project.mediaBin.count) { _, _ in
            editor.syncMultiViewSlots()
        }
        .onDisappear {
            controller.stopPollingAndPauseAll()
        }
    }

    private func startMultiView() {
        editor.ensurePrimaryClipInMediaBin()
        if editor.project.mediaBin.filter({ !$0.isImage }).count <= 1 {
            let viewingURLs = importableViewingMultiViewURLs
            if !viewingURLs.isEmpty {
                editor.importURLsToMediaBin(viewingURLs)
            }
        }
        editor.syncMultiViewSlots()
        controller.startPolling()
    }

    private var multiGridPane: some View {
        let slots = controller.slots
        return Group {
            if slots.isEmpty {
                ContentUnavailableView {
                    Label("동시에 볼 영상이 없습니다", systemImage: "square.grid.2x2")
                } description: {
                    Text("여러 영상 파일이나 폴더를 여기로 끌어다 놓거나 위 '영상 추가…' 버튼을 누르면 최대 8개 영상을 한 화면에서 보며 바로 컷·삽입 편집할 수 있습니다.")
                } actions: {
                    Button("여러 영상 불러오기…") {
                        editor.importToMediaBinWithPanel()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.9))
            } else {
                GeometryReader { geo in
                                let usableWidth = geo.size.width - 20
                // 열 수는 공간에 맞춰 모든 타일이 스크롤 없이 가장 크게 보이도록 고릅니다.
                let colCount = controller.forcedColumns > 0
                    ? controller.forcedColumns
                    : MultiViewPicking.gridColumns(count: slots.count, width: usableWidth, height: geo.size.height - 20)
                // 타일 폭을 직접 정해 안쪽 요소의 최소 폭 때문에 그리드가 칸 밖으로 밀려나지 않게 합니다.
                let tileWidth = max(120, (usableWidth - Double(colCount - 1) * 8) / Double(colCount))
                let columns = Array(repeating: GridItem(.fixed(tileWidth), spacing: 8), count: colCount)

                ScrollView {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(Array(slots.enumerated()), id: \.element.id) { idx, slot in
                            EditorMultiViewTileCard(
                                index: idx,
                                slot: slot,
                                isSelected: controller.selectedSlotID == slot.id,
                                isSyncedMode: controller.playbackMode == .synced,
                                usedRanges: MultiViewPicking.usedRanges(source: slot.sourcePath, in: editor.project),
                                onSaveToBank: { editor.addMultiViewSlotToClipBank(slot) },
                                onSelect: { controller.selectedSlotID = slot.id },
                                onToggleAudio: { controller.toggleSoloAudio(for: slot.id) },
                                onMarkIn: { editor.multiViewMark(isIn: true, slot: slot) },
                                onMarkOut: { editor.multiViewMark(isIn: false, slot: slot) },
                                onQuickCut: {
                                    editor.quickCutMultiViewSlot(slot)
                                },
                                onAppendV1: { editor.multiViewPlace(.append, slot: slot) },
                                onInsertV1: { editor.multiViewPlace(.insert, slot: slot) },
                                onAddV2: { layout in editor.multiViewPlace(.overlay(layout), slot: slot) },
                                videoLanes: editor.displayedVideoLanes.enumerated().map { (number: $0.offset + 2, id: $0.element.id) },
                                onAddToLane: { lane in editor.multiViewPlace(slot: slot, toLane: lane) },
                                onRemove: {
                                    controller.removeSlot(id: slot.id)
                                }
                            )
                            .frame(width: tileWidth)
                            .clipped()
                        }
                    }
                    .padding(10)
                }
                }
                .background(Color.black.opacity(0.92))
            }
        }
    }

    /// 오른쪽에 고정 표시되는 실시간 편집 결과(Program) 모니터
    private var programMonitorPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(editor.isPlaying ? Color.red : Color.green)
                    .frame(width: 7, height: 7)
                Text("편집 결과 (Program)")
                    .font(.caption.weight(.semibold))
                Spacer()
                // 재생 시계는 따로 떼어 멀티 보기 전체가 초당 12번 다시 그려지지 않게 한다.
                EditorProgramClockLabel(editor: editor)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            ZStack {
                Color.black
                if editor.isUsingMPVEngine, let mpv = editor.mpvEngine {
                    MPVPlayerSurface(engine: mpv)
                } else {
                    PlayerVideoSurface(player: editor.player)
                }
                EditorOverlayPreviewLayer(editor: editor, onSelectOverlay: onSelectOverlay)
                EditorTransitionPreviewOverlay(editor: editor)
                EditorPrivacyBlurPreviewOverlay(editor: editor)
                EditorSubtitlePreviewOverlay(editor: editor)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onTapGesture(count: 2) {
                editor.togglePlayback()
            }
        }
    }
}

// MARK: - 개별 멀티 보기 영상 타일 (독립 스크러빙 · 솔로 오디오 · IN/OUT 마크 · V1/V2 원클릭 편집)

private struct EditorMultiViewTileCard: View {
    let index: Int
    @Bindable var slot: EditorMultiViewSlot
    let isSelected: Bool
    let isSyncedMode: Bool
    /// 이 원본에서 타임라인에 이미 쓴 구간(원본 초).
    var usedRanges: [ClosedRange<Double>] = []
    var onSaveToBank: () -> Void = {}
    let onSelect: () -> Void
    let onToggleAudio: () -> Void
    let onMarkIn: () -> Void
    let onMarkOut: () -> Void
    let onQuickCut: () -> Void
    let onAppendV1: () -> Void
    let onInsertV1: () -> Void
    let onAddV2: (VideoOverlayLayout) -> Void
    /// 영상 트랙 V2 이상(번호, 트랙 ID). 메뉴에서 골라 올릴 수 있게 합니다.
    var videoLanes: [(number: Int, id: UUID)] = []
    /// nil이면 새 트랙에 올립니다.
    var onAddToLane: (UUID?) -> Void = { _ in }
    let onRemove: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // 영상 화면 + 상단 배지
            ZStack(alignment: .topLeading) {
                Color.black
                PlayerVideoSurface(player: slot.player)
                    .allowsHitTesting(false)
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onSelect()
                        if !isSyncedMode {
                            slot.togglePlay()
                        }
                    }

                // 상단 정보 바
                HStack(spacing: 5) {
                    Text(index < 8 ? "\(index + 1)" : "#\(index + 1)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(isSelected ? Color.accentColor : Color.black.opacity(0.75), in: Capsule())
                        .foregroundStyle(.white)

                    Image(systemName: "hand.draw").foregroundStyle(.white.opacity(0.8)).font(.caption2)
                    Text(slot.displayName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if slot.isUsingProxy {
                        Text("720p")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.8), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(.white)
                    } else if !slot.resolutionBadge.isEmpty {
                        Text(slot.resolutionBadge)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(.white.opacity(0.9))
                    }

                    Spacer(minLength: 2)

                    Button(action: onToggleAudio) {
                        Image(systemName: slot.isAudioActive ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .font(.caption2)
                            .foregroundStyle(slot.isAudioActive ? .cyan : .white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .help(slot.isAudioActive ? "이 영상 소리 끄기" : "이 영상 소리만 단독 청취(솔로)")

                    Button(action: onRemove) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                    .help("멀티 보기 화면에서 숨기기 (미디어 빈에는 유지)")
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.black.opacity(0.55))
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)

            .contentShape(Rectangle())
            .timelineSource(ClipBankEntry(id: slot.assetID, sourcePath: slot.sourcePath, name: slot.displayName,
                                          start: slot.inPoint, end: slot.outPoint, sourceDuration: slot.duration))

            // 하단 미니 타임바 + IN/OUT + V1/V2 원클릭 편집 컨트롤
            VStack(spacing: 4) {
                // 인/아웃 구간이 표시된 미니 스크러버
                // 재생 위치는 이 작은 뷰만 읽는다 → 0.2초마다 타일 전체를 다시 그리지 않는다.
                EditorMultiViewTileTransport(slot: slot, isSyncedMode: isSyncedMode)

                // 고른 구간(IN~OUT)과 이미 타임라인에 쓴 구간을 한눈에.
                rangeStrip

                // IN/OUT 마킹 + 타임라인 바로 넣기 버튼 행 (좁으면 아이콘만)
                ViewThatFits(in: .horizontal) {
                    controlRow(compact: false)
                    controlRow(compact: true).labelStyle(.iconOnly)
                    minimalControlRow
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.95))
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor : Color.white.opacity(0.18), lineWidth: isSelected ? 2 : 1)
        )
        .onTapGesture(perform: onSelect)
    }

    /// 재생 위치에 고른 영상 트랙(V2·V3·V4…)으로 전체 화면 덮기. 끌어다 놓기 없이 쓸 수 있습니다.
    @ViewBuilder private var laneButtons: some View {
        Section("재생 위치에 트랙 골라 덮기") {
            ForEach(videoLanes, id: \.id) { lane in
                Button("V\(lane.number)에 놓기", systemImage: "square.stack.3d.up") { onAddToLane(lane.id) }
            }
            Button("새 트랙 V\(videoLanes.count + 2)에 놓기", systemImage: "plus.square.on.square") { onAddToLane(nil) }
        }
    }

    private var rangeStrip: some View {
        GeometryReader { geo in
            let total = max(0.5, slot.duration)
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.12))
                ForEach(Array(usedRanges.enumerated()), id: \.offset) { _, range in
                    Rectangle().fill(Color.orange.opacity(0.85))
                        .frame(width: max(2, (range.upperBound - range.lowerBound) / total * w))
                        .offset(x: range.lowerBound / total * w)
                }
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5)
                    .background(Color.accentColor.opacity(0.25))
                    .frame(width: max(3, (slot.outPoint - slot.inPoint) / total * w))
                    .offset(x: slot.inPoint / total * w)
            }
            .clipShape(Capsule())
        }
        .frame(height: 5)
        .help(usedRanges.isEmpty ? "파란 칸: 고른 구간(IN~OUT)" : "파란 칸: 고른 구간 · 주황: 이미 타임라인에 쓴 구간 \(usedRanges.count)곳")
    }

    /// 타일이 아주 좁을 때: 자주 쓰는 IN·OUT·V1만 두고 나머지는 메뉴로.
    private var minimalControlRow: some View {
        HStack(spacing: 3) {
            Button("IN", action: onMarkIn).help("시작점(IN) · 단축키 I")
            Button("OUT", action: onMarkOut).help("끝점(OUT) · 단축키 O")
            Spacer(minLength: 0)
            Button(action: onAppendV1) { Image(systemName: "plus.rectangle") }
                .help("IN~OUT 구간을 V1 끝에 추가 · 단축키 ⏎ 또는 E")
            Menu {
                Button("5초 퀵 컷", systemImage: "bolt.fill", action: onQuickCut)
                Button("현재 위치에 삽입", systemImage: "arrow.down.to.line", action: onInsertV1)
                Divider()
                Button("V2 B-Roll 전체 덮기") { onAddV2(.fullCutaway) }
                Button("V2 PiP 우하단") { onAddV2(.pipBottomRight) }
                Button("V2 좌우 2분할") { onAddV2(.splitLeftRight) }
                Divider()
                laneButtons
                Button("클립 뱅크에 담기", systemImage: "tray.and.arrow.down", action: onSaveToBank)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    @ViewBuilder private func controlRow(compact: Bool) -> some View {
        HStack(spacing: 4) {
            Button("IN", action: onMarkIn)
                .help("현재 위치를 시작점(IN)으로 지정 · 단축키 I")
            Button("OUT", action: onMarkOut)
                .help("현재 위치를 끝점(OUT)으로 지정 · 단축키 O")
            if !compact {
                Text("\(VideoEditorModel.formatTimestamp(slot.inPoint))–\(VideoEditorModel.formatTimestamp(slot.outPoint))")
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
            Button(action: onQuickCut) {
                Label("5초", systemImage: "bolt.fill")
            }
            .tint(.orange)
            .help("현재 시점 기준 5초(-1초 ~ +4초)를 바로 V1 끝에 추가")
            Button(action: onAppendV1) {
                Label("V1", systemImage: "plus.rectangle")
            }
            .help("IN~OUT 구간을 V1 끝에 추가 · 단축키 ⏎ 또는 E")
            Button(action: onInsertV1) {
                Label("삽입", systemImage: "arrow.down.to.line")
            }
            .help("IN~OUT 구간을 현재 타임라인 위치에 끼워넣기 · 단축키 ⇧⏎")
            Menu {
                Button("B-Roll 전체 덮기") { onAddV2(.fullCutaway) }
                Button("PiP 우하단") { onAddV2(.pipBottomRight) }
                Button("PiP 우상단") { onAddV2(.pipTopRight) }
                Divider()
                Button("좌우 2분할") { onAddV2(.splitLeftRight) }
                Button("상하 2분할") { onAddV2(.splitTopBottom) }
                Button("4분할 우하단") { onAddV2(.splitGridBottomRight) }
                Divider()
                laneButtons
                Divider()
                Button("IN~OUT을 클립 뱅크에 담기  B", systemImage: "tray.and.arrow.down", action: onSaveToBank)
            } label: {
                Label("V2", systemImage: "square.on.square")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("IN~OUT 구간을 현재 위치의 V2 오버레이로 얹기")
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }
}


/// 타일의 재생 버튼·스크러버·시간. 재생 위치(currentTime)를 읽는 곳을 여기로 모은다.
private struct EditorMultiViewTileTransport: View {
    let slot: EditorMultiViewSlot
    let isSyncedMode: Bool

    var body: some View {
        HStack(spacing: 5) {
            Button {
                slot.togglePlay()
            } label: {
                Image(systemName: slot.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .disabled(isSyncedMode)

            // AppKit 슬라이더는 값이 바뀔 때마다 무거운 갱신을 하므로 가벼운 막대로 그린다.
            EditorMultiViewTileScrubber(slot: slot)

            Text("\(VideoEditorModel.formatTimestamp(slot.currentTime))")
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
        }
    }
}

/// 타일용 얇은 재생 위치 막대. 클릭하거나 끌어서 위치를 옮긴다.
private struct EditorMultiViewTileScrubber: View {
    let slot: EditorMultiViewSlot

    var body: some View {
        GeometryReader { geo in
            let total = max(0.5, slot.duration)
            let progress = min(1, max(0, slot.currentTime / total))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.18))
                    .frame(height: 4)
                Capsule().fill(Color.accentColor)
                    .frame(width: max(4, geo.size.width * progress), height: 4)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let ratio = min(1, max(0, value.location.x / max(1, geo.size.width)))
                        slot.seek(to: ratio * total, exact: false)
                    }
            )
        }
        .frame(height: 12)
        .accessibilityElement()
        .accessibilityLabel("재생 위치")
        .accessibilityValue(VideoEditorModel.formatTimestamp(slot.currentTime))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: slot.seek(to: slot.currentTime + 1)
            case .decrement: slot.seek(to: slot.currentTime - 1)
            @unknown default: break
            }
        }
    }
}

/// 편집 결과 모니터의 "현재 / 전체" 시계.
private struct EditorProgramClockLabel: View {
    let editor: VideoEditorModel

    var body: some View {
        Text("\(VideoEditorModel.formatTimestamp(editor.currentTime)) / \(VideoEditorModel.formatTimestamp(editor.duration))")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}

private struct MultiViewMontageSheet: View {
    let editor: VideoEditorModel
    let appModel: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var excluded = Set<UUID>()
    private enum Length: String, CaseIterable {
        case full = "원본 전체"
        case synced = "동시 촬영"
        case highlights = "하이라이트"
    }

    @State private var length = Length.full
    @State private var style = MultiViewMontage.Style.even
    @State private var interval = 6.0
    @State private var useMarks = false
    @State private var useAI = true
    @State private var keepAudio = false
    @State private var soundtrack: AudioBGMTrack?
    @State private var previous: (clips: [VideoClipSegment], status: String)?
    @State private var plannedDuration = 0.0
    @State private var brief = ""
    @State private var seconds = 30
    @State private var clips = [VideoClipSegment]()
    @State private var player = AVPlayer()
    @State private var job: Task<Void, Never>?
    @State private var status = ""
    @State private var problem: String?
    @State private var previewError: String?
    @State private var sourceID: UUID?

    private var sources: [MediaBinAsset] {
        editor.multiViewController.slots.compactMap { slot in
            guard !excluded.contains(slot.id),
                  var asset = editor.project.mediaBin.first(where: { $0.id == slot.assetID }) else { return nil }
            asset.inPoint = useRanges ? max(0, slot.inPoint) : 0
            asset.outPoint = useRanges ? min(asset.duration, slot.outPoint) : asset.duration
            return asset
        }
    }

    private var useRanges: Bool { length == .highlights || useMarks }
    private var requestsAI: Bool { length == .highlights || useAI }
    private var longest: MediaBinAsset? { sources.max { $0.selectedDuration < $1.selectedDuration } }
    private var estimate: Double {
        let sum = sources.reduce(0) { $0 + $1.selectedDuration }
        switch length {
        case .full: return sum
        case .synced: return longest?.selectedDuration ?? 0
        case .highlights: return min(sum, Double(seconds))
        }
    }
    private var draft: VideoEditProject {
        VideoEditProject(title: "AI 합본", clips: clips, audioTracks: soundtrack.map { [$0] } ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("멀티 보기 · AI 자동 편집").font(.title2.bold())
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if clips.isEmpty { setup.disabled(job != nil) } else { review }
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            if !status.isEmpty {
                HStack {
                    if job != nil { ProgressView().controlSize(.small) }
                    Text(status).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                if clips.isEmpty {
                    Text(requestsAI ? editor.aiEditPreference.mode.title : "Mac에서 규칙에 따라 편집").foregroundStyle(.secondary)
                    Spacer()
                    if job != nil {
                        Button("생성 취소") { job?.cancel() }
                    } else {
                        Button("랜덤 자동 생성", systemImage: "dice") { generate(randomized: true) }
                            .disabled(sources.count < 2)
                            .help("LLM 연결 없이 현재 길이와 선택한 영상 범위 안에서 컷을 무작위로 구성합니다.")
                        Button("편집안 생성") { generate() }.disabled(sources.count < 2).buttonStyle(.borderedProminent)
                    }
                } else {
                    Button("다시 설정") { player.pause(); clips = []; previous = nil; status = ""; problem = nil }
                    Button("다시 뽑기", systemImage: "dice") { generate(randomized: true) }
                    if let saved = previous {
                        Button("이전 안", systemImage: "arrow.uturn.backward") {
                            player.pause()
                            previous = (clips, status)
                            clips = saved.clips
                            status = saved.status
                            problem = nil
                        }
                    }
                    Spacer()
                    Button("합본만 MP4로 저장…") { save() }.disabled(editor.isExporting)
                    Button("V1 끝에 이어 붙이기") {
                        guard editor.project.id == sourceID else { problem = "현재 프로젝트가 변경되었습니다."; return }
                        editor.appendMainSequence(clips, soundtrack: soundtrack)
                        editor.setPreviewLayoutMode(.single)
                        dismiss()
                    }.buttonStyle(.borderedProminent)
                }
            }
        }
        .disabled(job != nil && !clips.isEmpty)
        .padding(20).frame(width: 780, height: 590)
        .onDisappear { job?.cancel(); player.pause(); player.replaceCurrentItem(with: nil) }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("길이", selection: $length) {
                ForEach(Length.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Text("영상 \(sources.count)개").bold()
                if length != .highlights { Toggle("IN–OUT 구간만 사용", isOn: $useMarks) }
                Spacer()
                Text("예상 길이  \(VideoEditorModel.formatTimestamp(estimate))").monospacedDigit()
            }
            ScrollView {
                ForEach(editor.multiViewController.slots) { slot in
                    HStack {
                        Toggle(slot.displayName, isOn: Binding(get: { !excluded.contains(slot.id) }, set: { yes in
                            if yes { excluded.remove(slot.id) } else { excluded.insert(slot.id) }
                        })).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if length == .synced && keepAudio && slot.assetID == longest?.id {
                            Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.accentColor)
                        }
                        Text(useRanges ? String(format: "%.2f – %.2f초", slot.inPoint, slot.outPoint)
                             : VideoEditorModel.formatTimestamp(slot.duration)).monospacedDigit()
                    }.padding(.vertical, 3)
                }
            }.frame(minHeight: 68)
            Divider()
            if length == .highlights {
                Stepper("목표 길이  \(seconds)초", value: $seconds, in: 5...600, step: 5)
            } else {
                if length == .synced {
                    Text("시작점을 같은 시각으로 맞추고 가장 긴 영상이 끝날 때까지 화면을 전환합니다.").foregroundStyle(.secondary)
                    Toggle("가장 긴 영상의 음성 유지", isOn: $keepAudio)
                } else {
                    Text("각 영상의 순서를 유지하며 모든 구간을 한 번씩 사용합니다.").foregroundStyle(.secondary)
                }
                HStack {
                    Picker("혼합 방식", selection: $style) {
                        ForEach(MultiViewMontage.Style.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.frame(width: 215)
                    Spacer()
                    Text("전환 간격 약 \(Int(interval))초").monospacedDigit()
                    Slider(value: $interval, in: 1...60, step: 1).frame(width: 185)
                }
                Text(style == .dialogue ? "주변 자막의 끝에 맞춥니다. 자막이 없는 구간은 일정한 간격으로 전환합니다." :
                     style == .rhythm ? "짧고 긴 컷을 번갈아 배치합니다. 영상 길이에 따라 간격이 조정됩니다." :
                     "전체 길이와 원본별 분량에 맞춰 간격을 조정합니다.").font(.caption).foregroundStyle(.secondary)
                Toggle("LLM으로 장면을 분석해 영상 순서 결정", isOn: $useAI)
            }
            if requestsAI {
                TextField("편집 지시 · 예시  전경으로 시작해서 인물과 풍경을 번갈아 보여줘", text: $brief, axis: .vertical)
                    .lineLimit(1...2).textFieldStyle(.roundedBorder)
                Text("편집용 LLM에 파일명, 장면 설명, 자막 일부와 편집 지시를 보냅니다. 원본은 Mac에서 분석합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var review: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading) {
                Text("\(length.rawValue) · \(clips.count)컷 · \(VideoEditorModel.formatTimestamp(draft.totalDuration))").bold()
                if abs(draft.totalDuration - plannedDuration) > 0.01 {
                    Text("초기 길이 \(VideoEditorModel.formatTimestamp(plannedDuration))에서 변경됨").foregroundStyle(.orange)
                }
                ScrollView {
                    LazyVStack {
                        ForEach(EditTimelineEngine.clipPlacements(in: clips), id: \.clip.id) { item in
                            let i = item.clipIndex
                            HStack {
                                Button {
                                    player.seek(to: CMTime(seconds: item.timelineStart, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text("\(i+1). \(item.clip.displayName)").lineLimit(1).truncationMode(.middle)
                                        Text(String(format: "%.2f – %.2f초", item.clip.sourceStart, item.clip.sourceEnd)).monospacedDigit().foregroundStyle(.secondary)
                                    }
                                }.buttonStyle(.plain)
                                Spacer()
                                Button("위로", systemImage: "chevron.up") { clips.swapAt(i, i-1) }.disabled(soundtrack != nil || i == 0)
                                Button("아래로", systemImage: "chevron.down") { clips.swapAt(i, i+1) }.disabled(soundtrack != nil || i+1 == clips.count)
                                Button("제외", systemImage: "minus.circle") { clips.remove(at: i) }.disabled(clips.count == 1 || soundtrack != nil)
                            }.labelStyle(.iconOnly).controlSize(.small).padding(.vertical, 3)
                        }
                    }
                }
            }
            VStack {
                VideoPlayer(player: player).frame(width: 330, height: 210)
                    .task(id: clips) { await preview() }
                if let previewError { Text(previewError).foregroundStyle(.orange) }
                Text(soundtrack == nil ? "합본은 각 컷의 원본 음성을 사용합니다." : "연속 음성과 화면의 싱크를 위해 컷 순서와 길이가 고정됩니다.").font(.callout).foregroundStyle(.secondary)
            }.frame(width: 330)
        }
    }

    private func generate(randomized: Bool = false) {
        guard job == nil else { return }
        guard clips.isEmpty || sourceID == editor.project.id else { problem = "프로젝트가 변경되었습니다."; return }
        player.pause()
        let oldStatus = status
        let inputs = sources
        let isFull = length != .highlights
        let candidates = isFull ? MultiViewMontage.chapters(inputs) : MultiViewMontage.candidates(inputs, target: Double(seconds))
        guard !candidates.isEmpty else { problem = "서로 다른 영상 2개 이상에서 각각 0.2초 이상의 구간을 지정해주세요."; return }
        problem = nil
        sourceID = editor.project.id
        plannedDuration = estimate
        status = "편집 준비 중…"
        let audio = length == .synced && keepAudio ? longest : nil
        job = Task {
            defer { job = nil }
            do {
                if let audio {
                    guard try await AVURLAsset(url: audio.sourceURL).loadTracks(withMediaType: .audio).first != nil else {
                        throw VideoLingoError.modelUnavailable("가장 긴 영상에 음성이 없습니다. 음성 유지 옵션을 해제해주세요.")
                    }
                }
                let analyzer = VideoEditSignalAnalyzer.shared
                let language = editor.preferredSubtitleLanguage
                let model = editor.preferredTranslationModel
                var ranked = [VideoClipSegment]()
                var label = "규칙 기반"
                if randomized {
                    label = "랜덤 편집 · Mac에서 생성"
                    if !isFull { ranked = MultiViewMontage.randomHighlights(inputs, target: Double(seconds)) }
                } else if requestsAI {
                    status = "편집용 LLM 연결 중…"
                    let llm = try await AIEditPlannerService.resolveLLM(preference: editor.aiEditPreference, appModel: appModel)
                    try Task.checkCancellation()
                    status = "대표 장면 \(candidates.count)개와 자막 분석 중…"
                    let catalog = try await analyzer.montageCatalog(candidates, language: language, model: model)
                    try Task.checkCancellation()
                    status = "\(llm.displayLabel) · 장면 순서 구성 중…"
                    let result = try await MultiClipAIAssemblerService.montage(candidates, catalog: catalog, brief: brief, llm: llm, fullLength: isFull)
                    ranked = result.clips
                    label = llm.displayLabel + (result.supplemented > 0 ? " · 장면 \(result.supplemented)개 순서 자동 보충" : "")
                }
                try Task.checkCancellation()
                var sequence = ranked
                if isFull {
                    let ends = style == .dialogue ? try await analyzer.montageDialogue(inputs, language: language, model: model) : [:]
                    let synchronized = length == .synced
                    let ordering = ranked
                    sequence = try await Task.detached(priority: .userInitiated) { [style, interval] in
                        try MultiViewMontage.fullLength(inputs, synchronized: synchronized, style: style, interval: interval,
                                                       ranked: ordering, dialogueEnds: ends, randomized: randomized)
                    }.value
                    label += " · " + style.rawValue
                    if style == .dialogue && ends.values.allSatisfy(\.isEmpty) { label += " · 자막이 없어 균등 교차 적용" }
                }
                try Task.checkCancellation()
                if !clips.isEmpty {
                    previous = (clips, oldStatus)
                }
                soundtrack = nil
                if let audio {
                    for i in sequence.indices { sequence[i].isMuted = true }
                    soundtrack = MultiViewMontage.continuousAudio(audio)
                }
                clips = sequence
                status = label
            } catch {
                status = clips.isEmpty ? "" : oldStatus
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func preview() async {
        player.pause()
        player.replaceCurrentItem(with: nil)
        previewError = nil
        let project = draft
        do {
            try await Task.sleep(for: .milliseconds(180))
            let built = try await VideoEditCompositionBuilder.build(project: project)
            try Task.checkCancellation()
            let item = AVPlayerItem(asset: built.composition)
            item.audioMix = built.audioMix
            item.videoComposition = VideoEditCompositionBuilder.makeVideoComposition(for: built, project: project, burnInSubtitles: false)
            player.replaceCurrentItem(with: item)
        } catch {
            if !Task.isCancelled { previewError = error.localizedDescription }
        }
    }

    private func save() {
        player.pause()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "AI 합본.mp4"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !editor.project.mediaBin.contains(where: { $0.sourceURL.standardizedFileURL == url.standardizedFileURL }) else {
            problem = "원본 영상과 다른 이름으로 저장해주세요."
            return
        }
        editor.startExport(to: url, draft: draft)
        dismiss()
    }
}
