import SwiftUI
import VideoLingoCore

/// 화자마다 추정한 인물을 보여 주고, 사용자가 확인한 이름만 자막에 붙입니다. 편집 모드에서는 더빙 목소리도 함께 맞춥니다.
struct SpeakerPeopleView: View {
    /// 사용자가 확인한 결과입니다. 화자 이름이 열쇠입니다.
    struct Choice {
        var names: [String: String] = [:]
        var voices: [String: SpeechVoice] = [:]
        var tones: [String: VoiceTone] = [:]
        /// 이름을 이어받을 스캔한 인물입니다.
        var people: [UUID: String] = [:]
    }
    @Environment(\.dismiss) private var dismiss
    @State private var finder: SpeakerPeopleFinder
    @State private var names: [String: String] = [:]
    @State private var chosen: [String: Int] = [:]
    @State private var remembers = FaceBankManager.shared.autoSaves
    @State private var picked: [String: UUID] = [:]
    @State private var voices: [String: SpeechVoice] = [:]
    @State private var original = OriginalVoice()
    private let bank = FaceBankManager.shared
    /// 편집 모드에서만 있습니다.
    private let match: EditorSpeakerMatch?
    /// 이름을 붙였으면 true입니다.
    private let apply: (Choice) -> Bool
    /// 인물 뱅크에 저장한 뒤 등록한 사람 수를 받습니다.
    private let registered: (Int) -> Void

    init(cast: VoiceCast, apply: @escaping (Choice) -> Bool) {
        self.init(finder: SpeakerPeopleFinder(cast), apply: apply)
    }

