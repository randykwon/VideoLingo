import SwiftUI
import VideoLingoCore

/// 타임라인에서 V1 클립 경계의 화면 전환 효과(`clip.transitionIn`)를 전용 트랙으로 시각화하고
/// 마우스 클릭·더블클릭 미리보기·좌우 핸들 드래그 길이 조절·우클릭 메뉴·드래그 앤 드롭을 지원하는 뷰입니다.
struct EditorTransitionTimelineLane: View {
    let editor: VideoEditorModel
    let pps: CGFloat
    let width: CGFloat
    let height: CGFloat
    let visiblePixels:ClosedRange<CGFloat>
    let onSelectClip: () -> Void

    @State private var draggingClipID: UUID?
    @State private var dragBaseDuration: TimeInterval = 0.6
    @State private var dragPreviewDuration: TimeInterval = 0.6
    @State private var dropTargetedClipID: UUID?

    var body: some View {
        // SwiftUI can evaluate a retained row after the editor has replaced its clips.
        let snapshot = editor.clipPlacements
        let placements = EditTimelineEngine.visiblePlacements(snapshot,
            in:(visiblePixels.lowerBound/pps-4)...(visiblePixels.upperBound/pps+4))
        ZStack(alignment: .leading) {
            Rectangle()
                .fill(editor.focusedTrack == .transitionTrack ? Color.indigo.opacity(0.08) : Color.secondary.opacity(0.04))

            // 클립 경계 가이드 점선
            ForEach(placements, id: \.clip.id) { placement in
                let boundaryX = CGFloat(placement.timelineStart) * pps
                if placement.clipIndex > 0 {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.22))
                        .frame(width: 1, height: height)
                        .offset(x: boundaryX)
                        .allowsHitTesting(false)
                }
            }

