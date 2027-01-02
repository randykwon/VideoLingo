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
        for speaker in wanted {
            guard let number = pairs[speaker.name] else { continue }
            if let found = known[number], found.isNamed { result.names[speaker.name] = found.name; continue }
            let own = faces.indices.filter { person[$0] == number && references[$0].sample.thumbnailJPEGData != nil }.sorted { faces[$0].quality > faces[$1].quality }
            guard !own.isEmpty else { continue }
            result.unknown.append(.init(id: speaker.name, lines: speaker.lines, faces: own.prefix(12).map { references[$0] }, video: speaker.samples[0].source.path))
        }
        return result
    }
}

extension EditChat {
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
