import SwiftUI
import VideoLingoCore

/// 화자 맞추기 창이 다루는 내용입니다. 번역 모드와 편집 모드가 저마다 만들어 주고, 창은 어느 쪽인지 몰라도 됩니다.
@MainActor struct SpeakerSource {
    struct Line {
        let url: URL
        let start, end: Double
        let text: String
        /// 화자 목록의 이름과 같습니다.
        let speaker: String
    }
    /// 얼굴과 목소리를 살펴볼 화자와 대사입니다.
    var people: VoiceCast
    /// 더빙이 읽을 대사입니다. 화자가 없는 대사도 있습니다.
    var voices: VoiceCast
    /// 편집 모드에서만 있습니다.
    var match: EditorSpeakerMatch?
    var lines: [Line] = []
    /// 창을 열 때 골라 둔 더빙 목소리입니다.
    var chosen: [String: SpeechVoice] = [:]
    /// 줄마다 화자를 다시 정한 내용입니다. 저장하기 전에는 자막을 바꾸지 않습니다.
    var assign: ([Int: String]) -> SpeakerSource? = { _ in nil }
    /// 저장하지 못했으면 까닭을 돌려줍니다.
    var save: (SpeakerDraft.Choice) -> String? = { _ in nil }
    var dub: () -> Void = {}
    /// 더빙할 수 없는 까닭입니다.
    var dubObstacle: () -> String? = { nil }
    var registered: (Int) -> Void = { _ in }
}

/// 저장하기 전의 화자 정리입니다. 저장하면 한 번에 적용하고, 취소하면 아무것도 바꾸지 않습니다.
@MainActor @Observable
final class SpeakerDraft: Identifiable {
    enum Step: Int, CaseIterable { case people, voices }

    /// 사용자가 확인한 결과입니다. 화자 이름이 열쇠입니다.
    struct Choice {
        var names: [String: String] = [:]
        var voices: [String: SpeechVoice] = [:]
        var tones: [String: VoiceTone] = [:]
        /// 이름을 이어받을 스캔한 인물입니다.
        var people: [UUID: String] = [:]
        /// 같은 사람으로 확인해 합칠 스캔 인물입니다.
        var joins: [FaceMerge.Join] = []
    }

    /// 대사마다 다시 맞춘 결과입니다.
    struct Summary: Equatable {
        var people = 0
        var changed = 0
        /// AI가 대화 흐름으로 가린 줄입니다.
        var decided = 0
        /// AI에 물어본 얼굴 짝과, 같은 사람이라 합친 얼굴 묶음 수입니다.
        var asked = 0
        var joined = 0
        /// 목소리가 둘로 나뉘었다고 AI가 답해 합친 사람 수입니다.
        var reunited = 0
        var unsure = 0
        var note: String?
    }

    struct State {
        var source: SpeakerSource
        var finder: SpeakerPeopleFinder
        var names: [String: String] = [:]
        var chosen: [String: Int] = [:]
        var picked: [String: UUID] = [:]
        var voices: [String: SpeechVoice] = [:]
        /// 화자마다의 성문입니다. 대사마다 다시 맞춘 뒤에만 있습니다.
        var prints: [String: [String: [Float]]] = [:]
        var summary: Summary?
        var isReassigned = false
        var joins: [FaceMerge.Join] = []
    }

    struct VoiceScore: Identifiable, Equatable {
        let title: String
        let rate: Double
        let lines: Int
        let isUsed: Bool
        var id: String { title }
    }

    /// 마지막으로 살펴본 얼굴입니다. 모델을 견줄 때 다시 씁니다.
    struct Studied {
        let faces: [CastEngine.Face]
        let jpegs: [Data?]
        let groups: [[Int]]
        /// 입 움직임으로 말한 사람을 아는 대사에서 성문 모델마다 틀리는 비율입니다.
        var voices: [VoiceScore] = []
        var exam: [FaceMerge.Exam] { FaceMerge.exam(faces, groups: groups) }
    }

    let id = UUID()
    var step: Step
    var registers: Bool
    private(set) var state: State
    private(set) var problem: String?
    /// 다시 맞추는 동안의 할 일과 진행 정도입니다.
    private(set) var working: (stage: String, progress: Double)?
    private(set) var studied: Studied?
    private(set) var scores: [FaceJudgeScore] = []
    private var history: [State] = []
    @ObservationIgnored private var typing: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let opened: [String: SpeechVoice]
    private let bank = FaceBankManager.shared

