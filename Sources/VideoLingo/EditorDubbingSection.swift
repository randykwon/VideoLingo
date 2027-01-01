import SwiftUI
import VideoLingoCore

/// 편집 모드의 더빙입니다. 만든 음성은 화자별 오디오 트랙에 한 줄씩 들어가 다른 오디오처럼 편집합니다.
struct EditorDubbingSection: View {
    @Environment(AppModel.self) private var model
    @State private var onlyRange = false
    @State private var showRedub = false

    private var editor: VideoEditorModel { model.editor }
    private var range: Range<Double>? { onlyRange ? editor.markedInterval : nil }

    var body: some View {
        @Bindable var model = model
        let track = editor.dubbingCaptions, cues = track?.cues ?? []
        let speakers = EditorDubbing.speakers(in: cues)
        let lines = EditorDubbing.speakers(in: cues, range: range).reduce(0) { $0 + $1.lines }
        let servers = RemoteWorkerPool.shared.speechWorkers(engine: model.speechEngine)
        let noServer = model.dubbingServer == .remote && servers.isEmpty
        VStack(alignment: .leading, spacing: 8) {
            Label("더빙", systemImage: "person.wave.2")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            readingControls(track)
            Picker("더빙 서버", selection: $model.dubbingServer) {
                Text("원격").tag(DubbingServer.remote)
                Text("로컬").tag(DubbingServer.thisMac)
            }
            .pickerStyle(.segmented)
            .help("원격은 음성 합성을 설치한 다른 컴퓨터에서, 로컬은 이 Mac에서 음성을 만듭니다")
            if model.dubbingServer == .remote { SpeechEnginePicker() }
            if noServer {
                Text(verbatim: DubbingServer.missing(model.speechEngine)).font(.caption2).foregroundStyle(.secondary)
            } else if model.dubbingServer == .thisMac, model.managedModel(kind: .tts, modelID: "qwen3-tts-0.6b")?.state != .downloaded {
                Text("이 Mac에 음성 모델이 없어 처음 한 번 내려받습니다.").font(.caption2).foregroundStyle(.secondary)
            }

            Picker("더빙할 곳", selection: $onlyRange) {
                Text("전체").tag(false)
                Text("구간만").tag(true)
            }
            .pickerStyle(.segmented)
            if onlyRange { rangeControls }

            if !speakers.isEmpty { voices(speakers.map(\.name), counts: speakers.map(\.lines))
                EditorSpeakerMatchButton(editor: editor)
                    .buttonStyle(.borderless)
                EditorSpeakerMatchButton(editor: editor, title: "원본과 비교해서 목소리 고르기…", symbol: "person.crop.square.badge.video", step: .voices)
                    .buttonStyle(.borderless)
                Button("원본에 맞춰 자동으로 정하기", systemImage: "wand.and.stars") { editor.matchDubbingVoices(again: true) }
                    .buttonStyle(.borderless)
                    .disabled(editor.dubbingItem != nil || editor.voiceMatching != nil)
                    .help("원본 목소리의 높이를 듣고 모든 화자의 목소리를 남녀에 맞게 다시 정합니다. 인물 뱅크에 등록한 사람은 등록한 목소리를 씁니다. ⌘Z로 되돌릴 수 있습니다")
            }

            LabeledContent("원본 소리") {
                HStack(spacing: 6) {
                    OriginalVolumeSlider(editor: editor)
                }
            }
            .help("더빙이 나오는 동안 원본 소리의 크기입니다")

            if let progress = editor.voiceMatching {
                ProgressView(value: progress) {
                    Text("원본 목소리를 듣고 목소리를 정하는 중…").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Button("중단", role: .cancel) { editor.stopMatchingVoices() }.buttonStyle(.bordered).frame(maxWidth: .infinity)
            } else if let item = editor.dubbingItem {
                ProgressView(value: min(1, max(0, item.progress))) {
                    Text(item.phase == .waiting ? String(localized: "앞의 더빙이 끝나면 시작합니다") : item.message)
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
                DubbingStopButton(item: item, fills: true).buttonStyle(.bordered)
            } else {
                Button { editor.makeDubbing(range: range) } label: {
                    Label(range == nil ? "더빙 만들기 · \(lines)줄" : "이 구간 더빙 · \(lines)줄", systemImage: "waveform.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(lines == 0 || noServer || (onlyRange && range == nil))
                .help(onlyRange && range == nil ? "먼저 구간의 시작과 끝을 정하세요"
                      : "자막을 읽은 음성을 화자별 오디오 트랙에 넣습니다. 같은 곳의 전 더빙은 바뀌고 ⌘Z로 되돌릴 수 있습니다")
            }

            if !editor.dubClips.isEmpty {
                Button("일부 화자만 다시 더빙…", systemImage: "person.fill.checkmark") { showRedub = true }
                    .buttonStyle(.borderless)
                    .disabled(editor.dubbingItem != nil || editor.voiceMatching != nil || (onlyRange && range == nil))
                    .help("만들어 둔 더빙에서 고른 화자의 목소리만 다시 만듭니다. 클립의 자리와 음량, 다른 화자의 더빙은 그대로입니다")
                    .popover(isPresented: $showRedub, arrowEdge: .leading) {
                        RedubSpeakersView(speakers: editor.redubSpeakers(range: range),
                                          note: range == nil ? "다 되면 타임라인의 클립이 바뀌고, ⌘Z로 되돌릴 수 있습니다." : "정한 구간의 클립만 바뀌고, ⌘Z로 되돌릴 수 있습니다.",
                                          problem: noServer ? DubbingServer.missing(model.speechEngine) : nil) {
                            editor.remakeDubbing(speakers: $0, range: range)
                        }
                    }
                HStack {
                    Text("더빙 클립 \(editor.dubClips.count)개").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button(range == nil ? "모두 지우기" : "이 구간 지우기", role: .destructive) { editor.removeDubbing(range: range) }
                        .buttonStyle(.borderless)
                        .disabled(editor.dubbingItem != nil || (onlyRange && range == nil))
                }
                Text("타임라인에서 끌어 옮기고, 우클릭해 자르거나 목소리와 음량을 바꿉니다.").font(.caption2).foregroundStyle(.secondary)
            }
            if editor.project.dubbingTrack != nil {
                Button("전에 만든 더빙을 편집할 수 있는 클립으로 바꾸기", systemImage: "rectangle.split.3x1") { editor.splitLegacyDubbing() }
                    .buttonStyle(.borderless)
            }
        }
        .controlSize(.small)
        .font(.caption)
        .task(id: model.dubbingServer) {
            if model.dubbingServer == .remote { await RemoteWorkerPool.shared.refreshUnchecked() }
        }
        .task { await FaceBankManager.shared.load() }
        .onDisappear { VoicePreview.shared.stop() }
    }

    @ViewBuilder private func readingControls(_ track: EditableSubtitleTrack?) -> some View {
        let reading = EditorDubbing.reading(in: editor.project), choices = EditorDubbing.tracks(reading, in: editor.project)
        let missing = DubbingReading.allCases.first { EditorDubbing.tracks($0, in: editor.project).isEmpty }
        Picker("읽을 말", selection: Binding(get: { reading }, set: { editor.setDubbingReading($0) })) {
            Text(title("번역", .translation)).tag(DubbingReading.translation)
            Text(title("원어", .original)).tag(DubbingReading.original)
        }
        .pickerStyle(.segmented)
        .disabled(missing != nil || editor.dubbingItem != nil)
        .help("번역한 자막을 읽을지, 영상에서 하는 말을 받아쓴 자막을 읽을지 정합니다")
        if missing != nil, track != nil {
            Text(missing == .translation ? "번역 자막이 없어 원어를 읽습니다." : "원어 자막이 없어 번역을 읽습니다.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        if choices.count > 1 {
            Picker("읽을 자막", selection: Binding(get: { track?.id }, set: { editor.setDubbingTrack($0) })) {
                ForEach(choices) { Text("\($0.name) · \($0.cues.count)줄").tag(Optional($0.id)) }
            }
            .disabled(editor.dubbingItem != nil)
        }
    }

    /// 읽을 언어를 함께 보여 줍니다.
    private func title(_ name: LocalizedStringResource, _ reading: DubbingReading) -> String {
        let name = String(localized: name), choices = EditorDubbing.tracks(reading, in: editor.project)
        let current = editor.dubbingCaptions.flatMap { now in choices.first { $0.id == now.id } } ?? choices.first
        guard let code = current.map(EditorDubbing.language), let language = Locale.current.localizedString(forLanguageCode: code) else { return name }
        return "\(name) · \(language)"
    }

    private var rangeControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button("시작 \(editor.selectionIn.map(VideoEditorModel.formatTimestamp) ?? "–")") { editor.setReviewPoint(start: true) }
                    .help("재생 위치를 구간의 시작으로 정합니다 (⌥I)")
                Button("끝 \(editor.selectionOut.map(VideoEditorModel.formatTimestamp) ?? "–")") { editor.setReviewPoint(start: false) }
                    .help("재생 위치를 구간의 끝으로 정합니다 (⌥O)")
                Spacer(minLength: 0)
                Button("구간 해제", systemImage: "xmark") { editor.selectionIn = nil; editor.selectionOut = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(editor.selectionIn == nil && editor.selectionOut == nil)
                    .help("정한 구간을 지웁니다")
            }
            .buttonStyle(.bordered)
            .monospacedDigit()
            Text("타임라인 눈금자를 ⌥ 누른 채 끌어도 됩니다.").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func voices(_ speakers: [String], counts: [Int]) -> some View {
        let chosen = editor.dubbingVoices(for: speakers), tones = editor.project.dubbing?.tones ?? [:]
        let mixed = speakers.contains { tones[$0]?.isMixed == true }
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(zip(speakers, counts)), id: \.0) { speaker, count in
                HStack(spacing: 6) {
                    Text(speaker.isEmpty ? (speakers.count == 1 ? String(localized: "목소리") : String(localized: "화자 없음")) : speaker)
                        .lineLimit(1).truncationMode(.tail)
                    Text("\(count)").foregroundStyle(.tertiary).monospacedDigit().help("\(count)줄")
                    if tones[speaker]?.isMixed == true {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                            .help("이 화자의 대사에서 남자 목소리와 여자 목소리가 함께 들립니다")
                            .accessibilityLabel("남녀 목소리가 섞여 있음")
                    }
                    if editor.project.dubbing?.voices[speaker] == nil, chosen[speaker] != nil {
                        Image(systemName: "person.crop.square.filled.and.at.rectangle").foregroundStyle(.secondary)
                            .help("인물 뱅크에 등록한 목소리입니다")
                            .accessibilityLabel("인물 뱅크에 등록한 목소리")
                    }
                    Spacer(minLength: 4)
                    VoicePicker(voice: Binding(get: { chosen[speaker] }, set: { editor.setDubbingVoice($0, for: speaker) }), allowsAutomatic: true)
                }
            }
            if mixed {
                Text("⚠︎ 화자에는 남녀 대사가 섞인 것 같습니다. 번역 모드에서 화자를 다시 나누거나 자막의 화자를 고치면 더 정확합니다.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(editor.dubbingItem != nil || editor.voiceMatching != nil)
    }
}

/// 끄는 동안 매번 프로젝트를 다시 짜지 않도록 놓을 때만 적용합니다.
private struct OriginalVolumeSlider: View {
    let editor: VideoEditorModel
    @State private var dragging: Double?

    var body: some View {
        let value = dragging ?? (editor.project.dubbing ?? DubbingSettings()).originalVolume
        Slider(value: Binding(get: { value }, set: { dragging = $0 }), in: 0...1) { editing in
            if !editing, let dragging { editor.setOriginalVolumeUnderDubbing(dragging) }
            if !editing { dragging = nil }
        }
        .accessibilityLabel("더빙 중 원본 소리")
        Text(value, format: .percent.precision(.fractionLength(0))).monospacedDigit().foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
    }
}

/// 목소리를 고르고 바로 들어 봅니다.
struct VoicePicker: View {
    /// nil이면 더빙을 만들 때 원본 목소리에 맞춰 정합니다.
    @Binding var voice: SpeechVoice?
    var allowsAutomatic = false

    var body: some View {
        let playing = voice != nil && VoicePreview.shared.playing == voice
        Picker("목소리", selection: $voice) {
            if allowsAutomatic {
                Text("자동").tag(SpeechVoice?.none)
                Divider()
            }
            Section("여성") { ForEach(SpeechVoice.women) { Text($0.title).tag(Optional($0)) } }
            Section("남성") { ForEach(SpeechVoice.men) { Text($0.title).tag(Optional($0)) } }
            // 전에 고른 목소리의 견본이 지워졌어도 무엇을 골랐는지 보여 줍니다.
            if let voice, !SpeechVoice.choices.contains(voice) { Text(voice.title).tag(Optional(voice)) }
        }
        .labelsHidden()
        .fixedSize()
        .help(voice == nil ? "더빙을 만들 때 원본 목소리의 높이를 듣고 남녀에 맞게 정합니다" : "")
        Button(playing ? "멈춤" : "미리 듣기", systemImage: playing ? "stop.fill" : "speaker.wave.2") { if let voice { VoicePreview.shared.toggle(voice) } }
            .disabled(voice == nil)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("원격 서버의 목소리 견본을 들어 봅니다. 로컬 목소리는 조금 다릅니다")
    }
}

/// 눈금자에 보이는 구간입니다. 양쪽 끝을 끌어 바꿉니다.
struct TimelineRangeBand: View {
    let editor: VideoEditorModel
    let pps: CGFloat

    var body: some View {
        if let range = editor.markedInterval {
            let width = max(2, (range.upperBound - range.lowerBound) * pps)
            ZStack(alignment: .leading) {
                Rectangle().fill(.yellow.opacity(0.28)).frame(width: width).offset(x: range.lowerBound * pps).allowsHitTesting(false)
                handle(at: range.lowerBound) { editor.selectionIn = min(max(0, $0), range.upperBound - 0.1) }
                handle(at: range.upperBound) { editor.selectionOut = max(min(editor.duration, $0), range.lowerBound + 0.1) }
            }
            .frame(maxHeight: .infinity, alignment: .leading)
            .coordinateSpace(.named("rangeBand"))
        }
    }

    private func handle(at time: Double, _ move: @escaping (Double) -> Void) -> some View {
        Capsule().fill(.yellow).frame(width: 4).padding(.horizontal, 4).contentShape(Rectangle())
            .offset(x: time * pps - 6)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("rangeBand")).onChanged { move($0.location.x / pps) })
            .pointerStyle(.columnResize)
            .accessibilityLabel("구간 끝")
    }
}
