import AppKit
import Observation
import SwiftUI

enum ShortcutAction: String, CaseIterable, Codable, Identifiable {
    case openVideo, playPause, seekBackward, seekForward, volumeUp, volumeDown
    case toggleSimpleMode, toggleMiniViewer, toggleBottomPanel, toggleTranslucency, hideApp, hideAndMute
    case startOrResume, refreshResults, exportSRT, revealOutput, cancelJob

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openVideo: "영상 열기"
        case .playPause: "재생/일시 정지"
        case .seekBackward: "10초 뒤로"
        case .seekForward: "10초 앞으로"
        case .volumeUp: "음량 크게"
        case .volumeDown: "음량 작게"
        case .toggleSimpleMode: "심플 모드 전환"
        case .toggleMiniViewer: "작게 보기 전환"
        case .toggleBottomPanel: "아래 결과 패널 전환"
        case .toggleTranslucency: "앱 반투명 모드 전환"
        case .hideApp: "앱 숨기기"
        case .hideAndMute: "앱 숨기고 음소거"
        case .startOrResume: "STT·번역 시작/재개"
        case .refreshResults: "결과 새로 고침"
        case .exportSRT: "SRT 내보내기"
        case .revealOutput: "결과 폴더 열기"
        case .cancelJob: "현재 작업 취소"
        }
    }

    var category: String {
        switch self {
        case .openVideo, .toggleSimpleMode, .toggleMiniViewer, .toggleBottomPanel, .toggleTranslucency, .hideApp, .hideAndMute: "앱·화면"
        case .playPause, .seekBackward, .seekForward, .volumeUp, .volumeDown: "재생"
        default: "STT·번역"
        }
    }
}

struct ShortcutDefinition: Codable, Hashable {
    let key: String
    let modifiersRawValue: Int

    init(_ key: String, _ modifiers: EventModifiers = []) {
        self.key = key
        modifiersRawValue = modifiers.rawValue
    }

    var modifiers: EventModifiers { EventModifiers(rawValue: modifiersRawValue) }

    var keyEquivalent: KeyEquivalent {
        switch key {
        case "left": .leftArrow
        case "right": .rightArrow
        case "up": .upArrow
        case "down": .downArrow
        case "space": .space
        case "return": .return
        case "tab": .tab
        default: KeyEquivalent(key.first ?? "?")
        }
    }

    var displayText: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        let keyText = switch key {
        case "left": "←"
        case "right": "→"
        case "up": "↑"
        case "down": "↓"
        case "space": "Space"
        case "return": "↩"
        case "tab": "⇥"
        default: key.uppercased()
        }
        text += keyText
        return text
    }

    static func from(event: NSEvent) -> ShortcutDefinition? {
        let key: String
        switch event.keyCode {
        case 123: key = "left"
        case 124: key = "right"
        case 125: key = "down"
        case 126: key = "up"
        case 49: key = "space"
        case 36: key = "return"
        case 48: key = "tab"
        default:
            guard let value = event.charactersIgnoringModifiers?.lowercased(),
                  value.count == 1,
                  value.unicodeScalars.first.map({ !CharacterSet.controlCharacters.contains($0) }) == true else { return nil }
            key = value
        }
        var modifiers: EventModifiers = []
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        return ShortcutDefinition(key, modifiers)
    }
}

@MainActor
@Observable
final class ShortcutSettings {
    private static let storageKey = "VideoLingo.keyboardShortcuts.v1"
    private(set) var values: [ShortcutAction: ShortcutDefinition]
    var message = ""

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([ShortcutAction: ShortcutDefinition].self, from: data) {
            values = Self.defaults.merging(decoded) { _, saved in saved }
        } else {
            values = Self.defaults
        }
    }

    subscript(action: ShortcutAction) -> ShortcutDefinition {
        values[action] ?? Self.defaults[action]!
    }

    func assign(_ shortcut: ShortcutDefinition, to action: ShortcutAction) {
        if let conflict = values.first(where: { $0.key != action && $0.value == shortcut })?.key {
            let format = NSLocalizedString("%@은(는) ‘%@’에서 사용 중입니다.", comment: "")
            message = String(format: format, shortcut.displayText, NSLocalizedString(conflict.title, comment: ""))
            return
        }
        values[action] = shortcut
        let format = NSLocalizedString("‘%@’ 단축키를 %@으로 저장했습니다.", comment: "")
        message = String(format: format, NSLocalizedString(action.title, comment: ""), shortcut.displayText)
        save()
    }

    func reset() {
        values = Self.defaults
        message = NSLocalizedString("모든 단축키를 기본값으로 복원했습니다.", comment: "")
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(values) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    private static let defaults: [ShortcutAction: ShortcutDefinition] = [
        .openVideo: ShortcutDefinition("o", .command),
        .playPause: ShortcutDefinition("space"),
        .seekBackward: ShortcutDefinition("left"),
        .seekForward: ShortcutDefinition("right"),
        .volumeUp: ShortcutDefinition("up"),
        .volumeDown: ShortcutDefinition("down"),
        .toggleSimpleMode: ShortcutDefinition("s", [.command, .shift]),
        .toggleMiniViewer: ShortcutDefinition("m", [.command, .shift]),
        .toggleBottomPanel: ShortcutDefinition("b", [.command, .shift]),
        .toggleTranslucency: ShortcutDefinition("t", [.command, .shift]),
        .hideApp: ShortcutDefinition("q", .shift),
        .hideAndMute: ShortcutDefinition("h", [.command, .shift]),
        .startOrResume: ShortcutDefinition("return", .command),
        .refreshResults: ShortcutDefinition("r", [.command, .shift]),
        .exportSRT: ShortcutDefinition("e", .command),
        .revealOutput: ShortcutDefinition("o", [.command, .shift]),
        .cancelJob: ShortcutDefinition(".", .command)
    ]
}