            // 각 클립 경계의 전환 블록 또는 '+' 추가 노드
            ForEach(placements, id: \.clip.id) { placement in
                let clip = placement.clip
                let boundaryX = CGFloat(placement.timelineStart) * pps
                let isSelected = editor.selectedClipID == clip.id && editor.focusedTrack == .transitionTrack

                if let left = EditTimelineEngine.precedingClip(for: placement, in: snapshot),
                   ClipAudioTransition.current(left, clip).type != .off {
                    Capsule().fill(Color.teal).frame(width: 20, height: 3)
                        .offset(x: max(0, boundaryX - 10), y: height / 2 - 2).allowsHitTesting(false).zIndex(1)
                }
                if clip.transitionIn.isActive {
                    let activeDur = (draggingClipID == clip.id) ? dragPreviewDuration : clip.transitionIn.duration
                    let rawWidth = CGFloat(activeDur) * pps
                    let blockWidth = max(44, min(rawWidth, max(44, CGFloat(clip.effectiveDuration) * pps)))
                    let blockX: CGFloat = placement.clipIndex == 0
                        ? 2
                        : max(2, boundaryX - blockWidth / 2)

                    transitionBlock(
                        placement: placement,
                        duration: activeDur,
                        blockWidth: blockWidth,
                        isSelected: isSelected
                    )
                    .offset(x: blockX)
                } else {
                    let nodeX: CGFloat = placement.clipIndex == 0 ? 4 : max(4, boundaryX - 11)
                    emptyBoundaryNode(placement: placement)
                        .offset(x: nodeX)
                }
            }
        }
        .frame(width: width, height: height, alignment: .leading)
        .clipped()
    }

    @ViewBuilder
    private func transitionBlock(
        placement: TimelineClipPlacement,
        duration: TimeInterval,
        blockWidth: CGFloat,
        isSelected: Bool
    ) -> some View {
        let clip = placement.clip
        let tType = clip.transitionIn.type

        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: isSelected
                            ? [Color.indigo.opacity(0.95), Color.purple.opacity(0.9)]
                            : [Color.indigo.opacity(0.75), Color.purple.opacity(0.68)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            dropTargetedClipID == clip.id ? Color.yellow : (isSelected ? Color.white : Color.white.opacity(0.32)),
                            lineWidth: (isSelected || dropTargetedClipID == clip.id) ? 1.5 : 1
                        )
                )

            HStack(spacing: 3) {
                Image(systemName: tType.symbol)
                    .font(.system(size: 9, weight: .bold))
                if blockWidth >= 60 {
                    Text(tType.shortTitle)
                        .font(.system(size: 9, weight: .semibold))
                        .lineLimit(1)
                }
                if blockWidth >= 92 {
                    Text(String(format: "%.1fs", duration))
                        .font(.system(size: 8.5, weight: .medium).monospacedDigit())
                        .opacity(0.88)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 8)

            // 좌/우 마우스 드래그 리사이즈 핸들 (전환 길이 0.2s ~ 2.0s 실시간 조절)
            HStack(spacing: 0) {
                resizeHandle(for: clip, edge: -1)
                Spacer(minLength: 0)
                resizeHandle(for: clip, edge: 1)
            }
        }
        .frame(width: blockWidth, height: max(20, height - 6))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            editor.focusedTrack = .transitionTrack
            editor.selectedClipID = clip.id
            let previewStart = max(0, placement.timelineStart - max(0.8, duration))
            editor.seek(to: previewStart)
            editor.play()
        }
        .onTapGesture {
            editor.focusedTrack = .transitionTrack
            editor.selectedClipID = clip.id
            onSelectClip()
        }
        .contextMenu {
            transitionContextMenu(for: placement)
        }
        .dropDestination(for: String.self) { items, _ in
            handleTransitionDrop(items, onto: clip.id)
        } isTargeted: { targeted in
            dropTargetedClipID = targeted ? clip.id : (dropTargetedClipID == clip.id ? nil : dropTargetedClipID)
        }
        .help("\(tType.title) (\(String(format: "%.2fs", duration))) — 좌우 끝을 드래그해 길이 조절 · 더블클릭으로 미리보기 · 우클릭으로 효과 변경")
    }

    private func resizeHandle(for clip: VideoClipSegment, edge: Double) -> some View {
        Rectangle()
            .fill(Color.white.opacity(0.001))
            .frame(width: 8)
            .overlay(
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.white.opacity(0.65))
                    .frame(width: 2, height: 10)
            )
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if draggingClipID != clip.id {
                            draggingClipID = clip.id
                            dragBaseDuration = clip.transitionIn.duration
                        }
                        let deltaSec = Double(value.translation.width / max(8, pps)) * edge * 2.0
                        let clamped = min(2.0, max(0.2, dragBaseDuration + deltaSec))
                        dragPreviewDuration = (clamped * 10).rounded() / 10
                    }
                    .onEnded { _ in
                        let finalDur = dragPreviewDuration
                        draggingClipID = nil
                        editor.updateClip(id: clip.id) { $0.transitionIn.duration = finalDur }
                        editor.statusMessage = String(format: "'%@' 전환 길이 %.1f초로 조절", clip.transitionIn.type.title, finalDur)
                    }
            )
    }

    @ViewBuilder
    private func emptyBoundaryNode(placement: TimelineClipPlacement) -> some View {
        let clip = placement.clip
        Menu {
            if placement.clipIndex > 0 {
                AudioJoinMenu(editor: editor, id: clip.id)
                Button("음향 전환 미리듣기") { editor.auditionJoin(placement) }
                Divider()
            }
            categorizedTransitionMenuItems(for: clip.id)
        } label: {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(dropTargetedClipID == clip.id ? Color.yellow : Color.secondary.opacity(0.75))
                .frame(width: 22, height: 22)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .dropDestination(for: String.self) { items, _ in
            handleTransitionDrop(items, onto: clip.id)
        } isTargeted: { targeted in
            dropTargetedClipID = targeted ? clip.id : (dropTargetedClipID == clip.id ? nil : dropTargetedClipID)
        }
        .help(placement.clipIndex == 0 ? "첫 클립 진입 전환 효과 추가" : "클립 #\(placement.clipIndex) ↔ #\(placement.clipIndex + 1) 영상·음향 전환 추가 (클릭 또는 드래그)")
    }

    @ViewBuilder
    private func transitionContextMenu(for placement: TimelineClipPlacement) -> some View {
        let clip = placement.clip
        if placement.clipIndex > 0 {
            AudioJoinMenu(editor: editor, id: clip.id)
            Button("음향 전환 미리듣기") { editor.auditionJoin(placement) }
            Divider()
        }
        Button("이 전환 미리보기", systemImage: "play.circle") {
            let previewStart = max(0, placement.timelineStart - max(0.8, clip.transitionIn.duration))
            editor.seek(to: previewStart)
            editor.play()
        }
        Divider()
        categorizedTransitionMenuItems(for: clip.id)
        Divider()
        Menu("전환 길이") {
            ForEach([0.3, 0.6, 1.0, 1.5, 2.0], id: \.self) { sec in
                Button(String(format: "%.1f초", sec)) {
                    editor.updateClip(id: clip.id) { $0.transitionIn.duration = sec }
                }
            }
        }
        Button("모든 클립 경계에 동일 적용", systemImage: "square.on.square") {
            editor.applyTransitionToAllClips(clip.transitionIn)
        }
        Divider()
        Button("전환 효과 제거 (컷으로)", systemImage: "trash", role: .destructive) {
            editor.updateClip(id: clip.id) { $0.transitionIn.type = .none }
        }
    }

    @ViewBuilder
    private func categorizedTransitionMenuItems(for clipID: UUID) -> some View {
        ForEach(VideoTransitionCategory.allCases) { category in
            Menu(category.title) {
                ForEach(VideoTransitionType.allCases.filter { $0 != .none && $0.category == category }) { tType in
                    Button {
                        editor.focusedTrack = .transitionTrack
                        editor.selectedClipID = clipID
                        editor.updateClip(id: clipID) {
                            $0.transitionIn.type = tType
                            if $0.transitionIn.duration < 0.2 { $0.transitionIn.duration = 0.6 }
                        }
                    } label: {
                        Label(tType.title, systemImage: tType.symbol)
                    }
                }
            }
        }
    }

    private func handleTransitionDrop(_ items: [String], onto clipID: UUID) -> Bool {
        guard let token = items.first, token.hasPrefix("vautolang:transition:") else { return false }
        let raw = String(token.dropFirst("vautolang:transition:".count))
        guard let tType = VideoTransitionType(rawValue: raw) else { return false }
        editor.focusedTrack = .transitionTrack
        editor.selectedClipID = clipID
        editor.updateClip(id: clipID) { $0.transitionIn.type = tType }
        editor.statusMessage = "'\(tType.title)' 전환 효과를 적용했습니다."
        return true
    }
}

