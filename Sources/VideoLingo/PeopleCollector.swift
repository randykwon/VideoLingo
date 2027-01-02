import AVFoundation
import Observation
import VideoLingoCore

/// 유튜브 영상에서 말하는 사람의 얼굴과 짧은 영상, 목소리를 모읍니다.
/// 찾은 사람은 모두 `found`에 두고 보여 주기만 합니다. 사용자가 이름을 확인해 저장한 사람만 인물 뱅크에 남고, 나머지와 받은 영상은 지웁니다.
@MainActor @Observable
final class PeopleCollector {
    static let shared = PeopleCollector()

    struct Choice: Identifiable { let video: WebVideoCandidate; var isOn: Bool; var id: String { video.id } }

    struct Take: Identifiable {
        let id = UUID()
        let source: PeopleWiki.Source
        let file: URL
        let start: Double, end: Double
        let text: String
        var isOn = true
    }

    struct Person: Identifiable {
        let id = UUID()
        /// 잘 나온 얼굴이 앞입니다.
        var faces: [PersonRecognitionService.Reference]
        var takes: [Take]
        var sources: [PeopleWiki.Source]
        /// 말하는 모습을 본 대목의 수입니다.
        var lines: Int
        var print: [Float]
        var tone: VoiceTone?
        /// 얼굴 뱅크에서 알아본 사람입니다.
        var known: UUID?
        var name = ""
        var suggestions: [String] = []
        /// 이름과 얼굴이 공개 사진과 맞은 위키데이터의 인물입니다.
        var match: PersonLookup.Match?
        /// 이름을 어떻게 알았는지 보여 주는 글입니다.
        var evidence = ""
        /// 공개 사진과 가장 비슷하지만 정하지는 못한 이름입니다.
        var near: (name: String, distance: Float)?
        var roles: [PeopleCast.Member] = []
        var isOn = false
    }

    enum Phase: Equatable { case idle, searching, choosing, scanning, reviewing, saving }

    private(set) var phase = Phase.idle
    private(set) var status = ""
    /// 0~1. 얼마나 걸릴지 모르면 nil입니다.
    private(set) var progress: Double?
    private(set) var problem: String?
    private(set) var notes: [String] = []
    var query = ""
    var choices: [Choice] = []
    var found: [Person] = []
    private(set) var savedCount = 0

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var folder = FileManager.default.temporaryDirectory.appending(path: "people-\(UUID().uuidString)", directoryHint: .isDirectory)
    @ObservationIgnored private var lookup = PersonInfoFinder.LookupCache()
    private let wiki: PeopleWikiManager
    private var bank: FaceBankManager { wiki.bank }

    var isBusy: Bool { [.searching, .scanning, .saving].contains(phase) }
    var isReady: Bool { FaceModelManager.shared.hasInstalledCoreMLModel }

    init(wiki: PeopleWikiManager = .shared) { self.wiki = wiki }

    // MARK: 영상 고르기

