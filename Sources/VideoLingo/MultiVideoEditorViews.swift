import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VideoLingoCore

// MARK: - Phase A & D: 미디어 빈(Media Bin) + 자동 프록시 + AI 멀티클립 스토리 조립 사이드바

struct MediaBinSidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var isDropTargeted = false
    @State private var showAIAssemblyPanel = false
    @State private var scenes = false

    private var editor: VideoEditorModel { model.editor }

    var body: some View {
        @Bindable var editor = editor
        VStack(spacing: 0) {
            Picker("미디어 보기", selection:$scenes) {
                Text("미디어 빈").tag(false)
                Text("장면 분석").tag(true)
            }.pickerStyle(.segmented).labelsHidden().padding(6)
            if scenes {
                SceneBrowser(editor:editor)
            } else {
            // 상단 액션 바
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Button("가져오기…", systemImage: "folder.badge.plus") {
                        editor.importToMediaBinWithPanel()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("여러 영상·이미지 또는 폴더 전체를 미디어 빈으로 가져오기")

                    EditorFolderImportButton(editor: editor).controlSize(.small)

                    Button("Vision 태깅", systemImage: "eye") {
                        editor.indexMediaBinWithVision()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(editor.project.mediaBin.isEmpty || editor.isIndexingMediaBin)
                    .help("Apple Vision으로 모든 미디어의 장면 태그와 A-Roll/B-Roll 역할을 자동 분석")

                    Spacer(minLength: 0)
                }

                // 경량 720p 프록시 제어 행
                HStack(spacing: 6) {
                    Toggle("720p 프록시 프리뷰", isOn: Binding(
                        get: { editor.project.useProxiesForPreview },
                        set: { editor.toggleProxyPreviewMode($0) }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.mini)
                    .font(.caption)
                    .help("프리뷰는 720p 경량 프록시로 부드럽게 재생하고, 내보내기 시에는 원본 4K 화질로 자동 치환합니다")

                    Spacer(minLength: 0)

                    Button("프록시 생성", systemImage: "bolt.horizontal") {
                        editor.generateRecommendedProxiesInBackground()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(editor.project.mediaBin.filter { !$0.isImage && $0.proxyPath == nil }.isEmpty)
                    .help("미디어 빈 영상들의 720p H.264 경량 프록시를 백그라운드에서 생성")
                }

                if !editor.mediaBinStatusMessage.isEmpty {
                    Text(editor.mediaBinStatusMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(10)

            Divider()

            // 미디어 목록 (드래그 앤 드롭 지원)
            if editor.project.mediaBin.isEmpty {
                ContentUnavailableView {
                    Label("미디어 빈이 비어 있습니다", systemImage: "film.stack")
                } description: {
                    Text("여러 영상·이미지·폴더를 여기로 끌어다 놓거나 '가져오기…'를 누르세요.")
                } actions: {
                    Button("미디어 가져오기…") { editor.importToMediaBinWithPanel() }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(editor.project.mediaBin) { asset in
                            MediaBinAssetCard(
                                asset: asset,
                                thumbnail: editor.mediaBinThumbnails[asset.id],
                                proxyProgress: editor.proxyProgressByAssetID[asset.id],
                                isSelected: editor.selectedMediaBinAssetID == asset.id,
                                onSelect: { editor.selectedMediaBinAssetID = asset.id },
                                onAppendV1: { editor.appendBinAssetToV1(asset) },
                                onInsertV1: { editor.insertBinAssetAtPlayheadV1(asset) },
                                onAddV2: { layout in editor.addBinAssetToV2Overlay(asset, layout: layout) },
                                onAddMulticam: { editor.addBinAssetToMulticam(asset) },
                                onGenerateProxy: { editor.generateProxyForAsset(id: asset.id) },
                                onSaveToClipBank: { editor.addBinAssetToClipBank(asset) },
                                onChangeRole: { role in
                                    editor.updateMediaBinAsset(id: asset.id) { $0.role = role }
                                },
                                onDelete: { editor.removeMediaBinAsset(id: asset.id) }
                            )
                            .draggable(asset.sourceURL)
                        }
                    }
                    .padding(8)
                }
            }

            // 선택된 에셋 인/아웃(In/Out) 빠른 구간 설정
            if let selected = editor.selectedMediaBinAsset, !selected.isImage {
                Divider()
                MediaBinInOutTrimBar(
                    asset: selected,
                    onUpdateInOut: { newIn, newOut in
                        editor.updateMediaBinAsset(id: selected.id) {
                            $0.inPoint = newIn
                            $0.outPoint = newOut
                        }
                    },
                    onAppendV1: { editor.appendBinAssetToV1(selected) },
                    onInsertV1: { editor.insertBinAssetAtPlayheadV1(selected) },
                    onAddV2: { editor.addBinAssetToV2Overlay(selected, layout: .fullCutaway) }
                )
            }

            // Phase D: LLM 멀티클립 스토리 자동 조립 접기/펼치기 패널
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        showAIAssemblyPanel.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .foregroundStyle(Color.accentColor)
                        Text("AI 멀티클립 스토리 자동 조립")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Image(systemName: showAIAssemblyPanel ? "chevron.down" : "chevron.up")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showAIAssemblyPanel {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("예: 제품 소개 60초로 A-Roll 엮고 B-Roll 자동 배치", text: $editor.multiClipPromptText, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .lineLimit(2...3)

                        HStack(spacing: 6) {
                            Stepper("목표 \(Int(editor.multiClipTargetSeconds))초", value: $editor.multiClipTargetSeconds, in: 15...300, step: 15)
                                .font(.caption2)
                                .controlSize(.mini)
                            Spacer()
                            Button {
                                editor.runLLMMultiClipAssembly(appModel: model)
                            } label: {
                                if editor.isRunningMultiClipAssembly {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Label("스토리 생성", systemImage: "wand.and.stars")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(editor.project.mediaBin.isEmpty || editor.isRunningMultiClipAssembly)
                        }

                        if let err = editor.multiClipErrorMessage {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }

                        if let plan = editor.pendingMultiClipPlan {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(plan.title)
                                    .font(.caption.weight(.semibold))
                                Text(plan.summary)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text("V1 클립 \(plan.v1Clips.count)개 (\(VideoEditorModel.formatTimestamp(plan.estimatedDuration))) · V2 B-Roll \(plan.v2Overlays.count)개")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(Color.accentColor)
                                HStack(spacing: 6) {
                                    Button("타임라인 적용") {
                                        editor.applyPendingMultiClipPlan()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                                    Button("닫기") {
                                        editor.pendingMultiClipPlan = nil
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(8)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(10)
            .background(.bar)
            }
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
    }
}

private struct MediaBinAssetCard: View {
    let asset: MediaBinAsset
    let thumbnail: NSImage?
    let proxyProgress: Double?
    let isSelected: Bool
    let onSelect: () -> Void
    let onAppendV1: () -> Void
    let onInsertV1: () -> Void
    let onAddV2: (VideoOverlayLayout) -> Void
    let onAddMulticam: () -> Void
    let onGenerateProxy: () -> Void
    var onSaveToClipBank: () -> Void = {}
    let onChangeRole: (MediaBinAssetRole) -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Color.black.opacity(0.45)
                            .overlay(
                                Image(systemName: asset.isImage ? "photo" : "film")
                                    .foregroundStyle(.secondary)
                            )
                    }
                    if !asset.resolutionBadge.isEmpty {
                        Text(asset.resolutionBadge)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(.white)
                            .padding(2)
                    }
                }
                .frame(width: 66, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 5))

                VStack(alignment: .leading, spacing: 2) {
                    Text(asset.displayName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 4) {
                        Text(asset.isImage ? "이미지" : VideoEditorModel.formatTimestamp(asset.duration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Text(asset.role.title)
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(roleColor.opacity(0.18), in: Capsule())
                            .foregroundStyle(roleColor)

                        if asset.proxyPath != nil {
                            Text("720p 프록시")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.green.opacity(0.18), in: Capsule())
                                .foregroundStyle(.green)
                        } else if let p = proxyProgress {
                            Text("프록시 \(Int((p * 100).rounded()))%")
                                .font(.system(size: 9, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.orange)
                        }
                    }

                    if !asset.screenText.isEmpty {
                        Text("OCR · \(asset.screenText.prefix(90))").lineLimit(1)
                            .font(.caption2).foregroundStyle(.secondary).help(String(asset.screenText.prefix(400)))
                    }
                    if !asset.visualTags.isEmpty {
                        Text(asset.visualTags.prefix(3).joined(separator: " · "))
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 4) {
                Button("+ V1", action: onAppendV1)
                    .help("인/아웃 구간을 V1 타임라인 끝에 추가")
                Menu("+ V2") {
                    Button("전체 덮기 (B-Roll)") { onAddV2(.fullCutaway) }
                    Button("PiP 우상단") { onAddV2(.pipTopRight) }
                    Button("PiP 우하단") { onAddV2(.pipBottomRight) }
                    Button("PiP 좌상단") { onAddV2(.pipTopLeft) }
                    Button("PiP 좌하단") { onAddV2(.pipBottomLeft) }
                    Divider()
                    Button("좌우 2분할") { onAddV2(.splitLeftRight) }
                    Button("상하 2분할") { onAddV2(.splitTopBottom) }
                    Button("4분할 우하단") { onAddV2(.splitGridBottomRight) }
                }
                .help("현재 재생 위치의 V2 오버레이 트랙에 추가")

                if !asset.isImage {
                    Button("멀티캠", action: onAddMulticam)
                        .help("멀티캠 앵글(최대 4대)에 추가")
                }

                Spacer(minLength: 0)

                if !asset.isImage && asset.proxyPath == nil && proxyProgress == nil {
                    Button {
                        onGenerateProxy()
                    } label: {
                        Image(systemName: "bolt.horizontal")
                    }
                    .accessibilityLabel("이 영상의 720p 경량 프록시 생성")
                    .help("이 영상의 720p 경량 프록시 생성")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.18), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .contextMenu {
            Button("V1 끝에 추가", systemImage: "plus.rectangle.on.rectangle", action: onAppendV1)
            Button("V1 현재 위치에 끼워넣기", systemImage: "arrow.down.to.line", action: onInsertV1)
            Button("V2 B-Roll로 얹기", systemImage: "rectangle.inset.filled") { onAddV2(.fullCutaway) }
            Button("V2 PiP(우하단)로 얹기", systemImage: "pip.fill") { onAddV2(.pipBottomRight) }
            if !asset.isImage {
                Button("IN~OUT 구간을 클립 뱅크에 담기", systemImage: "tray.and.arrow.down", action: onSaveToClipBank)
            }
            Button("영상뱅크에 영구 보관", systemImage: "archivebox") {
                EditorAssetBankManager.shared.registerVideoAsset(asset)
            }
            if !asset.isImage {
                Button("멀티캠 앵글 추가", systemImage: "video.badge.checkmark", action: onAddMulticam)
                Button("720p 경량 프록시 생성", systemImage: "bolt.horizontal", action: onGenerateProxy)
            }
            Divider()
            Menu("역할 분류 변경") {
                ForEach(MediaBinAssetRole.allCases) { r in
                    Button(r.title) { onChangeRole(r) }
                }
            }
            Divider()
            Button("빈에서 제거", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }

    private var roleColor: Color {
        switch asset.role {
        case .aRoll: .blue
        case .bRoll: .teal
        case .multicam: .purple
        case .graphic: .orange
        }
    }
}

private struct MediaBinInOutTrimBar: View {
    let asset: MediaBinAsset
    let onUpdateInOut: (TimeInterval, TimeInterval) -> Void
    let onAppendV1: () -> Void
    let onInsertV1: () -> Void
    let onAddV2: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("인/아웃 선택: \(asset.displayName)")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text("\(VideoEditorModel.formatTimestamp(asset.inPoint))–\(VideoEditorModel.formatTimestamp(asset.outPoint)) (\(String(format: "%.1fs", asset.selectedDuration)))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Text("IN").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { asset.inPoint },
                        set: { onUpdateInOut(min($0, max(0, asset.outPoint - 0.3)), asset.outPoint) }
                    ),
                    in: 0...max(0.5, asset.duration)
                )
                .controlSize(.mini)

                Text("OUT").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { asset.outPoint },
                        set: { onUpdateInOut(asset.inPoint, max(asset.inPoint + 0.3, $0)) }
                    ),
                    in: 0...max(0.5, asset.duration)
                )
                .controlSize(.mini)
            }

            HStack(spacing: 6) {
                Button("V1 끝에 추가", action: onAppendV1)
                Button("V1 삽입", action: onInsertV1)
                Button("V2 B-Roll", action: onAddV2)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

// MARK: - Phase B: 실시간 프리뷰 V2 오버레이 합성 레이어 (B-Roll · PiP · 분할 화면)

struct EditorOverlayPreviewLayer: View {
    let editor: VideoEditorModel
    let onSelectOverlay: (UUID) -> Void

    var body: some View {
        let active = editor.activeOverlaysAtPlayhead
        // V2 이상 트랙 하나만 볼 때는 아래 V1을 가려 그 트랙만 보이게 합니다.
        if case .videoOverlay = editor.soloVideoTrack, let name = editor.soloVideoTrackName {
            Color.black
                .overlay {
                    if active.isEmpty {
                        Text("이 위치에는 \(name) 영상이 없습니다").font(.callout).foregroundStyle(.white.opacity(0.7))
                    }
                }
                .allowsHitTesting(false)
        }
        if !active.isEmpty {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    ForEach(active) { ov in
                        let norm = MultiVideoEngine.normalizedFrame(for: ov)
                        let w = max(20, geo.size.width * norm.width)
                        let h = max(20, geo.size.height * norm.height)
                        let x = geo.size.width * norm.x
                        let y = geo.size.height * norm.y
                        let isSelected = editor.selectedOverlayID == ov.id

                        Group {
                            if ov.isImage, let img = editor.cachedOverlayImage(for: ov) {
                                Image(nsImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: ov.layout == .fullCutaway ? .fill : .fit)
                            } else if let player = editor.overlayPlayers[ov.id] {
                                PlayerVideoSurface(player: player)
                            } else {
                                Color.black.opacity(0.6)
                                    .overlay(
                                        Label(ov.displayName, systemImage: ov.layout.symbol)
                                            .font(.caption)
                                            .foregroundStyle(.white)
                                    )
                            }
                        }
                        .frame(width: w, height: h)
                        .clipShape(RoundedRectangle(cornerRadius: CGFloat(ov.cornerRadius), style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: CGFloat(ov.cornerRadius), style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.accentColor : Color.white.opacity(ov.layout == .fullCutaway ? 0 : 0.45),
                                    lineWidth: isSelected ? 2 : 1
                                )
                        )
                        .mask { OverlayMaskShape(mask: ov.mask) }
                        .opacity(ov.opacity)
                        .blendMode(ov.blendMode?.swiftUIBlendMode ?? .normal)
                        .modifier(PictureInPictureDrag(layer: ov, origin: CGPoint(x: x, y: y),
                                                       canvas: geo.size, size: CGSize(width: w, height: h)) { layout in
                            editor.updateOverlay(id: ov.id) { $0.layout = layout }
                            onSelectOverlay(ov.id)
                        })
                        .onTapGesture {
                            onSelectOverlay(ov.id)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Phase B: V2 오버레이 타임라인 레인

struct EditorOverlayTimelineLane: View {
    let editor: VideoEditorModel
    let pixelsPerSecond: Double
    let contentWidth: CGFloat
    let onSelectOverlay: (UUID) -> Void

    let visiblePixels: ClosedRange<CGFloat>
    let lane: TimelineLane<VideoOverlayClip>
    @GestureState private var dragging: (id: UUID, offset: CGSize)?
    @State private var trimOrigin: (id: UUID, sourceStart: TimeInterval, sourceEnd: TimeInterval, timelineStart: TimeInterval)?

    var body: some View {
        ZStack(alignment: .leading) {
            Color(nsColor: .underPageBackgroundColor).opacity(0.55)
            if lane.items.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "film.stack")
                        .font(.caption2)
                        .foregroundStyle(.teal.opacity(0.75))
                    Text("영상 · 이미지를 드래그하거나 더블클릭해 이 트랙에 올리세요")
                        .font(.caption2)
                        .foregroundStyle(.secondary.opacity(0.8))
                }
                .padding(.horizontal, 12)
                .allowsHitTesting(false)
            }
            ForEach(lane.items.filter { item in
                dragging?.id == item.id || (item.timelineStart * pixelsPerSecond <= visiblePixels.upperBound &&
                    (item.timelineStart + item.duration) * pixelsPerSecond >= visiblePixels.lowerBound)
            }) { ov in
                let translation = dragging?.id == ov.id ? dragging?.offset ?? .zero : .zero
                let x = CGFloat(ov.timelineStart * pixelsPerSecond)
                let w = max(lane.items.count > 1 ? 6 : 28, CGFloat(ov.duration * pixelsPerSecond))
                let isSelected = editor.selectedOverlayID == ov.id

                ZStack(alignment: .leading) {
                    HStack(spacing: 4) {
                        Image(systemName: ov.layout.symbol)
                            .font(.system(size: 10, weight: .semibold))
                        Text("\(ov.layout.shortTitle) · \(ov.displayName)")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .allowsHitTesting(false)

                    // 선택된 V2 오버레이 좌/우 끝점 드래그 트림 핸들
                    if isSelected && w >= 24 {
                        HStack(spacing: 0) {
                            Color.white.opacity(0.45)
                                .frame(width: 6)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 1)
                                        .onChanged { value in
                                            if trimOrigin?.id != ov.id {
                                                trimOrigin = (ov.id, ov.sourceStart, ov.sourceEnd, ov.timelineStart)
                                                editor.pushUndoSnapshotBeforeDrag()
                                            }
                                            guard let origin = trimOrigin else { return }
                                            let dt = Double(value.translation.width) / max(0.1, pixelsPerSecond)
                                            let maxShift = origin.sourceEnd - origin.sourceStart - 0.3
                                            let clampedShift = min(maxShift, max(-origin.timelineStart, dt))
                                            let newTimelineStart = max(0, origin.timelineStart + clampedShift)
                                            let newSourceStart = ov.isImage ? 0 : min(origin.sourceEnd - 0.3, max(0, origin.sourceStart + clampedShift))
                                            if let idx = editor.project.overlayClips.firstIndex(where: { $0.id == ov.id }) {
                                                var draft = editor.project
                                                draft.overlayClips[idx].timelineStart = newTimelineStart
                                                draft.overlayClips[idx].sourceStart = newSourceStart
                                                if let synced = EditTimelineEngine.syncingLinkedAudio(from: editor.project, to: draft) {
                                                    editor.project = synced
                                                }
                                            }
                                        }
                                        .onEnded { _ in
                                            trimOrigin = nil
                                            editor.scheduleAutoSave()
                                            if editor.project.audioTracks.contains(where: { $0.linkedVideoID == ov.id }) {
                                                editor.rebuildPreviewComposition(resumeAt: editor.currentTime, autoPlay: editor.isPlaying)
                                            }
                                        }
                                )
                            Spacer(minLength: 4)
                            Color.white.opacity(0.45)
                                .frame(width: 6)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 1)
                                        .onChanged { value in
                                            if trimOrigin?.id != ov.id {
                                                trimOrigin = (ov.id, ov.sourceStart, ov.sourceEnd, ov.timelineStart)
                                                editor.pushUndoSnapshotBeforeDrag()
                                            }
                                            guard let origin = trimOrigin else { return }
                                            let dt = Double(value.translation.width) / max(0.1, pixelsPerSecond)
                                            let maxEnd = ov.isImage ? max(600, origin.sourceEnd + 60) : ov.sourceDuration
                                            let newEnd = min(maxEnd, max(origin.sourceStart + 0.3, origin.sourceEnd + dt))
                                            if let idx = editor.project.overlayClips.firstIndex(where: { $0.id == ov.id }) {
                                                var draft = editor.project
                                                draft.overlayClips[idx].sourceEnd = newEnd
                                                if ov.isImage { draft.overlayClips[idx].sourceDuration = max(ov.sourceDuration, newEnd) }
                                                if let synced = EditTimelineEngine.syncingLinkedAudio(from: editor.project, to: draft) {
                                                    editor.project = synced
                                                }
                                            }
                                        }
                                        .onEnded { _ in
                                            trimOrigin = nil
                                            editor.scheduleAutoSave()
                                            if editor.project.audioTracks.contains(where: { $0.linkedVideoID == ov.id }) {
                                                editor.rebuildPreviewComposition(resumeAt: editor.currentTime, autoPlay: editor.isPlaying)
                                            }
                                        }
                                )
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                .frame(width: w, height: 28, alignment: .leading)
                .clipped()
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? Color.teal.opacity(0.55) : Color.teal.opacity(0.28))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(isSelected ? Color.white : Color.teal.opacity(0.6), lineWidth: isSelected ? 1.8 : 1)
                )
                .foregroundStyle(.primary)
                .opacity(ov.videoHidden == true ? 0.45 : 1)
                .contentShape(Rectangle())
                .offset(x: x, y: translation.height)
                .modifier(LinkedClipDragPreview(editor: editor, owner: ov.id,
                    video: ov.detachedAudioID == nil ? nil : ov.id, dx: max(-x, translation.width)))
                .onTapGesture {
                    editor.selectedOverlayID = ov.id
                    onSelectOverlay(ov.id)
                }
                .contextMenu {
                    Menu("배치 레이아웃") {
                        Button("전체 덮기 (B-Roll)") { editor.updateOverlay(id: ov.id) { $0.layout = .fullCutaway } }
                        Button("PiP 우하단") { editor.updateOverlay(id: ov.id) { $0.layout = .pipBottomRight } }
                        Button("PiP 우상단") { editor.updateOverlay(id: ov.id) { $0.layout = .pipTopRight } }
                        Button("좌우 2분할") { editor.updateOverlay(id: ov.id) { $0.layout = .splitLeftRight } }
                        Button("상하 2분할") { editor.updateOverlay(id: ov.id) { $0.layout = .splitTopBottom } }
                    }
                    Button("클립 복제", systemImage: "plus.square.on.square") { editor.duplicateOverlayClip(id: ov.id) }
                    Divider()
                    if !ov.isImage { ClipAudioAction(editor: editor, clipID: ov.id, detachedID: ov.detachedAudioID) }
                    VideoChannelCuts(editor: editor, layer: ov)
                    Button("클립 삭제", role: .destructive) { editor.deleteOverlay(id: ov.id) }
                }
                .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .onChanged { value in
                        let target = editor.videoRow(at: value.location)
                        if editor.hoveredVideoRow != target { editor.hoveredVideoRow = target }
                    }
                    .updating($dragging) { value, state, _ in state = (ov.id, value.translation) }
                    .onEnded { value in
                        let start = abs(value.translation.width) < 3 ? ov.timelineStart : editor.layerStart(ov.timelineStart + value.translation.width / pixelsPerSecond)
                        editor.hoveredVideoRow = nil
                        if let target = editor.videoRow(at: value.location), target != lane.id {
                            editor.placeTimelineVideo(ov.id, at: start, in: target)
                            return
                        }
                        editor.moveLayer(ov.id, to: start, by: 0)
                        editor.selectedOverlayID = ov.id
                    })
            }
        }
        .frame(width: contentWidth, height: 34, alignment: .leading)
        .onChange(of: dragging?.id) { _, id in if id == nil { editor.hoveredVideoRow = nil } }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if lane.items.isEmpty {
                editor.addOverlayClipWithPanel(lane: lane.id)
            }
        }
        .zIndex(dragging == nil ? 0 : 1)
    }
}

/// 영상 트랙 전체에 적용하는 메뉴입니다.
struct VideoLaneActions: View {
    let editor: VideoEditorModel
    let lane: TimelineLane<VideoOverlayClip>

    var body: some View {
        let lanes = editor.project.videoLanes
        Button("이 트랙에 클립 추가…", systemImage: "plus") { editor.addOverlayClipWithPanel(lane: lane.id) }
        Button("트랙 앞으로") { editor.moveVideoLane(lane.id, by: 1) }.disabled(lanes.last?.id == lane.id)
        Button("트랙 뒤로") { editor.moveVideoLane(lane.id, by: -1) }.disabled(lanes.first?.id == lane.id)
        Divider()
        Button("트랙 삭제", role: .destructive) { editor.deleteVideoLane(lane.id) }
    }
}

// MARK: - Phase B: 오른쪽 인스펙터 V2 오버레이 편집 섹션

struct EditorOverlayInspectorSection: View {
    let editor: VideoEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("영상 트랙 (B-Roll·PiP·분할)", systemImage: "square.on.square")
                    .font(.headline)
                Spacer()
                Menu("추가", systemImage: "plus") {
                    Button("B-Roll 전체 덮기 추가…") { editor.addOverlayClipWithPanel(layout: .fullCutaway) }
                    Button("PiP (우하단) 추가…") { editor.addOverlayClipWithPanel(layout: .pipBottomRight) }
                    Button("좌우 2분할 추가…") { editor.addOverlayClipWithPanel(layout: .splitLeftRight) }
                    Button("상하 2분할 추가…") { editor.addOverlayClipWithPanel(layout: .splitTopBottom) }
                }
                .controlSize(.mini)
            }

            if let ov = editor.selectedOverlay {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(ov.displayName)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("삭제", systemImage: "trash", role: .destructive) {
                            editor.deleteOverlay(id: ov.id)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("선택한 영상 클립 삭제")
                    }

                    // 레이아웃 프리셋 2열 그리드
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        ForEach(VideoOverlayLayout.allCases) { preset in
                            let selected = ov.layout == preset
                            Button {
                                editor.updateOverlay(id: ov.id) {
                                    $0.layout = preset
                                    if preset == .fullCutaway || preset == .splitLeftRight || preset == .splitTopBottom {
                                        $0.cornerRadius = 0
                                    } else if $0.cornerRadius < 4 {
                                        $0.cornerRadius = 12
                                    }
                                }
                            } label: {
                                Label(preset.shortTitle, systemImage: preset.symbol)
                                    .font(.caption2.weight(selected ? .semibold : .regular))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 5)
                            }
                            .buttonStyle(.bordered)
                            .tint(selected ? .accentColor : .secondary)
                            .controlSize(.mini)
                        }
                    }

                    // 타임라인 시작 & 지속 시간
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("시작 \(VideoEditorModel.formatTimestamp(ov.timelineStart))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { ov.timelineStart },
                                    set: { val in editor.updateOverlay(id: ov.id) { $0.timelineStart = val } }
                                ),
                                in: 0...max(1, editor.duration)
                            )
                            .controlSize(.mini)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: "길이 %.1fs", ov.duration))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { ov.duration },
                                    set: { len in
                                        editor.updateOverlay(id: ov.id) {
                                            $0.sourceEnd = min($0.sourceDuration, $0.sourceStart + max(0.3, len))
                                        }
                                    }
                                ),
                                in: 0.3...max(1.0, ov.sourceDuration - ov.sourceStart)
                            )
                            .controlSize(.mini)
                        }
                    }

                    if ov.layout == .pipTopLeft || ov.layout == .pipTopRight || ov.layout == .pipBottomLeft || ov.layout == .pipBottomRight {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("PiP 크기").font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int((ov.pipScale * 100).rounded()))%").font(.caption2.monospacedDigit())
                            }
                            Slider(
                                value: Binding(
                                    get: { ov.pipScale },
                                    set: { v in editor.updateOverlay(id: ov.id) { $0.pipScale = v } }
                                ),
                                in: 0.15...0.60
                            )
                            .controlSize(.mini)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("모서리 둥글기").font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int(ov.cornerRadius.rounded()))pt").font(.caption2.monospacedDigit())
                            }
                            Slider(
                                value: Binding(
                                    get: { ov.cornerRadius },
                                    set: { v in editor.updateOverlay(id: ov.id) { $0.cornerRadius = v } }
                                ),
                                in: 0...32
                            )
                            .controlSize(.mini)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("투명도").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int((ov.opacity * 100).rounded()))%").font(.caption2.monospacedDigit())
                        }
                        Slider(
                            value: Binding(
                                get: { ov.opacity },
                                set: { v in editor.updateOverlay(id: ov.id) { $0.opacity = v } }
                            ),
                            in: 0.15...1.0
                        )
                        .controlSize(.mini)
                    }

                    // 마스크·합성 모드(미리보기와 내보내기에 같이 반영)
                    HStack(spacing: 6) {
                        Picker("마스크", selection: Binding(
                            get: { ov.mask?.shape ?? .none },
                            set: { shape in
                                var mask = ov.mask ?? ClipMaskConfig()
                                mask.shape = shape
                                editor.updateOverlayMaskAndBlend(overlayID: ov.id, mask: shape == .none ? nil : mask, blendMode: ov.blendMode ?? .normal)
                            }
                        )) {
                            ForEach(ClipMaskShape.allCases) { Text($0.title).tag($0) }
                        }
                        Picker("합성", selection: Binding(
                            get: { ov.blendMode ?? .normal },
                            set: { editor.updateOverlayMaskAndBlend(overlayID: ov.id, mask: ov.mask, blendMode: $0) }
                        )) {
                            ForEach(ClipBlendMode.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    .controlSize(.mini)
                    .font(.caption2)
                    if let mask = ov.mask, mask.isActive {
                        HStack(spacing: 6) {
                            Text("크기").font(.caption2).foregroundStyle(.secondary)
                            Slider(value: Binding(get: { mask.width }, set: { v in
                                var m = mask; m.width = v; m.height = v
                                editor.updateOverlayMaskAndBlend(overlayID: ov.id, mask: m, blendMode: ov.blendMode ?? .normal)
                            }), in: 0.2...1.0)
                            Text("부드럽게").font(.caption2).foregroundStyle(.secondary)
                            Slider(value: Binding(get: { mask.feather }, set: { v in
                                var m = mask; m.feather = v
                                editor.updateOverlayMaskAndBlend(overlayID: ov.id, mask: m, blendMode: ov.blendMode ?? .normal)
                            }), in: 0...0.3)
                        }
                        .controlSize(.mini)
                    }

                    if !ov.isImage {
                        ClipAudioAction(editor: editor, clipID: ov.id, detachedID: ov.detachedAudioID).controlSize(.small)
                        Toggle("오버레이 오디오 음소거 (메인 음성 유지)", isOn: Binding(
                            get: { ov.isMuted },
                            set: { m in editor.updateOverlay(id: ov.id) {
                                $0.isMuted = m
                                if !m && $0.volume == 0 { $0.volume = 1 }
                            } }
                        ))
                        .disabled(ov.detachedAudioID != nil)
                        .controlSize(.mini)
                        .font(.caption2)
                    }
                }
                .padding(8)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            } else if !editor.project.overlayClips.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(editor.project.overlayClips) { ov in
                        Button {
                            editor.selectedOverlayID = ov.id
                        } label: {
                            HStack {
                                Image(systemName: ov.layout.symbol)
                                Text(ov.displayName).lineLimit(1)
                                Spacer()
                                Text(ov.layout.shortTitle).foregroundStyle(.secondary)
                            }
                            .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } else {
                Text("미디어 빈에서 '+ V2'를 누르거나 위 '추가' 버튼으로 B-Roll·PiP·분할 화면을 얹어보세요.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Phase C: 멀티캠 2×1 / 2×2 라이브 모니터 & AI SmartSwitch 뷰

struct MulticamMonitorView: View {
    let editor: VideoEditorModel
    @Environment(AppModel.self) private var model
    @State private var showsDirector = false

    var body: some View {
        let session = editor.project.multicamSession
        let angles = session?.angles ?? []
        let activeIdx = editor.activeMulticamAngleIndex
        let companions = session?.companionAngleIndices(at: editor.currentTime) ?? []
        let activeLayout = session?.cuts.last(where: { $0.timelineTime <= editor.currentTime + 0.02 })?.layout

        VStack(spacing: 0) {
            if angles.isEmpty {
                ContentUnavailableView {
                    Label("멀티캠 카메라가 없습니다", systemImage: "video.badge.checkmark")
                } description: {
                    Text("왼쪽 '미디어 빈'에서 같은 장면을 찍은 2~4개의 영상에 '멀티캠' 버튼을 눌러 추가하세요.")
                } actions: {
                    Button("일반 프리뷰로 돌아가기") { editor.closeMulticamMode() }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.92))
            } else {
                // 카메라 화면이 미리보기 높이를 넘지 않게 칸 크기를 맞춥니다(아래 조작 줄이 가려지지 않도록).
                GeometryReader { geo in
                    let rows = CGFloat(max(1, (angles.count + 1) / 2))
                    let tileWidth = max(80, min((geo.size.width - 26) / 2, (geo.size.height - 20 - 6 * (rows - 1)) / rows * 16 / 9))
                    let columns = [GridItem(.fixed(tileWidth), spacing: 6), GridItem(.fixed(tileWidth), spacing: 6)]
                    LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(Array(angles.enumerated()), id: \.element.id) { idx, angle in
                        let isLive = idx == activeIdx
                        ZStack(alignment: .topLeading) {
                            Color.black
                            if editor.multicamPlayers.indices.contains(idx) {
                                PlayerVideoSurface(player: editor.multicamPlayers[idx]).allowsHitTesting(false)
                            }

                            // 상단 탈리(Tally) 배지 + 오디오 오프셋 정보
                            HStack(spacing: 6) {
                                Text("\(idx + 1)")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .frame(width: 18, height: 18)
                                    .background(isLive ? Color.red : Color.black.opacity(0.7), in: Circle())
                                    .foregroundStyle(.white)

                                Text(angle.label)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)

                                if abs(angle.audioOffsetSeconds) > 0.01 {
                                    Text(String(format: "%+.2fs", angle.audioOffsetSeconds))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.cyan)
                                }

                                Spacer()

                                Button {
                                    editor.removeMulticamAngle(id: angle.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white.opacity(0.75))
                                }
                                .buttonStyle(.plain)
                                .help("\(angle.label) 제거")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55))
                        }
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isLive ? Color.red : (companions.contains(idx) ? Color.orange : Color.white.opacity(0.22)),
                                    lineWidth: isLive || companions.contains(idx) ? 3 : 1
                                )
                        )
                        .overlay(alignment: .bottomTrailing) {
                            if companions.contains(idx), let activeLayout {
                                Text(activeLayout == .split ? "2분할 오른쪽" : activeLayout.title)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.orange, in: Capsule())
                                    .foregroundStyle(.black)
                                    .padding(6)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editor.switchMulticamAngle(to: idx)
                        }
                        .timelineSource(ClipBankEntry(id: angle.id, sourcePath: angle.sourcePath, name: angle.label,
                                                      start: 0, end: angle.duration, sourceDuration: angle.duration))
                    }
                }
                    .padding(10)
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                // 키보드 1~4 라이브 스위칭 단축키
                .background(
                    Group {
                        Button("") { editor.switchMulticamAngle(to: 0) }.editorShortcut(editor, "1", modifiers: [])
                        Button("") { editor.switchMulticamAngle(to: 1) }.editorShortcut(editor, "2", modifiers: [])
                        Button("") { editor.switchMulticamAngle(to: 2) }.editorShortcut(editor, "3", modifiers: [])
                        Button("") { editor.switchMulticamAngle(to: 3) }.editorShortcut(editor, "4", modifiers: [])
                    }
                    .opacity(0)
                    .allowsHitTesting(false)
                )
            }

            Divider()

            // 멀티캠 액션 컨트롤 바
            HStack(spacing: 8) {
                Button {
                    editor.runMulticamAudioSync()
                } label: {
                    if editor.isSyncingMulticam {
                        ProgressView(value: editor.multicamSyncProgress).frame(width: 48)
                    } else {
                        Label("오디오 자동 싱크", systemImage: "waveform.badge.magnifyingglass")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(angles.count < 2 || editor.isSyncingMulticam)
                .help("오디오 파형 교차 상관(Cross-Correlation)으로 모든 카메라의 시작 오프셋을 자동 정렬")

                Button("AI SmartSwitch", systemImage: "sparkles") {
                    editor.runMulticamAISmartSwitch()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(angles.count < 2 || editor.isSyncingMulticam)
                .help("각 카메라의 발화 오디오 에너지를 분석해 말하는 사람 카메라로 컷 전환을 자동 생성")

                Button {
                    showsDirector.toggle()
                } label: {
                    if editor.isRunningDirector {
                        ProgressView().controlSize(.mini)
                    } else {
                        Label("편집 감독", systemImage: "film.stack")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(angles.count < 2)
                .help("편집 규칙에 맞춰 단독·2분할·PiP 컷을 자동으로 연출")
                .popover(isPresented: $showsDirector, arrowEdge: .top) {
                    EditGrammarDirectorPanel(editor: editor, appModel: model)
                }

                Text("컷 \(session?.cuts.count ?? 0)회 · 키 1–\(max(1, angles.count)) 라이브 전환")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer(minLength: 4)

                if !editor.multicamStatusMessage.isEmpty {
                    Text(editor.multicamStatusMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Button("V1 타임라인 반영", systemImage: "checkmark.circle.fill") {
                    editor.applyMulticamToV1Timeline()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(angles.isEmpty)
                .help("기록된 멀티캠 앵글 전환을 V1 타임라인 클립으로 확정 적용 (⌘Z 복구 가능)")

                Button("닫기") {
                    editor.closeMulticamMode()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }
}

private struct PictureInPictureDrag: ViewModifier {
    let layer: VideoOverlayClip
    let origin: CGPoint
    let canvas: CGSize
    let size: CGSize
    let setCorner: (VideoOverlayLayout) -> Void
    @GestureState private var drag = CGSize.zero

    @ViewBuilder func body(content: Content) -> some View {
        switch layer.layout {
        case .pipTopLeft, .pipTopRight, .pipBottomLeft, .pipBottomRight:
            content
                .offset(x: origin.x + drag.width, y: origin.y + drag.height)
                .gesture(DragGesture(minimumDistance: 4)
                    .updating($drag) { value, offset, _ in offset = value.translation }
                    .onEnded { value in
                        let left = origin.x + size.width / 2 + value.translation.width < canvas.width / 2
                        let top = origin.y + size.height / 2 + value.translation.height < canvas.height / 2
                        let corner: VideoOverlayLayout = top
                            ? (left ? .pipTopLeft : .pipTopRight)
                            : (left ? .pipBottomLeft : .pipBottomRight)
                        if corner != layer.layout { setCorner(corner) }
                    })
                .help("화면 모서리로 드래그해 PiP 위치 변경")
        default:
            content.offset(x: origin.x, y: origin.y)
        }
    }
}

// MARK: - 편집 문법 감독 패널

private struct EditGrammarDirectorPanel: View {
    @Bindable var editor: VideoEditorModel
    let appModel: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("편집 감독").font(.headline)
                Text("대사마다 말하는 사람, 반응, 빠른 대화를 읽고 단독·2분할·PiP 컷을 고릅니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Picker("방식", selection: $editor.directorMode) {
                ForEach(DirectorMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if editor.directorMode == .music {
                Text("기준 카메라 소리에서 박자를 찾아 마디마다 컷합니다. 조용한 부분은 단독, 고조되면 2분할, 클라이맥스는 4분할로 늘어납니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
            Picker("연출", selection: $editor.directorPreset) {
                Text("AI가 결정").tag(EditGrammarPreset?.none)
                Divider()
                ForEach(EditGrammarPreset.allCases) { preset in
                    Text(preset.title).tag(EditGrammarPreset?.some(preset))
                }
            }
            .pickerStyle(.menu)

            if let preset = editor.directorPreset {
                Text(preset.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                TextField("예: 토크쇼처럼 빠르게, 웃는 반응을 자주 보여줘", text: $editor.directorBrief, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                Text("편집용 LLM이 요청을 편집 규칙으로 바꾸고 감정이 강한 대사를 고릅니다. LLM이 없으면 인터뷰 규칙을 씁니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("듣는 사람 반응 찾기 (리액션 분할)", isOn: $editor.directorDetectsReactions)
                .font(.caption)
                .help("카메라마다 얼굴 움직임을 1초 간격으로 분석해 웃음·끄덕임 같은 반응을 2분할·반응 컷으로 보여줍니다. 처음 한 번은 시간이 걸립니다.")
            Toggle("비평가 검토 후 다시 자르기", isOn: $editor.directorUsesCritic)
                .font(.caption)
                .help("규칙(그리고 AI가 결정일 때는 LLM) 비평가가 단조로운 리듬, 화자가 안 보이는 구간, 분할 남용을 찾아 최대 두 번 다시 자르고 가장 좋은 결과를 고릅니다.")
            }

            HStack {
                if editor.isRunningDirector {
                    ProgressView().controlSize(.small)
                    Text(editor.multicamStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("취소") { editor.cancelEditGrammarDirector() }
                } else {
                    Spacer()
                    Button("컷 만들기") { editor.runEditGrammarDirector(appModel: appModel) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }

            if !editor.directorShots.isEmpty, !editor.isRunningDirector {
                Divider()
                Text(editor.directorSummary)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                if !editor.directorCriticNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("비평가 의견", systemImage: "text.bubble")
                            .font(.caption.weight(.semibold))
                        ForEach(editor.directorCriticNotes, id: \.self) { note in
                            Text("· " + note).font(.caption2).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                List(Array(editor.directorShots.enumerated()), id: \.offset) { _, shot in
                    Button {
                        editor.seek(to: shot.start)
                    } label: {
                        HStack(spacing: 8) {
                            Text(VideoEditorModel.formatTimestamp(shot.start))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 58, alignment: .leading)
                            Image(systemName: shot.layout == .split ? "rectangle.split.2x1" : (shot.layout == .pip ? "pip" : "rectangle"))
                                .frame(width: 18)
                            Text(shot.reason)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(String(format: "%.1f초", shot.duration))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
                .frame(height: 200)
                Text("확인한 뒤 'V1 타임라인 반영'을 누르면 컷과 분할·PiP·4분할이 타임라인에 들어갑니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("다국어 멀티 보기").font(.caption.weight(.semibold))
                    Text("반영한 2분할 구간의 자막을 말하는 사람 쪽 또는 원문·번역 좌우로 나눕니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Menu("자막 배치") {
                    ForEach(MultiViewSubtitlePlacement.Mode.allCases) { mode in
                        Button(mode.title) { editor.placeSubtitlesForMultiView(mode) }
                    }
                }
                .fixedSize()
            }
        }
        .padding(16)
        .frame(width: 420)
    }
}

/// 오버레이 마스크 미리보기(내보내기 geq 알파와 같은 식).
private struct OverlayMaskShape: View {
    let mask: ClipMaskConfig?

    var body: some View {
        if let mask, mask.isActive {
            Canvas { context, size in
                let w = 96, h = max(2, Int((96 * size.height / max(1, size.width)).rounded()))
                let bytes = mask.alphaRaster(width: w, height: h)
                guard let provider = CGDataProvider(data: Data(bytes) as CFData),
                      let gray = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                                         provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
                else { return }
                context.withCGContext { cg in
                    let rect = CGRect(origin: .zero, size: size)
                    cg.saveGState()
                    // 회색조 이미지를 마스크로 쓰면 흰색이 보이는 곳입니다. Canvas는 위가 원점이라 뒤집어 맞춥니다.
                    cg.translateBy(x: 0, y: size.height)
                    cg.scaleBy(x: 1, y: -1)
                    cg.clip(to: rect, mask: gray)
                    cg.setFillColor(.black)
                    cg.fill(rect)
                    cg.restoreGState()
                }
            }
        } else {
            Rectangle()
        }
    }
}

extension ClipBlendMode {
    var swiftUIBlendMode: BlendMode {
        switch self {
        case .normal: .normal
        case .screen: .screen
        case .multiply: .multiply
        case .overlay: .overlay
        case .lighten: .lighten
        case .darken: .darken
        case .difference: .difference
        case .softLight: .softLight
        }
    }
}
