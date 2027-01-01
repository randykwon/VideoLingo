import SwiftUI
import VideoLingoCore

/// 더빙한 뒤 고른 화자의 목소리만 다시 만듭니다. 번역 모드와 편집 모드가 같이 씁니다.
struct RedubSpeakersView: View {
    struct Speaker: Identifiable, Equatable {
        let name: String
        let lines: Int
        var voice: SpeechVoice
        /// 지금 더빙에 쓰인 목소리와 다르게 골라 두었으면 미리 체크합니다.
        var isChosen = false
        var id: String { name }
    }

    @State var speakers: [Speaker]
    /// 다 만든 뒤 어떻게 되는지 알려 줍니다.
    let note: LocalizedStringResource
    /// 지금 만들 수 없으면 그 까닭입니다.
    var problem: String?
    let start: (_ voices: [String: SpeechVoice]) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let chosen = speakers.filter(\.isChosen), lines = chosen.reduce(0) { $0 + $1.lines }
        VStack(alignment: .leading, spacing: 12) {
            Text("일부 화자만 다시 더빙").font(.headline)
            if speakers.isEmpty {
                Text("다시 만들 더빙이 없습니다. 화자와 구간을 확인하세요.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        ForEach($speakers) { $speaker in
                            GridRow {
                                Toggle(isOn: $speaker.isChosen) {
                                    Text(speaker.name.isEmpty ? String(localized: "화자 없음") : speaker.name).lineLimit(1).truncationMode(.tail)
                                }
                                .toggleStyle(.checkbox)
                                .frame(maxWidth: 150, alignment: .leading)
                                Text("\(speaker.lines)줄").font(.caption).foregroundStyle(.secondary).monospacedDigit().gridColumnAlignment(.trailing)
                                HStack(spacing: 6) {
                                    // 목소리를 바꾸면 그 화자를 다시 만들려는 것입니다.
                                    VoicePicker(voice: Binding(get: { speaker.voice }, set: { if let voice = $0 { speaker.voice = voice; speaker.isChosen = true } }))
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 260)
                .fixedSize(horizontal: false, vertical: true)
            }
            Group {
                Text("목소리를 그대로 두면 같은 목소리로 다르게 다시 읽습니다. 고르지 않은 화자는 그대로입니다.")
                Text(note)
                if let problem { Label(problem, systemImage: "exclamationmark.triangle") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(chosen.isEmpty ? "다시 만들기" : "\(chosen.count)명 · \(lines)줄 다시 만들기") {
                    start(Dictionary(chosen.map { ($0.name, $0.voice) }) { first, _ in first })
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty || problem != nil)
                .help(chosen.isEmpty ? "다시 만들 화자를 고르세요" : "")
            }
        }
        .controlSize(.regular)
        .font(.body)
        .padding(16)
        .frame(width: 380)
        .onDisappear { VoicePreview.shared.stop() }
    }
}

extension VideoEditorModel {
    /// 만들어 둔 더빙의 화자들입니다. 더빙한 뒤 목소리를 바꿔 고른 화자는 미리 체크합니다.
    func redubSpeakers(range: Range<Double>?) -> [RedubSpeakersView.Speaker] {
        let lines = Dictionary(grouping: EditorDubbing.placed(in: project, range: range), by: \.speaker)
        let names = SpeakerLines.sorted(Set(lines.keys)), chosen = dubbingVoices(for: names)
        return names.map { name in
            let used = Dictionary(grouping: lines[name] ?? [], by: \.voice).max { $0.value.count < $1.value.count }?.key ?? .woman
            let voice = chosen[name] ?? used
            return .init(name: name, lines: lines[name]?.count ?? 0, voice: voice, isChosen: voice != used)
        }
    }

    /// 이 클립과 같은 화자의 더빙을 모두 다시 읽습니다.
    func remakeDubbingOfSpeaker(_ clip: AudioBGMTrack) {
        guard let dub = clip.dub else { return }
        let speaker = EditorDubbing.placed(in: project).first { $0.clips.contains(clip.id) }?.speaker ?? dub.speaker ?? ""
        remakeDubbing(speakers: [speaker: dub.voice])
    }
}

extension AppModel {
    func redubSpeakers() -> [RedubSpeakersView.Speaker] {
        let lines = Dictionary(grouping: DubbingPlan.lines(transcript: transcript, translations: translations)) { $0.speaker ?? "" }
        let chosen = dubbingVoices
        return SpeakerLines.sorted(Set(lines.keys)).map { .init(name: $0, lines: lines[$0]?.count ?? 0, voice: chosen[$0] ?? speechVoice) }
    }

    /// 바꾼 목소리만 저장하고, 고른 화자의 음성만 다시 만들어 새 더빙 영상에 넣습니다.
    func startRedubbing(_ voices: [String: SpeechVoice]) {
        guard canDub, !voices.isEmpty else { return }
        var chosen = dubbingVoices
        for (speaker, voice) in voices where voice != (chosen[speaker] ?? speechVoice) { chosen[speaker] = voice }
        if chosen != dubbingVoices { dubbingVoices = chosen }
        startDubbing(remaking: voices.keys.sorted())
    }
}