    init(_ source: SpeakerSource, step: Step = .people, registers: Bool = FaceBankManager.shared.autoSaves, finder: SpeakerPeopleFinder? = nil) {
        self.step = step
        self.registers = registers
        opened = source.chosen
        state = State(source: source, finder: finder ?? SpeakerPeopleFinder(source.people, people: source.match?.people ?? []), voices: source.chosen)
    }

    var source: SpeakerSource { state.source }
    var finder: SpeakerPeopleFinder { state.finder }
    var match: EditorSpeakerMatch? { state.source.match }
    var speakers: [VoiceCast.Speaker] { finder.cast.speakers }

    // MARK: 되돌리기

    var canUndo: Bool { !history.isEmpty && working == nil }

    func undo() {
        guard canUndo, let last = history.popLast() else { return }
        typing = nil
        problem = nil
        state = last
        if finder.progress != nil { load() }
    }

    private func remember() {
        typing = nil
        problem = nil
        history.append(state)
        if history.count > 50 { history.removeFirst() }
    }

    // MARK: 살펴보기

    /// 얼굴과 목소리를 살펴보고 뚜렷한 것만 미리 채웁니다.
    func load() {
        let finder = finder
        task?.cancel()
        task = Task {
            await bank.load()
            if finder.progress != nil { await finder.load() }
            guard !Task.isCancelled, finder === self.finder else { return }
            suggest()
        }
    }

    func waitUntilLoaded() async { await task?.value }

    func close() { task?.cancel() }

    /// 알아본 사람이 뚜렷할 때만 이름을 미리 채웁니다. 이미 사용자가 이름을 붙인 화자는 건드리지 않습니다.
    private func suggest() {
        for speaker in speakers.map(\.name) where state.names[speaker] == nil && SpeakerLines.isGeneric(label(speaker)) {
            guard let match = finder.matches[speaker], match.confidence >= .medium,
                  let name = finder.faces[speaker]?.first.flatMap(self.name) else { continue }
            // 스캔한 인물 하나가 두 화자에 맞으면 합칠지는 사용자가 정합니다.
            if state.names.values.contains(name) { continue }
            state.names[speaker] = name
        }
        // 화면에 얼굴이 나오지 않는 화자는 인물 뱅크의 성문으로 알아봅니다. 얼굴이 보이는 화자는 권하기만 합니다.
        for speaker in speakers.map(\.name) where state.names[speaker] == nil && SpeakerLines.isGeneric(label(speaker)) && (finder.faces[speaker] ?? []).isEmpty {
            if let name = sounding(speaker)?.name, !state.names.values.contains(name) { state.names[speaker] = name }
        }
        // 인물 뱅크에 등록한 사람은 전에 쓰던 목소리로 더빙합니다.
        for speaker in speakers.map(\.name) where state.voices[speaker] == nil {
            if let voice = registered(speaker)?.voice?.dubbing { state.voices[speaker] = voice }
        }
        // 고르지 않은 화자만 원본 목소리에 맞춥니다. 듣지 못한 화자는 자동으로 둡니다.
        let heard = speakers.map(\.name).filter { finder.tones[$0] != nil }
        state.voices.merge(EditorDubbing.voices(for: heard, chosen: state.voices, tones: finder.tones, among: SpeechVoice.choices)) { old, _ in old }
    }

    // MARK: 읽기

    /// 자막에 붙어 있는 화자 표시입니다.
    func label(_ speaker: String) -> String { match?.speakers.speakers.first { $0.id == speaker }?.label ?? speaker }

    /// 이 얼굴에 권할 이름입니다. 스캔한 인물에 붙인 이름이 먼저이고, 이름이 없으면 `인물 1` 같은 번호로 잇습니다.
    func name(_ face: SpeakerPeopleFinder.Face) -> String? {
        if let name = face.scanned?.name, !PersonIndex.isAutomaticName(name) { return name }
        return face.known.flatMap { $0.isNamed ? $0.name : nil } ?? face.scanned?.name
    }

    /// 이 화자가 인물 뱅크의 누구인지 찾습니다. 이름을 적었으면 이름이 먼저입니다.
    func registered(_ speaker: String) -> FaceBank.Person? {
        if let name = finalName(speaker) { return bank.bank.person(named: name) }
        guard state.picked[speaker] == nil, state.chosen[speaker] != nil || (finder.matches[speaker]?.confidence ?? .none) >= .medium else { return nil }
        return face(speaker)?.known.flatMap { bank.bank[$0.id] }
    }

