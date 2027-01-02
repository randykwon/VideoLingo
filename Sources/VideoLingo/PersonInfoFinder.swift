import Foundation
import VideoLingoCore

/// 일반 검색은 후보만 표시하고 전체 자동 입력은 추가 검증을 통과해야 저장합니다.
struct PersonSuggestion: Equatable {
    var match: PersonLookup.Match?
    /// 공개 정보는 못 찾았거나 더 살펴볼 이름 후보.
    var names: [String] = []
    /// 못 찾은 까닭.
    var reason = ""
    var evidence = ""
    var canAutoFill = false
}

/// "정보 찾기를 자동으로 해줘": 인물마다 화면 자막·영상 제목·대화에서 이름을 추리고, 그 이름으로 공개 정보를 찾습니다.
/// 사용자가 켠 경우에만 영상 속 대표 얼굴 사진으로 웹 검색을 합니다.
@MainActor enum PersonInfoFinder {
    /// 한 번에 살펴볼 인물 수(한 사람당 몇 초씩 걸립니다).
    static let batch = 8

    static func targets(_ who: String?, on editor: VideoEditorModel, at time: Double) -> [PersonIndex.Entry] {
        let all = PersonIndex.entries(people: editor.recognizedPeople, in: editor.project)
        if let who, !who.isEmpty {
            let named = PersonIndex.mentioned(in: who, entries: all)
            if !named.isEmpty { return named }
            if PersonLookup.asksAboutScreen(who) || who.contains("화면") {
                return all.filter { $0.spans.contains { $0.start - 0.5 <= time && time <= $0.end + 0.5 } }
            }
        }
        // 아직 모르는 사람 가운데 오래 나온 순서로. "나머지도 찾아줘"라고 하면 다음 사람들로 이어집니다.
        // 목소리만 있는 사람은 견줘 볼 얼굴이 없어 빼 둡니다(이름을 콕 집으면 찾습니다).
        let known = Set(editor.recognizedPeople.filter { $0.profile != nil || $0.recognitionKind == .voice }.map(\.id))
        return Array(all.filter { !known.contains($0.id) && editor.editChat.suggestions[$0.id] == nil }.prefix(batch))
    }

    static func run(who: String?, on editor: VideoEditorModel, app: AppModel, at time: Double, summary: String) async -> [EditAgentExecutionStep] {
        let chat = editor.editChat
        chat.lookedUp = []
        let targets = targets(who, on: editor, at: time)
        guard !targets.isEmpty else {
            let screen = who.map { PersonLookup.asksAboutScreen($0) || $0.contains("화면") } ?? false
            return [.init(summary: summary, succeeded: false, detail: screen ? "지금 화면에서 색인한 얼굴이 없습니다. 얼굴이 잘 보이는 곳으로 옮겨 다시 물어보세요." : "더 찾아볼 인물이 없습니다.")]
        }
        chat.lookedUp = targets.map(\.id)
        let project = editor.project.id
        let cache = LookupCache()
        var found = 0, looked = 0, offline = false
        for (n, target) in targets.enumerated() {
            guard !Task.isCancelled, editor.project.id == project else { return [.init(summary: summary, succeeded: false, detail: "찾기를 중지했습니다.")] }
            guard let person = editor.recognizedPeople.first(where: { $0.id == target.id }), person.profile == nil else { continue }
            looked += 1
            func status(_ what: String) { chat.statusText = "\(n + 1)/\(targets.count) · \(person.name) \(what)" }
            status("이름 단서를 읽는 중…")
            let result = await suggestion(for: person, spans: target.spans, on: editor, app: app, cache: cache, status: status)
            guard !Task.isCancelled, editor.project.id == project else { return [.init(summary: summary, succeeded: false, detail: "찾기를 중지했습니다.")] }
            guard editor.recognizedPeople.first(where: { $0.id == person.id }) == person else { continue }
            chat.suggestions[person.id] = result.suggestion
            if result.suggestion.match != nil { found += 1 }
            offline = offline || result.offline
        }
        if looked == 0 { return [.init(summary: "이미 붙인 정보를 보여 드립니다", succeeded: true)] }
        if offline, found == 0 { return [.init(summary: summary, succeeded: false, detail: "인터넷에 연결하지 못했습니다. 이름 후보만 보여 드립니다.")] }
        return [.init(summary: "\(looked)명 중 \(found)명의 정보 후보를 찾음", succeeded: true, detail: offline ? "일부는 인터넷 응답이 없어 찾지 못했습니다." : nil)]
    }

