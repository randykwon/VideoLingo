import AppKit
import SwiftUI

/// 재생 중 타임라인을 스크롤해 빨간 재생 위치 선을 화면 가운데쯤에 둡니다(확대 배율과 상관없이).
/// 재생 위치만 읽는 작은 뷰라 타임라인 전체를 다시 그리지 않고, 스크롤 뷰를 직접 움직입니다.
struct TimelinePlayheadFollower: View {
    static let storageKey = "timeline.followPlayhead"
    let editor: VideoEditorModel
    let pps: CGFloat
    @SettingStorage(Self.storageKey) private var enabled = true

    var body: some View {
        TimelineScrollDriver(editor: editor, pps: pps, follow: enabled)
    }
}

private struct TimelineScrollDriver: NSViewRepresentable {
    let editor: VideoEditorModel
    let pps: CGFloat
    let follow: Bool

    func makeNSView(context: Context) -> Marker { Marker(frame: .zero) }

    func updateNSView(_ view: Marker, context: Context) {
        view.editor = editor
        view.pps = pps
        view.follow = follow
        view.scheduleRefresh()
    }

    /// A narrow AppKit view moves only its red layer. Never allocate a timeline-sized bitmap.
    final class Marker: NSView {
        weak var editor: VideoEditorModel?
        var pps: CGFloat = 1
        var follow = true
        private let line = CALayer()
        private var pending = false
        private var observing = false

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            clipsToBounds = false
            layer?.masksToBounds = false
            line.backgroundColor = NSColor.systemRed.cgColor
            line.anchorPoint = .zero
            layer?.addSublayer(line)
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { scheduleRefresh() }
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.bounds = CGRect(x: 0, y: 0, width: 2, height: bounds.height)
            CATransaction.commit()
        }

        func scheduleRefresh() {
            guard !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                self.refresh()
            }
        }

        private func refresh() {
            guard window != nil, let editor else { return }
            if !observing {
                observing = true
                withObservationTracking {
                    _ = editor.currentTime
                    _ = editor.isPlaying
                } onChange: { [weak self] in
                    MainActor.assumeIsolated {
                        self?.observing = false
                        self?.scheduleRefresh()
                    }
                }
            }
            let x = CGFloat(editor.currentTime) * pps
            guard x.isFinite else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.position = CGPoint(x: x, y: 0)
            CATransaction.commit()
            guard follow, editor.isPlaying, let scroll = enclosingScrollView,
                  let document = scroll.documentView else { return }
            let clip = scroll.contentView
            let width = clip.bounds.width
            guard width > 0 else { return }
            let target = min(max(0, document.frame.width - width), max(0, x - width * 0.42))
            guard abs(target - clip.bounds.origin.x) >= 1 else { return }
            clip.setBoundsOrigin(NSPoint(x: target, y: clip.bounds.origin.y))
            scroll.reflectScrolledClipView(clip)
        }
    }
}