extension VideoEditorModel {
    func setAudioJoin(_ effect: ClipAudioTransition, before id: UUID?, seconds: Double) {
        var clips = project.clips
        guard clips.count >= 2 else { return }
        var fallbacks = 0
        var count = 0
        for i in 1..<clips.count where id == nil || clips[i].id == id {
            if effect.apply(to: &clips, at: i, duration: seconds) { fallbacks += 1 }
            count += 1
        }
        guard count > 0 else { return }
        if clips != project.clips {
            mutateProject(rebuildComposition: true) { $0.clips = clips }
        }
        statusMessage = "음향 전환 · \(effect.rawValue) · \(count)곳" +
            (fallbacks > 0 ? " · 겹칠 수 없는 \(fallbacks)곳은 무음 페이드 적용" : "")
    }

    func auditionJoin(_ placement: TimelineClipPlacement) {
        guard placement.clipIndex > 0, project.clips.indices.contains(placement.clipIndex),
              project.clips[placement.clipIndex].id == placement.clip.id else { return }
        let left = project.clips[placement.clipIndex - 1]
        let join = ClipAudioTransition.current(left, placement.clip)
        seek(to: max(0, placement.timelineStart - max(1.5, join.duration + 0.5)))
        play()
        if isPreviewMuted { statusMessage = "미리보기가 음소거 상태입니다. 플레이어의 음량을 올려주세요." }
    }
}