    /// Search all face clusters, including media-bin sources that have no timeline span.
    static func collectAll(_ people: [RecognizedPerson], editor: VideoEditorModel, app: AppModel,
                           progress: (Int, String) -> Void) async throws -> (results: [UUID: PersonSuggestion], offline: Bool) {
        let entries = PersonIndex.entries(people: people, in: editor.project)
        let spans = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.spans) })
        let cache = LookupCache()
        var results: [UUID: PersonSuggestion] = [:]
        var offline = false
        for (index, person) in people.enumerated() {
            try Task.checkCancellation()
            progress(index, "\(person.name) · 자막과 이름표 확인 중…")
            let result = await suggestion(for: person, spans: spans[person.id] ?? [], on: editor, app: app, cache: cache) {
                progress(index, "\(person.name) · \($0)")
            }
            try Task.checkCancellation()
            results[person.id] = result.suggestion
            offline = offline || result.offline
        }
        return (results, offline)
    }

    private static func suggestion(for person: RecognizedPerson, spans: [PersonIndex.Span], on editor: VideoEditorModel, app: AppModel, cache: LookupCache, status: (String) -> Void) async -> (suggestion: PersonSuggestion, offline: Bool) {
        let path = person.appearances.first?.sourcePath ?? ""
        let title = URL(filePath: path).deletingPathExtension().lastPathComponent
        let project = editor.project
        let subtitles = await Task.detached(priority: .utility) {
            PersonLookup.subtitleNames(in: project, spans: spans, localOnly: true)
        }.value
        guard !Task.isCancelled else { return (.init(), false) }
        var names: [String] = [], spare: [String] = []
        if let given = PersonLookup.query(person.name) {
            names = [given]
        } else if !subtitles.isEmpty {
            names = subtitles
        } else {
            let hints = await PersonLookupService.hints(for: person, among: editor.recognizedPeople)
            guard !Task.isCancelled else { return (.init(), false) }
            let likely = hints.filter(\.isLikely)
            spare = likely.map(\.name)
            guard !likely.isEmpty else { return (.init(names: hints.prefix(3).map(\.name), reason: "자막과 영상 제목에 뚜렷한 이름 단서가 없습니다."), false) }
            let taken = editor.recognizedPeople.filter { $0.id != person.id && !PersonIndex.isAutomaticName($0.name) }.map(\.name)
            // 사용자가 대화에서 이 인물이나 후보 이름을 말한 적이 있으면 함께 봅니다.
            let notes = editor.editChat.record.turns.filter { t in t.user && (t.text.contains(person.name) || likely.contains { t.text.contains($0.name) }) }.suffix(4).map(\.text)
            status("이름을 고르는 중…")
            let raw = try? await EditAgentService.complete(instructions: PersonAutoLookup.nameInstructions,
                                                           prompt: PersonAutoLookup.namePrompt(title: title, hints: likely, taken: taken, notes: notes), maximumTokens: 120,
                                                           schema: PersonAutoLookup.nameSchema(likely.map(\.name)), editor: editor, app: app)
            guard !Task.isCancelled else { return (.init(), false) }
            // 모델을 쓸 수 없으면 유독 자주 뜬 순서 그대로 씁니다.
            names = raw.flatMap { PersonAutoLookup.names(from: $0, among: likely) } ?? likely.map(\.name)
            // 이미 다른 인물로 확인된 이름은 진행자처럼 남의 화면에 뜬 이름일 때가 많습니다.
            names = names.filter { !taken.contains($0) }
            if names.isEmpty { return (.init(names: spare, reason: "사람 이름으로 볼 만한 단서가 없습니다."), false) }
        }
        status("웹 이미지와 이름 후보를 대조하는 중…")
        let web = await PersonWebSearch.check(person, candidates: names)
        names = web.names + names.filter { !web.names.contains($0) }
        let samples = editor.lastFaceSamples
        let refs = await PersonRecognitionService.shared.lookupReferences(person, samples: samples)
        let clues = (names + spare.filter { !names.contains($0) })
        let note = [subtitles.isEmpty ? "" : "등장 구간 자막 · " + subtitles.prefix(4).joined(separator: ", "), web.note]
            .filter { !$0.isEmpty }.joined(separator: "\n")
        guard let backend = refs.first?.backend else {
            return (.init(names: clues, reason: "비교할 얼굴이 선명하지 않습니다.", evidence: note), false)
        }
        let dedicated = backend.hasPrefix("CoreML")
        var offline = false
        var candidates: [String: PersonLookup.Match] = [:]
        var scores: [String: PersonLookup.PortraitScore] = [:]
        for name in names.prefix(6) {
            guard !Task.isCancelled else { return (.init(), false) }
            status("‘\(name)’ 공개 사진을 비교하는 중…")
            do {
                if cache.names[name] == nil {
                    cache.names[name] = PersonAutoLookup.exact(try await PersonLookupService.search(name), name: name)
                }
                for match in (cache.names[name] ?? []).prefix(3) where candidates[match.id] == nil {
                    guard !Task.isCancelled else { return (.init(), false) }
                    candidates[match.id] = match
                    let photos = await cache.photos(match, backend: backend)
                    let rows = photos.map { photo in
                        refs.map { PersonStoryEngine.cosineDistance(photo.vector, $0.sample.embedding) }
                    }
                    scores[match.id] = PersonLookup.portraitScore(rows: rows, linked: photos.prefix(while: { $0.linked }).count, dedicated: dedicated)
                }
            } catch { offline = true }
        }
        let chosen = PersonLookup.winner(scores, dedicated: dedicated).flatMap { candidates[$0] }
        let reason: String
        if chosen != nil { reason = "" }
        else if scores.isEmpty { reason = offline ? "인터넷 응답이 없습니다." : "비교할 공개 인물 사진을 확보하지 못했습니다." }
        else if scores.values.contains(where: { $0.eligible }) { reason = "여러 후보의 얼굴이 비슷해 판단을 보류했습니다." }
        else { reason = "얼굴 일치 근거가 부족합니다." }
        let proof = chosen.flatMap { scores[$0.id] }.map { "공개 사진과 유사한 얼굴 · 사진 \($0.votes)장" } ?? "얼굴 일치 미확인"
        let evidence = [note, "\(backend) · 영상 얼굴 \(refs.count)장 · \(proof)"].filter { !$0.isEmpty }.joined(separator: "\n")
        let verified = chosen.flatMap { scores[$0.id] }.map {
            dedicated && $0.eligible && (($0.votes >= 2 && $0.distance <= 0.44) ||
                ($0.distance <= 0.08 && (!subtitles.isEmpty || PersonLookup.query(person.name) != nil)))
        } ?? false
        return (.init(match: chosen, names: clues.filter { $0 != chosen?.name }, reason: reason,
                      evidence: evidence, canAutoFill: verified), offline)
    }

    struct Verdict {
        /// 뚜렷하게 닮은 한 사람입니다. 애매하면 nil입니다.
        var match: PersonLookup.Match?
        var photos = 0
        /// 닮은 순서로 적은 이름입니다. 사진이 모자라 정하지 못한 사람을 사용자가 고를 때 씁니다.
        var near: [(name: String, distance: Float)] = []
    }

    /// 이름마다 위키데이터의 같은 이름 사람을 찾아 공개 사진과 얼굴을 견줍니다.
    /// 밖으로 나가는 것은 이름뿐이고, 견주는 일은 이 Mac에서 합니다.
    static func verify(_ refs: [PersonRecognitionService.Reference], names: [String], cache: LookupCache) async -> Verdict {
        guard let backend = refs.first?.backend, backend.hasPrefix("CoreML") else { return Verdict() }
        var near: [String: Float] = [:], candidates: [String: PersonLookup.Match] = [:], scores: [String: PersonLookup.PortraitScore] = [:]
        for name in names {
            guard !Task.isCancelled else { return Verdict() }
            if cache.names[name] == nil { cache.names[name] = (try? await PersonLookupService.search(name)).map { PersonAutoLookup.exact($0, name: name) } }
            for match in (cache.names[name] ?? []).prefix(3) where candidates[match.id] == nil {
                guard !Task.isCancelled else { return Verdict() }
                candidates[match.id] = match
                let photos = await cache.photos(match, backend: backend)
                let rows = photos.map { photo in refs.map { PersonStoryEngine.cosineDistance(photo.vector, $0.sample.embedding) } }
                scores[match.id] = PersonLookup.portraitScore(rows: rows, linked: photos.prefix(while: { $0.linked }).count, dedicated: true)
                if let distance = scores[match.id]?.distance { near[name] = min(near[name] ?? 9, distance) }
            }
        }
        var verdict = Verdict(near: near.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.map { ($0.key, $0.value) })
        if let id = PersonLookup.winner(scores, dedicated: true) { verdict.match = candidates[id]; verdict.photos = scores[id]?.votes ?? 0 }
        return verdict
    }

    /// Keep public vectors only for the current batch. Never upload video frames.
    @MainActor final class LookupCache {
        struct Photo { let vector: [Float]; let linked: Bool }
        var names: [String: [PersonLookup.Match]] = [:]
        var vectors: [String: [Photo]] = [:]

        func photos(_ match: PersonLookup.Match, backend: String) async -> [Photo] {
            let key = backend + match.id
            if let cached = vectors[key] { return cached }
            var files = Array(match.portraits.prefix(4))
            let linked = files.count
            if files.count < 4 {
                let more = (try? await PersonLookupService.additionalPortraits(match)) ?? []
                files += PersonStoryEngine.stratifiedSample(more, limit: 5)
            }
            var result: [Photo] = []
            var seen = Set<String>()
            let unique = files.enumerated().filter { seen.insert($0.element.replacingOccurrences(of: "_", with: " ")).inserted }
            for start in stride(from: 0, to: unique.count, by: 3) {
                guard !Task.isCancelled, result.count < 4 else { break }
                let batch = unique.dropFirst(start).prefix(3)
                let fetched = await withTaskGroup(of: (Int, PersonRecognitionService.Reference?).self) { group in
                    for (index, file) in batch {
                        group.addTask { (index, await PersonWebSearch.portrait(file)) }
                    }
                    var items: [(Int, PersonRecognitionService.Reference)] = []
                    for await (index, face) in group {
                        if let face, face.backend == backend { items.append((index, face)) }
                    }
                    return items.sorted { $0.0 < $1.0 }
                }
                for (index, face) in fetched {
                    let vector = face.sample.embedding
                    guard !result.contains(where: { PersonStoryEngine.cosineDistance($0.vector, vector) < 0.006 }) else { continue }
                    result.append(Photo(vector: vector, linked: index < linked))
                }
            }
            vectors[key] = result
            return result
        }
    }
}