    /// 인물 뱅크에서 이 화자와 목소리가 같은 사람입니다.
    func sounding(_ speaker: String) -> FaceBank.Person? { state.prints[speaker].flatMap { bank.bank.person(soundingLike: $0) } }

    /// 사람 이름으로 확인된 화자의 이름입니다. `화자 1`이나 `인물 1`이면 nil입니다.
    func finalName(_ speaker: String) -> String? {
        let name = changes[speaker] ?? label(speaker)
        return name.isEmpty || SpeakerLines.isGeneric(name) || PersonIndex.isAutomaticName(name) ? nil : name
    }

    /// 등록할 사람 수입니다. 바꿀 것이 없어도 이미 이름이 있는 화자는 등록할 수 있습니다.
    var namedCount: Int { Set(speakers.compactMap { finalName($0.name) }).count }
    var hasChanges: Bool { state.isReassigned || !state.joins.isEmpty || !changes.isEmpty || state.voices != opened }
    var canRegister: Bool { registers && namedCount > 0 && !bank.isLocked && finder.progress == nil }
    var canSave: Bool { working == nil && (hasChanges || canRegister) }

    var changes: [String: String] {
        state.names.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { name in
            !name.value.isEmpty && (name.value != label(name.key) || match?.speakers.speakers.first { $0.id == name.key }?.source != nil)
        }
    }

    /// 사용자가 고르거나 얼굴로 찾은 스캔 인물입니다.
    func person(_ speaker: String) -> RecognizedPerson? {
        if let id = state.picked[speaker] { return finder.people.first { $0.id == id } }
        guard state.chosen[speaker] != nil || (finder.matches[speaker]?.confidence ?? .none) >= .medium else { return nil }
        return face(speaker)?.scanned
    }

    func face(_ speaker: String) -> SpeakerPeopleFinder.Face? {
        let faces = finder.faces[speaker] ?? []
        guard let id = state.chosen[speaker] else { return faces.first }
        return faces.first { $0.id == id }
    }

    /// 저장했을 때 붙을 이름입니다. 같은 이름을 준 화자는 한 사람입니다.
    private var resolved: [String: String] {
        if let match { return match.speakers.names(changes) }
        return changes
    }

    /// 목소리를 고를 사람들입니다. 합친 화자는 한 사람으로 보입니다.
    var voiceCast: VoiceCast {
        let names = resolved
        var order: [String] = [], groups: [String: [VoiceCast.Speaker]] = [:]
        for speaker in source.voices.speakers {
            let name = names[speaker.name] ?? speaker.name
            if groups[name] == nil { order.append(name) }
            groups[name, default: []].append(speaker)
        }
        return VoiceCast(speakers: order.map { name in
            let all = groups[name]!
            return .init(name: name, lines: all.reduce(0) { $0 + $1.lines }, samples: Array(all.flatMap(\.samples).prefix(3)))
        }, language: source.voices.language)
    }

    /// 이 이름으로 묶인 화자들입니다.
    private func members(_ name: String) -> [String] {
        let names = resolved
        return source.voices.speakers.map(\.name).filter { (names[$0] ?? $0) == name }
    }

    /// 합친 화자들의 목소리가 다르면 대사가 많은 쪽을 따릅니다.
    func voice(ofPerson name: String) -> SpeechVoice? {
        let lines = Dictionary(source.voices.speakers.map { ($0.name, $0.lines) }) { first, _ in first }
        return members(name).sorted { (lines[$1] ?? 0, $0) < (lines[$0] ?? 0, $1) }.lazy.compactMap { self.state.voices[$0] }.first
    }

    func faces(ofPerson name: String) -> [SpeakerPeopleFinder.Face] {
        members(name).flatMap { speaker -> [SpeakerPeopleFinder.Face] in
            let current = face(speaker)
            return (current.map { [$0] } ?? []) + (finder.faces[speaker] ?? []).filter { $0.id != current?.id }
        }
    }

    // MARK: 고치기

    /// 한 칸에 이어서 쓴 이름은 한 번에 되돌립니다.
    func type(_ name: String, for speaker: String) {
        guard state.names[speaker] ?? "" != name else { return }
        if typing != speaker { remember(); typing = speaker }
        state.names[speaker] = name
    }