struct AudioJoinMenu: View {
    let editor: VideoEditorModel
    let id: UUID?

    var body: some View {
        Menu(id == nil ? "전체 음향 전환" : "음향 전환", systemImage: "waveform") {
            ForEach(ClipAudioTransition.allCases.filter { $0 != .off }, id: \.self) { effect in
                Menu(effect.rawValue) {
                    ForEach([0.1, 0.3, 0.6, 1.0, 1.5, 2.0, 3.0], id: \.self) { duration in
                        Button(String(format: "%.1f초", duration)) {
                            editor.setAudioJoin(effect, before: id, seconds: duration)
                        }
                    }
                }
            }
            Divider()
            Button("음향 전환 해제") { editor.setAudioJoin(.off, before: id, seconds: 0) }
        }
    }
}

struct AudioJoinInspector: View {
    let editor: VideoEditorModel
    let placement: TimelineClipPlacement
    let left: VideoClipSegment
    @State private var draft: Double?

    var body: some View {
        let i = placement.clipIndex
        let right = placement.clip
        let current = ClipAudioTransition.current(left, right)
        let seconds = draft ?? (current.duration > 0 ? current.duration : 0.6)
        let capacity = ClipAudioTransition.capacity(left, right)
        GroupBox("음향 전환 · #\(i) → #\(i+1)") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("효과", selection: Binding(get: { current.type }, set: {
                    editor.setAudioJoin($0, before: right.id, seconds: seconds)
                })) {
                    ForEach(ClipAudioTransition.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden()
                if current.type != .off {
                    HStack {
                        Text("길이")
                        Slider(value: Binding(get: { seconds }, set: { draft = $0 }), in: 0.1...6, step: 0.1) { editing in
                            if !editing, let draft {
                                editor.setAudioJoin(current.type, before: right.id, seconds: draft)
                                self.draft = nil
                            }
                        }
                        Text(String(format: "%.2f초", seconds)).monospacedDigit()
                    }
                }
                if left.detachedAudioID != nil || right.detachedAudioID != nil {
                    Text("분리된 음성은 해당 오디오 트랙에서 조절하세요.")
                } else if capacity.lead + capacity.tail < 0.01 {
                    Text("겹칠 여유가 없어 크로스페이드와 J·L컷은 무음 페이드로 적용됩니다.")
                } else {
                    Text(String(format: "겹칠 수 있는 길이 · J컷 %.2f초 / L컷 %.2f초", capacity.lead, capacity.tail))
                }
                HStack {
                    Button("미리듣기", systemImage: "play.fill") { editor.auditionJoin(placement) }
                        .disabled(editor.isBuildingPreview)
                    Spacer()
                    Button(current.type == .off ? "전체 해제" : "전체 적용") {
                        editor.setAudioJoin(current.type, before: nil, seconds: seconds)
                    }
                }
                HStack {
                    Label("미리듣기 음량", systemImage: editor.isPreviewMuted ? "speaker.slash" : "speaker.wave.2")
                    Slider(value: Binding(get: { editor.previewVolume }, set: { editor.previewVolume = $0 }), in: 0...1)
                    Text(editor.previewVolume.formatted(.percent)).monospacedDigit()
                }.help("미리듣기 음량은 내보내기에 영향을 주지 않습니다.")

                if editor.isUsingMPVEngine { Text("mpv에서는 두 음성의 겹침을 미리 들을 수 없습니다.") }
            }.font(.caption).controlSize(.small).padding(.vertical, 4)
        }
    }
}