extension PersonRecognitionService {
    func lookupReferences(_ person: RecognizedPerson, samples: [FaceSample]) -> [Reference] {
        guard person.recognitionKind != .voice else { return [] }
        let backend = activeBackendName()
        var refs: [Reference] = []
        if backend == person.faceBackend, !person.centroidEmbedding.isEmpty {
            let windows = Dictionary(grouping: person.appearances, by: \.sourcePath)
            let eligible = samples.filter { sample in
                guard sample.embedding.count == person.centroidEmbedding.count, sample.captureQuality >= 0.25,
                      abs(sample.yawRadians) <= 0.55,
                      windows[sample.sourcePath]?.contains(where: { $0.startTime <= sample.timestamp && sample.timestamp <= $0.endTime }) == true
                else { return false }
                return PersonStoryEngine.cosineDistance(sample.embedding, person.centroidEmbedding) < (backend.hasPrefix("CoreML") ? 0.32 : 0.12)
            }.sorted { $0.captureQuality > $1.captureQuality }
            for sample in eligible {
                if refs.contains(where: { $0.sample.sourcePath == sample.sourcePath && abs($0.sample.timestamp - sample.timestamp) < 0.75 }) { continue }
                refs.append(Reference(sample: sample, backend: backend))
                if refs.count == 7 { break }
            }
        }
        if refs.isEmpty, let data = person.thumbnailJPEGData, let faces = try? references(.clipboard(data)), faces.count == 1 {
            return faces
        }
        return refs
    }
}


