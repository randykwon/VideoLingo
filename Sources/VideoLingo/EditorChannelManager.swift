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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let layers = editor.project.videoLanes
        let audio = editor.project.audioLanes
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("채널 관리").font(.title2.bold())
                Spacer()
                Button("영상 추가…", systemImage: "video.badge.plus") { editor.addOverlayClipWithPanel() }
                Button("오디오 추가…", systemImage: "waveform.badge.plus") { editor.chooseAudioLayers() }
                Button("완료") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("여러 파일을 선택하거나 각 영역에 끌어 놓으면 재생 헤드 위치에 파일별 트랙이 생깁니다. 한 트랙에 이어 넣으려면 트랙의 클립 추가를 누르세요. V1 · A1은 기본 영상과 음성입니다.")
                .font(.callout).foregroundStyle(.secondary)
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
                    GroupBox("추가 영상  ·  \(layers.count)") {
                        VStack(spacing: 10) {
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