    func rename(_ speaker: String, to name: String) {
        remember()
        state.names[speaker] = name
    }

    func setVoice(_ voice: SpeechVoice?, for speaker: String) {
        guard state.voices[speaker] != voice else { return }
        remember()
        state.voices[speaker] = voice
    }

    func setVoice(_ voice: SpeechVoice, forPerson name: String) {
        guard self.voice(ofPerson: name) != voice else { return }
        remember()
        for speaker in members(name) { state.voices[speaker] = voice }
    }

    func pick(_ person: RecognizedPerson, for speaker: String) {
        remember()
        state.picked[speaker] = person.id
        state.chosen[speaker] = nil
        state.names[speaker] = person.name
    }

    func choose(_ face: SpeakerPeopleFinder.Face, for speaker: String) {
        let old = self.face(speaker)
        remember()
        state.chosen[speaker] = face.id
        let before = state.picked.removeValue(forKey: speaker).flatMap { id in finder.people.first { $0.id == id }?.name } ?? old.flatMap(self.name)
        // 앞 얼굴에서 온 이름은 새 얼굴의 이름으로 바꾸고, 직접 쓴 이름은 둡니다.
        let typed = state.names[speaker] ?? ""
        if typed.isEmpty || typed == before { state.names[speaker] = name(face) ?? "" }
    }

    /// 같은 사람으로 확인한 화자들을 한 이름으로 합칩니다. `names`와 `keep`은 화면에 보이는 이름입니다.
    func merge(_ names: [String], into keep: String) {
        let joined = Set(names + [keep]).flatMap(members), voice = voice(ofPerson: keep) ?? names.lazy.compactMap { self.voice(ofPerson: $0) }.first
        remember()
        for speaker in joined {
            state.names[speaker] = keep
            state.voices[speaker] = voice
        }
    }

    /// 비슷한 화자로 권한 상대와 이름을 같게 합니다.
    func join(_ speaker: String, with other: String) {
        let shared = changes[other] ?? match?.speakers.names(changes)[other] ?? other
        remember()
        // 여러 영상에 같은 번호가 있으면 상대에게도 이름을 적어야 같은 사람으로 남습니다.
        if shared != other, changes[other] == nil { state.names[other] = shared }
        state.names[speaker] = shared
    }

    // MARK: 저장

    /// 저장했으면 true입니다. 저장하지 못하면 정리한 내용은 창에 그대로 남습니다.
    func save() -> Bool {
        guard working == nil else { return false }
        let changes = changes
        var choice = Choice(names: changes, voices: state.voices, tones: finder.tones, joins: state.joins)
        for person in voiceCast.speakers {
            let voice = voice(ofPerson: person.name)
            for speaker in members(person.name) { choice.voices[speaker] = voice }
        }
        for (speaker, name) in changes { if let person = person(speaker) { choice.people[person.id] = name } }
        if hasChanges, let problem = source.save(choice) {
            self.problem = problem
            return false
        }
        if canRegister { register() }
        return true
    }

