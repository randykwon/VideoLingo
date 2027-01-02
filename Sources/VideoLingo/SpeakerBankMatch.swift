import SwiftUI
import VideoLingoCore

/// 뱅크에 없어 이름을 모르는 화자입니다.
struct UnknownSpeaker: Identifiable {
    /// 자막의 화자 표시입니다.
    let id: String
    let lines: Int
    /// 말할 때 본 얼굴이고, 잘 나온 것이 앞입니다.
    let faces: [PersonRecognitionService.Reference]
    let video: String
}

/// 화자마다 대사 마흔 줄쯤에서 입이 움직이는 얼굴을 보고 얼굴 뱅크의 누구인지 찾습니다. 영상과 뱅크는 읽기만 합니다.
@MainActor
enum SpeakerBankMatch {
    struct Result {
        /// 화자 → 뱅크에 등록한 이름
        var names: [String: String] = [:]
        var unknown: [UnknownSpeaker] = []
    }

    private typealias Shot = [(PersonRecognitionService.Reference, Double?)]

    static func run(_ cast: VoiceCast, progress: @escaping @MainActor (Double) -> Void) async -> Result {
        let wanted = cast.speakers.filter { SpeakerLines.isGeneric($0.name) }
        let samples = wanted.flatMap { speaker in speaker.samples.map { (speaker: speaker.name, sample: $0) } }
        guard !samples.isEmpty else { return Result() }
        await FaceBankManager.shared.load()
        let videos = Set(samples.map(\.sample.source)), lanes = 3
        let frames = Dictionary(uniqueKeysWithValues: videos.map { url in (url, (0..<lanes).map { _ in SpeechFrames(url) }) })
        var shots = [Shot?](repeating: nil, count: samples.count), done = 0
        await withTaskGroup(of: (Int, Shot?).self) { group in
            var next = 0
            func add(_ lane: Int) {
                guard next < samples.count, !Task.isCancelled else { return }
                let index = next, sample = samples[index].sample, reader = frames[sample.source]![lane]
                next += 1
                group.addTask { (index * lanes + lane, await reader.shot(from: sample.start, to: sample.end)) }
            }
            for lane in 0..<lanes { add(lane) }
            for await (key, shot) in group {
                shots[key / lanes] = shot
                done += 1
                progress(Double(done) / Double(samples.count))
                add(key % lanes)
            }
        }
        guard !Task.isCancelled else { return Result() }

        // 같은 사람의 얼굴을 묶고, 묶음마다 뱅크에서 찾습니다. 각도가 달라 나뉜 묶음도 뱅크의 한 사람이면 하나로 봅니다.
        var faces: [CastEngine.Face] = [], references: [PersonRecognitionService.Reference] = []
        for (line, shot) in shots.enumerated() {
            for (reference, lips) in shot ?? [] {
                faces.append(.init(line: line, embedding: reference.sample.embedding, quality: reference.sample.captureQuality, lips: lips))
                references.append(reference)
            }
        }
        guard let backend = references.first?.backend else { return Result() }
        let shown = faces, threshold = FaceBank.grouping(backend)
        let groups = await Task.detached { CastEngine.faceGroups(shown, threshold: threshold) }.value
        var person = [Int](repeating: 0, count: faces.count), known: [Int: FaceBank.Person] = [:], first: [UUID: Int] = [:]
        for (number, group) in groups.enumerated() {
            var number = number
            if let found = await FaceBankManager.shared.person(like: group.map { references[$0] }) {
                number = first[found.id] ?? number
                first[found.id] = number
                known[number] = found
            }
            for face in group { person[face] = number }
        }
        let byLine = Dictionary(grouping: faces.indices) { faces[$0].line }
        let pairs = SpeakerBank.pair(byLine.map { line, all in .init(speaker: samples[line].speaker, faces: all.map { (person[$0], faces[$0].lips) }) })

        var result = Result()
        let taken = Set(pairs.values.compactMap { known[$0]?.name })
        let voices = await Self.sounding(wanted.filter { speaker in pairs[speaker.name].flatMap { known[$0] } == nil }, except: taken)
        for speaker in wanted {
            // 얼굴이 안 보이거나 모르는 얼굴이어도 목소리가 등록한 사람과 뚜렷하게 같으면 그 사람입니다.
            if let name = voices[speaker.name] { result.names[speaker.name] = name; continue }
            guard let number = pairs[speaker.name] else { continue }
            if let found = known[number], found.isNamed { result.names[speaker.name] = found.name; continue }
            let own = faces.indices.filter { person[$0] == number && references[$0].sample.thumbnailJPEGData != nil }.sorted { faces[$0].quality > faces[$1].quality }
            guard !own.isEmpty else { continue }
            result.unknown.append(.init(id: speaker.name, lines: speaker.lines, faces: own.prefix(12).map { references[$0] }, video: speaker.samples[0].source.path))
        }
        return result
    }

    /// 성문으로 찾은 사람입니다. 두 화자가 같은 사람으로 나오면 둘 다 정하지 않습니다.
    private static func sounding(_ speakers: [VoiceCast.Speaker], except taken: Set<String>) async -> [String: String] {
        let bank = FaceBankManager.shared.bank
        guard VoicePrints.isReady, bank.people.contains(where: { $0.isNamed && $0.voice?.prints?[VoicePrints.model] != nil }) else { return [:] }
        var found: [String: String] = [:]
        for speaker in speakers {
            let samples = SpeakerPeopleFinder.spread(speaker.samples.filter { $0.end - $0.start >= 1.5 }).prefix(12)
            var prints: [[Float]] = []
            for (source, own) in Dictionary(grouping: samples, by: \.source) {
                prints += ((try? await VoicePrints.shared.prints(of: source, spans: own.map { ($0.start, $0.end) }) { _ in }) ?? []).filter { !$0.isEmpty }
            }
            guard !Task.isCancelled else { return [:] }
            guard prints.count >= 3, let center = FaceBank.center(prints), let person = bank.person(soundingLike: [VoicePrints.model: center]), !taken.contains(person.name) else { continue }
            found[speaker.name] = person.name
        }
        let count = Dictionary(found.values.map { ($0, 1) }, uniquingKeysWith: +)
        return found.filter { count[$0.value] == 1 }
    }
}

