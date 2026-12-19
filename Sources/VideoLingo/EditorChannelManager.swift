import SwiftUI
import VideoLingoCore

struct VideoChannelCuts: View {
    let editor: VideoEditorModel
    let layer: VideoOverlayClip

    private func cut(_ action: EditTimelineEngine.AudioCut) {
        let next = EditTimelineEngine.cutOverlay(in: editor.project, id: layer.id, at: editor.currentTime, action: action)
        guard next != editor.project else { return }
        editor.commitProject(next, rebuildComposition: false)
    }

    var body: some View {
        Section("재생 헤드에서") {
            Button("영상 분할", systemImage: "scissors") { cut(.split) }
            Button("앞부분 자르기") { cut(.trimStart) }
            Button("뒷부분 자르기") { cut(.trimEnd) }
        }
        .disabled(editor.currentTime - layer.timelineStart < EditTimelineEngine.minimumClipDuration ||
                  layer.timelineEnd - editor.currentTime < EditTimelineEngine.minimumClipDuration)
    }
}

struct EditorChannelManager: View {
    let editor: VideoEditorModel
    @State private var picked: [UUID] = []
    @State private var sound = false
    @State private var switchError: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let layers = editor.displayedVideoLanes
        let audio = editor.displayedAudioLanes
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("채널 관리").font(.title2.bold())
                Spacer()
                Button("+ V 트랙") { editor.addEmptyVideoLane() }
                Button("+ A 트랙") { editor.addEmptyAudioLane() }
                Button("메인 영상 추가…", systemImage: "film.stack") { editor.addClipsWithPanel() }.buttonStyle(.borderedProminent)
                Button("PiP 추가…", systemImage: "video.badge.plus") { editor.addOverlayClipWithPanel() }
                Button("오디오 추가…", systemImage: "waveform.badge.plus") { editor.chooseAudioLayers() }
                Button("완료") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 10) {
                Label("타임라인 최대 영상 수", systemImage: "film.stack")
                    .font(.caption.weight(.semibold))
                Text(editor.timelineVideoLimitBadge)
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                Picker("한도 프리셋", selection: Binding(
                    get: {
                        let v = editor.timelineMaxVideoLimit
                        return [0, 12, 24, 48, 96].contains(v) ? v : -1
                    },
                    set: { newVal in
                        if newVal >= 0 { editor.timelineMaxVideoLimit = newVal }
                    }
                )) {
                    Text("12개").tag(12)
                    Text("24개 (기본)").tag(24)
                    Text("48개").tag(48)
                    Text("96개").tag(96)
                    Text("무제한 (∞)").tag(0)
                    if ![0, 12, 24, 48, 96].contains(editor.timelineMaxVideoLimit) {
                        Text("직접 지정 (\(editor.timelineMaxVideoLimit)개)").tag(-1)
                    }
                }
                .labelsHidden()
                .frame(width: 135)
                if !editor.isTimelineVideoLimitUnlimited {
                    Stepper(
                        value: Binding(
                            get: { editor.timelineMaxVideoLimit },
                            set: { editor.timelineMaxVideoLimit = max(1, $0) }
                        ),
                        in: 1...999
                    ) {
                        Text("\(editor.timelineMaxVideoLimit)개")
                            .font(.caption.monospacedDigit())
                    }
                }
                Spacer()
                Text("무제한 선택 시 사실상 제한 없이 추가 가능")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack {
                Text("재생 헤드")
                Text(VideoEditorModel.formatTimestamp(editor.currentTime)).monospacedDigit()
                Slider(value: Binding(get: { editor.currentTime }, set: { editor.seek(to: $0, exact: false) }),
                       in: 0...max(0.1, editor.duration))
                Text(VideoEditorModel.formatTimestamp(editor.duration)).monospacedDigit()
            }
            .font(.caption)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    mainLane
                    GroupBox("추가 영상  ·  \(layers.count)") {
                        VStack(spacing: 10) {
                            if !layers.isEmpty { selectionTools }
                            if layers.isEmpty { empty("영상 또는 이미지 파일을 여기에 놓으세요.") }
                            ForEach(Array(layers.enumerated().reversed()), id: \.element.id) { index, layer in
                                laneHeader("V\(index + 2)", color: .teal, count: layer.items.count,
                                           add: { editor.addOverlayClipWithPanel(lane: layer.id) },
                                           order: orderButtons(index: layers.count - 1 - index, count: layers.count) {
                                               editor.moveVideoLane(layer.id, by: -$0)
                                           }) { VideoLaneActions(editor: editor, lane: layer) }
                                ForEach(layer.items) { videoRow($0) }
                                Divider()
                            }
                        }.padding(6).frame(maxWidth: .infinity).contentShape(Rectangle())
                    }.dropDestination(for: URL.self) { urls, _ in
                        editor.acceptFiles(urls, at: editor.currentTime, lane: .overlay)
                    }
                    GroupBox("추가 오디오  ·  \(audio.count)") {
                        VStack(spacing: 10) {
                            if audio.isEmpty { empty("오디오 파일이나 음성을 가져올 영상을 여기에 놓으세요.") }
                            ForEach(Array(audio.enumerated()), id: \.element.id) { index, track in
                                laneHeader("A\(index + 2)", color: .purple, count: track.items.count,
                                           add: { editor.chooseAudioLayers(lane: track.id) },
                                           order: orderButtons(index: index, count: audio.count) {
                                               editor.moveAudioLane(track.id, by: $0)
                                           }) { AudioLaneActions(editor: editor, lane: track) }
                                ForEach(track.items) { audioRow($0, lane: track.id) }
                                Divider()
                            }
                        }.padding(6).frame(maxWidth: .infinity).contentShape(Rectangle())
                    }.dropDestination(for: URL.self) { urls, _ in
                        editor.addAudioLayers(urls, at: editor.currentTime)
                        return !urls.isEmpty
                    }
                }
            }
            HStack {
                Text("솔로는 추가 오디오끼리 적용되며 내보내기에도 반영됩니다.")
                    .foregroundStyle(.secondary).font(.caption)
                Spacer()
                if editor.project.audioTracks.contains(where: { $0.isSolo == true }) {
                    Button("솔로 모두 해제") {
                        editor.mutateProject(rebuildComposition: !editor.isUsingMPVEngine) { project in
                            for i in project.audioTracks.indices { project.audioTracks[i].isSolo = nil }
                        }
                    }
                }
            }
        }
        .controlSize(.small).padding(20).frame(width: 770, height: 540)
    }

    private var mainLane: some View {
        GroupBox("V1 · 메인 영상  ·  \(editor.project.clips.count)") {
            VStack(alignment: .leading, spacing: 6) {
                Text("영상 여러 개를 여기에 놓으면 전체 화면으로 이어 붙입니다.").foregroundStyle(.secondary)
                ForEach(editor.clipPlacements, id: \.clip.id) { item in
                    HStack {
                        Button { editor.selectedClipID = item.clip.id; editor.seek(to: item.timelineStart) } label: {
                            Text("\(item.clipIndex + 1)   \(item.clip.displayName)").lineLimit(1).truncationMode(.middle)
                        }.buttonStyle(.link)
                        Spacer()
                        Text(VideoEditorModel.formatTimestamp(item.timelineStart)).monospacedDigit()
                        Text(String(format: "%.2f초", item.clip.effectiveDuration)).frame(width: 78)
                        orderButtons(index: item.clipIndex, count: editor.project.clips.count) { delta in
                            editor.moveClips(fromOffsets: IndexSet(integer: item.clipIndex), toOffset: item.clipIndex + (delta < 0 ? -1 : 2))
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(6).contentShape(Rectangle())
        }.dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            editor.addClips(files)
            return true
        }
    }

    private var selectionTools: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("전체 선택") { picked = editor.videoLanes.reversed().flatMap { $0.items }.filter { !$0.isImage }.map(\.id) }
                Button("선택 해제") { picked = [] }.disabled(picked.isEmpty)
                Toggle("원본 소리 켜기", isOn: $sound)
                Spacer()
                Button("선택한 \(picked.count)개를 V1 끝으로 이동") {
                    editor.appendMainSequence(EditTimelineEngine.mainClips(from: editor.project, orderedIDs: picked, originalSound: sound), movingLayers: true)
                    picked = []
                }.disabled(picked.isEmpty)
            }
            Text("선택한 순서대로 이동합니다. 분리한 음성은 기존 위치에 남습니다.").foregroundStyle(.secondary)
            HStack {
                Text("여기부터 화면 전환")
                Button("V1") { switchTo(nil) }
                ForEach(Array(editor.videoLanes.enumerated()), id: \.element.id) { i, lane in
                    if let layer = lane.items.first(where: { !$0.isImage && $0.timelineStart <= editor.currentTime && editor.currentTime < $0.timelineEnd }) {
                        Button("V\(i + 2)") { switchTo(layer.id) }.help(layer.displayName)
                    }
                }
            }.help("현재 겹친 영상만 분할해 선택한 화면을 크게 표시합니다. 소리는 유지합니다.")
            if let switchError { Text(switchError).foregroundStyle(.orange) }
            Divider()
        }
    }

    private func switchTo(_ id: UUID?) {
        guard let next = EditTimelineEngine.switchPicture(in: editor.project, at: editor.currentTime, to: id) else {
            switchError = "분할하려면 양쪽에 0.2초 이상 남겨주세요."
            return
        }
        switchError = nil
        guard next != editor.project else { return }
        editor.commitProject(next, rebuildComposition: true)
        editor.refreshOverlayPlayerPool()
        picked = []
    }

    private func empty(_ title: String) -> some View {
        Text(title).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 72)
    }

    private func laneHeader(_ name: String, color: Color, count: Int, add: @escaping () -> Void, order: some View,
                            @ViewBuilder actions: () -> some View) -> some View {
        HStack {
            Text(name).bold().foregroundStyle(color).frame(width: 30)
            Text("클립 \(count)개").foregroundStyle(.secondary)
            Spacer()
            Button("클립 추가…", systemImage: "plus", action: add)
            order
            Menu(content: actions) { Image(systemName: "ellipsis.circle") }.fixedSize()
        }
    }

    private func videoRow(_ layer: VideoOverlayClip) -> some View {
        VStack(spacing: 6) {
            HStack {
                if !layer.isImage {
                    Toggle("선택", isOn: Binding(get: { picked.contains(layer.id) }, set: { value in
                        picked.removeAll { $0 == layer.id }
                        if value { picked.append(layer.id) }
                    })).labelsHidden().toggleStyle(.checkbox).help("선택 순서대로 V1에 이동")
                    if let n = picked.firstIndex(of: layer.id) { Text("\(n + 1)").foregroundStyle(Color.accentColor) }
                }
                Text(layer.displayName).lineLimit(1).truncationMode(.middle).help(layer.sourcePath)
                Spacer()
                Picker("배치", selection: Binding(get: { layer.layout }, set: { layout in
                    editor.updateOverlay(id: layer.id) { $0.layout = layout }
                })) {
                    ForEach(VideoOverlayLayout.allCases) { Text($0.shortTitle).tag($0) }
                }.frame(width: 180)
                Menu {
                    VideoChannelCuts(editor: editor, layer: layer)
                    if !layer.isImage { ClipAudioAction(editor: editor, clipID: layer.id, detachedID: layer.detachedAudioID) }
                    Button("클립 삭제", role: .destructive) { editor.deleteOverlay(id: layer.id) }
                } label: { Image(systemName: "ellipsis.circle") }.fixedSize()
            }
            HStack {
                startField(layer.timelineStart) { value in editor.updateOverlay(id: layer.id) { $0.timelineStart = value } }
                Button(layer.videoHidden == true ? "표시" : "숨김", systemImage: layer.videoHidden == true ? "eye.slash" : "eye") {
                    editor.updateOverlay(id: layer.id) { $0.videoHidden = $0.videoHidden != true }
                }.help("영상만 표시하거나 숨깁니다. 오디오는 별도로 조절합니다.")
                Spacer()
                if !layer.isImage && layer.detachedAudioID == nil {
                    ChannelLevel(volume: layer.volume, muted: layer.isMuted, toggle: {
                        editor.updateOverlay(id: layer.id) {
                            $0.isMuted.toggle()
                            if !$0.isMuted && $0.volume == 0 { $0.volume = 1 }
                        }
                    }, change: { value in editor.updateOverlay(id: layer.id) { $0.volume = value } })
                } else if layer.detachedAudioID != nil { Text("음성 분리됨").foregroundStyle(.secondary) }
            }
        }.padding(.leading, 38)
    }

    private func audioRow(_ track: AudioBGMTrack, lane: UUID) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text(track.displayName).lineLimit(1).truncationMode(.middle).help(track.sourcePath)
                Spacer()
                Text(String(format: "%.2f초", track.effectiveDuration)).foregroundStyle(.secondary)
                Menu { AudioTrackActions(editor: editor, track: track) } label: { Image(systemName: "ellipsis.circle") }.fixedSize()
            }
            HStack {
                startField(track.timelineStart) { value in editor.editAudio(track.id) { $0.timelineStart = value } }
                Toggle("솔로", isOn: Binding(get: { track.isSolo == true }, set: { value in
                    editor.editAudioLane(lane) { $0.isSolo = value }
                })).toggleStyle(.button)
                Spacer()
                ChannelLevel(volume: track.volume, muted: track.isMuted, toggle: {
                    editor.editAudio(track.id) { $0.isMuted.toggle() }
                }, change: { value in editor.editAudio(track.id) { $0.volume = value } })
            }
        }.padding(.leading, 38)
    }

    private func startField(_ time: Double, change: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 6) {
            Text("시작(초)")
            TextField("시작", value: Binding(get: { time }, set: { value in
                if value.isFinite { change(min(max(0, editor.duration - 0.1), max(0, value))) }
            }), format: .number.precision(.fractionLength(0...3)))
            .frame(width: 78).monospacedDigit()
            Button("헤드로 이동", systemImage: "timeline.selection") { change(min(max(0, editor.duration - 0.1), editor.currentTime)) }
        }
    }

    private func orderButtons(index: Int, count: Int, move: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 4) {
            Button("위로", systemImage: "chevron.up") { move(-1) }.disabled(index == 0)
            Button("아래로", systemImage: "chevron.down") { move(1) }.disabled(index == count - 1)
        }.labelStyle(.iconOnly)
    }
}

/// 드래그가 끝날 때만 합성을 갱신하고 실행 취소 기록을 한 번 남깁니다.
private struct ChannelLevel: View {
    let volume: Double
    let muted: Bool
    let toggle: () -> Void
    let change: (Double) -> Void
    @State private var draft: Double?

    var body: some View {
        HStack(spacing: 6) {
            Button(muted ? "음소거 해제" : "음소거", systemImage: muted ? "speaker.slash" : "speaker.wave.2", action: toggle)
                .labelStyle(.iconOnly)
            Slider(value: Binding(get: { draft ?? volume }, set: { draft = $0 }), in: 0...1, step: 0.01) { editing in
                if !editing, let draft { change(draft); self.draft = nil }
            }.frame(width: 138).disabled(muted)
            Text((draft ?? volume).formatted(.percent.precision(.fractionLength(0)))).monospacedDigit().frame(width: 46)
        }
    }
}
