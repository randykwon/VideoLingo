import SwiftUI
import VideoLingoCore

extension VideoEditorModel {
    func permitsEdit(_ next: VideoEditProject) -> Bool {
        for lane in lockedLanes {
            let changed: Bool
            switch lane {
            case .mainVideo: changed = project.clips != next.clips
            case .transitionTrack: changed = project.clips.map(\.transitionIn) != next.clips.map(\.transitionIn)
            case .bgm: changed = project.bgmTrack != next.bgmTrack
            case .audioLane(let id):
                changed = project.audioTracks.filter { $0.lane == id } != next.audioTracks.filter { $0.lane == id }
            case .videoOverlay(let id):
                changed = project.overlayClips.filter { $0.lane == id } != next.overlayClips.filter { $0.lane == id }
            case .subtitleTrack(let id):
                changed = project.subtitleTracks.first { $0.id == id } != next.subtitleTracks.first { $0.id == id }
            }
            if changed {
                statusMessage = "잠긴 트랙이 포함되어 있습니다. 타임라인의 자물쇠에서 잠금을 해제하세요."
                return false
            }
        }
        return true
    }

    func duplicateMain(_ id: UUID, at time: Double) {
        let ids = selectedClipIDs.contains(id) ? selectedClipIDs : [id]
        let source = project.clips.filter { ids.contains($0.id) }
        guard !source.isEmpty, source.allSatisfy({ $0.detachedAudioID == nil }) else {
            statusMessage = "복제하기 전에 분리 음성 연결을 해제하세요."
            return
        }
        let copies = source.map { item in
            var copy = item
            copy.id = UUID()
            return copy
        }
        var next = project
        next.clips.insert(contentsOf: copies, at: min(next.clips.count, max(0, insertionIndex(at: time))))
        guard permitsEdit(next) else { return }
        commitProject(next, rebuildComposition: true)
        if project.clips.contains(where: { $0.id == copies[0].id }) { selectClipRows(Set(copies.map(\.id))) }
    }
}

struct LaneLocks: View {
    let editor: VideoEditorModel
    private func item(_ name: String, _ lane: EditorFocusedTrack) -> some View {
        Toggle(
            name,
            isOn: Binding(
                get: { editor.lockedLanes.contains(lane) },
                set: { locked in
                    if locked { editor.lockedLanes.insert(lane) } else { editor.lockedLanes.remove(lane) }
                }))
    }
    var body: some View {
        Menu {
            item("V1 · 메인 영상", .mainVideo)
            item("FX · 전환", .transitionTrack)
            ForEach(Array(editor.videoLanes.enumerated()), id: \.element.id) { i, l in
                item("V\(i+2)", .videoOverlay(l.id))
            }
            ForEach(Array(editor.audioLanes.enumerated()), id: \.element.id) { i, l in item("A\(i+2)", .audioLane(l.id))
            }
            ForEach(editor.project.subtitleTracks) { t in item(t.name, .subtitleTrack(t.id)) }
            item("BGM", .bgm)
            Divider()
            Button("모두 해제") { editor.lockedLanes.removeAll() }
        } label: {
            Label("트랙 잠금", systemImage: editor.lockedLanes.isEmpty ? "lock.open" : "lock.fill")
                .foregroundStyle(editor.lockedLanes.isEmpty ? Color.primary : Color.orange)
        }.labelStyle(.iconOnly).fixedSize().help("트랙 잠금 · 체크된 트랙의 편집 방지")
    }
}

