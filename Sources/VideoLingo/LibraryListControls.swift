import AppKit
import SwiftUI
import VideoLingoCore

extension LibrarySort.Key {
    var title: LocalizedStringKey {
        switch self {
        case .downloaded: "최근 다운로드"
        case .name: "이름"
        case .size: "크기"
        case .duration: "길이"
        case .modified: "수정일"
        }
    }

    func directionTitle(ascending: Bool) -> LocalizedStringKey {
        switch self {
        case .downloaded, .modified: ascending ? "오래된 것부터" : "최신부터"
        case .name: ascending ? "이름 오름차순" : "이름 내림차순"
        case .duration: ascending ? "짧은 것부터" : "긴 것부터"
        case .size: ascending ? "작은 것부터" : "큰 것부터"
        }
    }
}

/// 목록 바로 위의 정렬·보기 줄. 번역·감상 모드가 같은 저장값을 씁니다.
struct LibraryListHeader: View {
    @Binding var sort: LibrarySort
    @Binding var isCompact: Bool
    let canReveal: Bool
    /// 편집 화면에서는 재생 중인 영상 대신 선택한 클립의 영상을 찾습니다.
    var revealsClip = false
    var shortcutEnabled = true
    let onReveal: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Menu {
                Picker("정렬 기준", selection: Binding(get: { sort.key }, set: { if $0 != sort.key { sort = LibrarySort($0) } })) {
                    ForEach(LibrarySort.Key.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                Picker("정렬 방향", selection: $sort.ascending) {
                    Text(sort.key.directionTitle(ascending: sort.key.startsAscending)).tag(sort.key.startsAscending)
                    Text(sort.key.directionTitle(ascending: !sort.key.startsAscending)).tag(!sort.key.startsAscending)
                }
                .pickerStyle(.inline)
            } label: {
                Text(sort.key.title)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("정렬 기준 선택")
            Button {
                sort.ascending.toggle()
            } label: {
                Label(sort.key.directionTitle(ascending: sort.ascending), systemImage: sort.ascending ? "arrow.up" : "arrow.down")
            }
            .labelStyle(.iconOnly)
            .help(sort.key.directionTitle(ascending: sort.ascending))
            Spacer(minLength: 4)
            Button(revealsClip ? "선택한 클립의 영상으로 이동" : "재생 중인 영상으로 이동", systemImage: "scope", action: onReveal)
                .labelStyle(.iconOnly)
                .keyboardShortcut(shortcutEnabled ? KeyboardShortcut("l", modifiers: .command) : nil)
                .disabled(!canReveal)
                .help(revealsClip ? "선택한 클립의 원본 영상을 목록에서 보기 (⌘L)" : "재생 중인 영상을 목록에서 보기 (⌘L)")
            Toggle(isOn: $isCompact) {
                Label("촘촘한 목록", systemImage: "list.dash")
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help("한 줄에 한 파일씩 촘촘하게 보기")
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .controlSize(.small)
    }
}

/// 메뉴의 ↑/↓(음량) 단축키는 목록보다 먼저 키를 받습니다. 목록이나 검색란에 포커스가 있을 때만 그 키를 목록 이동에 씁니다.
struct LibraryListKeys: NSViewRepresentable {
    enum Key { case up, down, pageUp, pageDown, home, end, open, leave }
    let handle: (Key) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.handle = handle
        context.coordinator.start(for: view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { context.coordinator.handle = handle }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.stop() }

    @MainActor
    final class Coordinator {
        var handle: (Key) -> Bool = { _ in false }
        private var monitor: Any?

        func start(for view: NSView) {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak view] event in
                let taken = MainActor.assumeIsolated {
                    guard let self, let window = view?.window, event.window === window, window.attachedSheet == nil,
                          event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
                          let key = Self.key(event.keyCode) else { return false }
                    // 한글 조합 중인 글자는 입력기가 먼저 처리합니다.
                    if let text = window.firstResponder as? NSTextView, text.hasMarkedText() { return false }
                    return self.handle(key)
                }
                return taken ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private static func key(_ code: UInt16) -> Key? {
            switch code {
            case 126: .up
            case 125: .down
            case 116: .pageUp
            case 121: .pageDown
            case 115: .home
            case 119: .end
            case 36, 76: .open
            case 53: .leave
            default: nil
            }
        }
    }
}
