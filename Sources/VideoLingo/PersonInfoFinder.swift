import Foundation
import VideoLingoCore

/// 인물마다 스스로 찾은 결과. 사용자가 맞다고 눌러야 이름과 정보가 붙습니다.
struct PersonSuggestion: Equatable {
    var match: PersonLookup.Match?
    /// 공개 정보는 못 찾았거나 더 살펴볼 이름 후보.
    var names: [String] = []
    /// 못 찾은 까닭.
    var reason = ""
    var evidence = ""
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
        var found = 0, looked = 0, offline = false
        for (n, target) in targets.enumerated() {
            guard !Task.isCancelled, editor.project.id == project else { return [.init(summary: summary, succeeded: false, detail: "찾기를 중지했습니다.")] }
            guard let person = editor.recognizedPeople.first(where: { $0.id == target.id }), person.profile == nil else { continue }
            looked += 1
            func status(_ what: String) { chat.statusText = "\(n + 1)/\(targets.count) · \(person.name) \(what)" }
            status("이름 단서를 읽는 중…")
            let result = await suggestion(for: person, spans: target.spans, on: editor, app: app, status: status)
            guard !Task.isCancelled, editor.project.id == project else { return [.init(summary: summary, succeeded: false, detail: "찾기를 중지했습니다.")] }
            chat.suggestions[person.id] = result.suggestion
            if result.suggestion.match != nil { found += 1 }
            offline = offline || result.offline
        }
        if looked == 0 { return [.init(summary: "이미 붙인 정보를 보여 드립니다", succeeded: true)] }
        if offline, found == 0 { return [.init(summary: summary, succeeded: false, detail: "인터넷에 연결하지 못했습니다. 이름 후보만 보여 드립니다.")] }
        return [.init(summary: "\(looked)명 중 \(found)명의 정보 후보를 찾음", succeeded: true, detail: offline ? "일부는 인터넷 응답이 없어 찾지 못했습니다." : nil)]
    }

    private static func suggestion(for person: RecognizedPerson, spans: [PersonIndex.Span], on editor: VideoEditorModel, app: AppModel, status: (String) -> Void) async -> (suggestion: PersonSuggestion, offline: Bool) {
        let path = person.appearances.first?.sourcePath ?? ""
        let title = URL(filePath: path).deletingPathExtension().lastPathComponent
        let project = editor.project
        let subtitles = await Task.detached(priority: .utility) {
            PersonLookup.subtitleNames(in: project, spans: spans)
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
        var reference: PersonRecognitionService.Reference?
        if person.recognitionKind != .voice, let photo = person.thumbnailJPEGData,
           let faces = try? await PersonRecognitionService.shared.references(.clipboard(photo)), faces.count == 1 {
            reference = faces.first
        }
        var offline = false
        var first: PersonLookup.Match?
        var best: (match: PersonLookup.Match, distance: Float)?
        for name in names.prefix(3) {
            guard !Task.isCancelled else { return (.init(), false) }
            status("‘\(name)’ 공개 사진과 정보를 확인하는 중…")
            do {
                let matches = Array(PersonAutoLookup.exact(try await PersonLookupService.search(name), name: name).prefix(4))
                guard !matches.isEmpty else { continue }
                if first == nil {
                    first = matches.first
                    if matches.count > 1, reference == nil {
                        let raw = try? await EditAgentService.complete(instructions: PersonAutoLookup.pickInstructions, prompt: PersonAutoLookup.pickPrompt(title: title, name: name, matches: matches),
                                                                      maximumTokens: 30, schema: PersonAutoLookup.pickSchema, editor: editor, app: app)
                        if let n = raw.flatMap({ PersonAutoLookup.pick(from: $0, count: matches.count) }) { first = matches[n] }
                    }
                }
                guard let reference else { break }
                for match in matches {
                    if let distance = await PersonWebSearch.similarPortrait(match, reference: reference, threshold: Float(editor.faceClusterSensitivity)),
                       distance < (best?.distance ?? 2) { best = (match, distance) }
                }
                if best != nil && web.names.contains(name) { break }
            } catch { offline = true }
        }
        let chosen = best?.match ?? first
        let note = [subtitles.isEmpty ? "" : "자막 후보 · " + subtitles.prefix(4).joined(separator: ", "),
                    web.note, best != nil ? "공개 사진과 유사한 얼굴" : "얼굴 일치 미확인"].filter { !$0.isEmpty }.joined(separator: "\n")
        let alternatives = (names + spare.filter { !names.contains($0) }).filter { $0 != chosen?.name }
        return (.init(match: chosen, names: alternatives, reason: chosen != nil ? "" :
            (offline ? "인터넷 응답이 없습니다." : "이름 후보의 공개 정보를 찾지 못했습니다."), evidence: note), offline)
    }
}
