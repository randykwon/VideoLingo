import SwiftUI
import VideoLingoCore

/// 받아쓰기의 화자를 얼굴, 목소리와 맞추고 더빙 목소리까지 고르는 창입니다. 번역 모드와 편집 모드가 같은 창을 씁니다.
/// 저장하기 전에는 자막도 더빙도 바꾸지 않습니다.
struct SpeakerMatchView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app: AppModel?
    @AppStorage("speakerMatch.usesLLM") private var usesLLM = true
    @AppStorage("speakerMatch.usesVision") private var usesVision = true
    /// 토론 영상에서 이 Mac의 모델과 오류율이 같아(27.7% 대 28.9%) 소리를 보내지 않는 쪽을 기본으로 둡니다.
    @AppStorage("speakerMatch.usesVoiceprint") private var usesVoiceprint = false
    /// 비어 있으면 설치된 모델을 알아서 고릅니다.
    @AppStorage("speakerMatch.visionModel") private var visionModel = ""
    @State private var draft: SpeakerDraft
    @State private var showsVoices = false
    @State private var compare: VoiceCompare
    /// 0이면 목소리로 몇 명인지도 정합니다.
    @State private var count: Int
    @State private var original = OriginalVoice()
    private let bank = FaceBankManager.shared

    init(draft: SpeakerDraft, count: Int = 0) {
        _draft = State(initialValue: draft)
        _compare = State(initialValue: VoiceCompare(draft.voiceCast))
        _count = State(initialValue: count)
    }

    private var finder: SpeakerPeopleFinder { draft.finder }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(16)
            Divider()
            Group {
                switch draft.step {
                case .people: people
                case .voices: VoiceCompareView(draft: draft, compare: compare)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(draft.working != nil)
            Divider()
            footer.padding(12)
        }
        .frame(width: 780, height: 660)
        .task { draft.load() }
        .task { await compare.load() }
        // 이름을 쓰는 동안에는 소리를 다시 살피지 않고, 목소리를 고를 때만 맞춥니다.
        .onChange(of: draft.step == .voices ? Self.key(draft.voiceCast) : nil) { _, key in
            if let key, key != Self.key(compare.cast) { compare.adopt(draft.voiceCast) }
        }
        .onChange(of: draft.step) { original.stop(); VoicePreview.shared.stop() }
        .onDisappear { draft.close(); compare.close(); original.stop(); VoicePreview.shared.stop() }
    }

    /// 목소리를 고를 사람이 바뀌었는지 알아봅니다.
    private static func key(_ cast: VoiceCast) -> [String] { cast.speakers.flatMap { [$0.name, "\($0.lines)"] + $0.samples.map(\.id) } }

    // MARK: 위

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("화자 맞추기").font(.title3.weight(.semibold))
                    Text(draft.step == .people ? "말할 때 나온 얼굴과 입 움직임, 목소리로 추정했습니다. 얼굴을 보고 이름을 확인하세요."
                         : "원본 목소리와 더빙 목소리를 번갈아 들어 보고 사람마다 고르세요.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
                Picker("단계", selection: $draft.step) {
                    Text("1. 화자 확인").tag(SpeakerDraft.Step.people)
                    Text("2. 목소리 고르기").tag(SpeakerDraft.Step.voices)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if draft.step == .people, !draft.source.lines.isEmpty { rematching }
        }
    }

    /// 출연자 수를 알려 주고 대사마다 다시 맞춥니다.
    @ViewBuilder private var rematching: some View {
        if let working = draft.working {
            HStack(spacing: 12) {
                ProgressView(value: working.progress) { Text(working.stage).font(.callout) }
                Button("중단", role: .cancel) { draft.stop() }
            }
        } else {
            HStack(spacing: 12) {
                Picker("출연자", selection: $count) {
                    Text("자동").tag(0)
                    ForEach(1...10, id: \.self) { Text("\($0)명").tag($0) }
                }
                .fixedSize()
                .help("영상에서 말하는 사람이 몇 명인지 알면 골라 주세요")
                Button("대사마다 다시 맞추기", systemImage: "person.2.wave.2") {
                    let app = app
                    draft.rematch(count: count == 0 ? nil : count, connect: usesLLM ? app.map { app in { try await SpeakerDraft.editingLLM(app) } } : nil,
                                  judge: usesVision ? FaceJudge.ready(preferring: VisionModel(rawValue: visionModel)) : nil,
                                  voices: usesVoiceprint ? RemoteWorkerPool.shared.voiceprintServer : nil)
                }
                .help("모든 대사의 목소리를 듣고 입 움직임을 견줘, 줄마다 누가 말했는지 다시 정합니다. 저장하기 전에는 자막을 바꾸지 않습니다")
                Toggle("헷갈리는 대사는 AI로 가리기", isOn: $usesLLM)
                    .help("목소리와 얼굴로 가릴 수 없는 대사만 앞뒤 대화와 함께 편집용 AI에 묻습니다. 편집용 AI로 외부 서비스를 골랐다면 그 대사가 그곳으로 전송됩니다")
                Spacer(minLength: 0)
                faceMenu
            }
            if let summary = draft.state.summary { result(summary) }
            ForEach(draft.scores) { score($0) }
            if showsVoices { ForEach(draft.studied?.voices ?? []) { score($0) } }
        }
    }

    /// 얼굴과 목소리 비교는 워커에 모델을 설치했을 때만 쓸 수 있습니다.
    private var faceMenu: some View {
        let installed = VisionModel.allCases.filter { !RemoteWorkerPool.shared.visionServers($0).isEmpty }
        let hears = RemoteWorkerPool.shared.voiceprintServer != nil
        return Menu("얼굴·목소리 비교", systemImage: "person.crop.rectangle.stack") {
            if installed.isEmpty {
                Text("워커 관리에서 얼굴 비교 모델을 설치하면 쓸 수 있습니다")
            } else {
                Toggle("같은 사람의 얼굴은 AI로 합치기", isOn: $usesVision)
                Picker("모델", selection: $visionModel) {
                    Text("자동").tag("")
                    ForEach(installed) { Text($0.title).tag($0.rawValue) }
                }
                if visionModel != VisionModel.gemma.rawValue, !installed.contains(.qwen) { Text("‘자동’은 Qwen3-VL 4B를 씁니다. 워커 관리에서 설치하세요") }
                if visionModel == VisionModel.gemma.rawValue { Text("Gemma 3 4B는 다른 사람도 같은 사람으로 볼 때가 많습니다") }
                Divider()
                Button("이 영상으로 모델 견주기") { draft.compare(FaceJudge.all()) }
                    .disabled(draft.studied?.exam.isEmpty != false)
            }
            Divider()
            if hears {
                Toggle("목소리는 워커의 ReDimNet2로 구별하기", isOn: $usesVoiceprint)
            } else {
                Text("워커 관리에서 ‘목소리 구별’을 설치하면 다른 성문 모델과 견줄 수 있습니다")
            }
            Toggle("성문 모델의 오류율 보기", isOn: $showsVoices)
                .disabled(draft.studied?.voices.isEmpty != false)
            if draft.studied == nil { Text("‘대사마다 다시 맞추기’를 한 뒤에 견줄 수 있습니다") }
        }
        .fixedSize()
        .help("얼굴 검색이 둘로 나눈 같은 사람을 분산 워커의 그림 읽는 모델로 합칩니다. 얼굴 사진과 대사의 소리는 등록한 워커에만 보냅니다")
    }

    private func score(_ score: FaceJudgeScore) -> some View {
        let pace = score.pace.map { String(localized: " · 한 번에 \($0.formatted(.number.precision(.fractionLength(1))))초") } ?? ""
        return VStack(alignment: .leading, spacing: 4) {
            Label("\(score.title): 같은 사람 \(score.same.right)/\(score.same.total) · 다른 사람 \(score.different.right)/\(score.different.total) 맞힘\(pace)", systemImage: "chart.bar")
                .font(.callout.monospacedDigit())
            if let problem = score.problem { warning(verbatim: problem) }
        }
    }

    private func score(_ score: SpeakerDraft.VoiceScore) -> some View {
        Label("\(score.title): 목소리 구별 오류 \(score.rate.formatted(.percent.precision(.fractionLength(1)))) · 입 움직임으로 아는 대사 \(score.lines)줄\(score.isUsed ? String(localized: " · 사용함") : "")", systemImage: "waveform")
            .font(.callout.monospacedDigit())
    }

    private func result(_ summary: SpeakerDraft.Summary) -> some View {
        var parts = [String(localized: "\(summary.people)명"), summary.changed == 0 ? String(localized: "바뀐 줄 없음") : String(localized: "\(summary.changed)줄의 화자를 바로잡음")]
        if summary.asked > 0 { parts.append(summary.joined > 0 ? String(localized: "AI가 같은 얼굴 \(summary.joined)묶음을 합침") : String(localized: "합칠 얼굴 없음")) }
        if summary.reunited > 0 { parts.append(String(localized: "AI가 나뉜 목소리 \(summary.reunited)명을 합침")) }
        if summary.decided > 0 { parts.append(String(localized: "AI가 가린 대사 \(summary.decided)줄")) }
        if summary.unsure > 0 { parts.append(String(localized: "확실하지 않은 대사 \(summary.unsure)줄")) }
        return VStack(alignment: .leading, spacing: 4) {
            Label(parts.joined(separator: " · "), systemImage: "checkmark.circle").font(.callout.monospacedDigit())
            if let note = summary.note { warning(verbatim: note) }
        }
    }

    // MARK: 화자 확인

    @ViewBuilder private var people: some View {
        if draft.speakers.isEmpty {
            ContentUnavailableView("화자가 없습니다", systemImage: "person.wave.2",
                                   description: Text("번역 모드의 화자 메뉴에서 ‘화자 나누기’를 먼저 하세요. 목소리는 다음 단계에서 고를 수 있습니다."))
        } else if draft.working == nil, let progress = finder.progress {
            VStack(spacing: 8) {
                ProgressView(value: progress).frame(width: 280)
                Text("화자마다 대사 몇 줄을 살펴보는 중…").font(.callout).foregroundStyle(.secondary)
            }
        } else {
            List {
                if draft.match?.speakers.speakers.contains(where: { $0.source != nil }) == true {
                    Text("화자 번호는 영상마다 따로 매겨져, 번호가 같아도 영상이 다르면 다른 사람으로 나눠 붙입니다.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(draft.speakers) { row($0).padding(.vertical, 8).alignmentGuide(.listRowSeparatorLeading) { _ in 0 } }
            }
            .listStyle(.inset)
        }
    }

    // MARK: 아래

    private var footer: some View {
        let obstacle = draft.source.dubObstacle(), named = draft.namedCount
        return VStack(alignment: .leading, spacing: 8) {
            if let problem = draft.problem { warning(verbatim: problem) }
            HStack(spacing: 12) {
                Button("되돌리기", systemImage: "arrow.uturn.backward") { draft.undo() }
                    .disabled(!draft.canUndo)
                    .help("이 창에서 마지막에 바꾼 것을 한 단계 되돌립니다")
                Toggle(named == 0 ? "인물 뱅크에 등록" : "\(named)명을 인물 뱅크에 등록", isOn: $draft.registers)
                    .disabled(bank.isLocked)
                    .help(bank.isLocked ? bank.error ?? "" : String(localized: "이름을 적은 사람의 얼굴과 목소리를 이 Mac에 저장해, 다음 영상의 인물 찾기와 더빙, AI 편집 채팅에서 씁니다"))
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("이 창에서 바꾼 것을 모두 버립니다")
                Button("저장하고 더빙") { save(dubbing: true) }
                    .disabled(draft.working != nil || obstacle != nil)
                    .help(obstacle ?? String(localized: "바꾼 것을 저장하고 고른 목소리로 바로 더빙합니다"))
                Button("저장") { save(dubbing: false) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.canSave)
                    .help("바꾼 것을 한 번에 적용합니다. 자막은 ⌘Z로 되돌릴 수 있습니다")
            }
        }
    }

    private func save(dubbing: Bool) {
        let source = draft.source
        guard draft.save() else { return }
        dismiss()
        if dubbing { source.dub() }
    }

    // MARK: 화자 한 명

    private func row(_ speaker: VoiceCast.Speaker) -> some View {
        let name = speaker.name, scanned = draft.state.picked[name].flatMap { id in finder.people.first { $0.id == id } }
        let current = scanned == nil ? draft.face(name) : nil, match = finder.matches[name]
        return HStack(alignment: .top, spacing: 12) {
            picture(scanned?.thumbnailJPEGData ?? current?.jpeg, size: 72)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(speaker.title).font(.headline)
                    Text("\(speaker.lines)줄").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    if scanned != nil { Label("직접 고름", systemImage: "hand.tap").font(.caption).foregroundStyle(.secondary) }
                    if let current { trust(draft.state.chosen[name] != nil ? nil : match?.confidence, current) }
                }
                HStack(spacing: 8) {
                    TextField("인물 이름", text: Binding(get: { draft.state.names[name] ?? "" }, set: { draft.type($0, for: name) }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("\(speaker.title)의 인물 이름")
                    people(name)
                }
                voice(speaker)
                Text(evidence(name, current, match)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                hints(name, current, match)
                others(name, current)
            }
        }
    }

    @ViewBuilder private func trust(_ confidence: SpeakerPeople.Confidence?, _ face: SpeakerPeopleFinder.Face) -> some View {
        switch confidence {
        case nil: Label("직접 고름", systemImage: "hand.tap").font(.caption).foregroundStyle(.secondary)
        case .high: Label("뚜렷함", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
        case .medium: Label("확인 필요", systemImage: "questionmark.circle.fill").font(.caption).foregroundStyle(.orange)
        case .low, .some(.none): Label("불확실", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
        }
    }

    /// 원본 목소리를 듣고 더빙 목소리를 고릅니다.
    private func voice(_ speaker: VoiceCast.Speaker) -> some View {
        let name = speaker.name, voices = draft.state.voices, tone = finder.tones[name], isPlaying = original.playing == name
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button(isPlaying ? "멈춤" : "원본 듣기", systemImage: isPlaying ? "stop.fill" : "play.fill") { original.toggle(speaker) }
                    .disabled(speaker.samples.isEmpty)
                    .help("이 화자가 원본에서 말하는 소리를 듣습니다")
                Text("더빙 목소리").font(.caption).foregroundStyle(.secondary)
                VoicePicker(voice: Binding(get: { voices[name] }, set: { draft.setVoice($0, for: name) }), allowsAutomatic: true)
            }
            .controlSize(.small)
            if let known = draft.registered(name)?.voice {
                if let dubbing = known.dubbing, dubbing != voices[name] {
                    Button("등록한 목소리 쓰기 · \(dubbing.title)") { draft.setVoice(dubbing, for: name) }
                        .controlSize(.small)
                        .help("이 사람을 전에 더빙한 목소리입니다")
                }
                if let tone, !tone.isMixed, let before = known.tone, abs(log2(tone.pitch / before.pitch)) > 0.4 {
                    warning("인물 뱅크에 등록한 목소리(약 \(Int(before.pitch.rounded()))Hz)와 높이가 많이 다릅니다. 같은 사람인지 확인하세요.")
                }
            }
            if let tone, !tone.isMixed, let voice = voices[name], voice.isWoman == tone.isLow {
                HStack(spacing: 8) {
                    warning(tone.isLow ? "원본은 낮은 목소리인데 여성 목소리로 더빙합니다." : "원본은 높은 목소리인데 남성 목소리로 더빙합니다.")
                    Button("원본에 맞추기") {
                        var others = voices
                        others[name] = nil
                        draft.setVoice(EditorDubbing.voices(for: finder.cast.speakers.map(\.name).filter { others[$0] != nil } + [name], chosen: others, tones: [name: tone], among: SpeechVoice.choices)[name], for: name)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func evidence(_ name: String, _ face: SpeakerPeopleFinder.Face?, _ match: SpeakerPeople.Match?) -> String {
        var parts: [String] = []
        if let person = draft.person(name) {
            parts.append(String(localized: "스캔한 인물 ‘\(person.name)’ · \(person.appearances.count)장면에 나옴"))
        }
        if draft.state.picked[name] != nil {
            // 사용자가 고른 인물이라 얼굴로 추정한 근거는 보이지 않습니다.
        } else if let face, let match {
            parts.append(String(localized: "얼굴이 보인 대사 \(match.visible)줄 중 \(face.candidate.lines)줄에 나옴"))
            if face.candidate.isCommon { parts.append(String(localized: "다른 화자가 말할 때도 나옴")) }
            if face.candidate.isTalking { parts.append(String(localized: "입이 움직임")) }
        } else {
            parts.append(String(localized: "말하는 동안 얼굴이 나오지 않음"))
        }
        if let tone = finder.tones[name] {
            parts.append(tone.isLow ? String(localized: "낮은 목소리 약 \(Int(tone.pitch.rounded()))Hz") : String(localized: "높은 목소리 약 \(Int(tone.pitch.rounded()))Hz"))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func hints(_ name: String, _ face: SpeakerPeopleFinder.Face?, _ match: SpeakerPeople.Match?) -> some View {
        if finder.tones[name]?.isMixed == true {
            warning("남녀 목소리가 함께 들립니다. 두 사람이 한 화자로 묶였을 수 있으니 화자를 다시 나눠 보세요.")
        }
        if let other = match?.sameAs {
            HStack(spacing: 8) {
                warning("‘\(other)’와 얼굴과 목소리가 비슷합니다. 같은 사람일 수 있습니다.")
                Button("합치기") { draft.join(name, with: other) }
                .controlSize(.small)
            }
        }
        if let face, let known = draft.name(face), draft.state.names[name] != known, draft.label(name) != known {
            Button("‘\(known)’ 이름 쓰기") { draft.rename(name, to: known) }
                .controlSize(.small)
                .help(face.scanned?.name == known ? "인물 스캔에서 같은 얼굴을 찾았습니다" : "인물 뱅크에서 닮은 사람을 찾았습니다")
        }
        if let heard = draft.sounding(name), draft.finalName(name) != heard.name {
            HStack(spacing: 8) {
                if draft.finalName(name) == nil {
                    Text("인물 뱅크의 ‘\(heard.name)’와 목소리가 같습니다.").font(.caption).foregroundStyle(.secondary)
                } else {
                    warning("목소리는 인물 뱅크의 ‘\(heard.name)’와 같습니다. 같은 사람인지 확인하세요.")
                }
                Button("‘\(heard.name)’ 이름 쓰기") { draft.rename(name, to: heard.name) }.controlSize(.small)
            }
        }
        if let new = draft.changes[name], finder.cast.speakers.contains(where: { $0.name != name && (draft.changes[$0.name] ?? draft.label($0.name)) == new }) {
            Label("이름이 같은 화자와 합쳐집니다.", systemImage: "arrow.triangle.merge").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func warning(_ text: LocalizedStringKey) -> some View { warning(Text(text)) }
    private func warning(verbatim text: String) -> some View { warning(Text(verbatim: text)) }
    private func warning(_ text: Text) -> some View {
        Label { text } icon: { Image(systemName: "exclamationmark.triangle.fill") }.font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }

    /// 다른 얼굴이 맞으면 눌러서 바꿉니다.
    @ViewBuilder private func others(_ name: String, _ current: SpeakerPeopleFinder.Face?) -> some View {
        let rest = (finder.faces[name] ?? []).filter { $0.id != current?.id }
        if !rest.isEmpty {
            HStack(spacing: 8) {
                Text("다른 얼굴").font(.caption).foregroundStyle(.secondary)
                ForEach(rest) { face in
                    Button { draft.choose(face, for: name) } label: { picture(face.jpeg, size: 36) }
                        .buttonStyle(.plain)
                        .help(face.known?.isNamed == true ? "이 얼굴이 화자입니다: \(face.known!.name)" : "이 얼굴이 화자입니다")
                        .accessibilityLabel("이 얼굴이 화자입니다")
                }
            }
        }
    }

    private func people(_ name: String) -> some View {
        let known = bank.bank.sorted().filter(\.isNamed)
        return Menu {
            if !finder.people.isEmpty {
                Section("이 프로젝트의 인물") {
                    ForEach(finder.people) { person in
                        Button {
                            draft.pick(person, for: name)
                        } label: {
                            if let image = person.thumbnailJPEGData.flatMap(NSImage.init(data:)) { Image(nsImage: Self.small(image)) }
                            Text(person.name)
                        }
                    }
                }
            }
            if !known.isEmpty {
                Section("인물 뱅크") { ForEach(known) { person in Button(person.name) { draft.rename(name, to: person.name) } } }
            }
        } label: {
            Label("아는 사람", systemImage: "person.crop.circle.badge.checkmark")
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        .disabled(known.isEmpty && finder.people.isEmpty)
        .help(!finder.people.isEmpty ? "스캔한 인물이나 인물 뱅크에서 고르기" : known.isEmpty ? "인물 뱅크에 이름을 붙인 사람이 없습니다" : "인물 뱅크에서 고르기")
    }

    private static func small(_ image: NSImage) -> NSImage {
        let side = 24.0, scale = side / max(1, min(image.size.width, image.size.height))
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
            return true
        }
    }

    @ViewBuilder private func picture(_ jpeg: Data?, size: CGFloat) -> some View {
        Group {
            if let jpeg, let image = NSImage(data: jpeg) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.45)).foregroundStyle(.tertiary)
                    .frame(width: size, height: size).background(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size * 0.15))
        .accessibilityHidden(true)
    }
}
