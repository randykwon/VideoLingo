import AppKit
import SwiftUI

/// 편집 모드 타임라인에서 현재 키보드/마우스 포커스를 가진 트랙 행을 식별합니다.
enum EditorFocusedTrack: Equatable, Hashable {
    case videoOverlay(UUID)
    case transitionTrack
    case mainVideo
    case audioLane(UUID)
    case subtitleTrack(UUID)
    case bgm
}

/// 편집 모드 활성화 중 텍스트 입력 중이 아닐 때 NLE 단축키(재생·탐색·트랙/항목 선택·분할·자르기·미세 이동·음소거·삭제·확대/축소)를 처리합니다.
struct EditorKeyboardMonitorModifier: ViewModifier {
    let editor: VideoEditorModel
    let onFocusInspector: (VideoEditorWorkspaceView.InspectorTab) -> Void

    @State private var monitorToken: Any?

    func body(content: Content) -> some View {
        content
            .onAppear {
                installMonitor()
            }
            .onDisappear {
                removeMonitor()
            }
    }

    private func installMonitor() {
        guard monitorToken == nil else { return }
        monitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            let handled = MainActor.assumeIsolated {
                handleKeyEvent(keyCode: keyCode, flags: flags, chars: chars)
            }
            return handled ? nil : event
        }
    }

    private func removeMonitor() {
        if let token = monitorToken {
            NSEvent.removeMonitor(token)
            monitorToken = nil
        }
    }

    @MainActor
    private func handleKeyEvent(keyCode: UInt16, flags: NSEvent.ModifierFlags, chars: String) -> Bool {
        guard !editor.isOffScreen, let window = NSApp.keyWindow, window.attachedSheet == nil else { return false }
        // 텍스트 입력 필드나 텍스트 뷰에 포커스가 있을 때는 타이핑을 가로채지 않습니다.
        if let responder = window.firstResponder {
            if responder is NSTextView || responder is NSTextField {
                return false
            }
        }

        // 파일 목록에 포커스가 있으면 ↑↓·Page·Home/End·⏎·Esc는 목록이 쓰고, Delete로 타임라인 클립이 지워지지 않게 합니다.
        if editor.fileListHasFocus, [126, 125, 116, 121, 115, 119, 36, 76, 53, 51, 117].contains(keyCode) { return false }

        if keyCode == 53, flags.isEmpty {
            if editor.sweepMode { editor.sweepMode=false;return true }
            if editor.canvasMode != .off {editor.canvasMode = .off;return true}
            if editor.timelineOnly {editor.timelineOnly=false;return true}
        }
        // ⌘ 단축키
        if flags.contains(.command) {
            if flags == .command && chars == "z" {
                editor.undo()
                return true
            }
            if flags == [.command, .shift] && chars == "z" {
                editor.redo()
                return true
            }
            if flags == .command && chars == "b" {
                editor.splitAtPlayhead()
                return true
            }
            if flags == .command && (keyCode == 51 || keyCode == 117) {
                editor.deleteSelectedItem()
                return true
            }
            if flags == .command && (chars == "+" || chars == "=") {
                editor.zoomTimeline(byFactor: 1.35)
                return true
            }
            if flags == .command && chars == "-" {
                editor.zoomTimeline(byFactor: 1.0 / 1.35)
                return true
            }
            if flags == .command && chars == "0" {
                editor.fitTimelineToView()
                return true
            }
            return false
        }

        // Control 조합은 시스템 기본 동작 유지
        if flags.contains(.control) { return false }

        // 클립 뱅크 목록이 포커스를 가지면 ⏎·Space·숫자·화살표는 목록이 처리합니다.
        if editor.clipBankHasFocus, flags.subtracting([.shift, .numericPad, .function]).isEmpty {
            return false
        }

        // 멀티 보기: 1~8 타일 선택 · Space 재생 · ←/→ 탐색 · I/O 구간 · ⏎(E) V1에 추가 · ⇧⏎ 현재 위치에 삽입
        if editor.previewLayoutMode == .multiView, !editor.multiViewController.slots.isEmpty, flags.isEmpty || flags == .shift {
            if flags.isEmpty, chars.count == 1, let digit = Int(chars), (1...8).contains(digit) {
                editor.multiViewSelect(index: digit - 1)
                return true
            }
            switch keyCode {
            case 49:
                editor.multiViewTogglePlay()
                return true
            case 123, 124:
                let step: Double = flags == .shift ? 5 : 1
                editor.multiViewStep(by: keyCode == 123 ? -step : step)
                return true
            case 36, 76:
                editor.multiViewPlace(flags == .shift ? .insert : .append)
                return true
            default:
                break
            }
            switch chars {
            case "i":
                editor.multiViewMark(isIn: true)
                return true
            case "o":
                editor.multiViewMark(isIn: false)
                return true
            case "e":
                editor.multiViewPlace(flags == .shift ? .insert : .append)
                return true
            case "b":
                editor.addMultiViewSlotToClipBank()
                return true
            case ",", ".":
                editor.multiViewStep(by: chars == "," ? -1.0 / 30 : 1.0 / 30)
                return true
            default:
                break
            }
        }

        if flags == .option && (keyCode == 34 || keyCode == 31) {
            editor.setReviewPoint(start: keyCode == 34)
            return true
        }
        if flags.isEmpty && (editor.focusedTrack == .mainVideo || editor.markedInterval != nil) {
            switch keyCode {
            case 3:
                editor.markSource(.favorite)
                return true
            case 7:
                editor.markSource(.rejected)
                return true
            case 32:
                editor.markSource(nil)
                return true
            default: break
            }
        }

        // ⌥← / ⌥→ : 선택한 항목(자막 · 오버레이 · 오디오 · 클립) 미세 이동
        if flags.contains(.option) {
            let step = flags.contains(.shift) ? 0.5 : 0.1
            if keyCode == 123 { // Left
                editor.nudgeSelectedItem(by: -step)
                return true
            }
            if keyCode == 124 { // Right
                editor.nudgeSelectedItem(by: step)
                return true
            }
            return false
        }

        // 특수 키코드 (화살표 · 스페이스 · 백스페이스 · Home/End · Esc · Tab)
        switch keyCode {
        case 49: // Space
            editor.togglePlayback()
            return true
        case 123: // Left Arrow
            let delta: Double = flags.contains(.shift) ? 5.0 : 1.0
            editor.seek(to: max(0, editor.currentTime - delta))
            return true
        case 124: // Right Arrow
            let delta: Double = flags.contains(.shift) ? 5.0 : 1.0
            editor.seek(to: min(editor.duration, editor.currentTime + delta))
            return true
        case 126: // Up Arrow — 위 트랙 선택
            editor.selectAdjacentTrack(direction: -1)
            syncInspectorForFocusedTrack()
            return true
        case 125: // Down Arrow — 아래 트랙 선택
            editor.selectAdjacentTrack(direction: 1)
            syncInspectorForFocusedTrack()
            return true
        case 48: // Tab / Shift+Tab — 현재 트랙의 다음/이전 항목 선택
            editor.selectAdjacentItem(direction: flags.contains(.shift) ? -1 : 1)
            return true
        case 51, 117: // Delete / Forward Delete — 선택 항목 삭제
            editor.deleteSelectedItem()
            return true
        case 115: // Home
            editor.seek(to: 0)
            return true
        case 119: // End
            editor.seek(to: editor.duration)
            return true
        case 53: // Esc
            if editor.isShowingEditorShortcutsPopover {
                editor.isShowingEditorShortcutsPopover = false
                return true
            }
            editor.clearSelection()
            return true
        default:
            break
        }

        // 단일 문자 단축키 (Shift 포함 '?' 포함)
        if chars == "?" || (flags == .shift && chars == "/") {
            editor.isShowingEditorShortcutsPopover.toggle()
            return true
        }

        guard flags.isEmpty || flags == .shift else { return false }

        if flags == .shift, keyCode == 43 || keyCode == 47 {
            guard editor.focusedTrack == .mainVideo, editor.selectedClipIDs.count == 1,
                  let id = editor.selectedClipID else { return false }
            editor.precisionEdit(editor.precisionTool, id: id, forward: keyCode == 47)
            return true
        }

        switch chars {
        case "k":
            editor.togglePlayback()
            return true
        case "j":
            editor.seek(to: max(0, editor.currentTime - (flags.contains(.shift) ? 1.0 : 5.0)))
            return true
        case "l":
            editor.seek(to: min(editor.duration, editor.currentTime + (flags.contains(.shift) ? 1.0 : 5.0)))
            return true
        case ",":
            editor.stepFrame(forward: false)
            return true
        case ".":
            editor.stepFrame(forward: true)
            return true
        case "[":
            editor.selectAdjacentItem(direction: -1)
            return true
        case "]":
            editor.selectAdjacentItem(direction: 1)
            return true
        case "b", "s":
            editor.splitAtPlayhead()
            return true
        case "i", "q":
            editor.trimStartToPlayhead()
            return true
        case "o", "w":
            editor.trimEndToPlayhead()
            return true
        case "m":
            editor.toggleMuteSelectedTrack()
            return true
        case "v":
            editor.toggleVisibilitySelectedTrack()
            return true
        case "n":
            editor.snapEnabled.toggle()
            editor.statusMessage = editor.snapEnabled ? "자석 스냅 켜짐" : "자석 스냅 꺼짐"
            return true
        case "c":
            editor.addCueAtPlayhead()
            onFocusInspector(.subtitle)
            return true
        case "+", "=":
            editor.zoomTimeline(byFactor: 1.35)
            return true
        case "-":
            editor.zoomTimeline(byFactor: 1.0 / 1.35)
            return true
        case "0":
            editor.fitTimelineToView()
            return true
        default:
            return false
        }
    }

    @MainActor
    private func syncInspectorForFocusedTrack() {
        switch editor.focusedTrack {
        case .videoOverlay, .transitionTrack, .mainVideo:
            onFocusInspector(.clip)
        case .audioLane, .bgm:
            onFocusInspector(.effects)
        case .subtitleTrack:
            onFocusInspector(.subtitle)
        }
    }
}

