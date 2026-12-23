import SwiftUI
import VideoLingoCore

// MARK: - 편집 퍼스펙티브(심플 · 중간 · 전문가) 공용 뷰

/// 현재 퍼스펙티브가 `minimum`보다 낮으면 내용을 숨깁니다.
private struct EditorPerspectiveGate: ViewModifier {
    let minimum: EditorPerspective
    @SettingStorage(EditorPerspective.storageKey) private var raw = EditorPerspective.defaultValue.rawValue

    func body(content: Content) -> some View {
        if EditorPerspective(storedValue: raw).shows(minimum) {
            content
        }
    }
}

extension View {
    /// 편집 퍼스펙티브가 `minimum` 이상일 때만 보이게 합니다.
    func editorPerspective(atLeast minimum: EditorPerspective) -> some View {
        modifier(EditorPerspectiveGate(minimum: minimum))
    }
}

/// 편집 툴바 맨 앞의 퍼스펙티브 전환 버튼.
struct EditorPerspectivePicker: View {
    @SettingStorage(EditorPerspective.storageKey) private var raw = EditorPerspective.defaultValue.rawValue

    var body: some View {
        Picker("편집 퍼스펙티브", selection: Binding(
            get: { EditorPerspective(storedValue: raw) },
            set: { raw = $0.rawValue }
        )) {
            ForEach(EditorPerspective.allCases) { perspective in
                Text(perspective.title).tag(perspective)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .help("편집 퍼스펙티브: 심플(⌃⌘1) · 중간(⌃⌘2) · 전문가(⌃⌘3) — 역할에 맞게 메뉴와 도구를 바꿉니다")
    }
}

/// 심플·중간에서 숨겨진 도구가 있다는 것을 조용히 알려 주고, 한 단계 올릴 수 있게 합니다.
struct EditorPerspectiveMoreToolsHint: View {
    @SettingStorage(EditorPerspective.storageKey) private var raw = EditorPerspective.defaultValue.rawValue

    var body: some View {
        let current = EditorPerspective(storedValue: raw)
        if current != .pro, let next = EditorPerspective.allCases.first(where: { $0 > current }) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { raw = next.rawValue }
            } label: {
                Label("\(next.title) 퍼스펙티브에서 더 많은 도구 보기", systemImage: next.symbol)
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help(next.summary)
        }
    }
}

/// 메뉴 막대 "보기 > 편집 퍼스펙티브".
struct EditorPerspectiveMenu: View {
    @SettingStorage(EditorPerspective.storageKey) private var raw = EditorPerspective.defaultValue.rawValue

    var body: some View {
        let current = EditorPerspective(storedValue: raw)
        Menu("편집 퍼스펙티브 (\(current.title))") {
            ForEach(EditorPerspective.allCases) { perspective in
                Button {
                    raw = perspective.rawValue
                } label: {
                    if perspective == current {
                        Label(perspective.title, systemImage: "checkmark")
                    } else {
                        Text(perspective.title)
                    }
                }
                .keyboardShortcut(KeyEquivalent(perspective.shortcutDigit), modifiers: [.command, .control])
            }
        }
    }
}

extension EditWorkspace {
    /// 작업 데스크가 메뉴에 나타나기 시작하는 퍼스펙티브.
    var minimumPerspective: EditorPerspective {
        switch self {
        case .basic, .captions, .chat, .export: .simple
        case .color, .effects, .audio, .ai: .standard
        case .precise, .multicam, .graphics: .pro
        }
    }
}