    func search() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isBusy else { return }
        discard()
        begin(.searching, "유튜브에서 영상을 찾는 중…") {
            let videos = try await WebVideoSearch.browse(text)
            guard !videos.isEmpty else { throw WebVideoSearch.Problem(errorDescription: "맞는 영상을 찾지 못했습니다. 다른 말로 찾아 보세요.") }
            // 주소를 준 영상은 바로, 찾은 영상은 사용자가 고른 것만 살펴봅니다.
            let isLink = text.contains("://")
            self.choices = videos.map { .init(video: $0, isOn: isLink && videos.count <= 3) }
            self.phase = .choosing
        } fallback: { .idle }
    }

    func cancel() { task?.cancel() }

    /// 저장하지 않은 것을 모두 버리고 받은 영상을 지웁니다.
    func discard() {
        task?.cancel()
        found = []; choices = []; notes = []; problem = nil; savedCount = 0
        phase = .idle
        clean()
    }

    private func clean() {
        try? FileManager.default.removeItem(at: folder)
        folder = FileManager.default.temporaryDirectory.appending(path: "people-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func begin(_ phase: Phase, _ status: String, _ work: @escaping @MainActor () async throws -> Void, fallback: @escaping @MainActor () -> Phase) {
        self.phase = phase
        self.status = status
        progress = nil
        problem = nil
        task = Task {
            do { try await work() } catch {
                if !(error is CancellationError) { problem = error.localizedDescription }
                if self.phase == phase { self.phase = fallback() }
            }
            progress = nil
        }
    }

    func waitUntilDone() async { await task?.value }

    // MARK: 살펴보기

    func scan() {
        let videos = choices.filter(\.isOn).map(\.video)
        guard !videos.isEmpty, !isBusy, isReady else { return }
        begin(.scanning, "준비하는 중…") {
            await self.wiki.load()
            for (number, video) in videos.enumerated() {
                let head = videos.count > 1 ? "\(number + 1)/\(videos.count) · " : ""
                do { try await self.scan(video, head: head) } catch is CancellationError { throw CancellationError() } catch {
                    // 한 편을 못 봐도 나머지는 살펴봅니다.
                    self.notes.append("‘\(video.title)’: \(error.localizedDescription)")
                }
            }
            self.found.sort { ($0.known != nil || $0.match != nil ? 1 : 0, $0.lines) > ($1.known != nil || $1.match != nil ? 1 : 0, $1.lines) }
            if self.found.isEmpty, self.notes.isEmpty { self.notes.append("말하는 얼굴이 뚜렷한 사람을 찾지 못했습니다.") }
            self.phase = .reviewing
        } fallback: { self.found.isEmpty ? .choosing : .reviewing }
    }

    private func show(_ text: String, _ value: Double? = nil) throws {
        try Task.checkCancellation()
        status = text
        progress = value
    }

    private func scan(_ listed: WebVideoCandidate, head: String) async throws {
        try show(head + "영상 정보를 읽는 중…")
        // 목록에는 설명과 날짜가 없습니다.
        let video = (try? await WebVideoSearch.details([listed.id]).first) ?? listed, source = PeopleWiki.Source(video)
        try show(head + "영상을 받는 중…")
        let folder = folder
        async let captions = WebVideoSearch.captions(video.id, language: String((video.language ?? "ko").prefix(2)))
        let watching = Task { while !Task.isCancelled { let size = Self.size(of: folder, video.id); if size > 0 { self.status = head + "영상을 받는 중 · \(size / 1_000_000)MB" }; try? await Task.sleep(for: .seconds(1)) } }
        defer { watching.cancel() }
        let file = try await WebVideoSearch.fetchForPeople(video.id, into: folder)
        watching.cancel()
        let duration = try await AVURLAsset(url: file).load(.duration).seconds
        let limit = min(240, max(40, Int(duration / 4)))
        var lines = PeopleHarvest.sample(await captions.filter { $0.end <= duration }, limit: limit)
        if lines.count < 12 { lines = PeopleHarvest.windows(duration: duration, limit: limit) }

        let shots = try await Self.shots(file, lines) { done in try self.show(head + "말하는 얼굴을 찾는 중 \(Int(done * 100))%", done) }
        var faces: [CastEngine.Face] = [], references: [PersonRecognitionService.Reference] = []
        for (line, shot) in shots.enumerated() {
            for (reference, lips) in shot where reference.backend.hasPrefix("CoreML") {
                faces.append(.init(line: line, embedding: reference.sample.embedding, quality: reference.sample.captureQuality, lips: lips))
                references.append(reference)
            }
        }
        guard let backend = references.first?.backend else { throw WebVideoSearch.Problem(errorDescription: "얼굴을 찾지 못했습니다.") }
        let seen = faces, threshold = FaceBank.grouping(backend)
        try show(head + "같은 사람끼리 모으는 중…")
        let groups = await joined(await Task.detached { CastEngine.faceGroups(seen, threshold: threshold) }.value, references)
        try show(head + "목소리를 견주는 중…")
        var voices: [[Float]] = []
        if VoicePrints.isReady {
            voices = (try? await VoicePrints.shared.prints(of: file, spans: lines.map { ($0.start, $0.end) }) { self.progress = $0 }) ?? []
            try Task.checkCancellation()
        } else if !notes.contains(where: { $0.contains("목소리를 구별하는 모델") }) {
            notes.append("목소리를 구별하는 모델이 없어 얼굴과 입 움직임만으로 골랐습니다. 번역 모드에서 ‘화자 나누기’를 한 번 실행하면 준비됩니다.")
        }
        let heard = voices, spans = lines
        let people = await Task.detached { PeopleHarvest.people(spans, faces: seen, groups: groups, voices: heard) }.value
        guard !people.isEmpty else { notes.append("‘\(video.title)’에는 말하는 얼굴이 뚜렷한 사람이 없습니다."); return }

        try show(head + "출연자 이름을 찾는 중…")
        let members = await cast(of: video)
        try Task.checkCancellation()
        var scanned: [Person] = []
        for (number, one) in people.enumerated() {
            try show(head + "인물을 확인하는 중 \(number + 1)/\(people.count)", Double(number) / Double(people.count))
            let refs = Self.best(one.faces.map { references[$0] }, 12)
            let takes = one.clips.sorted().map { line in Take(source: source, file: file, start: max(0, lines[line].start - 0.15), end: min(duration, lines[line].end + 0.25), text: lines[line].text) }
            // 몇 마디만 재면 외침이나 배경음에 흔들립니다. 클립으로 고른 대목에 같은 사람의 다른 대목을 더합니다.
            let measured = takes.isEmpty ? [] : Set(one.clips + PersonStoryEngine.stratifiedSample(one.lines, limit: 12)).sorted()
            let sounds = VoiceCast(speakers: [.init(name: "", lines: one.lines.count, samples: measured.map { .init(source: file, start: lines[$0].start, end: lines[$0].end, text: "") })], language: "ko")
            let tone = await VoiceCompare.tones(of: sounds, among: [""], progress: { _ in })[""]
            var person = Person(faces: refs, takes: takes, sources: [source], lines: one.lines.count, print: one.print, tone: tone)
            person.roles = members
            await identify(&person, members: members, others: people.enumerated().filter { $0.offset != number }.map(\.element), own: one, lines: lines, file: file, video: video)
            scanned.append(person)
        }
        for i in scanned.indices {
            guard let near = scanned[i].near else { continue }
            // 같은 영상의 더 닮은 사람이나 이미 알아본 사람의 이름이면 권하지 않습니다.
            let taken = scanned.indices.contains { $0 != i && (scanned[$0].name == near.name || scanned[$0].near.map { $0.name == near.name && $0.distance < near.distance } == true) }
            if taken { scanned[i].suggestions.removeAll { $0 == near.name } } else { scanned[i].evidence = "공개 사진과 가장 비슷한 출연자는 ‘\(near.name)’ · 확인 필요" }
        }
        for person in scanned { add(person, backend: backend) }
    }

    private nonisolated static func size(of folder: URL, _ id: String) -> Int {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []).filter { $0.lastPathComponent.hasPrefix(id) }
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }

    /// 서로 다른 각도가 남도록 잘 나온 얼굴에서 고릅니다.
    private static func best(_ refs: [PersonRecognitionService.Reference], _ count: Int) -> [PersonRecognitionService.Reference] {
        Array(refs.filter { $0.sample.thumbnailJPEGData != nil }.sorted { $0.sample.captureQuality > $1.sample.captureQuality }.prefix(count))
    }

    private static func shots(_ file: URL, _ lines: [HighlightReel.Line], progress: (Double) throws -> Void) async throws -> [[(PersonRecognitionService.Reference, Double?)]] {
        let lanes = 3, readers = (0..<lanes).map { _ in SpeechFrames(file) }
        var result = [[(PersonRecognitionService.Reference, Double?)]](repeating: [], count: lines.count), next = 0, done = 0
        try await withThrowingTaskGroup(of: (Int, Int, [(PersonRecognitionService.Reference, Double?)]).self) { group in
            func add(_ lane: Int) {
                guard next < lines.count else { return }
                let index = next, line = lines[index], reader = readers[lane]
                next += 1
                group.addTask { (index, lane, await reader.shot(from: line.start, to: line.end) ?? []) }
            }
            for lane in 0..<lanes { add(lane) }
            for try await (index, lane, shot) in group {
                result[index] = shot
                done += 1
                try progress(Double(done) / Double(lines.count))
                add(lane)
            }
        }
        return result
    }

    /// 각도가 달라 나뉜 묶음도 뱅크의 한 사람이면 하나로 봅니다.
    private func joined(_ groups: [[Int]], _ references: [PersonRecognitionService.Reference]) async -> [[Int]] {
        var out: [[Int]] = [], place: [UUID: Int] = [:]
        for group in groups {
            if let person = await bank.person(like: group.map { references[$0] }) {
                if let at = place[person.id] { out[at] += group; continue }
                place[person.id] = out.count
            }
            out.append(group)
        }
        return out
    }

    /// 앞에서 본 영상의 같은 사람이면 한 사람으로 모읍니다.
    private func add(_ person: Person, backend: String) {
        func center(_ p: Person) -> [Float]? { FaceBank.center(p.faces.filter { $0.backend == backend }.map(\.sample.embedding)) }
        let mine = center(person)
        let same = found.indices.filter { index in
            let other = found[index]
            if let a = person.known, let b = other.known { return a == b }
            if let a = person.match?.id, let b = other.match?.id { return a == b }
            // 한 영상에서 따로 묶인 두 얼굴은 이름까지 같아야 한 사람입니다.
            guard other.sources.allSatisfy({ !person.sources.contains($0) }) else { return false }
            guard let mine, let theirs = center(other) else { return false }
            return PersonStoryEngine.cosineDistance(mine, theirs) <= FaceBank.threshold(backend)
        }
        guard same.count == 1 else { found.append(person); return }
        var old = found[same[0]]
        old.faces = Self.best(old.faces + person.faces, 16)
        old.takes += person.takes
        old.sources += person.sources.filter { !old.sources.contains($0) }
        old.lines += person.lines
        old.print = old.print.isEmpty ? person.print : person.print.isEmpty || (FaceBank.alike(old.print, person.print) ?? 0) < 0.5 ? old.print : FaceBank.center([old.print, person.print]) ?? old.print
        old.tone = old.tone ?? person.tone
        old.known = old.known ?? person.known
        old.match = old.match ?? person.match
        old.roles += person.roles
        if old.name.isEmpty { old.name = person.name; old.evidence = person.evidence }
        old.suggestions = Array(PeopleWiki.list(old.suggestions + person.suggestions).prefix(6))
        old.isOn = old.isOn || person.isOn
        found[same[0]] = old
    }

    // MARK: 이름 찾기

    /// 편집 모델입니다. 위키를 편집 화면에서 열었을 때만 쓸 수 있고, 없으면 규칙으로 읽습니다.
    private func ask(_ system: String, _ prompt: String, _ schema: LLMResponseSchema, tokens: Int) async -> String? {
        guard let app = wiki.app else { return nil }
        return try? await EditAgentService.complete(instructions: system, prompt: prompt, maximumTokens: tokens, schema: schema, editor: app.editor, app: app)
    }

    /// 영상 설명과 프로그램의 위키백과 문서에 적힌 출연자입니다.
    private func cast(of video: WebVideoCandidate) async -> [PeopleCast.Member] {
        func read(_ title: String, _ text: String, _ origin: String) async -> [PeopleCast.Member] {
            let rules = PeopleCast.listed(in: text, title: title, origin: origin)
            guard let reply = await ask(PeopleCast.instructions, PeopleCast.prompt(title: title, text: text), PeopleCast.schema, tokens: 900) else { return rules }
            let model = PeopleCast.read(reply, in: title + "\n" + text, origin: origin)
            return model + rules.filter { rule in !model.contains { $0.name.contains(rule.name) || rule.name.contains($0.name) } }
        }
        var members = await read(video.title, String(video.text.prefix(3000)), "영상 설명")
        for name in PeopleCast.programs(title: video.title, channel: video.channel) {
            guard !Task.isCancelled, let page = await PersonLookupService.program(name) else { continue }
            let cast = PeopleCast.wikiCast(page.text, origin: "위키백과 ‘\(page.title)’ \(page.url)")
            // 설명에는 이름만 있고 역할은 문서에 있는 일이 많습니다.
            for i in members.indices where members[i].role.isEmpty { if let same = cast.first(where: { $0.name == members[i].name }) { members[i] = same } }
            members += cast
            if !cast.isEmpty { break }
        }
        var seen = Set<String>()
        return members.filter { seen.insert($0.name).inserted }
    }

    private func identify(_ person: inout Person, members: [PeopleCast.Member], others: [PeopleHarvest.Found], own: PeopleHarvest.Found, lines: [HighlightReel.Line], file: URL, video: WebVideoCandidate) async {
        // 얼굴이 뱅크의 사람과 같으면 그 이름을 씁니다.
        if let known = await bank.person(like: person.faces) {
            person.known = known.id
            person.name = known.name
            person.isOn = known.isNamed
            person.evidence = "인물 뱅크의 얼굴과 같음"
        }
        guard person.name.isEmpty else { return }
        // 말할 때 화면에 뜬 이름표입니다.
        func times(_ one: PeopleHarvest.Found, _ count: Int) -> [(path: String, time: TimeInterval)] { PersonStoryEngine.stratifiedSample(one.lines, limit: count).map { (file.path, (lines[$0].start + lines[$0].end) / 2) } }
        let mine = times(own, 24), rest = others.flatMap { times($0, 6) }
        let read = await ScreenTextReader.shared.lines(mine + rest)
        let hints = PersonLookup.nameHints(own: Array(read.prefix(mine.count)), others: Array(read.dropFirst(mine.count)), title: video.title)
        let names = members.map(\.name)
        person.suggestions = PeopleHarvest.names(hints: hints, title: video.title, text: video.text, known: names)
        // 이름만으로 정하지 않고, 공개 사진과 얼굴이 맞을 때만 이름을 채웁니다.
        let tried = Array(PeopleWiki.list(person.suggestions + names).prefix(20))
        let verdict = await PersonInfoFinder.verify(Self.best(person.faces, 7), names: tried, cache: lookup)
        guard let match = verdict.match else {
            // 공개 인물 가운데 같은 이름이 있는 후보만 단추로 보여 줍니다. 제목의 일반 낱말이 여기서 걸러집니다.
            let near = verdict.near.filter { $0.distance <= 0.7 }.map(\.name)
            person.suggestions = Array(PeopleWiki.list(near + tried).filter { name in lookup.names[name]?.isEmpty == false || hints.contains { $0.name == name && $0.isLikely } }.prefix(6))
            // 사진이 한두 장뿐이면 정하지 않고 닮은 순서만 알려 줍니다.
            if let first = verdict.near.first, first.distance <= 0.64, verdict.near.count == 1 || verdict.near[1].distance - first.distance >= 0.07 {
                person.near = first
            }
            return
        }
        let plain = match.name.replacing(/\s*\([^)]*\)/, with: "")
        person.match = match
        person.suggestions = []
        person.name = plain
        person.isOn = true
        person.evidence = "출연자 이름과 공개 사진 \(max(1, verdict.photos))장의 얼굴이 맞음"
        if let same = wiki.wiki.person(called: plain, in: bank.bank), bank.bank[same.id]?.faces.isEmpty == true { person.known = same.id }
    }

    // MARK: 저장하기

    /// 이름이 있고 저장하기로 한 사람만 남깁니다.
    func save() {
        let people = found.filter { $0.isOn && !FaceBank.cleanName($0.name).isEmpty }
        guard !people.isEmpty, !isBusy else { return }
        begin(.saving, "저장하는 중…") {
            await self.wiki.load()
            guard !self.bank.isLocked, !self.wiki.isLocked else { throw WebVideoSearch.Problem(errorDescription: self.bank.error ?? self.wiki.error ?? "인물 뱅크에 저장할 수 없습니다.") }
            for (number, person) in people.enumerated() {
                try self.show("‘\(person.name)’ 저장하는 중 \(number + 1)/\(people.count)", Double(number) / Double(people.count))
                try await self.keep(person)
                self.found.removeAll { $0.id == person.id }
                self.savedCount += 1
            }
            await self.wiki.waitForWrites()
            self.phase = self.found.isEmpty ? .idle : .reviewing
            if self.found.isEmpty { self.choices = []; self.clean() }
        } fallback: { .reviewing }
    }

    private func keep(_ person: Person) async throws {
        // 사용자가 알아본 이름을 고쳤으면 다른 사람입니다.
        let name = FaceBank.cleanName(person.name), known = person.known.flatMap { bank.bank[$0] }
        let id = known.flatMap { $0.name.isEmpty || $0.name == name ? $0.id : nil }
        let match = person.match.flatMap { $0.name.hasPrefix(name) || $0.exactAlias == name ? $0 : nil }
        let saved = await bank.enroll([.init(name: name, references: person.faces, tone: person.takes.isEmpty ? nil : person.tone,
                                             prints: person.print.isEmpty ? [:] : [VoicePrints.model: person.print], person: id, profile: match?.profile)])
        guard let id = saved.first ?? nil else { throw WebVideoSearch.Problem(errorDescription: "‘\(name)’을(를) 인물 뱅크에 저장하지 못했습니다.") }
        if known?.name.isEmpty == true { bank.rename(id, to: name) }
        for source in person.sources {
            var clips: [PeopleWiki.Clip] = []
            for take in person.takes where take.isOn && take.source.id == source.id {
                let clip = PeopleWiki.Clip(source: source.id, start: take.start, end: take.end, text: take.text)
                try Task.checkCancellation()
                if await Self.cut(take, video: wiki.video(clip.id), voice: wiki.voice(clip.id)) { clips.append(clip) }
            }
            await wiki.add(clips, from: source, to: id)
        }
        let roles = person.roles.filter { $0.name == name && !$0.role.isEmpty }
        if !roles.isEmpty {
            wiki.edit(id, "출연 정보") { page in
                for role in roles {
                    let line = "- \(role.role) (\(role.origin))"
                    if !page.body.contains(line) { page.body += (page.body.isEmpty ? "" : "\n") + line }
                }
            }
        }
    }

    /// 대목 하나를 영상과 목소리 파일로 만듭니다. 목소리만 안 되면 영상만 남깁니다.
    nonisolated static func cut(_ take: Take, video: URL, voice: URL) async -> Bool {
        guard let ffmpeg = MediaToolLocator.executable(named: "ffmpeg") else { return false }
        for url in [video, voice] { try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-v", "error", "-nostdin", "-y", "-ss", String(take.start), "-t", String(take.end - take.start), "-i", take.file.path,
                             "-map", "0:v:0", "-map", "0:a:0?", "-c:v", "libx264", "-preset", "veryfast", "-crf", "21", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart", video.path,
                             "-map", "0:a:0?", "-vn", "-ac", "1", "-ar", "48000", "-c:a", "aac", "-b:a", "96k", voice.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = await withCheckedContinuation { (next: CheckedContinuation<Bool, Never>) in
            process.terminationHandler = { next.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch { process.terminationHandler = nil; next.resume(returning: false) }
        }
        let size = (try? video.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if done, size > 1000 { return true }
        for url in [video, voice] { try? FileManager.default.removeItem(at: url) }
        return false
    }
}