/// One cancellable lookup per editor. Stage every result before changing the scan.
@MainActor @Observable final class PersonAutoFill {
    static let action = "전체 인물 정보 자동 입력"
    private(set) var running = false
    private(set) var status = ""
    private(set) var completed = 0
    private(set) var total = 0
    private(set) var results: [UUID: PersonSuggestion] = [:]
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var token = UUID()
    @ObservationIgnored private var rejected: [UUID: Set<String>] = [:]

    func reject(_ id: UUID, match: PersonLookup.Match) {
        rejected[id, default: []].insert(match.id)
        results[id] = nil
    }

    func cancel(reset: Bool = false) {
        token = UUID()
        job?.cancel()
        job = nil
        running = false
        status = reset ? "" : "검색을 중지했습니다. 저장된 정보는 그대로입니다."
        if reset { results = [:]; rejected = [:] }
    }

    static func targets(_ people: [RecognizedPerson]) -> [RecognizedPerson] {
        people.filter { $0.recognitionKind != .voice && $0.profile == nil }
    }

    func start(editor: VideoEditorModel, app: AppModel) {
        guard !running, !editor.isScanningPeople, !editor.isReclusteringPeople, !editor.editChat.busy else { return }
        let original = editor.recognizedPeople
        let people = Self.targets(original)
        guard !people.isEmpty else { status = "정보를 입력할 얼굴이 없습니다."; return }
        let project = editor.project
        let version = editor.activePersonScanVersionID
        let scan = editor.personScanRun
        let id = UUID()
        token = id
        running = true
        completed = 0
        total = people.count
        status = "전체 얼굴 확인 중…"
        job = Task { [weak self, weak editor, weak app] in
            guard let self, let editor, let app else { return }
            defer {
                if self.token == id { self.running = false; self.job = nil }
            }
            do {
                let batch = try await PersonInfoFinder.collectAll(people, editor: editor, app: app) { n, message in
                    guard self.token == id else { return }
                    self.completed = n
                    self.status = message
                }
                guard !Task.isCancelled, self.token == id else { return }
                guard editor.project == project, editor.activePersonScanVersionID == version,
                      editor.personScanRun == scan, !editor.isScanningPeople, !editor.isReclusteringPeople,
                      editor.recognizedPeople == original else {
                    self.status = "영상이나 인물 정보가 변경되어 저장을 보류했습니다. 다시 검색해 주세요."
                    return
                }
                self.completed = people.count
                self.apply(batch.results, editor: editor, offline: batch.offline)
            } catch {
                if self.token == id { self.status = "검색이 중단되어 저장하지 않았습니다." }
            }
        }
    }