extension EditChat {
    /// 인물 위키를 부르는 말을 처리합니다.
    func run(_ command: PeopleWikiCommand, editor: VideoEditorModel, app: AppModel) {
        let manager = PeopleWikiManager.shared
        manager.app = app
        switch command {
        case .collect(let query):
            manager.request = command
            say(query.isEmpty ? "인물 위키를 열었습니다. 찾을 영상을 적어 주세요." : "인물 위키에서 ‘\(query)’ 영상을 찾고 있습니다. 영상을 고르면 말하는 사람을 모아 보여 드립니다. 이름을 확인한 사람만 저장합니다.")
        case .open(let name):
            manager.request = command
            say(name.map { "인물 위키에서 ‘\($0)’을(를) 찾아 열었습니다." } ?? "인물 위키를 열었습니다.")
        case .insert(let name):
            Task {
                await manager.load()
                guard let person = manager.wiki.person(called: name, in: manager.bank.bank) else { return say("인물 위키에 ‘\(name)’이(가) 없거나 같은 이름이 둘 이상입니다.") }
                guard let clip = manager.wiki[person.id].clips.first(where: { FileManager.default.fileExists(atPath: manager.video($0.id).path) }) else { return say("‘\(person.name)’의 저장한 영상이 없습니다. ‘유튜브에서 \(person.name) 나온 인물 수집해줘’라고 하면 모을 수 있습니다.") }
                manager.insert([clip], name: person.name, into: editor)
                say("‘\(person.name)’의 \(Int((clip.end - clip.start).rounded()))초 클립을 재생 위치에 넣었습니다. ⌘Z로 되돌릴 수 있습니다." + (clip.text.isEmpty ? "" : "\n“\(clip.text)”"))
            }
        }
    }

    /// 모르는 화자의 이름을 자막과 더빙에 적고 얼굴 뱅크에 저장합니다. 다음 영상부터 알아봅니다.
    func name(_ speaker: UnknownSpeaker, as raw: String, in editor: VideoEditorModel) async {
        let name = FaceBank.cleanName(SpeakerLabelRewriter.sanitizedSpeakerName(raw))
        guard !name.isEmpty, unknownSpeakers.contains(where: { $0.id == speaker.id }), !busy else { return }
        let speakers = EditorSpeakers(editor.project), voice = editor.project.dubbing?.voices[speaker.id], tone = editor.project.dubbing?.tones?[speaker.id]
        unknownSpeakers.removeAll { $0.id == speaker.id }
        let next = speakers.applying(names: [speaker.id: name], to: editor.project)
        if next != editor.project, !editor.commitProject(next, rebuildComposition: false) {
            unknownSpeakers.append(speaker)
            return say("자막의 이름을 바꾸지 못했습니다. \(editor.statusMessage)")
        }
        // 이미 목소리를 정해 둔 사람이면 그 목소리를 지킵니다.
        let bank = FaceBankManager.shared
        await bank.load()
        let count = await bank.register([.init(name: name, references: speaker.faces, tone: tone, dubbing: bank.bank.person(named: name)?.voice?.dubbing == nil ? voice : nil, videos: [speaker.video])])
        say("‘\(speaker.id)’을(를) ‘\(name)’(으)로 바꿨습니다." + (count > 0 ? " 얼굴 뱅크에도 저장해, 다음 영상부터 알아보고 같은 목소리로 더빙합니다." : " 얼굴 뱅크에는 저장하지 못했습니다."))
    }
}

/// 더빙을 마친 뒤 이름을 모르는 사람을 얼굴과 함께 물어봅니다.
struct UnknownSpeakerCards: View {
    let chat: EditChat
    let editor: VideoEditorModel
    @State private var names: [String: String] = [:]

    var body: some View {
        if !chat.unknownSpeakers.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("이 사람은 누구인가요?").font(.headline)
                    Spacer(minLength: 8)
                    Button("나중에") { chat.unknownSpeakers = [] }.buttonStyle(.borderless).controlSize(.small)
                }
                ForEach(chat.unknownSpeakers) { speaker in
                    HStack(spacing: 8) {
                        if let data = speaker.faces.first?.sample.thumbnailJPEGData, let image = NSImage(data: data) {
                            Image(nsImage: image).resizable().scaledToFill().frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityLabel("\(speaker.id)의 얼굴")
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(speaker.id) · 대사 \(speaker.lines)줄").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            TextField("이름", text: Binding { names[speaker.id] ?? "" } set: { names[speaker.id] = $0 })
                                .textFieldStyle(.roundedBorder).onSubmit { save(speaker) }
                        }
                        Button("저장") { save(speaker) }
                            .disabled(chat.busy || (names[speaker.id] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                Text("저장하면 얼굴 뱅크에 등록해 다음 영상부터 알아봅니다.").font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func save(_ speaker: UnknownSpeaker) {
        guard let name = names.removeValue(forKey: speaker.id) else { return }
        Task { await chat.name(speaker, as: name, in: editor) }
    }
}
