import AppKit
import SwiftUI

/// 재생 중 타임라인을 스크롤해 빨간 재생 위치 선을 화면 가운데쯤에 둡니다(확대 배율과 상관없이).
/// 재생 위치만 읽는 작은 뷰라 타임라인 전체를 다시 그리지 않고, 스크롤 뷰를 직접 움직입니다.
struct TimelinePlayheadFollower: View {
    static let storageKey = "timeline.followPlayhead"
    let editor: VideoEditorModel
    let pps: CGFloat
    @AppStorage(Self.storageKey) private var enabled = true

    var body: some View {
        TimelineScrollDriver(x: CGFloat(editor.currentTime) * pps, active: enabled && editor.isPlaying)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
    }
}

private struct TimelineScrollDriver: NSViewRepresentable {
    let x: CGFloat
    let active: Bool
    /// 화면 왼쪽에서 재생 위치 선까지의 비율(가운데보다 조금 왼쪽이라 앞으로 올 내용이 더 보입니다).
    static let anchor: CGFloat = 0.42

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        guard active, x.isFinite, let scrollView = view.enclosingScrollView,
              let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let width = clip.bounds.width
        guard width > 0 else { return }
        let maxX = max(0, document.frame.width - width)
        let target = min(maxX, max(0, x - width * Self.anchor))
        // 1pt 미만 흔들림은 무시합니다.
        guard abs(target - clip.bounds.origin.x) >= 1 else { return }
        clip.setBoundsOrigin(NSPoint(x: target, y: clip.bounds.origin.y))
        scrollView.reflectScrolledClipView(clip)
    }
}