    func apply(_ candidates: [UUID: PersonSuggestion], editor: VideoEditorModel, offline: Bool = false) {
        let people = editor.recognizedPeople
        let targets = Self.targets(people)
        let ids = Set(targets.map(\.id))
        let hits = candidates.filter { ids.contains($0.key) }.values.compactMap(\.match)
        let counts = Dictionary(grouping: hits, by: \.id)
        var updates: [(UUID, String, PersonProfile)] = []
        var review: [UUID: PersonSuggestion] = [:]
        for person in targets {
            guard var result = candidates[person.id] else { continue }
            if let hit = result.match {
                if rejected[person.id]?.contains(hit.id) == true {
                    result.match = nil
                    result.reason = "제외한 후보입니다."
                } else if counts[hit.id]?.count != 1 || people.contains(where: {
                    $0.id != person.id && ((!hit.profile.link.isEmpty && $0.profile?.link == hit.profile.link) ||
                        (!PersonIndex.isAutomaticName($0.name) && $0.name == hit.name))
                }) {
                    result.evidence += "\n다른 인물과 후보가 겹쳐 확인이 필요합니다."
                } else if result.canAutoFill && !hit.profile.isEmpty && !hit.name.isEmpty {
                    let name = PersonIndex.isAutomaticName(person.name) || person.name.isEmpty ? hit.name : person.name
                    updates.append((person.id, name, hit.profile))
                    continue
                } else {
                    result.evidence += "\n자동 입력에 필요한 얼굴 일치 근거가 부족합니다."
                }
            }
            review[person.id] = result
        }
        if !updates.isEmpty {
            editor.pushPersonEditUndoSnapshot(actionLabel: Self.action)
            for (id, name, profile) in updates {
                guard let index = editor.recognizedPeople.firstIndex(where: { $0.id == id }) else { continue }
                editor.renamePerson(id, to: name)
                editor.recognizedPeople[index].profile = profile
            }
            editor.savePersonScanVersion(label: Self.action, isAutoSaved: true)
        }
        results = review
        status = "\(targets.count)명 검색 · \(updates.count)명 입력 · \(review.count)명 미확인" +
            (offline ? " · 일부 인터넷 응답 없음" : "")
    }
}
