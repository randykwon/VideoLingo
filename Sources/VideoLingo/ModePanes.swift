import AppKit
import SwiftUI

/// 번역·감상·편집 화면을 오갈 때마다 새로 만들지 않도록, 한 번 만든 화면을 숨겨 두었다가 다시 보여 줍니다.
///
/// 편집 화면을 다시 만드는 데만 0.5초 넘게 걸려 전환할 때마다 앱이 얼고, 영상 화면(mpv)은 파일을 처음부터 다시 열었습니다.
/// 숨은 화면은 배치·단축키·마우스·파일 놓기를 받지 않습니다.
struct ModePanes<ID: Hashable, Content: View>: NSViewRepresentable {
    /// 지금 보일 화면. nil이면 모두 숨깁니다.
    let selection: ID?
    /// 숨긴 채로 남겨 둘 화면. 여기 없는 화면은 숨길 때 버립니다.
    let kept: Set<ID>
    @ViewBuilder let content: (ID) -> Content

    func makeNSView(context: Context) -> ModePanesView<ID> { ModePanesView() }

    func updateNSView(_ view: ModePanesView<ID>, context: Context) {
        view.show(selection, keeping: kept, root: selection.map {
            let e = context.environment
            if ProcessInfo.processInfo.environment["PANE_ENV"] == "all" { return AnyView(content($0).environment(\.self, e)) }
            return AnyView(content($0).environment(e[AppModel.self]).environment(e[ThemeManager.self]).environment(\.openWindow, e.openWindow).environment(\.locale, e.locale))
        })
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ModePanesView<ID>, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 400, height: 300))
    }

    static func dismantleNSView(_ view: ModePanesView<ID>, coordinator: ()) { view.removeAll() }
}

final class ModePanesView<ID: Hashable>: NSView {
    private var panes: [ID: ModePaneView] = [:]
    private var shown: ID?

    override var isFlipped: Bool { true }

    func show(_ id: ID?, keeping kept: Set<ID>, root: AnyView?) {
        for (key, pane) in panes where key != id && (pane.isHidden == false || !kept.contains(key)) {
            pane.resignFocus()
            pane.isHidden = true
            if ProcessInfo.processInfo.environment["PANE_DETACH"] == "1" { pane.removeFromSuperview() }
            if !kept.contains(key) {
                pane.removeFromSuperview()
                panes[key] = nil
            }
        }
        isHidden = id == nil
        shown = id
        guard let id, let root else { return }
        if let pane = panes[id] {
            pane.host.rootView = root
            pane.frame = bounds
            pane.isHidden = false
            if pane.superview == nil { addSubview(pane) }
        } else {
            let pane = ModePaneView(root: root)
            pane.frame = bounds
            panes[id] = pane
            addSubview(pane)
        }
    }

    func removeAll() {
        for pane in panes.values { pane.removeFromSuperview() }
        panes = [:]
        shown = nil
    }

    /// 보이는 화면만 크기를 맞춥니다. 숨은 화면은 다시 보일 때 한 번에 맞춥니다.
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        if let shown { panes[shown]?.frame = bounds }
    }
}

final class ModePaneView: NSView {
    let host: NSHostingView<AnyView>

    init(root: AnyView) {
        host = NSHostingView(rootView: root)
        super.init(frame: .zero)
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        isHidden ? false : super.performKeyEquivalent(with: event)
    }

    /// 숨기는 화면의 입력칸이 계속 글자를 받지 않게 합니다.
    func resignFocus() {
        guard let window, let focused = window.firstResponder as? NSView, focused.isDescendant(of: self) else { return }
        window.makeFirstResponder(nil)
    }
}