    init(finder: SpeakerPeopleFinder, match: EditorSpeakerMatch? = nil, registered: @escaping (Int) -> Void = { _ in }, apply: @escaping (Choice) -> Bool) {
        _finder = State(initialValue: finder)
        _voices = State(initialValue: match?.voices ?? [:])
        self.match = match
        self.apply = apply
        self.registered = registered
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(match == nil ? "화자를 인물과 연결" : "얼굴 · 목소리 · 화자 맞춰 등록").font(.title3.weight(.semibold))
                Text("말할 때 나온 얼굴과 입 움직임, 목소리로 추정했습니다. 얼굴을 보고 이름을 확인하세요.").font(.callout).foregroundStyle(.secondary)
                if let match {
                    if finder.people.isEmpty {
                        Text("인물 스캔 결과가 없어 화자가 말하는 장면의 얼굴만 살펴봅니다.").font(.caption).foregroundStyle(.secondary)
                    }
                    if match.speakers.speakers.contains(where: { $0.source != nil }) {
                        Text("화자 번호는 영상마다 따로 매겨져, 번호가 같아도 영상이 다르면 다른 사람으로 나눠 붙입니다.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            Divider()
            if let progress = finder.progress {
                VStack(spacing: 8) {
                    ProgressView(value: progress).frame(width: 280)
                    Text("화자마다 대사 몇 줄을 살펴보는 중…").font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(finder.cast.speakers) { row($0).padding(.vertical, 8).alignmentGuide(.listRowSeparatorLeading) { _ in 0 } }
                    .listStyle(.inset)
            }
            Divider()
            HStack(spacing: 12) {
                if match != nil {
                    Text(namedCount == 0 ? "이름을 적은 사람만 인물 뱅크에 등록됩니다." : "\(namedCount)명을 등록합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                } else { Toggle("인물 뱅크에 등록", isOn: $remembers)
                    .help("이름을 붙인 사람의 얼굴과 목소리를 이 Mac에 저장해, 다음 영상의 인물 찾기와 더빙, AI 편집 채팅에서 씁니다")
                    .disabled(finder.progress != nil)
                }
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if match != nil {
                    Button("등록 없이 적용") { save(registering: false) }
                        .disabled(finder.progress != nil || !hasChanges)
                        .help("이 프로젝트의 화자 이름과 더빙 목소리만 바꿉니다")
                    Button("인물 뱅크에 등록", systemImage: "person.crop.circle.badge.plus") { save(registering: true) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(finder.progress != nil || namedCount == 0 || bank.isLocked)
                        .help(bank.isLocked ? bank.error ?? "" : String(localized: "이름과 더빙 목소리를 적용하고, 이름을 적은 사람의 얼굴과 목소리를 인물 뱅크에 등록합니다"))
                } else {
                    Button("이름 붙이기") { save(registering: remembers) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(finder.progress != nil || !hasChanges)
                }
            }
            .padding(12)
        }
        .frame(width: 640, height: 600)
        .task {
            await bank.load()
            if finder.progress != nil { await finder.load() }
            suggest()
        }
        .onDisappear { original.stop(); VoicePreview.shared.stop() }
    }

    /// 알아본 사람이 뚜렷할 때만 이름을 미리 채웁니다. 이미 사용자가 이름을 붙인 화자는 건드리지 않습니다.
    private func suggest() {
        for speaker in finder.cast.speakers where names[speaker.name] == nil && SpeakerLines.isGeneric(label(speaker.name)) {
            guard let match = finder.matches[speaker.name], match.confidence >= .medium,
                  let name = finder.faces[speaker.name]?.first.flatMap(self.name) else { continue }
            // 스캔한 인물 하나가 두 화자에 맞으면 합칠지는 사용자가 정합니다.
            if names.values.contains(name) { continue }
            names[speaker.name] = name
        }
        guard match != nil else { return }
        // 인물 뱅크에 등록한 사람은 전에 쓰던 목소리로 더빙합니다.
        for speaker in finder.cast.speakers.map(\.name) where voices[speaker] == nil {
            if let voice = registered(speaker)?.voice?.dubbing { voices[speaker] = voice }
        }
        // 고르지 않은 화자만 원본 목소리에 맞춥니다. 듣지 못한 화자는 자동으로 둡니다.
        let heard = finder.cast.speakers.map(\.name).filter { finder.tones[$0] != nil }
        voices.merge(EditorDubbing.voices(for: heard, chosen: voices, tones: finder.tones)) { old, _ in old }
    }

    /// 이 화자가 인물 뱅크의 누구인지 찾습니다. 이름을 적었으면 이름이 먼저입니다.
    private func registered(_ speaker: String) -> FaceBank.Person? {
        if let name = finalName(speaker) { return bank.bank.person(named: name) }
        guard picked[speaker] == nil, chosen[speaker] != nil || (finder.matches[speaker]?.confidence ?? .none) >= .medium else { return nil }
        return face(speaker)?.known.flatMap { bank.bank[$0.id] }
    }

    /// 사람 이름으로 확인된 화자의 이름입니다. `화자 1`이나 `인물 1`이면 nil입니다.
    private func finalName(_ speaker: String) -> String? {
        let name = changes[speaker] ?? label(speaker)
        return name.isEmpty || SpeakerLines.isGeneric(name) || PersonIndex.isAutomaticName(name) ? nil : name
    }

    /// 등록할 사람 수입니다. 바꿀 것이 없어도 이미 이름이 있는 화자는 등록할 수 있습니다.
    private var namedCount: Int { Set(finder.cast.speakers.compactMap { finalName($0.name) }).count }
    private var hasChanges: Bool { !changes.isEmpty || voices != match?.voices ?? [:] }

    /// 자막에 붙어 있는 화자 표시입니다.
    private func label(_ speaker: String) -> String { match?.speakers.speakers.first { $0.id == speaker }?.label ?? speaker }

    /// 이 얼굴에 권할 이름입니다. 스캔한 인물에 붙인 이름이 먼저이고, 이름이 없으면 `인물 1` 같은 번호로 잇습니다.
    private func name(_ face: SpeakerPeopleFinder.Face) -> String? {
        if let name = face.scanned?.name, !PersonIndex.isAutomaticName(name) { return name }
        return face.known.flatMap { $0.isNamed ? $0.name : nil } ?? face.scanned?.name
    }

    /// 사용자가 고르거나 얼굴로 찾은 스캔 인물입니다.
    private func person(_ speaker: String) -> RecognizedPerson? {
        if let id = picked[speaker] { return finder.people.first { $0.id == id } }
        guard chosen[speaker] != nil || (finder.matches[speaker]?.confidence ?? .none) >= .medium else { return nil }
        return face(speaker)?.scanned
    }

    private var changes: [String: String] {
        names.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { name in !name.value.isEmpty && (name.value != label(name.key) || match?.speakers.speakers.first { $0.id == name.key }?.source != nil) }
    }

    private func face(_ speaker: String) -> SpeakerPeopleFinder.Face? {
        let faces = finder.faces[speaker] ?? []
        guard let id = chosen[speaker] else { return faces.first }
        return faces.first { $0.id == id }
    }

    private func save(registering: Bool) {
        let changes = changes
        var choice = Choice(names: changes, voices: voices, tones: finder.tones)
        for (speaker, name) in changes { if let person = person(speaker) { choice.people[person.id] = name } }
        guard apply(choice) else { return dismiss() }
        if registering { register() }
        dismiss()
    }

    /// 이름을 확인한 사람의 얼굴, 원본 목소리, 더빙 목소리를 인물 뱅크에 남깁니다.
    private func register() {
        // 한 이름으로 합친 화자가 있으면 대사가 많은 쪽의 목소리가 남도록 나중에 넣습니다.
        let speakers = finder.cast.speakers.sorted { $0.lines < $1.lines }
        let entries = speakers.compactMap { speaker -> (FaceBankManager.Registration, RecognizedPerson?)? in
            let id = speaker.name
            guard let name = finalName(id) else { return nil }
            // 추정한 얼굴이 틀린 채 저장되면 다음 영상까지 틀립니다. 뚜렷하거나 사용자가 직접 고른 얼굴만 기억합니다.
            let isSure = chosen[id] != nil || (finder.matches[id]?.confidence ?? .none) >= .medium
            let faces = picked[id] == nil && isSure ? face(id)?.references ?? [] : []
            return (.init(name: name, references: faces, tone: finder.tones[id], dubbing: match == nil ? nil : voices[id],
                          videos: Array(Set(speaker.samples.map(\.source.path))).sorted()), picked[id] == nil ? nil : person(id))
        }
        let samples = match?.faces ?? []
        Task {
            var all: [FaceBankManager.Registration] = []
            for (entry, person) in entries {
                var entry = entry
                if let person { entry.references = await PersonRecognitionService.shared.lookupReferences(person, samples: samples) }
                all.append(entry)
            }
            let count = await FaceBankManager.shared.register(all)
            if count > 0 { registered(count) }
        }
    }

    // MARK: 화자 한 명

    private func row(_ speaker: VoiceCast.Speaker) -> some View {
        let name = speaker.name, scanned = picked[name].flatMap { id in finder.people.first { $0.id == id } }
        let current = scanned == nil ? face(name) : nil, match = finder.matches[name]
        return HStack(alignment: .top, spacing: 12) {
            picture(scanned?.thumbnailJPEGData ?? current?.jpeg, size: 72)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(speaker.title).font(.headline)
                    Text("\(speaker.lines)줄").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    if scanned != nil { Label("직접 고름", systemImage: "hand.tap").font(.caption).foregroundStyle(.secondary) }
                    if let current { trust(chosen[name] != nil ? nil : match?.confidence, current) }
                }
                HStack(spacing: 8) {
                    TextField("인물 이름", text: Binding(get: { names[name] ?? "" }, set: { names[name] = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("\(speaker.title)의 인물 이름")
                    people(name)
                }
                if self.match != nil { voice(speaker) }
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
        let name = speaker.name, tone = finder.tones[name], isPlaying = original.playing == name
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button(isPlaying ? "멈춤" : "원본 듣기", systemImage: isPlaying ? "stop.fill" : "play.fill") { original.toggle(speaker) }
                    .disabled(speaker.samples.isEmpty)
                    .help("이 화자가 원본에서 말하는 소리를 듣습니다")
                Text("더빙 목소리").font(.caption).foregroundStyle(.secondary)
                VoicePicker(voice: Binding(get: { voices[name] }, set: { voices[name] = $0 }), allowsAutomatic: true)
            }
            .controlSize(.small)
            if let known = registered(name)?.voice {
                if let dubbing = known.dubbing, dubbing != voices[name] {
                    Button("등록한 목소리 쓰기 · \(dubbing.title)") { voices[name] = dubbing }
                        .controlSize(.small)
                        .help("이 사람을 전에 더빙한 목소리입니다")
                }
                if let tone, !tone.isMixed, let before = known.tone, abs(log2(tone.pitch / before.pitch)) > 0.4 {
                    warning("인물 뱅크에 등록한 목소리(약 \(Int(before.pitch.rounded()))Hz)와 높이가 많이 다릅니다. 같은 사람인지 확인하세요.")
                }
            }
            if let tone, !tone.isMixed, let voice = voices[name], (voice.base == .man) != tone.isLow {
                HStack(spacing: 8) {
                    warning(tone.isLow ? "원본은 낮은 목소리인데 여성 목소리로 더빙합니다." : "원본은 높은 목소리인데 남성 목소리로 더빙합니다.")
                    Button("원본에 맞추기") {
                        var others = voices
                        others[name] = nil
                        voices[name] = EditorDubbing.voices(for: finder.cast.speakers.map(\.name).filter { others[$0] != nil } + [name], chosen: others, tones: [name: tone])[name]
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func evidence(_ name: String, _ face: SpeakerPeopleFinder.Face?, _ match: SpeakerPeople.Match?) -> String {
        var parts: [String] = []
        if let person = person(name) {
            parts.append(String(localized: "스캔한 인물 ‘\(person.name)’ · \(person.appearances.count)장면에 나옴"))
        }
        if picked[name] != nil {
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
                Button("합치기") {
                    let shared = changes[other] ?? self.match?.speakers.names(changes)[other] ?? other
                    // 여러 영상에 같은 번호가 있으면 상대에게도 이름을 적어야 같은 사람으로 남습니다.
                    if shared != other, changes[other] == nil { names[other] = shared }
                    names[name] = shared
                }
                .controlSize(.small)
            }
        }
        if let face, let known = self.name(face), names[name] != known, label(name) != known {
            Button("‘\(known)’ 이름 쓰기") { names[name] = known }
                .controlSize(.small)
                .help(face.scanned?.name == known ? "인물 스캔에서 같은 얼굴을 찾았습니다" : "인물 뱅크에서 닮은 사람을 찾았습니다")
        }
        if let new = changes[name], finder.cast.speakers.contains(where: { $0.name != name && (changes[$0.name] ?? label($0.name)) == new }) {
            Label("이름이 같은 화자와 합쳐집니다.", systemImage: "arrow.triangle.merge").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func warning(_ text: LocalizedStringKey) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }

    /// 다른 얼굴이 맞으면 눌러서 바꿉니다.
    @ViewBuilder private func others(_ name: String, _ current: SpeakerPeopleFinder.Face?) -> some View {
        let rest = (finder.faces[name] ?? []).filter { $0.id != current?.id }
        if !rest.isEmpty {
            HStack(spacing: 8) {
                Text("다른 얼굴").font(.caption).foregroundStyle(.secondary)
                ForEach(rest) { face in
                    Button { choose(face, for: name, instead: current) } label: { picture(face.jpeg, size: 36) }
                        .buttonStyle(.plain)
                        .help(face.known?.isNamed == true ? "이 얼굴이 화자입니다: \(face.known!.name)" : "이 얼굴이 화자입니다")
                        .accessibilityLabel("이 얼굴이 화자입니다")
                }
            }
        }
    }

    private func choose(_ face: SpeakerPeopleFinder.Face, for name: String, instead old: SpeakerPeopleFinder.Face?) {
        chosen[name] = face.id
        let before = picked.removeValue(forKey: name).flatMap { id in finder.people.first { $0.id == id }?.name } ?? old.flatMap(self.name)
        // 앞 얼굴에서 온 이름은 새 얼굴의 이름으로 바꾸고, 직접 쓴 이름은 둡니다.
        let typed = names[name] ?? ""
        if typed.isEmpty || typed == before { names[name] = self.name(face) ?? "" }
    }

    private func people(_ name: String) -> some View {
        let known = bank.bank.sorted().filter(\.isNamed)
        return Menu {
            if !finder.people.isEmpty {
                Section("이 프로젝트의 인물") {
                    ForEach(finder.people) { person in
                        Button {
                            picked[name] = person.id
                            chosen[name] = nil
                            names[name] = person.name
                        } label: {
                            if let image = person.thumbnailJPEGData.flatMap(NSImage.init(data:)) { Image(nsImage: Self.small(image)) }
                            Text(person.name)
                        }
                    }
                }
            }
            if !known.isEmpty {
                Section("인물 뱅크") { ForEach(known) { person in Button(person.name) { names[name] = person.name } } }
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
