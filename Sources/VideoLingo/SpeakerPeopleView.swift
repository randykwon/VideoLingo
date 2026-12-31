import SwiftUI
import VideoLingoCore

/// 화자마다 추정한 인물을 보여 주고, 사용자가 확인한 이름만 자막에 붙입니다.
struct SpeakerPeopleView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var finder: SpeakerPeopleFinder
    @State private var names: [String: String] = [:]
    @State private var chosen: [String: Int] = [:]
    @State private var remembers = FaceBankManager.shared.autoSaves
    private let bank = FaceBankManager.shared
    /// 이름을 붙였으면 true입니다.
    private let apply: ([String: String]) -> Bool

    init(cast: VoiceCast, apply: @escaping ([String: String]) -> Bool) {
        self.init(finder: SpeakerPeopleFinder(cast), apply: apply)
    }

    init(finder: SpeakerPeopleFinder, apply: @escaping ([String: String]) -> Bool) {
        _finder = State(initialValue: finder)
        self.apply = apply
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("화자를 인물과 연결").font(.title3.weight(.semibold))
                Text("말할 때 나온 얼굴과 입 움직임, 목소리로 추정했습니다. 얼굴을 보고 이름을 확인하세요.").font(.callout).foregroundStyle(.secondary)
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
                Toggle("얼굴 뱅크에 기억", isOn: $remembers)
                    .help("이름을 붙인 얼굴을 이 Mac에 저장해 다음 영상에서 알아봅니다")
                    .disabled(finder.progress != nil)
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("이름 붙이기") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(changes.isEmpty)
            }
            .padding(12)
        }
        .frame(width: 640, height: 600)
        .task {
            if finder.progress != nil { await finder.load() }
            suggest()
        }
    }

    /// 알아본 사람이 뚜렷할 때만 이름을 미리 채웁니다. 이미 사용자가 이름을 붙인 화자는 건드리지 않습니다.
    private func suggest() {
        for speaker in finder.cast.speakers where names[speaker.name] == nil && SpeakerLines.isGeneric(speaker.name) {
            guard let match = finder.matches[speaker.name], match.confidence >= .medium,
                  let known = finder.faces[speaker.name]?.first?.known, known.isNamed else { continue }
            names[speaker.name] = known.name
        }
    }

    private var changes: [String: String] {
        names.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty && $0.value != $0.key }
    }

    private func face(_ speaker: String) -> SpeakerPeopleFinder.Face? {
        let faces = finder.faces[speaker] ?? []
        guard let id = chosen[speaker] else { return faces.first }
        return faces.first { $0.id == id }
    }

    private func save() {
        let changes = changes
        guard apply(changes) else { return dismiss() }
        if remembers {
            let video = finder.cast.speakers.lazy.flatMap(\.samples).first?.source.path ?? ""
            // 추정한 얼굴이 틀린 채 저장되면 다음 영상까지 틀립니다. 뚜렷하거나 사용자가 직접 고른 얼굴만 기억합니다.
            let faces = changes.compactMap { speaker, name -> (String, [PersonRecognitionService.Reference])? in
                guard chosen[speaker] != nil || (finder.matches[speaker]?.confidence ?? .none) >= .medium, let face = face(speaker) else { return nil }
                return (name, face.references)
            }
            Task { for (name, references) in faces { await FaceBankManager.shared.remember(references, name: name, video: video) } }
        }
        dismiss()
    }

    // MARK: 화자 한 명

    private func row(_ speaker: VoiceCast.Speaker) -> some View {
        let name = speaker.name, current = face(name), match = finder.matches[name]
        return HStack(alignment: .top, spacing: 12) {
            picture(current?.jpeg, size: 72)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(speaker.title).font(.headline)
                    Text("\(speaker.lines)줄").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    if let current { trust(chosen[name] != nil ? nil : match?.confidence, current) }
                }
                HStack(spacing: 8) {
                    TextField("인물 이름", text: Binding(get: { names[name] ?? "" }, set: { names[name] = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("\(speaker.title)의 인물 이름")
                    people(name)
                }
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

    private func evidence(_ name: String, _ face: SpeakerPeopleFinder.Face?, _ match: SpeakerPeople.Match?) -> String {
        var parts: [String] = []
        if let face, let match {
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
                Button("합치기") { names[name] = changes[other] ?? other }.controlSize(.small)
            }
        }
        if let known = face?.known, known.isNamed, names[name] != known.name, name != known.name {
            Button("‘\(known.name)’ 이름 쓰기") { names[name] = known.name }
                .controlSize(.small)
                .help("얼굴 뱅크에서 닮은 사람을 찾았습니다")
        }
        if let new = changes[name], finder.cast.speakers.contains(where: { $0.name != name && (changes[$0.name] ?? $0.name) == new }) {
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
        // 앞 얼굴에서 온 이름은 새 얼굴의 이름으로 바꾸고, 직접 쓴 이름은 둡니다.
        let typed = names[name] ?? ""
        if typed.isEmpty || typed == old?.known?.name { names[name] = face.known?.name ?? "" }
    }

    private func people(_ name: String) -> some View {
        let known = bank.bank.sorted().filter(\.isNamed)
        return Menu {
            ForEach(known) { person in Button(person.name) { names[name] = person.name } }
        } label: {
            Label("아는 사람", systemImage: "person.crop.circle.badge.checkmark")
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        .disabled(known.isEmpty)
        .help(known.isEmpty ? "얼굴 뱅크에 이름을 붙인 사람이 없습니다" : "얼굴 뱅크에서 고르기")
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
