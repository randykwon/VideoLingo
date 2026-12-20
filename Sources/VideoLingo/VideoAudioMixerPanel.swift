import SwiftUI
import VideoLingoCore

extension VideoEditorModel {
    /// 믹서 변경을 한 번의 되돌리기 단위로 반영합니다(미리보기·내보내기 모두).
    func applyVideoAudioMix(_ message: String, _ transform: (VideoEditProject) -> VideoEditProject) {
        var next = transform(project)
        guard next != project else { return }
        next.updatedAt = .now
        // V2 이상만 바뀌면 미리보기를 다시 짜지 않고 각 플레이어 볼륨만 바꿉니다(재생 위치·화면 그대로).
        // V1 볼륨이 바뀌면 오디오 믹스를 다시 짜되 지금 위치·재생 상태에서 이어 갑니다.
        let mainChanged = next.clips != project.clips
        let time = currentTime
        guard commitProject(next, rebuildComposition: mainChanged, targetTime: time) else { return }
        if !mainChanged { applyPreviewVolume() }
        statusMessage = message
    }
}

/// 여러 영상의 소리를 트랙 단위로 섞는 믹서(V1, V2, V3…).
struct VideoAudioMixerPanel: View {
    let editor: VideoEditorModel

    var body: some View {
        let channels = VideoAudioMixer.channels(editor.project)
        let soloed = VideoAudioMixer.soloedChannel(editor.project)
        VStack(alignment: .leading, spacing: 12) {
            if editor.isPreviewMuted {
                HStack(spacing: 8) {
                    Label("미리보기 소리가 0%라 아무것도 들리지 않습니다", systemImage: "speaker.slash.fill")
                        .font(.caption).foregroundStyle(.orange)
                    Spacer(minLength: 8)
                    Button("소리 켜기 (80%)") { editor.previewVolume = 0.8 }
                        .controlSize(.small)
                }
            }
            HStack {
                Text("영상 오디오 믹서").font(.headline)
                Spacer()
                Menu("프리셋") {
                    ForEach(VideoAudioMixPreset.allCases) { preset in
                        Button(preset.title) {
                            editor.applyVideoAudioMix("오디오 믹스: \(preset.title)") { VideoAudioMixer.apply(preset, to: $0) }
                        }
                    }
                }
                .fixedSize()
                .controlSize(.small)
            }
            if channels.isEmpty {
                ContentUnavailableView("소리 낼 영상이 없습니다", systemImage: "speaker.slash",
                                       description: Text("V1이나 V2 이상에 영상을 올리면 여기서 섞을 수 있습니다."))
                    .frame(height: 140)
            } else {
                ForEach(channels) { state in
                    VideoAudioMixerRow(editor: editor, state: state, isSoloed: soloed == state.channel)
                }
                Text("V2 이상 영상은 처음에 소리가 꺼진 채 들어갑니다. 'V2 이상 소리 모두 켜기' 프리셋이나 각 줄의 스피커로 켜세요. 바꾼 값은 내보내기에도 반영되고 ⌘Z로 되돌릴 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}

private struct VideoAudioMixerRow: View {
    let editor: VideoEditorModel
    let state: VideoAudioChannelState
    let isSoloed: Bool
    @State private var draft: Double?

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(state.name).font(.callout.weight(.semibold)).foregroundStyle(state.channel == .v1 ? Color.primary : Color.teal)
                Text("클립 \(state.clipCount)개").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(width: 52, alignment: .leading)

            Button(state.isMuted ? "\(state.name) 소리 켜기" : "\(state.name) 음소거",
                   systemImage: state.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                let muted = !state.isMuted
                editor.applyVideoAudioMix(muted ? "\(state.name) 음소거" : "\(state.name) 소리 켬") {
                    VideoAudioMixer.setMuted(muted, for: state.channel, in: $0)
                }
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(state.isMuted ? Color.orange : Color.primary)
            .help(state.isMuted ? "이 트랙 소리 켜기" : "이 트랙 음소거")

            Button(isSoloed ? "솔로 끄기" : "\(state.name)만 듣기", systemImage: isSoloed ? "s.circle.fill" : "s.circle") {
                if isSoloed {
                    editor.applyVideoAudioMix("모든 영상 소리를 켰습니다") { VideoAudioMixer.apply(.overlaysOn, to: VideoAudioMixer.setMuted(false, for: .v1, in: $0)) }
                } else {
                    editor.applyVideoAudioMix("\(state.name) 소리만 듣는 중") { VideoAudioMixer.solo(state.channel, in: $0) }
                }
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(isSoloed ? Color.yellow : Color.secondary)
            .help(isSoloed ? "솔로 끄기 — 모든 영상 소리 켜기" : "이 트랙 소리만 듣기(나머지 음소거)")

            Slider(value: Binding(get: { draft ?? state.volume }, set: { draft = $0 }), in: 0...2, step: 0.01) { editing in
                guard !editing, let value = draft else { return }
                draft = nil
                editor.applyVideoAudioMix("\(state.name) 볼륨 \(Int((value * 100).rounded()))%") {
                    VideoAudioMixer.setVolume(value, for: state.channel, in: $0)
                }
            }
            .disabled(state.isMuted)

            Text((draft ?? state.volume).formatted(.percent.precision(.fractionLength(0))))
                .font(.caption.monospacedDigit())
                .frame(width: 42, alignment: .trailing)
        }
        .buttonStyle(.borderless)
    }
}