struct ShortcutRecorder: NSViewRepresentable {
    let shortcut: ShortcutDefinition
    let onChange: (ShortcutDefinition) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    func makeNSView(context: Context) -> RecorderControl {
        let control = RecorderControl()
        control.onShortcut = context.coordinator.onChange
        control.shortcut = shortcut
        return control
    }

    func updateNSView(_ control: RecorderControl, context: Context) {
        context.coordinator.onChange = onChange
        control.onShortcut = context.coordinator.onChange
        control.shortcut = shortcut
    }

    @MainActor
    final class Coordinator {
        var onChange: (ShortcutDefinition) -> Void
        init(onChange: @escaping (ShortcutDefinition) -> Void) { self.onChange = onChange }
    }
}

final class RecorderControl: NSView {
    var shortcut = ShortcutDefinition("?") { didSet { needsDisplay = true } }
    var onShortcut: ((ShortcutDefinition) -> Void)?
    private var recording = false
    private var keyMonitor: Any?

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 118, height: 28) }

    override func mouseDown(with event: NSEvent) {
        recording = true
        window?.makeFirstResponder(self)
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.recording else { return event }
                self.accept(event)
                return nil
            }
        }
        needsDisplay = true
    }

    override func resignFirstResponder() -> Bool {
        recording = false
        removeKeyMonitor()
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        accept(event)
    }

    private func accept(_ event: NSEvent) {
        guard recording, let value = ShortcutDefinition.from(event: event) else { NSSound.beep(); return }
        recording = false
        removeKeyMonitor()
        onShortcut?(value)
        window?.makeFirstResponder(nil)
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        (recording ? NSColor.controlAccentColor.withAlphaComponent(0.16) : NSColor.controlBackgroundColor).setFill()
        path.fill()
        (recording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.stroke()
        let value = recording ? NSLocalizedString("새 단축키 입력…", comment: "") : shortcut.displayText
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        let size = value.size(withAttributes: attributes)
        value.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attributes)
    }
}