/// 편집 모드의 마우스 · 키보드 조작 단축키를 한눈에 보여주는 치트시트 팝오버입니다.
struct EditorShortcutsCheatSheetView: View {
    private let sections: [(title: String, items: [(key: String, desc: String)])] = [
        ("재생 · 탐색", [
            ("Space / K", "재생 · 일시 정지"),
            ("← / →", "1초 이동 (⇧: 5초)"),
            ("J / L", "5초 뒤로 · 앞으로 (⇧: 1초)"),
            (", / .", "기준 프레임률로 한 프레임 이동"),
            ("Home / End", "타임라인 맨 앞 · 맨 끝")
        ]),
        ("트랙 · 항목 선택", [
            ("↑ / ↓", "위 · 아래 트랙 포커스 이동"),
            ("[ / ] 또는 Tab", "현재 트랙의 이전 · 다음 항목 선택"),
            ("트랙 우클릭", "분할 · 음소거 · 표시 · 복제 · 삭제 메뉴"),
            ("Esc", "현재 선택 해제")
        ]),
        ("편집 · 미세 조작", [
            ("B / S / ⌘B", "재생 위치에서 클립 분할"),
            ("Q / W 또는 I / O", "재생 위치까지 앞 · 뒤 리플 트림"),
            ("⇧, / ⇧.", "최근 정밀 편집 도구로 앞 · 뒤 조정"),
            ("⌥← / ⌥→", "선택 항목 0.1초 미세 이동 (⇧⌥: 0.5초)"),
            ("⌥I / ⌥O", "선별 시작 · 끝 지정 (스키밍 또는 재생 위치)"),
            ("F / X / U", "즐겨찾기 · 제외 후보 · 표시 해제"),
            ("⇧ 클릭", "V1 범위 선택 · 드래그로 이동 · 우클릭으로 병합"),
            ("C", "현재 위치에 새 자막 추가"),
            ("M / V", "선택 트랙 음소거 / 표시·숨김 토글"),
            ("⌫ (Delete)", "선택 항목 삭제 (자막·오버레이·오디오·클립)"),
            ("N", "자석 스냅 켜기 · 끄기"),
            ("+ / - / 0", "타임라인 확대 · 축소 · 전체 맞춤"),
            ("⌘Z / ⇧⌘Z", "실행 취소 · 다시 실행")
        ])
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("편집 모드 키보드 · 마우스 조작 안내", systemImage: "keyboard")
                    .font(.headline)
                Spacer()
                Text("? 로 열기/닫기")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Divider()
            ForEach(sections, id: \.title) { section in
                VStack(alignment: .leading, spacing: 5) {
                    Text(section.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(section.items, id: \.key) { item in
                        HStack {
                            Text(item.key)
                                .font(.caption.monospaced().weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            Spacer()
                            Text(item.desc)
                                .font(.caption)
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}

/// 편집 화면이 보일 때만 쓰는 단축키입니다. SwiftUI 단축키는 숨은 화면의 것도 창 전체에서 눌리므로, 숨으면 뺍니다.
private struct EditorShortcut: ViewModifier {
    let editor: VideoEditorModel
    let shortcut: KeyboardShortcut

    func body(content: Content) -> some View {
        content.keyboardShortcut(editor.isOffScreen ? nil : shortcut)
    }
}

extension View {
    func editorShortcut(_ editor: VideoEditorModel, _ key: KeyEquivalent, modifiers: EventModifiers = .command) -> some View {
        modifier(EditorShortcut(editor: editor, shortcut: KeyboardShortcut(key, modifiers: modifiers)))
    }
}
