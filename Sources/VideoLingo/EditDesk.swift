import SwiftUI
import VideoLingoCore

enum EditWorkspace: String, CaseIterable {
    case basic = "기본 편집"
    case precise = "정밀 편집"
    case multicam = "멀티캠"
    case captions = "자막·번역"
    case color = "색상 보정"
    case effects = "효과 라이브러리"
    case audio = "오디오 믹서"
    case graphics = "그래픽"
    case ai = "AI 편집"
    case chat = "편집 도우미"
    case export = "내보내기"
}

struct DeskMenu: View {
    @Bindable var editor: VideoEditorModel
    @Binding var tab: VideoEditorWorkspaceView.InspectorTab
    @SettingStorage("desk.saved") private var saved = ""
    @State private var settings = false
    @SettingStorage(EditorPerspective.storageKey) private var perspectiveRaw = EditorPerspective.defaultValue.rawValue
    private var perspective: EditorPerspective { EditorPerspective(storedValue: perspectiveRaw) }
    private func choose(_ mode: EditWorkspace) {
        editor.timelineOnly = false
        editor.canvasMode = .off
        editor.desk = mode
        editor.showInspector = true
        if mode == .multicam {
            editor.openOrCreateMulticamSession()
        } else if editor.previewLayoutMode != .single {
            editor.setPreviewLayoutMode(.single)
        }
        switch mode {
        case .precise:
            tab = .clip
            editor.showKeys = true
            editor.zoomTimeline(byFactor: 2)
        case .captions: tab = .subtitle
        case .color: tab = .effects
        case .export: tab = .export
        default: tab = .clip
        }
    }
    var body: some View {
        HStack(spacing: 5) {
            Menu {
                ForEach(EditWorkspace.allCases.filter { perspective.shows($0.minimumPerspective) || $0 == editor.desk }, id: \.self) { mode in
                    Button(mode.rawValue, systemImage: mode == editor.desk ? "checkmark" : "rectangle.3.group") {
                        choose(mode)
                    }
                }
                Divider()
                Toggle("속성 패널", isOn: $editor.showInspector).editorShortcut(editor, "i", modifiers: [.command, .option])
                if perspective.shows(.standard) {
                Toggle("타임라인 집중", isOn: $editor.timelineOnly).editorShortcut(editor, "t", modifiers: [.command, .option])
                Button("별도 모니터 창 열기") { editor.deskMedia.monitor(editor) }
                Button("현재 구성 저장") {
                    saved = [
                        editor.desk.rawValue, tab.rawValue, editor.showInspector ? "1" : "0",
                        editor.showKeys ? "1" : "0", String(editor.pixelsPerSecond),
                    ].joined(separator: "|")
                }
                Button("저장한 구성 복원") {
                    let a = saved.components(separatedBy: "|")
                    guard a.count == 5, let m = EditWorkspace(rawValue: a[0]), perspective.shows(m.minimumPerspective) else { return }
                    choose(m)
                    tab = VideoEditorWorkspaceView.InspectorTab(rawValue: a[1]) ?? .clip
                    editor.showInspector = a[2] == "1"
                    editor.showKeys = a[3] == "1"
                    editor.pixelsPerSecond = max(editor.minPixelsPerSecond, Double(a[4]) ?? 36)
                }.disabled(saved.isEmpty)
                }
            } label: {
                Label(editor.desk.rawValue, systemImage: "rectangle.3.group")
            }.fixedSize().help("작업 공간과 패널")
            Button("편집 도우미",systemImage:"bubble.left.and.text.bubble.right.fill"){
                choose(editor.desk == .chat && editor.showInspector ? .basic:.chat)
            }.labelStyle(.iconOnly).help("말로 편집하기 · 편집 도우미 열기/닫기").editorShortcut(editor, "j",modifiers:[.command,.option])
            if editor.timelineOnly {
                Button("화면 복원", systemImage: "rectangle.split.2x1") { editor.timelineOnly = false }.labelStyle(
                    .iconOnly)
            } else {
                Menu {
                    ForEach(CanvasTool.allCases, id: \.self) { mode in
                        Button(mode.rawValue, systemImage: mode == editor.canvasMode ? "checkmark" : "cursorarrow") {
                            editor.pause()
                            editor.canvasMode = mode
                        }
                    }
                    Toggle("안전 영역", isOn: $editor.showsSafeAreaGuides)
                } label: {
                    Image(systemName: "viewfinder")
                }.disabled(editor.previewLayoutMode != .single)
                    .help("화면에서 직접 편집 · 영상, 자막, 스티커")
                    .editorPerspective(atLeast: .standard)
            }
            Button("성능과 백그라운드 작업", systemImage: editor.deskMedia.busy ? "hourglass" : "speedometer") {
                settings.toggle()
            }
            .labelStyle(.iconOnly).help("미리보기 화질 · 프록시 · 백그라운드 렌더링 · 캐시")
            .popover(isPresented: $settings) { DeskPerformance(editor: editor) }
            .editorPerspective(atLeast: .standard)
        }.controlSize(.small)
    }
}