struct WindowModeAccessor: NSViewRepresentable {
    let model: AppModel
    let mini: Bool
    let opacity: Double
    var translucent: Bool = false

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { [weak view] in
            guard let window = view?.window else { return }
            context.coordinator.observeFullScreen(of: window, model: model)
            context.coordinator.apply(mini: mini, to: window)
            context.coordinator.apply(opacity: opacity, to: window)
            context.coordinator.apply(translucent: translucent, to: window)
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    @MainActor
    final class Coordinator {
        private var normalFrame: NSRect?
        private var savedMiniSize: NSSize?
        private var normalToolbarVisible = true
        private var normalTitlebarTransparent = false
        private var normalTitleVisibility: NSWindow.TitleVisibility = .visible
        private var normalHadFullSizeContentView = false
        private var normalMovableByBackground = false
        private var appliedMini: Bool?
        private var appliedOpacity: Double?
        private var appliedTranslucent: Bool?
        private weak var observedWindow: NSWindow?
        private var fullScreenObservers: [NSObjectProtocol] = []
        private var toolbarWasVisible = true
        private var wantsTheater = false

        /// 영화관 화면 전환은 사이드바와 목록을 통째로 없애거나 만듭니다. 전체 화면 전환이 창 크기를 바꾸는 도중에 하면
        /// 없어지는 List(NSOutlineView)가 viewDidEndLiveResize에서 새 행을 만들려다 죽으므로, 크기 조절이 끝난 뒤에 바꿉니다.
        private func setTheater(_ on: Bool, window: NSWindow?, model: AppModel) {
            wantsTheater = on
            Task { [weak self, weak window, weak model] in
                while let window, window.inLiveResize || window.contentView?.inLiveResize == true {
                    try? await Task.sleep(for: .milliseconds(30))
                }
                // 기다리는 사이 다시 나가거나 들어왔으면 마지막 상태를 따릅니다.
                guard let self, let model, window != nil, model.isTheaterMode != self.wantsTheater else { return }
                model.isTheaterMode = self.wantsTheater
            }
        }

        func stopObserving() {
            fullScreenObservers.forEach(NotificationCenter.default.removeObserver)
            fullScreenObservers.removeAll()
            observedWindow = nil
        }

        func observeFullScreen(of window: NSWindow, model: AppModel) {
            guard observedWindow !== window else { return }
            fullScreenObservers.forEach(NotificationCenter.default.removeObserver)
            fullScreenObservers.removeAll()
            observedWindow = window

            let center = NotificationCenter.default
            fullScreenObservers.append(center.addObserver(
                forName: NSWindow.willEnterFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.toolbarWasVisible = window?.toolbar?.isVisible ?? true
                    window?.toolbar?.isVisible = false
                }
            })
            fullScreenObservers.append(center.addObserver(
                forName: NSWindow.didEnterFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window, weak model] _ in
                MainActor.assumeIsolated {
                    guard let self, let model else { return }
                    self.setTheater(true, window: window, model: model)
                }
            })
            fullScreenObservers.append(center.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window, weak model] _ in
                MainActor.assumeIsolated {
                    guard let self, let model else { return }
                    self.setTheater(false, window: window, model: model)
                    window?.toolbar?.isVisible = self.toolbarWasVisible
                }
            })

            fullScreenObservers.append(center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak model] _ in
                MainActor.assumeIsolated { model?.closePlayerWindow() }
            })

            if window.styleMask.contains(.fullScreen) {
                window.toolbar?.isVisible = false
                setTheater(true, window: window, model: model)
            }
        }

        func apply(translucent: Bool, to window: NSWindow) {
            guard appliedTranslucent != translucent else { return }
            appliedTranslucent = translucent
            window.isOpaque = !translucent
            window.backgroundColor = translucent ? .clear : .windowBackgroundColor
        }

        func apply(mini: Bool, to window: NSWindow) {
            guard appliedMini != mini else { return }
            let wasMini = (appliedMini == true)
            appliedMini = mini
            if mini {
                if window.styleMask.contains(.fullScreen) {
                    window.toggleFullScreen(nil)
                }
                normalFrame = window.frame
                normalToolbarVisible = window.toolbar?.isVisible ?? true
                normalTitlebarTransparent = window.titlebarAppearsTransparent
                normalTitleVisibility = window.titleVisibility
                normalHadFullSizeContentView = window.styleMask.contains(.fullSizeContentView)
                normalMovableByBackground = window.isMovableByWindowBackground

                window.level = .floating
                window.collectionBehavior.insert(.fullScreenAuxiliary)
                window.toolbar?.isVisible = false
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.styleMask.insert(.fullSizeContentView)
                window.standardWindowButton(.closeButton)?.isHidden = true
                window.standardWindowButton(.miniaturizeButton)?.isHidden = true
                window.standardWindowButton(.zoomButton)?.isHidden = true
                window.isMovableByWindowBackground = true
                window.minSize = NSSize(width: 240, height: 135)

                let targetSize = savedMiniSize ?? NSSize(width: 360, height: 203)
                var frame = window.frame
                frame.origin.y = frame.maxY - targetSize.height
                frame.size = targetSize
                if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                    frame.origin.x = min(max(frame.origin.x, visible.minX + 12), visible.maxX - frame.width - 12)
                    frame.origin.y = min(max(frame.origin.y, visible.minY + 12), visible.maxY - frame.height - 12)
                }
                // animate: true는 NSMoveHelper의 중첩 런루프 + liveResize 상태를 열어
                // SwiftUI NavigationSplitView/List(NSOutlineView) 해제 도중 viewDidEndLiveResize -> makeRowViewForRow:
                // 재진입 크래시(EXC_BREAKPOINT)를 유발하므로 반드시 animate: false로 즉시 적용합니다.
                window.setFrame(frame, display: true, animate: false)
            } else if wasMini {
                savedMiniSize = window.frame.size
                window.level = .normal
                window.collectionBehavior.remove(.fullScreenAuxiliary)
                window.titleVisibility = normalTitleVisibility
                window.titlebarAppearsTransparent = normalTitlebarTransparent
                if !normalHadFullSizeContentView {
                    window.styleMask.remove(.fullSizeContentView)
                }
                window.standardWindowButton(.closeButton)?.isHidden = false
                window.standardWindowButton(.miniaturizeButton)?.isHidden = false
                window.standardWindowButton(.zoomButton)?.isHidden = false
                window.toolbar?.isVisible = normalToolbarVisible
                window.isMovableByWindowBackground = normalMovableByBackground
                window.minSize = NSSize(width: 820, height: 560)
                if let normalFrame { window.setFrame(normalFrame, display: true, animate: false) }
            }
        }

        func apply(opacity: Double, to window: NSWindow) {
            guard appliedOpacity != opacity else { return }
            appliedOpacity = opacity
            window.animator().alphaValue = CGFloat(opacity)
        }
    }
}