// Installed inside the horizontal scroll document. Never intercept other windows or regular two-finger scrolling.
struct TimelinePointer: NSViewRepresentable {
    let editor: VideoEditorModel
    let pps: Double
    let maximum: Double
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        view.editor = editor
        view.scale = pps
        view.maximum = maximum
    }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.stop() }
    final class Surface: NSView {
        weak var editor: VideoEditorModel?
        var scale = 1.0, maximum = 140.0
        private var monitor: Any?
        private var revision = 0
        private var startedHere = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [
                .scrollWheel, .magnify, .smartMagnify, .otherMouseDragged, .leftMouseDown, .leftMouseDragged,
            ]) { [weak self] e in
                let handled = MainActor.assumeIsolated { self?.handle(e) == true }
                return handled ? nil : e
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            revision += 1
        }
        private func handle(_ e: NSEvent) -> Bool {
            guard let editor, let window, e.window === window, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
                let scroll = enclosingScrollView, scroll.hasHorizontalScroller || scroll.documentView != nil
            else { return false }
            let clip = scroll.contentView
            let point = clip.convert(e.locationInWindow, from: nil)
            let inside = clip.bounds.contains(point) && visibleRect.contains(convert(e.locationInWindow,from:nil))
            if e.type == .leftMouseDown {startedHere = inside; return false}
            guard inside else {
                return false
            }
            let x = point.x - clip.bounds.minX
            func move(_ x: CGFloat) {
                var rect = clip.bounds
                rect.origin.x = x
                clip.scroll(to: clip.constrainBoundsRect(rect).origin)
                scroll.reflectScrolledClipView(clip)
            }
            if e.type == .leftMouseDragged {
                guard startedHere else{return false}
                if x < 22 {
                    move(clip.bounds.minX - 10)
                } else if x > clip.bounds.width - 22 {
                    move(clip.bounds.minX + 10)
                }
                return false
            }
            if e.type == .otherMouseDragged && e.buttonNumber == 2 {
                move(clip.bounds.minX - e.deltaX)
                return true
            }
            let next: Double
            if e.type == .magnify {
                next = scale * max(0.5, 1 + e.magnification)
            } else if e.type == .smartMagnify {
                next = scale > editor.minPixelsPerSecond * 1.2 ? editor.minPixelsPerSecond : scale * 4
            } else if e.type == .scrollWheel && e.modifierFlags.contains(.option) {
                let delta = e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 0.012 : 0.15)
                next = scale * exp(min(0.6, max(-0.6, delta)))
            } else if e.type == .scrollWheel && e.modifierFlags.contains(.shift) && e.scrollingDeltaX == 0 {
                move(clip.bounds.minX - e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1 : 36))
                return true
            } else {
                return false
            }
            let target = min(maximum, max(editor.minPixelsPerSecond, next))
            let origin = point.x / scale * target - x
            editor.pixelsPerSecond = target
            revision += 1
            let token = revision
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == token, self.window != nil else { return }
                scroll.layoutSubtreeIfNeeded()
                move(origin)
            }
            return true
        }
    }
}

struct RangeSweep: View {
    let editor: VideoEditorModel
    let pps: Double
    @GestureState private var selection: ClosedRange<Double>?
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Color.accentColor.opacity(0.08)
                if let r = selection {
                    Rectangle().fill(.tint.opacity(0.25)).frame(width: r.upperBound - r.lowerBound)
                        .overlay(Rectangle().stroke(Color.accentColor)).offset(x: r.lowerBound)
                }
            }.contentShape(Rectangle()).gesture(
                DragGesture(minimumDistance: 0)
                    .updating($selection) { v, s, _ in
                        s = min(v.startLocation.x, v.location.x)...max(v.startLocation.x, v.location.x)
                    }
                    .onEnded { v in
                        let range =
                            min(v.startLocation.x, v.location.x) / pps...max(v.startLocation.x, v.location.x) / pps
                        let hits = EditTimelineEngine.visiblePlacements(editor.clipPlacements, in: range)
                        var ids = Set(hits.map(\.clip.id))
                        if NSEvent.modifierFlags.contains(.shift) { ids.formUnion(editor.selectedClipIDs) }
                        editor.selectClipRows(ids)
                        editor.sweepMode = false
                    })
        }
    }
}

enum DeskLabel: String, CaseIterable {
    case blue = "파랑"
    case orange = "주황"
    case pink = "분홍"
    case purple = "보라"
    case green = "초록"
    case teal = "청록"
    var color: Color {
        switch self {
        case .blue: .blue
        case .orange: .orange
        case .pink: .pink
        case .purple: .purple
        case .green: .green
        case .teal: .teal
        }
    }
}
struct TrimGrip: View {
    let editor: VideoEditorModel
    let clip: VideoClipSegment
    let pps: CGFloat
    let leading: Bool
    @GestureState private var dx = 0.0
    func proposed(_ x: Double) -> Double {
        let dt = x / max(0.001, pps) * clip.playbackRate
        return leading
            ? min(clip.sourceEnd - 0.2, max(0, clip.sourceStart + dt))
            : min(clip.sourceDuration, max(clip.sourceStart + 0.2, clip.sourceEnd + dt))
    }
    var body: some View {
        Color.white.opacity(0.55).frame(width: 8).contentShape(Rectangle())
            .onHover { over in if over { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() } }
            .overlay {
                if dx != 0 {
                    Rectangle().fill(.yellow).frame(width: 2).overlay {
                        Text(VideoEditorModel.formatTimestamp(proposed(dx))).font(.caption2.monospacedDigit())
                            .fixedSize().padding(3).background(.black.opacity(0.8), in: Capsule()).foregroundStyle(
                                .white)
                    }.offset(x: dx).allowsHitTesting(false)
                }
            }
            .highPriorityGesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .updating($dx) { v, s, _ in s = v.translation.width }
                    .onEnded { v in
                        let t = proposed(v.translation.width)
                        editor.trimClip(
                            id: clip.id, newSourceStart: leading ? t : clip.sourceStart,
                            newSourceEnd: leading ? clip.sourceEnd : t)
                    })
    }
}