struct ContextTools: View {
    let editor: VideoEditorModel
    let onSelectCue: () -> Void
    var body: some View {
        switch editor.focusedTrack {
        case .audioLane, .bgm, .subtitleTrack, .videoOverlay, .transitionTrack:
            ViewThatFits(in: .horizontal) {
                tools
                tools.labelStyle(.iconOnly)
            }
        default:
            // 폭에 맞춰 스스로 줄어듭니다. 여기서 또 감싸면 버튼 줄이 네 벌 만들어져 편집 화면이 늦게 뜹니다.
            TimelineClipTools(editor: editor, onSelectCue: onSelectCue).controlSize(.small)
        }
    }
    private var tools: some View {
        HStack {
            switch editor.focusedTrack {
            case .audioLane:
                if let id = editor.selectedAudioTrackID {
                    Button("음성 분할", systemImage: "scissors") { editor.cutAudio(id, action: .split) }
                    Button("음소거 전환", systemImage: "speaker.slash") { editor.editAudio(id) { $0.isMuted.toggle() } }
                    Button("삭제", systemImage: "trash") { editor.removeAudio(id) }
                }
                mixer
            case .bgm:
                Button("BGM 선택", systemImage: "music.note") { editor.chooseBGMTrackWithPanel() }
                mixer
            case .subtitleTrack:
                Button("추가", systemImage: "plus.bubble") {
                    editor.addCueAtPlayhead()
                    onSelectCue()
                }
                Button("분할", systemImage: "scissors") { editor.splitSelectedCue() }
                Button("다음과 병합", systemImage: "link") { editor.mergeSelectedCueWithNext() }
                Button("삭제", systemImage: "trash") { editor.deleteSelectedCue() }
            case .videoOverlay:
                Button("영상 추가", systemImage: "plus.rectangle") { editor.addOverlayClipWithPanel() }
                if let id = editor.selectedOverlayID {
                    Button("음소거 전환", systemImage: "speaker.slash") {
                        editor.updateOverlay(id: id) { $0.isMuted.toggle() }
                    }
                    Button("삭제", systemImage: "trash") { editor.deleteOverlay(id: id) }
                }
            case .transitionTrack:
                Button("전환 라이브러리", systemImage: "rectangle.stack") {
                    editor.desk = .effects
                    editor.showInspector = true
                }
                Button("전환 삭제", systemImage: "trash") { editor.deleteSelectedItem() }
            default: EmptyView()
            }
        }.controlSize(.small)
    }
    private var mixer: some View {
        Button("믹서", systemImage: "slider.vertical.3") {
            editor.desk = .audio
            editor.showInspector = true
        }
    }
}

struct DeskMixer: View {
    let editor: VideoEditorModel
    var body: some View {
        let tracks = [editor.project.bgmTrack].compactMap { $0 } + editor.project.audioTracks
        VStack(alignment: .leading) {
            HStack {
                Text("채널 믹서").font(.headline)
                Spacer()
                Button(editor.isPlaying ? "일시 정지" : "재생") { editor.togglePlayback() }
                Button("오디오 추가", systemImage: "plus") { editor.chooseAudioLayers() }.labelStyle(.iconOnly)
            }
            Text("채널 EQ 직후의 피크 · 페이더 적용 전").font(.caption).foregroundStyle(.secondary)
            if tracks.isEmpty {
                ContentUnavailableView(
                    "보조 오디오 없음", systemImage: "waveform", description: Text("오디오를 추가하거나 영상의 음성을 분리하세요."))
            }
            ScrollView {
                LazyVStack {
                    ForEach(tracks) { t in
                        GroupBox {
                            VStack {
                                SignalMeter(bus: editor.channelBus, id: t.id)
                                RealtimeStripView(editor: editor, track: t)
                            }
                        }
                    }
                }
            }
        }.padding(10)
    }
}
private struct SignalMeter: View {
    let bus: ChannelBus
    let id: UUID
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let level = bus.peak(id)
            let db = 20 * log10(max(0.0001, Double(level)))
            HStack {
                ProgressView(value: max(0, min(1, (db + 60) / 60))).tint(db >= 0 ? .red : db > -6 ? .orange : .green)
                Text(db < -60 ? "−∞ dB" : String(format: "%.1f dB", db)).monospacedDigit().font(.caption)
            }
        }
    }
}

struct InspectorSplit<Preview: View, Panel: View>: View {
    let visible: Bool
    @ViewBuilder var preview: () -> Preview
    @ViewBuilder var panel: () -> Panel
    @SettingStorage("desk.inspectorWidth") private var width = 356.0
    @GestureState private var change = 0.0
    var body: some View {
        GeometryReader { geo in
            let limit = min(620, max(285, geo.size.width - 330))
            HStack(spacing: 0) {
                preview().frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                if visible {
                    Divider().overlay {
                        Color.clear.frame(width: 8).contentShape(Rectangle())
                            .onHover { if $0 { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() } }
                            .onTapGesture(count: 2) { width = 356 }
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .updating($change) { v, s, _ in s = v.translation.width }
                                    .onEnded { width = max(285, min(limit, min(width, limit) - $0.translation.width)) })
                    }.zIndex(2)
                    panel().frame(width: max(285, min(limit, min(width, limit) - change)), height: geo.size.height)
                        .clipped()
                }
            }
        }
    }
}