    /// 이름을 확인한 사람의 얼굴, 원본 목소리, 더빙 목소리를 인물 뱅크에 남깁니다.
    private func register() {
        // 한 이름으로 합친 화자가 있으면 대사가 많은 쪽의 목소리가 남도록 나중에 넣습니다.
        let entries = speakers.sorted { $0.lines < $1.lines }.compactMap { speaker -> (FaceBankManager.Registration, RecognizedPerson?)? in
            let id = speaker.name
            guard let name = finalName(id) else { return nil }
            // 추정한 얼굴이 틀린 채 저장되면 다음 영상까지 틀립니다. 뚜렷하거나 사용자가 직접 고른 얼굴만 기억합니다.
            let isSure = state.chosen[id] != nil || (finder.matches[id]?.confidence ?? .none) >= .medium
            let faces = state.picked[id] == nil && isSure ? face(id)?.references ?? [] : []
            return (.init(name: name, references: faces, tone: finder.tones[id], dubbing: state.voices[id], prints: state.prints[id] ?? [:],
                          videos: Array(Set(speaker.samples.map(\.source.path))).sorted()), state.picked[id] == nil ? nil : person(id))
        }
        let samples = match?.faces ?? [], registered = source.registered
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

    // MARK: 출연자 수에 맞추기

    /// 짧은 답 하나를 받는 LLM입니다.
    typealias Ask = @Sendable (_ instructions: String, _ prompt: String, _ schema: LLMResponseSchema) async throws -> String

    /// 목소리, 입 움직임, 대화 흐름으로 대사마다 누구인지 다시 정합니다. `connect`는 편집용 LLM을 준비하고, `judge`는 같은 얼굴인지 가립니다.
    func rematch(count: Int?, connect: (@MainActor () async throws -> Ask)?, judge: FaceJudge? = nil, voices server: VoiceprintServer? = nil) {
        guard working == nil, !source.lines.isEmpty else { return }
        problem = nil
        task?.cancel()
        working = (String(localized: "대사마다 목소리를 듣는 중…"), 0)
        task = Task {
            do { try await run(count: count, connect: connect, judge: judge, server: server) } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
            let stopped = Task.isCancelled
            working = nil
            guard !stopped else { return }
            if finder.progress != nil { await finder.load() }
            if !Task.isCancelled { suggest() }
        }
    }

    func stop() {
        guard working != nil else { return }
        let last = task
        last?.cancel()
        Task { await last?.value; load() }
    }

    private func run(count: Int?, connect: (@MainActor () async throws -> Ask)?, judge: FaceJudge?, server: VoiceprintServer?) async throws {
        let source = source, all = source.lines
        // 1. 목소리
        var lines = all.map { CastEngine.Line(start: $0.start, end: $0.end, text: $0.text, label: $0.speaker) }
        let videos = Dictionary(grouping: all.indices, by: { all[$0].url }).sorted { $0.key.path < $1.key.path }
        let spans = videos.map { url, indices in (url: url, indices: indices, spans: indices.map { (start: all[$0].start, end: all[$0].end) }) }
        // 워커의 성문은 이 Mac의 성문과 함께 뽑아, 기준을 맞추고 워커가 답하지 않으면 바로 씁니다. 둘을 섞어 견주지는 않습니다.
        async let remote = Self.hear(spans, count: all.count, on: server)
        var local = [[Float]](repeating: [], count: all.count), done = 0, unheard: Error?
        do {
            for video in spans {
                let before = done
                let prints = try await VoicePrints.shared.prints(of: video.url, spans: video.spans) {
                    self.working?.progress = (Double(before) + $0 * Double(video.indices.count)) / Double(all.count) * 0.3
                }
                for (index, print) in zip(video.indices, prints) { local[index] = print }
                done += video.indices.count
            }
        } catch {
            try Task.checkCancellation()
            guard server != nil else { throw error }
            unheard = error
        }
        var summary = Summary(), scale = CastEngine.VoiceScale.local, better: [[Float]]?
        do { better = try await remote } catch {
            try Task.checkCancellation()
            if let unheard { throw unheard }
            summary.note = String(localized: "워커의 성문 모델이 답하지 않아 이 Mac의 모델로 목소리를 구별했습니다.")
        }
        if let better { scale = CastEngine.matching(better, like: local) ?? .redimnet }
        for (index, print) in (better ?? local).enumerated() { lines[index].voice = print }
        let heard = lines, measure = scale
        guard let first = await Task.detached(operation: { CastEngine.match(heard, count: count, scale: measure) }).value else {
            throw VideoLingoError.modelUnavailable(String(localized: "대사에서 목소리를 듣지 못해 화자를 맞출 수 없습니다."))
        }
        try Task.checkCancellation()

        // 2. 입 움직임. 헷갈리는 줄부터 보고, 얼굴이 누구인지 알도록 분명한 줄도 사람마다 고르게 봅니다.
        working = (String(localized: "말하는 사람의 얼굴을 찾는 중…"), 0.3)
        let seen = await look(at: Self.lookup(first, all), in: all)
        try Task.checkCancellation()
        var faces: [CastEngine.Face] = [], jpegs: [Data?] = []
        for (line, shot) in seen.sorted(by: { $0.key < $1.key }) { for (reference, lips) in shot { jpegs.append(reference.sample.thumbnailJPEGData); faces.append(.init(line: line, embedding: reference.sample.embedding, quality: reference.sample.captureQuality, lips: lips)) } }
        let threshold = FaceBank.grouping(seen.values.lazy.compactMap { $0.first?.0.backend }.first ?? "CoreML"), shown = faces
        let groups = await Task.detached { CastEngine.faceGroups(shown, threshold: threshold) }.value
        let talkers = CastEngine.talkers(faces, groups: groups, lines: all.count)
        studied = Studied(faces: faces, jpegs: jpegs, groups: groups, voices: [(String(localized: "이 Mac의 모델"), local, better == nil), ("ReDimNet2", better ?? [], better != nil)].compactMap { title, prints, isUsed in
            CastEngine.voiceError(prints, talkers: talkers).map { VoiceScore(title: title, rate: $0.rate, lines: $0.lines, isUsed: isUsed) }
        })
        scores = []

        // 3. 얼굴 검색이 둘로 나눈 같은 사람을 합칩니다.
        var same = groups.map { [$0] }, joins: [FaceMerge.Join] = []
        if let judge {
            let noted = summary.note
            working = (String(localized: "같은 사람의 얼굴인지 AI가 견주는 중…"), 0.7)
            let end = Date.now.addingTimeInterval(180)
            let kept = groups.filter { $0.count > 1 }, centers = kept.map { group in FaceBank.center(group.map { faces[$0].embedding }) ?? [] }
            let lines = kept.map { Set($0.map { faces[$0].line }) }
            let found = try await tidy(centers, pictures: kept.map { group in group.sorted { faces[$0].quality > faces[$1].quality }.compactMap { jpegs[$0] } },
                                       within: threshold * 1.6, judge: judge, until: end, from: 0.7, summary: &summary) { !lines[$0].isDisjoint(with: lines[$1]) }
            same = found.map { $0.map { kept[$0] } } + groups.filter { $0.count == 1 }.map { [$0] }

            let people = source.match?.people ?? [], backends = Set(people.map(\.faceBackend))
            if people.count > 1, backends.count == 1, summary.note == noted {
                let limit = FaceBank.grouping(people[0].faceBackend ?? "CoreML") * 1.6
                let found = try await tidy(people.map(\.centroidEmbedding), pictures: people.map { [$0.thumbnailJPEGData].compactMap { $0 } }, within: limit, judge: judge,
                                           until: end, from: 0.78, summary: &summary) { FaceMerge.appearTogether(people[$0], people[$1]) }
                joins = FaceMerge.joins(people, groups: found)
            }
        }
        let tidied = same
        var result = await Task.detached { CastEngine.match(heard, faces: shown, count: count, threshold: threshold, groups: tidied.map { $0.flatMap { $0 } }, scale: measure, facesFirst: true) }.value ?? first

        // 4. 그래도 헷갈리는 줄만 앞뒤 대화를 보고 가립니다.
        let doubtful = count == nil ? CastEngine.doubtful(lines, result, scale: scale) : []
        if let connect, !(result.unsure.isEmpty && doubtful.isEmpty), result.count > 1 {
            working = (String(localized: "헷갈리는 대사를 AI가 읽는 중…"), 0.85)
            do {
                let ask = try await Self.wait(120, for: connect), end = Date.now.addingTimeInterval(90)
                // 한 사람의 목소리가 둘로 나뉜 것 같으면 먼저 합칩니다.
                var same: [CastEngine.VoicePair] = []
                for pair in doubtful where Date.now < end {
                    try Task.checkCancellation()
                    if CastEngine.isSamePerson(try await ask(CastEngine.pairInstructions, CastEngine.pairPrompt(lines, result, pair, scale: scale), CastEngine.pairSchema)) { same.append(pair) }
                }
                let before = result.count
                result = CastEngine.merging(same, in: result)
                summary.reunited = before - result.count
                let unsure = result.unsure.count
                let questions = CastEngine.questions(lines, result)
                for (number, question) in questions.enumerated() {
                    guard Date.now < end else { summary.note = String(localized: "AI 답이 늦어 일부만 물어봤습니다."); break }
                    try Task.checkCancellation()
                    CastEngine.apply(try await ask(CastEngine.instructions, question.prompt, CastEngine.schema(people: result.count)), to: question, &result)
                    working?.progress = 0.85 + 0.15 * Double(number + 1) / Double(questions.count)
                }
                summary.decided = unsure - result.unsure.count
            } catch {
                try Task.checkCancellation()
                summary.note = summary.note ?? String(localized: "편집용 AI를 쓸 수 없어 목소리와 얼굴로만 맞췄습니다.")
            }
        }
        summary.people = result.count
        summary.unsure = result.unsure.count
        summary.changed = all.indices.count { result.label($0) != all[$0].speaker }
        if let count, result.count < count { summary.note = String(localized: "목소리로는 \(result.count)명까지만 구별됩니다.") }

        guard var next = source.assign(Dictionary(uniqueKeysWithValues: all.indices.map { ($0, result.label($0)) })) else {
            throw VideoLingoError.modelUnavailable(String(localized: "그사이 자막이 바뀌어 화자를 맞추지 못했습니다. 창을 닫고 다시 열어 보세요."))
        }
        try Task.checkCancellation()
        remember()
        let allJoins = state.joins + joins
        if let people = next.match?.people { next.match?.people = FaceMerge.apply(allJoins, to: people) }
        let kept = Set(next.people.speakers.map(\.name))
        var prints: [String: [String: [Float]]] = [:]
        for (person, print) in CastEngine.prints(lines, result).enumerated() {
            guard let print, let line = all.indices.first(where: { result.person($0) == person }), next.lines.indices.contains(line) else { continue }
            prints[next.lines[line].speaker] = [better == nil ? VoicePrints.model : VoiceprintServer.model: print]
        }
        // 이미 본 장면은 다시 보지 않습니다.
        var links: [String: SpeakerPeopleFinder.Link] = [:]
        for (person, match) in result.faces.enumerated() {
            guard let match else { continue }
            // 합친 얼굴은 묶음마다 따로 기억해야, 각도가 다른 얼굴도 모두 이 사람으로 찾습니다.
            let own = Set(match.faces), centers = tidied.flatMap { $0 }.filter { !own.isDisjoint(with: $0) }.compactMap { group in FaceBank.center(group.map { faces[$0].embedding }) }
            guard !centers.isEmpty,
                  let line = all.indices.first(where: { result.person($0) == person }), next.lines.indices.contains(line) else { continue }
            links[next.lines[line].speaker] = .init(centers: centers, confidence: match.confidence)
        }
        let shots = Dictionary(seen.map { ("\(all[$0.key].url.path)|\(all[$0.key].start)", $0.value) }) { first, _ in first }
        state = State(source: next, finder: SpeakerPeopleFinder(next.people, people: next.match?.people ?? [], seen: shots, links: links),
                      names: state.names.filter { kept.contains($0.key) }, voices: state.voices.filter { kept.contains($0.key) || $0.key.isEmpty }, prints: prints,
                      summary: summary, isReassigned: state.isReassigned || summary.changed > 0, joins: allJoins)
    }

    private static func hear(_ videos: [(url: URL, indices: [Int], spans: [(start: Double, end: Double)])], count: Int, on server: VoiceprintServer?) async throws -> [[Float]]? {
        guard let server else { return nil }
        var prints = [[Float]](repeating: [], count: count)
        for video in videos { for (index, print) in zip(video.indices, try await VoicePrints.prints(of: video.url, spans: video.spans, on: server)) { prints[index] = print } }
        return prints
    }

    /// 모델을 메모리에 올리는 일은 도중에 멈추지 못합니다. ‘중단’을 누르거나 너무 오래 걸리면 기다리기만 그만두고, 올리던 모델은 다음에 씁니다.
    static func wait(_ seconds: Double, for connect: @escaping @MainActor () async throws -> Ask) async throws -> Ask {
        var answer: Result<Ask, Error>?
        Task { do { answer = .success(try await connect()) } catch { answer = .failure(error) } }
        let end = Date.now.addingTimeInterval(seconds)
        while answer == nil {
            guard Date.now < end else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try answer!.get()
    }

    /// 애매한 얼굴 짝만 AI에 묻고, 같은 사람끼리 묶은 번호를 돌려줍니다. 답을 못 얻으면 얼굴 검색 결과를 그대로 씁니다.
    private func tidy(_ centers: [[Float]], pictures: [[Data]], within limit: Float, judge: FaceJudge, until end: Date, from start: Double, summary: inout Summary,
                      together: (Int, Int) -> Bool) async throws -> [[Int]] {
        let strips = pictures.map { FaceJudge.strip($0) }
        let pairs = FaceMerge.pairs(centers, within: limit, count: 12, together: together).filter { strips[$0.a] != nil && strips[$0.b] != nil }
        var answers = [Bool?](repeating: nil, count: pairs.count)
        do {
            for (number, pair) in pairs.enumerated() {
                guard Date.now < end else { summary.note = String(localized: "AI 답이 늦어 일부만 물어봤습니다."); break }
                try Task.checkCancellation()
                answers[number] = try await judge.isSame(strips[pair.a]!, strips[pair.b]!)
                summary.asked += 1
                working?.progress = start + 0.07 * Double(number + 1) / Double(pairs.count)
            }
        } catch {
            try Task.checkCancellation()
            summary.note = String(localized: "워커의 얼굴 비교 모델이 답하지 않아, 얼굴 검색 결과를 그대로 썼습니다.")
        }
        let groups = FaceMerge.merged(centers.count, pairs: pairs, answers: answers, together: together)
        summary.joined += centers.count - groups.count
        return groups
    }

    // MARK: 모델 견주기

    /// 이 영상에서 답을 아는 얼굴 짝을 모델마다 똑같이 묻습니다. 화자 정리는 바꾸지 않습니다.
    func compare(_ judges: [FaceJudge]) {
        guard working == nil, let studied else { return }
        problem = nil
        scores = []
        working = (String(localized: "얼굴 비교 모델을 견주는 중…"), 0)
        task?.cancel()
        task = Task {
            let questions = studied.exam, total = Double(max(1, questions.count * judges.count))
            var done = 0.0
            for judge in judges {
                var score = FaceJudgeScore(title: judge.title)
                do {
                    for question in questions {
                        try Task.checkCancellation()
                        guard let a = studied.jpegs[question.a].flatMap({ FaceJudge.strip([$0]) }), let b = studied.jpegs[question.b].flatMap({ FaceJudge.strip([$0]) }) else { continue }
                        let begin = Date.now, answer = try await judge.isSame(a, b)
                        score.seconds.append(Date.now.timeIntervalSince(begin))
                        if question.same { score.same.total += 1; if answer == true { score.same.right += 1 } }
                        else { score.different.total += 1; if answer != true { score.different.right += 1 } }
                        done += 1
                        working?.progress = done / total
                    }
                } catch {
                    if Task.isCancelled { break }
                    score.problem = error.localizedDescription
                }
                scores.append(score)
            }
            working = nil
        }
    }

    /// 얼굴을 볼 줄입니다.
    private static func lookup(_ result: CastEngine.Result, _ lines: [SpeakerSource.Line]) -> [Int] {
        func usable(_ index: Int) -> Bool { lines[index].end - lines[index].start > 0.9 }
        let unsure = result.unsure.filter(usable).prefix(48)
        let sure = (0..<result.count).flatMap { person in
            SpeakerPeopleFinder.spread(lines.indices.filter { result.isSure($0) && result.person($0) == person && usable($0) }).prefix(max(12, 60 / result.count))
        }
        return Array(unsure) + sure
    }

    private func look(at indices: [Int], in lines: [SpeakerSource.Line]) async -> [Int: [(PersonRecognitionService.Reference, Double?)]] {
        let work = indices.map { ($0, lines[$0].url, lines[$0].start, min(lines[$0].end, lines[$0].start + 10)) }
        var seen: [Int: [(PersonRecognitionService.Reference, Double?)]] = [:], done = 0
        // 화면 읽기가 느려 셋이 나눠 봅니다.
        await withTaskGroup(of: (Int, [(PersonRecognitionService.Reference, Double?)]?).self) { group in
            var next = work.makeIterator()
            func add() {
                guard !Task.isCancelled, let (index, url, start, end) = next.next() else { return }
                group.addTask { (index, await SpeechFrames(url).shot(from: start, to: end)) }
            }
            for _ in 0..<3 { add() }
            while let (index, shot) = await group.next() {
                if let shot { seen[index] = shot }
                done += 1
                working?.progress = 0.3 + 0.55 * Double(done) / Double(max(1, work.count))
                add()
            }
        }
        return seen
    }

    /// 편집에 쓰는 LLM으로 묻습니다.
    static func editingLLM(_ app: AppModel) async throws -> Ask {
        let llm = try await AIEditPlannerService.resolveLLM(preference: EditingLLMSettings.shared.preference, appModel: app)
        let client = ExternalLLMClient(configuration: llm.configuration, timeout: 45, maxAttempts: 1), limit = min(600, llm.maxOutputTokens)
        return { try await client.complete(instructions: $0, prompt: $1, maximumTokens: limit, schema: $2) }
    }
}
