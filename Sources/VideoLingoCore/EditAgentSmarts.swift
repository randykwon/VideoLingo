import Foundation

// MARK: - 더 똑똑한 편집 에이전트
// 1) 고치기: 모델이 잘못 부른 도구를 이유와 함께 돌려줘 한 번 더 고치게 합니다(호출 단위 수리).
// 2) 말 경계 맞춤: 내용으로 가리킨 자르기 경계가 문장 중간이면 가까운 문장 경계로 옮깁니다.
// 3) 되묻기: 가리키는 곳이 여러 군데면 고르게 묻습니다(ask_user).
// 4) 배운 예시: 사용자가 실행하고 되돌리지 않은 요청을 비슷한 요청의 예시로 다시 보여 줍니다.

/// 에이전트가 사용자에게 고르라고 묻는 질문.
public struct EditAgentQuestion: Sendable, Equatable {
    public var question: String
    public var options: [String]

    public init(question: String, options: [String]) {
        self.question = question
        self.options = options
    }

    /// ask_user 도구 인자를 질문으로 바꿉니다. 선택지는 '|'로 나눕니다.
    public static func decode(_ args: [String: Any]) -> EditAgentQuestion? {
        guard let q = (args["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else { return nil }
        let raw = (args["options"] as? String) ?? ""
        var options: [String] = []
        for part in raw.split(separator: "|") {
            let item = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !item.isEmpty, !options.contains(item) { options.append(String(item.prefix(60))) }
        }
        return EditAgentQuestion(question: q, options: Array(options.prefix(5)))
    }
}

public enum EditAgentRepair {

    /// 응답 JSON에서 해석하지 못한 도구 호출을 이유와 함께 돌려줍니다. JSON이 아니면 그 사실을 알려 줍니다.
    public static func problems(in raw: String, duration: Double, playhead: Double, allowReads: Bool, request: String = "") -> [String] {
        guard let json = EditAgentPromptBuilder.extractJSONObject(from: raw), let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["응답이 JSON 객체가 아닙니다. {\"reply\":...,\"actions\":[...]} 하나로만 답하세요."]
        }
        let items = obj["actions"] as? [[String: Any]] ?? []
        var notes: [String] = []
        for item in items {
            let tool = ((item["tool"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let args = item["args"] as? [String: Any] ?? [:]
            guard let spec = EditAgentCatalog.spec(tool) else {
                notes.append("'\(tool)'는 없는 도구입니다. 목록에 있는 도구만 쓰세요.")
                continue
            }
            switch spec.group {
            case .read:
                if !allowReads { notes.append("'\(tool)'는 지금 쓸 수 없습니다. 조회 결과로 바로 편집 도구를 고르세요.") }
            case .ask:
                if EditAgentQuestion.decode(args) == nil { notes.append("ask_user에는 question이 꼭 있어야 합니다.") }
            case .edit, .control:
                if EditAgentPromptBuilder.decodeForTesting(tool: tool, args: args, duration: duration, playhead: playhead) == nil {
                    let missing = spec.args.filter { $0.required && args[$0.name] == nil }.map(\.name)
                    let why = missing.isEmpty ? "인자 값이 허용 범위를 벗어났습니다" : "필수 인자 \(missing.joined(separator: ", "))가 없습니다"
                    notes.append("\(tool): \(why). 형식은 \(spec.promptLine.dropFirst(2))")
                }
                for key in args.keys where !spec.args.contains(where: { $0.name == key }) {
                    notes.append("\(tool): '\(key)'라는 인자는 없습니다.")
                }
                if tool == "set_speed_range", let rate = (args["rate"] as? NSNumber)?.doubleValue, abs(rate - 1) < 0.01 {
                    notes.append("set_speed_range rate 1은 아무것도 바꾸지 않습니다. 자르려면 cut_range를 쓰세요.")
                }
            }
        }
        // 자르라고 했는데 자르는 도구가 하나도 없으면(묻기·조회도 아니면) 알려 줍니다.
        let compact = request.replacingOccurrences(of: " ", with: "")
        let wantsCut = ["잘라", "자르", "삭제", "빼줘", "없애"].contains { compact.contains($0) }
        let tools = items.compactMap { ($0["tool"] as? String)?.lowercased() }
        let cutTools: Set<String> = ["cut_range", "keep_range", "remove_silences", "split_at", "ask_user", "delete_subtitle", "set_volume", "style_subtitle", "graphic"]
        if wantsCut, !tools.isEmpty, !tools.contains(where: { cutTools.contains($0) || EditAgentCatalog.readToolNames.contains($0) }) {
            notes.append("요청은 자르기인데 자르는 도구가 없습니다. 구간을 자르려면 cut_range, 어느 곳인지 모르면 ask_user를 쓰세요.")
        }
        if case .ready? = RandomTrackCut.read(request), !tools.contains(where: { ["random_cut", "ask_user"].contains($0) || EditAgentCatalog.readToolNames.contains($0) }) {
            notes.append("요청은 트랙에서 랜덤으로 뽑아 새 영상을 만드는 것인데 random_cut이 없습니다. random_cut을 넣으세요.")
        }
        if tools.contains("random_cut"), !tools.contains("set_aspect_ratio"),
           compact.lowercased().range(of: "세로|9:16|쇼츠|숏츠|숏폼|릴스|틱톡", options: .regularExpression) != nil {
            notes.append("세로 영상을 원하는데 set_aspect_ratio shortForm9x16이 없습니다. random_cut과 함께 넣으세요.")
        }
        for tool in EditAgentRelevance.unrequested(tools: tools, request: request) where !notes.contains(where: { $0.hasPrefix(tool) }) {
            notes.append("\(tool)은 요청에 없는 작업입니다. 빼세요.")
        }
        return notes
    }

    /// 고치기 요청에 붙일 글.
    public static func repairBlock(problems: [String], previous: String) -> String {
        (["[이전 답의 문제 — 고쳐서 JSON 전체를 다시 보내세요]"] + problems.prefix(6).map { "- \($0)" }
            + ["[이전 답]", String(previous.prefix(1200))]).joined(separator: "\n")
    }

    /// 자르기·남기기 경계가 말 중간이면 가까운 문장 경계로 옮깁니다(maxShift초 이내일 때만).
    public static func snapToSpeech(_ actions: [EditAgentAction], project: VideoEditProject, maxShift: Double = 1.2) -> (actions: [EditAgentAction], notes: [String]) {
        let lines = EditAgentGrounding.transcript(of: project)
        guard !lines.isEmpty else { return (actions, []) }
        var notes: [String] = []

        func snap(_ t: Double) -> Double {
            guard t > 0.05, t < project.totalDuration - 0.05,
                  let line = lines.first(where: { $0.start + 0.3 < t && t < $0.end - 0.3 }) else { return t }
            let target = (t - line.start) <= (line.end - t) ? line.start : line.end
            return abs(target - t) <= maxShift ? target : t
        }

        let out = actions.map { action -> EditAgentAction in
            guard action.isEnabled else { return action }
            let (s, e, keep): (Double, Double, Bool)
            switch action.kind {
            case .cutRange(let a, let b): (s, e, keep) = (a, b, false)
            case .keepRange(let a, let b): (s, e, keep) = (a, b, true)
            default: return action
            }
            let ns = snap(s), ne = snap(e)
            guard (ns != s || ne != e), ne - ns > 0.2 else { return action }
            notes.append("말이 끊기지 않게 \(sec(s))~\(sec(e))초를 \(sec(ns))~\(sec(ne))초로 맞췄어요.")
            var copy = action
            copy.kind = keep ? .keepRange(start: ns, end: ne) : .cutRange(start: ns, end: ne)
            copy.summary = EditAgentAction.defaultSummary(for: copy.kind)
            return copy
        }
        return (out, notes)
    }

    static func sec(_ t: Double) -> String { String(format: "%.1f", max(0, t)) }
}

// MARK: - 배운 예시

public struct EditAgentExample: Codable, Sendable, Equatable {
    public var request: String
    public var actionsJSON: String
    public var date: Date

    public init(request: String, actionsJSON: String, date: Date = Date()) {
        self.request = request
        self.actionsJSON = actionsJSON
        self.date = date
    }
}

public enum EditAgentExampleBank {
    public static let storageKey = "editAgent.examples.v1"
    public static let capacity = 40
    static let generic = ["만들", "영상", "비디오", "편집", "해주", "바꿔", "바꾸", "넣어", "추가", "다시", "전부", "모두", "하게", "으로", "에서"]

    /// 새 예시를 넣습니다. 같은 요청은 새것으로 바꾸고, 넘치면 오래된 것부터 뺍니다.
    public static func adding(_ example: EditAgentExample, to bank: [EditAgentExample]) -> [EditAgentExample] {
        let key = normalized(example.request)
        guard !key.isEmpty, example.actionsJSON.count <= 1500 else { return bank }
        var out = bank.filter { normalized($0.request) != key }
        out.append(example)
        return Array(out.suffix(capacity))
    }

    public static func removing(request: String, from bank: [EditAgentExample]) -> [EditAgentExample] {
        let key = normalized(request)
        return bank.filter { normalized($0.request) != key }
    }

    /// 요청과 낱말이 많이 겹치는 예시를 고릅니다(최근 것 우선).
    public static func relevant(to request: String, in bank: [EditAgentExample], limit: Int = 3) -> [EditAgentExample] {
        // "만들어", "영상"처럼 어디에나 나오는 말만 겹친 예시는 비슷한 요청이 아닙니다.
        let query = EditAgentGrounding.tokens(request).filter { word in !generic.contains { word.hasPrefix($0) } }
        guard !query.isEmpty else { return [] }
        return bank.enumerated()
            .filter { EditAgentRelevance.unrequested(tools: EditAgentRelevance.tools(inActionsJSON: $0.element.actionsJSON), request: $0.element.request).isEmpty }
            .map { (score: EditAgentGrounding.score($0.element.request, query), order: $0.offset, item: $0.element) }
            .filter { $0.score >= 2 }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order > $1.order }
            .prefix(limit).map(\.item)
    }

    public static func promptBlock(_ examples: [EditAgentExample]) -> String? {
        guard !examples.isEmpty else { return nil }
        return (["[이 사용자가 전에 실행하고 유지한 비슷한 요청 — 시각은 지금 프로젝트에 맞게 다시 정하세요]"]
            + examples.map { "- \"\($0.request.prefix(80))\" → \($0.actionsJSON.prefix(400))" }).joined(separator: "\n")
    }

    /// LLM 응답에서 실행된 편집 도구 호출만 JSON 배열 글로 꺼냅니다(조회·되묻기 제외).
    public static func actionsJSON(fromRaw raw: String) -> String? {
        guard let json = EditAgentPromptBuilder.extractJSONObject(from: raw), let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["actions"] as? [[String: Any]] else { return nil }
        let kept = items.filter {
            guard let tool = ($0["tool"] as? String)?.lowercased(), let spec = EditAgentCatalog.spec(tool) else { return false }
            return spec.group == .edit
        }
        guard !kept.isEmpty, let out = try? JSONSerialization.data(withJSONObject: kept, options: [.sortedKeys]) else { return nil }
        return String(data: out, encoding: .utf8)
    }

    static func normalized(_ s: String) -> String {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }
}

// MARK: - 여러 트랙에서 랜덤으로 뽑아 새 영상 만들기

/// "V1, V2, V3에서 랜덤하게 뽑아 3분짜리 만들어줘" 같은 요청입니다.
public struct RandomTrackCut: Sendable, Equatable {
    /// 1 = V1, 2 = V2 … 비어 있으면 모든 영상 트랙.
    public var tracks: [Int]
    /// 완성 길이(초).
    public var duration: Double
    /// 컷 하나의 평균 길이(초). nil이면 5초 안팎.
    public var clipLength: Double?

    public init(tracks: [Int] = [], duration: Double, clipLength: Double? = nil) {
        self.tracks = Array(Set(tracks)).sorted()
        self.duration = min(7200, max(1, duration.isFinite ? duration : 60))
        self.clipLength = clipLength.map { min(120, max(0.5, $0.isFinite ? $0 : 5)) }
    }

    public var summary: String {
        let names = tracks.isEmpty ? "모든 영상 트랙" : tracks.map { "V\($0)" }.joined(separator: "·")
        let pace = clipLength.map { String(format: " (컷 약 %g초)", $0) } ?? ""
        return "\(names)에서 랜덤으로 뽑아 \(Self.clock(duration)) 영상 만들기\(pace)"
    }

    static func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)초" }
        return s % 60 == 0 ? "\(s / 60)분" : "\(s / 60)분 \(s % 60)초"
    }

    // MARK: 요청 해석

    public enum Reading: Sendable, Equatable {
        case ready(RandomTrackCut)
        /// 랜덤 영상 요청은 맞는데 길이가 없음.
        case needsDuration
    }

    /// 랜덤 추출 요청이면 해석합니다. '랜던'처럼 흔한 오타와 받아쓰기 표기도 받아들입니다.
    public static func read(_ text: String) -> Reading? {
        let s = text.lowercased().filter { !$0.isWhitespace }
        guard s.range(of: "[랜렌][덤던]|램덤|무작위|임의로|random", options: .regularExpression) != nil,
              s.range(of: "만들|뽑|섞|편집|구성|추출|골라|이어|생성", options: .regularExpression) != nil else { return nil }
        let clip = seconds(in: s, followedBy: "씩")
        let rest = clip.map { s.replacingOccurrences(of: $0.matched, with: "") } ?? s
        guard let total = seconds(in: rest, followedBy: "") else { return .needsDuration }
        return .ready(RandomTrackCut(tracks: trackNumbers(in: s), duration: total.value, clipLength: clip?.value))
    }

    /// 랜덤 추출 말고 다른 편집도 함께 부탁했는지(그러면 언어 모델이 나눠 처리합니다).
    public static func asksForMore(_ text: String) -> Bool {
        let s = text.lowercased().filter { !$0.isWhitespace }
        return s.range(of: "자막|음악|bgm|효과|스티커|색감|색보정|전환|템플릿|세로|9:16|16:9|정사각|쇼츠|숏폼|릴스|배속|줌|잡음|그래픽|필터", options: .regularExpression) != nil
    }

    static func trackNumbers(in compact: String) -> [Int] {
        let s = compact.replacingOccurrences(of: "브이", with: "v")
        if let m = s.firstMatch(of: /v([1-9])(?:부터|~|-)v?([1-9])(?![0-9분초])/), let a = Int(m.1), let b = Int(m.2), a < b {
            return Array(a...b)
        }
        if let m = s.firstMatch(of: /v([1-9])에서v?([1-9])까지/), let a = Int(m.1), let b = Int(m.2), a < b { return Array(a...b) }
        var found = s.matches(of: /v([1-9])(?![0-9])/).compactMap { Int($0.1) }
        // "v1,2,3"처럼 V를 한 번만 쓴 경우.
        if let m = s.firstMatch(of: /v([1-9](?:[,·\/][1-9](?![0-9분초:]))+)/) {
            found += m.1.compactMap { $0.wholeNumberValue }
        }
        return Array(Set(found)).sorted()
    }

    private static func seconds(in s: String, followedBy suffix: String) -> (value: Double, matched: String)? {
        let number = "([0-9]+(?:\\.[0-9]+)?|[일이삼사오육칠팔구십]+)"
        let pattern = "(?:\(number)시간)?(?:\(number)분(반)?)?(?:\(number)초)?\(suffix)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = s as NSString
        for m in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            func value(_ i: Int) -> Double? {
                let r = m.range(at: i)
                return r.location == NSNotFound ? nil : amount(ns.substring(with: r))
            }
            guard value(1) != nil || value(2) != nil || value(4) != nil else { continue }
            let half = m.range(at: 3).location == NSNotFound ? 0.0 : 30
            let total = (value(1) ?? 0) * 3600 + (value(2) ?? 0) * 60 + half + (value(4) ?? 0)
            if total > 0 { return (total, ns.substring(with: m.range)) }
        }
        return nil
    }

    private static func amount(_ s: String) -> Double? {
        if let d = Double(s) { return d }
        let digits: [Character: Double] = ["일": 1, "이": 2, "삼": 3, "사": 4, "오": 5, "육": 6, "칠": 7, "팔": 8, "구": 9]
        var total = 0.0, last = 0.0
        for c in s {
            if c == "십" { total += max(1, last) * 10; last = 0 } else { last = digits[c] ?? 0 }
        }
        return total + last > 0 ? total + last : nil
    }

    // MARK: 만들기

    public struct Output: Sendable {
        public var project: VideoEditProject
        /// 트랙 번호 → 뽑은 컷 수.
        public var counts: [Int: Int]
        public var notes: [String]
        public var detail: String {
            let parts = counts.keys.sorted().map { "V\($0) \(counts[$0] ?? 0)컷" }
            return (["\(RandomTrackCut.clock(project.totalDuration)) · " + parts.joined(separator: " · ")] + notes).joined(separator: "\n")
        }
    }

    public struct Failure: Error, Equatable { public let message: String }

    private struct Span { var path: String; var name: String; var total: Double; var start: Double; var end: Double
        var length: Double { end - start }
    }

    /// 트랙마다 고르게, 같은 원본 구간은 두 번 쓰지 않고 뽑아 V1에 이어 붙인 새 타임라인을 만듭니다.
    public func build<R: RandomNumberGenerator>(from project: VideoEditProject, using rng: inout R,
                                                isUsable: (String) -> Bool = { _ in true }) -> Result<Output, Failure> {
        let lanes = project.videoLanes
        let wanted = tracks.isEmpty ? Array(1...(lanes.count + 1)) : tracks
        var pool: [Int: [Span]] = [:]
        var notes: [String] = []
        var offline = Set<String>()
        // 랜덤 영상을 한 번 만들면 V2 이상이 비워집니다. 그 뒤 같은 요청을 다시 하면 미디어 보관함에서 빈 트랙을 채웁니다.
        let onV1 = Set(project.clips.map(\.sourcePath))
        var spare = lanes.isEmpty && !tracks.isEmpty
            ? project.mediaBin.filter { !$0.isImage && !onV1.contains($0.sourcePath) && $0.duration > 0.4 && isUsable($0.sourcePath) } : []
        for number in wanted {
            var spans: [Span] = []
            if number == 1 {
                spans = project.clips.filter { $0.freezeFrame == nil }.map {
                    Span(path: $0.sourcePath, name: $0.displayName, total: $0.sourceDuration, start: $0.sourceStart, end: $0.sourceEnd)
                }
            } else if lanes.indices.contains(number - 2) {
                spans = lanes[number - 2].items.filter { !$0.isImage }.map {
                    Span(path: $0.sourcePath, name: URL(fileURLWithPath: $0.sourcePath).lastPathComponent,
                         total: $0.sourceDuration, start: $0.sourceStart, end: $0.sourceEnd)
                }
            } else if !spare.isEmpty {
                let asset = spare.removeFirst()
                spans = [Span(path: asset.sourcePath, name: asset.displayName, total: asset.duration, start: asset.inPoint, end: asset.outPoint)]
                notes.append("V\(number)이(가) 비어 있어 미디어 보관함의 ‘\(asset.displayName)’에서 뽑았어요.")
            }
            spans = spans.filter {
                if isUsable($0.path) { return true }
                offline.insert(URL(fileURLWithPath: $0.path).lastPathComponent)
                return false
            }
            if spans.isEmpty { notes.append("V\(number)에는 뽑을 영상이 없어 건너뛰었어요.") } else { pool[number] = Self.merged(spans) }
        }
        if !offline.isEmpty { notes.append("원본을 찾을 수 없는 영상은 뺐어요: " + offline.sorted().joined(separator: ", ")) }
        guard !pool.isEmpty else {
            return .failure(.init(message: (["뽑을 영상이 없습니다. 트랙에 영상을 먼저 올려 주세요."] + notes).joined(separator: "\n")))
        }

        // 먼저 타임라인에 올린 구간만 쓰고, 그걸로 길이가 모자랄 때만 같은 원본의 나머지까지 넓힙니다.
        var drawn = draw(from: pool, using: &rng)
        if drawn.left > 0.05 {
            let whole = pool.mapValues { spans in
                Self.merged(spans.map { span in
                    var full = span
                    full.start = 0
                    full.end = max(span.total, span.end)
                    return full
                })
            }
            let wider = draw(from: whole, using: &rng)
            if wider.left < drawn.left - 0.05 {
                drawn = wider
                notes.append("타임라인에 올린 구간만으로는 모자라 같은 영상의 나머지 부분에서도 뽑았어요.")
            }
        }
        let (picks, counts, left) = drawn
        guard !picks.isEmpty else { return .failure(.init(message: "뽑을 만큼 긴 영상이 없습니다.")) }
        if left > 0.5 {
            notes.append("고른 트랙의 영상이 모자라 \(Self.clock(duration)) 대신 \(Self.clock(duration - left))로 만들었어요(같은 장면은 반복하지 않았어요).")
        }

        var output = project
        var cues: [UUID: [EditableSubtitleCue]] = [:]
        let tracksWithCues = project.subtitleTracks.map { ($0, FootageIndexer.sourceCues(for: project, track: $0)) }
        var t = 0.0
        output.clips = picks.map { item in
            let span = item.span
            for (track, bySource) in tracksWithCues {
                for cue in bySource[span.path] ?? [] where cue.end > span.start + 0.05 && cue.start < span.end - 0.05 {
                    let a = t + max(cue.start, span.start) - span.start, b = t + min(cue.end, span.end) - span.start
                    guard b - a >= 0.2 else { continue }
                    cues[track.id, default: []].append(EditableSubtitleCue(startTime: a, endTime: b, text: cue.text, speaker: cue.speaker))
                }
            }
            t += span.length
            return VideoClipSegment(sourcePath: span.path, displayName: span.name, sourceDuration: span.total,
                                    sourceStart: span.start, sourceEnd: span.end)
        }
        for i in output.subtitleTracks.indices {
            output.subtitleTracks[i].cues = (cues[output.subtitleTracks[i].id] ?? []).sorted { $0.startTime < $1.startTime }
        }
        // 옛 타임라인 시각에 묶인 것들은 새 영상과 맞지 않습니다. 남겨 두면 V2 이상이 새 V1을 가립니다.
        output.overlayClips = []
        output.multicamSession = nil
        output.dubbingTrack = nil
        output.dynamicReframe = nil
        output.graphicLayers = []
        output.trackedAttachments = []
        // 뽑은 원본에서 떼어 둔 음성도 뺍니다. 새 컷은 자기 음성을 갖고 있어 두 소리가 겹칩니다.
        let used = Set(picks.map(\.span.path))
        output.audioTracks.removeAll { used.contains($0.sourcePath) || $0.linkedVideoID != nil || (!$0.isLooping && $0.effectiveDuration < 30) }
        return .success(Output(project: output, counts: counts, notes: notes))
    }

    private var shortest: Double { min(1, clipLength ?? 1, duration) }

    /// 트랙마다 고르게 뽑습니다. `left`는 채우지 못한 길이입니다.
    private func draw<R: RandomNumberGenerator>(from source: [Int: [Span]], using rng: inout R)
        -> (picks: [(track: Int, span: Span)], counts: [Int: Int], left: Double) {
        let least = shortest
        // 눈에 깜빡임처럼 보이는 1초 미만 자투리는 쓰지 않습니다.
        var pool = source.mapValues { $0.filter { $0.length >= least } }
        let average = min(clipLength ?? 5, max(0.5, duration / Double(max(1, pool.count))))
        var picks: [(track: Int, span: Span)] = []
        var counts: [Int: Int] = [:]
        var left = duration
        while left > 0.05 {
            // 가장 적게 뽑은 트랙부터(동률이면 무작위), 방금 쓴 트랙은 되도록 피합니다.
            let live = pool.filter { !$0.value.isEmpty }.map(\.key)
            guard !live.isEmpty else { break }
            let others = live.filter { $0 != picks.last?.track }
            let choices = others.isEmpty ? live : others
            let fewest = choices.map { counts[$0] ?? 0 }.min() ?? 0
            guard let track = choices.sorted().filter({ (counts[$0] ?? 0) == fewest }).randomElement(using: &rng),
                  let spans = pool[track] else { break }

            var want = clipLength ?? average * Double.random(in: 0.65...1.35, using: &rng)
            if left - want < 1 { want = left }
            // 충분히 긴 자리 중 길이에 비례해 고르고, 없으면 가장 긴 자리를 통째로 씁니다.
            let fits = spans.filter { $0.length >= want }
            var chosen = spans.max { $0.length < $1.length } ?? spans[0]
            if !fits.isEmpty {
                var roll = Double.random(in: 0..<fits.reduce(0) { $0 + $1.length }, using: &rng)
                chosen = fits[fits.count - 1]
                for span in fits {
                    if roll < span.length { chosen = span; break }
                    roll -= span.length
                }
            }
            var length = min(want, chosen.length)
            // 마지막에 아주 짧은 컷이 남지 않게 이번 컷을 조금 줄입니다.
            if left - length > 0.05, left - length < least, length - least >= least { length = left - least }
            let start = chosen.start + (chosen.length > length ? Double.random(in: 0...(chosen.length - length), using: &rng) : 0)
            var pick = chosen
            pick.start = start
            pick.end = start + length
            picks.append((track, pick))
            counts[track, default: 0] += 1
            left -= length
            // 같은 원본이 여러 트랙에 있어도 같은 장면이 두 번 나오지 않게 모든 트랙에서 뺍니다.
            for key in pool.keys { pool[key] = Self.removing(pick, from: pool[key] ?? []).filter { $0.length >= least } }
        }
        return (picks, counts, left)
    }

    /// 같은 원본에서 겹치는 구간을 하나로 합칩니다.
    private static func merged(_ spans: [Span]) -> [Span] {
        var out: [Span] = []
        for span in spans.sorted(by: { ($0.path, $0.start) < ($1.path, $1.start) }) {
            if let last = out.last, last.path == span.path, span.start <= last.end + 0.001 {
                out[out.count - 1].end = max(last.end, span.end)
            } else { out.append(span) }
        }
        return out.filter { $0.length >= 0.4 }
    }

    private static func removing(_ used: Span, from spans: [Span]) -> [Span] {
        spans.flatMap { span -> [Span] in
            guard span.path == used.path, used.start < span.end, used.end > span.start else { return [span] }
            var a = span, b = span
            a.end = used.start
            b.start = used.end
            return [a, b].filter { $0.length >= 0.4 }
        }
    }
}

// MARK: - 요청에 없는 꾸미기 걸러내기

/// 작은 모델은 모르는 요청을 받으면 엉뚱한 스티커·템플릿을 넣곤 합니다. 요청에 근거가 없으면 빼고, 예시로도 배우지 않습니다.
public enum EditAgentRelevance {
    static let evidence: [String: String] = [
        "add_sticker": "스티커|이모지|이모티콘|박수|하트|불꽃|폭죽",
        "remove_sticker": "스티커|이모지|이모티콘|박수|하트|불꽃|폭죽",
        "set_aspect_ratio": "비율|세로|가로|정사각|9:16|16:9|1:1|쇼츠|숏츠|숏폼|릴스|틱톡|인스타|유튜브",
        "apply_design_template": "템플릿|디자인|예능|시네마|브이로그|다큐|리뷰|레트로|vhs|쇼츠|숏츠|숏폼|릴스|틱톡",
        "insert_sfx": "효과음|소리|사운드|sfx|우쉬|딩동|붐|셔터|글리치|비프|팝",
        "apply_speed_curve": "속도|배속|빠르|빨리|빨라|느리|느려|슬로|천천히|몽타주|리듬|템포|박진|불릿|점프|커브|곡선",
        "auto_zoom": "줌|확대|강조|클로즈업|당겨|펀치",
        "apply_transitions": "전환|디졸브|페이드|트랜지션|와이프|슬라이드|이어|넘어가|사이",
        "apply_lut": "색|lut|루트|필름|흑백|톤|시네마|파스텔|필터",
        "adjust_color": "색|흑백|밝|어둡|어두|톤|채도|대비|따뜻|차갑|차가|시원|화사|칙칙|선명|뽀샤|노출|필터",
        "configure_voice": "소리|음성|목소리|잡음|노이즈|소음|울려|울림|잔향|에코|또렷|오디오|마이크|대사|들리|들려",
        "style_subtitle": "자막|글자|글씨|캡션|텍스트",
        "delete_subtitle": "자막|글자|글씨|캡션",
        "set_volume": "소리|음악|bgm|브금|볼륨|음량|오디오|효과음|노래|음소거|시끄|원음|목소리|음성",
        "set_speed_range": "속도|배속|배로|빠르|빨리|빨라|느리|느려|천천|슬로|타임랩스|스피드|템포",
        "split_at": "나눠|나누|분할|쪼개|끊|갈라|split|잘라|자르|컷",
        "cut_range": "잘라|자르|지워|지우|삭제|빼|없애|컷|남기|남겨|줄여|줄이|짧|정리|다듬|요약|하이라이트|쇼츠|숏|만들|추려|뽑|초로|분으로|덜어|들어내|날려|날리|짤라|늘어|지루|건너|스킵|골라|압축|타이트|군더더기|필요없|편집|살려",
        "insert_freeze_frame": "멈|정지|프리즈|스틸|얼려|freeze|스톱",
        "toggle_reverse": "거꾸로|역재생|되감|뒤로",
        "set_stabilization": "흔들|안정|손떨림",
        "set_export_preset": "해상도|4k|1080|720|2160|화질|프레임|fps|내보내|출력|uhd",
        "edit_subtitle": "자막|글자|글씨|문구|캡션|텍스트|바꿔|바꾸|고쳐|고치|수정|오타|맞춤법|번역|다듬|줄여|말투|존댓말|대사|멘트|제목",
        "time_subtitle": "자막|싱크|캡션",
        "rewrite_subtitles": "자막|번역|말투|반말|존댓말|맞춤법|캡션",
        "move_clip": "순서|옮겨|옮기|이동|맞바|뒤바|자리|맨앞|맨뒤",
        "fade_audio": "서서히|점점|천천히|페이드|스르륵|자연스럽게",
        "add_subtitle": "자막|글자|글씨|텍스트|문구|캡션|제목|써|적어|라고|멘트|인사(?!할|하)",
    ]
    private static let openEnded = "알아서|멋|재미|재밌|꾸며|꾸미|예쁘|이쁘|스타일|느낌|화려|분위기|완성|다듬|연출|효과|처럼|같이|추천"

    static func isOpenEnded(_ s: String) -> Bool {
        s.replacingOccurrences(of: "전환효과|효과음", with: "", options: .regularExpression).range(of: openEnded, options: .regularExpression) != nil
    }

    /// 요청에 근거가 없는 꾸미기 도구 이름들.
    public static func unrequested(tools: [String], request: String) -> [String] {
        let s = request.lowercased().filter { !$0.isWhitespace }
        // '전환 효과', '효과음'의 '효과'는 알아서 꾸며 달라는 말이 아닙니다.
        guard s.count > 8, !isOpenEnded(s) else { return [] }
        return tools.filter { tool in
            guard let pattern = evidence[tool] else { return false }
            return s.range(of: pattern, options: .regularExpression) == nil
        }
    }

    static func tools(inActionsJSON json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return items.compactMap { ($0["tool"] as? String)?.lowercased() }
    }

    public static func tool(of action: EditAgentAction) -> String? {
        switch action.kind {
        case .addSticker: "add_sticker"
        case .setAspectRatio: "set_aspect_ratio"
        case .applyDesignTemplate: "apply_design_template"
        case .insertSFX: "insert_sfx"
        case .applyLUTPreset: "apply_lut"
        case .applySpeedCurvePreset: "apply_speed_curve"
        case .autoZoom: "auto_zoom"
        case .applyTransitionToAllClips: "apply_transitions"
        case .adjustColor, .colorRange: "adjust_color"
        case .styleSubtitles: "style_subtitle"
        case .removeSubtitles: "delete_subtitle"
        case .timeSubtitle: "time_subtitle"
        case .rewriteSubtitles: "rewrite_subtitles"
        case .phraseSubtitles: "phrase_subtitles"
        case .moveClip: "move_clip"
        case .removeStickers: "remove_sticker"
        case .setVolume: "set_volume"
        case .configureVoiceEnhancement: "configure_voice"
        case .splitAt: "split_at"
        case .setSpeedRange: "set_speed_range"
        case .cutRange: "cut_range"
        case .insertFreezeFrame: "insert_freeze_frame"
        case .editSubtitle: "edit_subtitle"
        case .toggleReverseSelectedClip: "toggle_reverse"
        case .setStabilizationSelectedClip: "set_stabilization"
        case .setExportPreset: "set_export_preset"
        case .addSubtitleAtPlayhead, .addSubtitleAt: "add_subtitle"
        default: nil
        }
    }

    /// 고치기까지 했는데도 남은 엉뚱한 작업을 실행 전에 뺍니다.
    public static func filtered(_ response: EditAgentResponse, request: String) -> EditAgentResponse {
        var out = response
        let bad = Set(unrequested(tools: response.actions.compactMap(tool(of:)), request: request))
        guard !bad.isEmpty else { return response }
        let dropped = response.actions.filter { tool(of: $0).map(bad.contains) ?? false }
        out.actions.removeAll { action in dropped.contains { $0.id == action.id } }
        // 일부가 엉뚱했던 답은 배우지 않습니다.
        out.rawJSON = nil
        let note = "요청에 없던 작업은 뺐어요: " + dropped.map(\.summary).joined(separator: ", ")
        if out.actions.isEmpty {
            var empty = EditAgentResponse(reply: "이 요청에 맞는 편집 방법을 찾지 못해 아무것도 바꾸지 않았습니다. 트랙·길이·구간처럼 바꿀 것을 조금 더 구체적으로 알려 주세요.",
                                          actions: [], source: response.source)
            empty.lookups = response.lookups
            return empty
        }
        out.adjustments.append(note)
        return out
    }
}

// MARK: - 조건 교집합 (인물 · 화면 글자 · 대사 · 장면)

/// 인물 등장·화면 글자(OCR)·대사·장면 근거를 타임라인 시각 구간으로 바꾸고, 여러 조건이 함께 맞는 때를 구합니다.
/// 모델에게 시각을 짐작하게 하지 않고 앱이 근거로 계산합니다.
public enum EditMoments {
    public enum Condition: Sendable, Hashable {
        case person(String)
        /// 이 사람이 말하는 동안입니다. 자막의 화자 이름으로 찾습니다.
        case speaks(String)
        case screenText(String)
        case said(String)
        /// ShotCard.shot 값(close · wide · medium · insert)
        case shot(String)
        /// ShotCard.quality 값(dark · shaky · blurry · black)
        case quality(String)

        public var title: String {
            switch self {
            case .person(let name): "\(name) 등장"
            case .speaks(let name): "\(name)의 말"
            case .screenText(let text): "화면 글자 ‘\(text)’"
            case .said(let text): "대사 ‘\(text)’"
            case .shot(let kind): (ShotCard.shotTitles[kind] ?? kind) + " 장면"
            case .quality(let kind): (ShotCard.qualityTitles[kind] ?? kind) + " 장면"
            }
        }

        /// 이 조건을 따지려면 있어야 하는 자료.
        public var needs: String {
            switch self {
            case .person: "인물 색인"
            case .speaks: "화자가 붙은 자막"
            case .screenText: "화면 글자 분석"
            case .said: "자막"
            case .shot, .quality: "영상 전체 분석"
            }
        }
    }

    public struct Found: Sendable, Equatable {
        public var ranges: [Range<Double>]
        /// 근거 자료가 없어 따지지 못한 조건. 비어 있지 않으면 ranges는 나머지 조건만의 결과입니다.
        public var unknown: [Condition]
        public var seconds: Double { EditMoments.length(ranges) }
        /// 모든 조건을 근거로 따졌는지.
        public var isComplete: Bool { unknown.isEmpty }
    }

    static func key(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// 한 조건이 맞는 타임라인 구간. 근거 자료가 아예 없으면 nil입니다(맞는 곳이 없다는 []와 다릅니다).
    public static func ranges(for condition: Condition, project: VideoEditProject, people: [PersonIndex.Entry]) -> [Range<Double>]? {
        let total = project.totalDuration
        func clamp(_ list: [Range<Double>]) -> [Range<Double>] {
            union(list.compactMap { r in
                let a = max(0, r.lowerBound), b = min(total, r.upperBound)
                return a < b ? a..<b : nil
            })
        }
        switch condition {
        case .person(let name):
            guard !people.isEmpty else { return nil }
            let k = key(name)
            return clamp(people.filter { key($0.name) == k }.flatMap { $0.spans.map { $0.start..<$0.end } })
        case .speaks(let name):
            let lines = EditAgentGrounding.transcript(of: project).filter { $0.speaker != nil }
            guard !lines.isEmpty else { return nil }
            let k = key(name)
            return clamp(lines.filter { key($0.speaker ?? "") == k }.map { $0.start..<max($0.end, $0.start + 0.2) })
        case .said(let text):
            let lines = EditAgentGrounding.transcript(of: project)
            guard !lines.isEmpty else { return nil }
            let k = key(text)
            guard !k.isEmpty else { return [] }
            return clamp(lines.filter { key($0.text).contains(k) }.map { $0.start..<max($0.end, $0.start + 0.2) })
        case .screenText(let text):
            guard let index = project.footageIndex, index.covers(project) else { return nil }
            let rows = index.timelineText(for: project)
            guard !rows.isEmpty else { return nil }
            let k = key(text)
            guard !k.isEmpty else { return [] }
            let times = rows.filter { $0.sample.confidence >= 0.4 && key($0.sample.text).contains(k) }.map(\.time).sorted()
            // 화면 글자는 띄엄띄엄 찍은 표본이므로 가까운 관측끼리 이어 한 구간으로 봅니다.
            var spans: [Range<Double>] = []
            for t in times {
                if let last = spans.last, t - last.upperBound <= 1.5 {
                    spans[spans.count - 1] = last.lowerBound..<(t + 1)
                } else {
                    spans.append(max(0, t - 1)..<(t + 1))
                }
            }
            return clamp(spans)
        case .shot(let kind), .quality(let kind):
            guard let index = project.footageIndex, index.covers(project), !index.cards.isEmpty else { return nil }
            let byShot: Bool = if case .shot = condition { true } else { false }
            return clamp(index.timelineCards(for: project)
                .filter { byShot ? $0.card.shot == kind : $0.card.quality == kind }
                .map { $0.start..<$0.end })
        }
    }

    /// 모든 조건이 함께 맞는 구간(교집합).
    public static func find(_ conditions: [Condition], project: VideoEditProject, people: [PersonIndex.Entry]) -> Found {
        var result: [Range<Double>]?
        var unknown: [Condition] = []
        for condition in conditions {
            guard let r = ranges(for: condition, project: project, people: people) else {
                unknown.append(condition)
                continue
            }
            result = result.map { intersect($0, r) } ?? r
        }
        return Found(ranges: (result ?? []).filter { $0.upperBound - $0.lowerBound >= 0.3 }, unknown: unknown)
    }

    public static func intersect(_ a: [Range<Double>], _ b: [Range<Double>]) -> [Range<Double>] {
        var out: [Range<Double>] = []
        for x in a {
            for y in b {
                let s = max(x.lowerBound, y.lowerBound), e = min(x.upperBound, y.upperBound)
                if s < e { out.append(s..<e) }
            }
        }
        return union(out)
    }

    public static func union(_ list: [Range<Double>]) -> [Range<Double>] {
        var merged: [Range<Double>] = []
        for r in list.filter({ $0.upperBound > $0.lowerBound }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, r.lowerBound <= last.upperBound + 0.05 {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    public static func complement(_ list: [Range<Double>], total: Double) -> [Range<Double>] {
        var out: [Range<Double>] = []
        var cursor = 0.0
        for r in union(list) {
            if r.lowerBound > cursor + 0.05 { out.append(cursor..<min(total, r.lowerBound)) }
            cursor = max(cursor, r.upperBound)
        }
        if total > cursor + 0.05 { out.append(cursor..<total) }
        return out
    }

    public static func length(_ list: [Range<Double>]) -> Double {
        union(list).reduce(0) { $0 + $1.upperBound - $1.lowerBound }
    }

    static func shared(_ a: [Range<Double>], _ b: [Range<Double>]) -> Double { length(intersect(a, b)) }

    public static func text(_ list: [Range<Double>], limit: Int = 8) -> String {
        guard !list.isEmpty else { return "맞는 구간 없음" }
        let shown = list.prefix(limit).map { String(format: "%.1f~%.1f초", $0.lowerBound, $0.upperBound) }.joined(separator: ", ")
        return shown + (list.count > limit ? " 외 \(list.count - limit)곳" : "") + String(format: " (합계 %.1f초)", length(list))
    }

    /// 말 속의 장면 조건. strict이면 ‘클로즈업 장면’처럼 장면을 가리키는 말이 붙은 것만 봅니다(‘어둡게 해줘’는 색 보정).
    public static func sceneConditions(_ text: String, strict: Bool = true) -> [Condition] {
        let c = text.lowercased().filter { !$0.isWhitespace }
        let tail = strict ? "[가-힣]{0,3}(?:장면|샷|부분|컷|구간|화면)" : ""
        let shots: [(String, String)] = [("클로즈업|근접|얼굴이크게", "close"), ("넓은|와이드|전경|풀샷", "wide"),
                                         ("미디엄|상반신", "medium"), ("인서트", "insert")]
        let qualities: [(String, String)] = [("어두운|어둡게나온|깜깜한", "dark"), ("흔들린|흔들리는", "shaky"),
                                             ("흐린|흐릿한|초점이?나간|뿌연", "blurry"), ("검은|까만|블랙", "black")]
        var out: [Condition] = []
        for (pattern, kind) in shots where c.range(of: "(?:\(pattern))\(tail)", options: .regularExpression) != nil { out.append(.shot(kind)) }
        for (pattern, kind) in qualities where c.range(of: "(?:\(pattern))\(tail)", options: .regularExpression) != nil { out.append(.quality(kind)) }
        return out
    }

    /// find_moments 조회 도구의 결과 글.
    public static func lookup(args: [String: Any], project: VideoEditProject, people: [PersonIndex.Entry]) -> String {
        func value(_ name: String) -> String? {
            let v = (args[name] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return v.isEmpty ? nil : v
        }
        var conditions: [Condition] = []
        if let names = value("person") {
            conditions += names.split(whereSeparator: { ",·&".contains($0) }).map { .person($0.trimmingCharacters(in: .whitespaces)) }
        }
        if let names = value("speaker") {
            conditions += names.split(whereSeparator: { ",·&".contains($0) }).map { .speaks($0.trimmingCharacters(in: .whitespaces)) }
        }
        if let text = value("text") { conditions.append(.screenText(text)) }
        if let said = value("said") { conditions.append(.said(said)) }
        if let scene = value("scene") { conditions += sceneConditions(scene, strict: false) }
        guard !conditions.isEmpty else { return "find_moments: person·speaker·text·said·scene 중 하나는 있어야 합니다." }
        let found = find(conditions, project: project, people: people)
        var out = "find_moments(" + conditions.map(\.title).joined(separator: " ∩ ") + "): " + text(found.ranges)
        if !found.unknown.isEmpty {
            out += "\n확인하지 못한 조건: " + found.unknown.map { "\($0.title)(\($0.needs) 필요)" }.joined(separator: ", ")
        }
        return out
    }
}

// MARK: - 요청 분해 · 금지 조건 · 가상 타임라인 검증

/// 사용자 요청을 할 일·금지로 나누고, 각 절의 조건(인물·화면 글자·대사·장면·시각)을 근거로 구간까지 계산합니다.
/// 모델에게 미리 보여 주고(빠뜨리지 않게), 계획과 미리 돌려 본 타임라인을 이것과 견줍니다.
public struct EditRequestPlan: Sendable, Equatable {
    public enum Role: String, Sendable { case task = "할 일", forbid = "금지" }

    public struct Item: Sendable, Equatable {
        public var text: String
        public var role: Role
        /// 이 절과 관련된 도구 이름들(확실하지 않으면 비어 있음).
        public var tools: [String]
        /// 숫자로 말한 구간(예: ‘처음 10초’).
        public var range: Range<Double>?
        public var conditions: [EditMoments.Condition]
        public var found: EditMoments.Found?
        /// ‘~만 남겨/모아’
        public var onlyThese: Bool
        /// ‘~ 지워/빼’
        public var removes: Bool
        /// 영상 자체(자르기·속도)를 건드리지 말라는 금지인지.
        public var guardsFootage: Bool

        /// "음악은 그대로 두고"·"전환은 필요 없고"는 할 일이 아니라 건드리지 말라는 말입니다.
        public var leaves: Bool {
            EditAgentIntent.has(EditAgentIntent.compact(EditAgentIntent.unquoted(text)), "그대로(?:두|둔|둬|놔|유지|남)|필요없")
        }

        /// 이 절이 가리키는 타임라인 구간. 조건을 다 따지지 못했으면 nil.
        public var area: [Range<Double>]? {
            if let found { return found.isComplete ? found.ranges : nil }
            return range.map { [$0] }
        }
    }

    public var items: [Item]
    public var total: Double

    public var tasks: [Item] { items.filter { $0.role == .task } }
    public var forbids: [Item] { items.filter { $0.role == .forbid } }

    /// 나눌 것이 없는 단순한 요청.
    public var isTrivial: Bool { tasks.count < 2 && forbids.isEmpty && items.allSatisfy { $0.conditions.isEmpty } }

    static let footageTools: Set<String> = ["cut_range", "split_at", "set_speed_range", "random_cut", "move_clip"]

    public static func read(_ request: String, project: VideoEditProject, people: [PersonIndex.Entry]) -> EditRequestPlan {
        let total = project.totalDuration
        // 따옴표 안은 자막에 넣을 글이거나 찾을 글이므로 나누기 전에 감춰 두었다가 되돌립니다.
        var quotes: [String] = []
        let masked = request.replacing(/[‘“"]([^’”"]{1,60})[’”"]/) { match -> String in
            quotes.append(String(match.1))
            return "⟦\(quotes.count - 1)⟧"
        }
        func restore(_ s: String) -> String {
            var out = s
            for (i, q) in quotes.enumerated() { out = out.replacingOccurrences(of: "⟦\(i)⟧", with: "‘\(q)’") }
            return out
        }
        var items: [Item] = []
        // "철수가 나오고 화면에 ‘할인’이 보이는 장면만 남겨줘"의 앞 절처럼 동작 없이 조건만 있는 절은 다음 절의 조건입니다.
        var carried: (text: String, conditions: [EditMoments.Condition])?
        // "v1, v2, v3"·"1, 2번"의 쉼표는 절 경계가 아닙니다.
        let listed = masked.replacingOccurrences(of: #"(?<=[0-9A-Za-z])\s*,\s*(?=[vV]?\s*[0-9])"#, with: "·", options: .regularExpression)
        let all = EditAgentIntent.clauses(listed)
        let speakers = EditAgentGrounding.speakers(of: project)
        for (n, clause) in all.enumerated() {
            let plain = EditAgentIntent.compact(clause.replacingOccurrences(of: #"⟦[0-9]+⟧"#, with: "‘’", options: .regularExpression))
            // "20초부터 40초까지 들어내고 앞뒤를 이어줘": 자르면 저절로 이어집니다.
            if n > 0, EditAgentIntent.has(plain, "^(?:앞뒤|나머지|남은(?:거|것|부분))[^0-9]*(?:이어|붙여|연결)"),
               EditAgentIntent.has(EditAgentIntent.compact(all[n - 1]), "들어내|잘라|자르|지우|지워|빼|삭제|없애|날리") { continue }
            let role: Role = EditAgentIntent.has(plain, EditAgentIntent.prohibition) ? .forbid : .task
            var tools = Set(EditAgentRelevance.evidence.filter { EditAgentIntent.has(plain, $0.value) }.map(\.key))
            if RandomTrackCut.read(restore(clause)) != nil { tools.insert("random_cut") }

            // "지수가 말하는 장면"은 화면에 나온 때가 아니라 지수가 말한 때입니다.
            let talks = EditAgentIntent.has(plain, "말하는|말한|말할|대사|얘기하|이야기하|발언|목소리")
            let voices = talks ? PersonIndex.mentioned(in: clause, entries: speakers).map(\.name) : []
            var conditions = voices.map { EditMoments.Condition.speaks($0) }
            conditions += PersonIndex.mentioned(in: clause, entries: people).filter { !voices.contains($0.name) }.map { .person($0.name) }
            let pointsAtTime = EditAgentIntent.has(plain, "장면|때|부분|구간|곳|순간|대목|동안")
            let writes = EditAgentIntent.has(plain, "넣|추가|달아|써줘|적어|띄워|바꿔|바꾸|고쳐|수정|으로|로바")
            if pointsAtTime && !writes {
                for match in clause.matches(of: /⟦([0-9]+)⟧/) {
                    guard let i = Int(match.1), quotes.indices.contains(i) else { continue }
                    let screen = EditAgentIntent.has(plain, "화면|글자|글씨|간판|텍스트|문구|보이|적힌|써있|쓰여|ocr|표지|자막에뜨")
                    conditions.append(screen ? .screenText(quotes[i]) : .said(quotes[i]))
                }
            }
            conditions += EditMoments.sceneConditions(plain)
            let only = EditAgentIntent.has(plain, "만(?:남|살|모|뽑|골|보여|이어|추려|써|쓰|있)|만으로|모아|추려|골라")
            let removes = !only && EditAgentIntent.has(plain, "잘라|자르|짤라|지워|지우|삭제|빼|없애|날려|날리|제거|덜어|들어내")
            if role == .task, tools.isEmpty, !conditions.isEmpty, !only, !removes, n < all.count - 1 {
                carried = (restore(clause), (carried?.conditions ?? []) + conditions)
                continue
            }
            var text = restore(clause)
            if let before = carried {
                conditions = before.conditions + conditions
                text = before.text + " · " + text
                carried = nil
            }
            var seen = Set<EditMoments.Condition>()
            conditions = conditions.filter { seen.insert($0).inserted }

            let guards = role == .forbid
                && (tools.isEmpty || !tools.isDisjoint(with: footageTools) || EditAgentIntent.has(plain, "건드|손대|그대로|유지"))
            items.append(Item(
                text: text, role: role, tools: tools.sorted(),
                range: EditAgentIntent.saidRange(plain, total: total),
                conditions: conditions,
                found: conditions.isEmpty ? nil : EditMoments.find(conditions, project: project, people: people),
                onlyThese: only, removes: removes, guardsFootage: guards))
        }
        return EditRequestPlan(items: items, total: total)
    }

    // MARK: 모델에게 보여 줄 글

    func advice(_ item: Item) -> String? {
        guard let area = item.area, !area.isEmpty, item.role == .task else { return nil }
        if item.onlyThese {
            if area.count == 1 { return String(format: "keep_range %.1f~%.1f를 쓰세요", area[0].lowerBound, area[0].upperBound) }
            return "그 밖의 구간(" + EditMoments.text(EditMoments.complement(area, total: total), limit: 6) + ")을 cut_range로 지우세요(keep_range를 여러 번 쓰지 마세요)"
        }
        if item.removes { return "cut_range로 " + EditMoments.text(area, limit: 6) + "를 지우세요" }
        return nil
    }

    func evidence(_ item: Item) -> String {
        guard let found = item.found else { return "" }
        var s = " → 조건 " + item.conditions.map(\.title).joined(separator: " ∩ ") + " = " + EditMoments.text(found.ranges)
        if !found.isComplete {
            s += " · 확인 못 한 조건: " + found.unknown.map { "\($0.title)(\($0.needs) 필요)" }.joined(separator: ", ") + " — 추측하지 말고 ask_user로 물으세요"
        } else if found.ranges.isEmpty {
            s += " — 편집하지 말고 맞는 곳이 없다고 답하세요"
        }
        return s
    }

    public var block: String {
        var lines = ["[요청 분해 — 할 일은 하나도 빠뜨리지 말고, 금지는 꼭 지키세요. 조건 구간은 앱이 근거로 계산한 타임라인 시각입니다]"]
        for (i, item) in tasks.enumerated() {
            lines.append("할 일 \(i + 1). \(item.text)" + evidence(item) + (advice(item).map { " · " + $0 } ?? ""))
        }
        for (i, item) in forbids.enumerated() {
            var line = "금지 \(i + 1). \(item.text)" + evidence(item)
            if let area = item.area, !area.isEmpty {
                line += " · " + EditMoments.text(area, limit: 6) + (item.guardsFootage ? "는 자르거나 속도를 바꾸지 마세요" : "에는 이 작업을 하지 마세요")
            } else if !item.tools.isEmpty, item.range == nil, item.found == nil {
                line += " · 쓰지 말 도구: " + item.tools.joined(separator: ", ")
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    /// 고칠 때 붙이는 할 일 점검표.
    public func checklist(_ actions: [EditAgentAction]) -> String {
        let missing = Set(uncovered(actions).map(\.text))
        var lines = ["[요청 점검표 — 됨은 그대로 두고 빠짐만 더하세요]"]
        for (i, item) in tasks.enumerated() {
            let mark = item.tools.isEmpty ? "?" : missing.contains(item.text) ? "빠짐" : "됨"
            lines.append("\(i + 1). [\(mark)] \(item.text)")
        }
        lines += forbids.map { "금지: \($0.text)" }
        return lines.joined(separator: "\n")
    }

    // MARK: 계획 검사

    static func tool(of action: EditAgentAction) -> String? {
        switch action.kind {
        case .keepRange, .removeSilences: "cut_range"
        case .randomCut: "random_cut"
        default: EditAgentRelevance.tool(of: action)
        }
    }

    /// 해 달라고 했는데 계획에 맞는 작업이 없는 할 일. 어디에 쓰인 작업인지 모르는 작업이 있으면 따지지 않습니다.
    public func uncovered(_ actions: [EditAgentAction]) -> [Item] {
        let on = actions.filter { $0.isEnabled && $0.mutatesProject }
        let used = on.map(Self.tool(of:))
        guard !on.isEmpty, used.allSatisfy({ $0 != nil }) else { return [] }
        let have = Set(used.compactMap { $0 })
        return tasks.filter { item in
            guard !item.tools.isEmpty, !item.leaves else { return false }
            // 조건으로 남기거나 지우는 일은 자르는 도구로만 할 수 있습니다.
            if item.found != nil, item.onlyThese || item.removes { return !have.contains("cut_range") }
            return have.isDisjoint(with: item.tools)
        }
    }

    /// 계획이 지우는 타임라인 구간(남기기는 그 밖을 지우는 것으로 봅니다).
    static func removed(_ actions: [EditAgentAction], total: Double) -> [Range<Double>] {
        var cuts: [Range<Double>] = [], keeps: [Range<Double>] = []
        for action in actions where action.isEnabled {
            switch action.kind {
            case .cutRange(let a, let b) where b > a: cuts.append(a..<b)
            case .keepRange(let a, let b) where b > a: keeps.append(a..<b)
            default: break
            }
        }
        return EditMoments.union(cuts + (keeps.isEmpty ? [] : EditMoments.complement(keeps, total: total)))
    }

    /// 한 작업이 건드리는 타임라인 구간.
    static func touched(_ action: EditAgentAction, total: Double) -> [Range<Double>] {
        switch action.kind {
        case .cutRange(let a, let b), .setSpeedRange(let a, let b, _): b > a ? [a..<b] : []
        case .keepRange(let a, let b): EditMoments.complement([a..<max(a, b)], total: total)
        case .colorRange(let r): r.end > r.start ? [r.start..<r.end] : []
        case .randomCut: total > 0 ? [0..<total] : []
        default: []
        }
    }

    /// 계획(작업 목록)을 요청과 견줘 고칠 점을 돌려줍니다.
    public func problems(_ actions: [EditAgentAction], coverage: Bool = true) -> [String] {
        var out: [String] = []
        for item in coverage ? uncovered(actions) : [] {
            out.append("요청한 ‘\(item.text)’을 하는 작업이 빠졌습니다." + (advice(item).map { " " + $0 + "." } ?? ""))
        }
        // 금지: 말한 구간 안에서 하지 말라고 한 일을 하는지.
        for item in forbids {
            guard let area = item.area, !area.isEmpty else { continue }
            for action in actions where action.isEnabled {
                let tool = Self.tool(of: action) ?? ""
                let banned = item.guardsFootage ? (Self.footageTools.contains(tool) || item.tools.contains(tool)) : item.tools.contains(tool)
                guard banned else { continue }
                let hit = EditMoments.intersect(Self.touched(action, total: total), area)
                guard EditMoments.length(hit) > 0.1 else { continue }
                out.append("‘\(item.text)’라고 하셨는데 ‘\(action.summary)’가 금지 구간 \(EditMoments.text(hit, limit: 3))을 건드립니다. 그 구간을 피해서 다시 쓰세요.")
            }
        }
        // 조건으로 남기기·지우기: 앱이 계산한 구간과 계획이 맞는지.
        let skip = actions.contains { $0.isEnabled && { if case .randomCut = $0.kind { true } else if case .removeSilences = $0.kind { true } else { false } }($0) }
        if !skip {
            let gone = Self.removed(actions, total: total)
            for item in tasks where item.found != nil && (item.onlyThese || item.removes) {
                guard let area = item.area, !area.isEmpty, EditMoments.length(area) < total - 0.5 else { continue }
                let need = EditMoments.length(area), slack = max(1, need * 0.1)
                if item.onlyThese {
                    let kept = EditMoments.complement(gone, total: total)
                    let extra = EditMoments.length(kept) - EditMoments.shared(kept, area)
                    let lost = need - EditMoments.shared(kept, area)
                    if extra > slack || lost > slack {
                        out.append(String(format: "‘%@’ 조건에 맞는 구간과 남는 영상이 다릅니다(조건 밖 %.1f초가 남고 조건 안 %.1f초가 지워짐).", item.text, max(0, extra), max(0, lost))
                                   + (advice(item).map { " " + $0 + "." } ?? ""))
                    }
                } else {
                    let extra = EditMoments.length(gone) - EditMoments.shared(gone, area)
                    let left = need - EditMoments.shared(gone, area)
                    if extra > slack || left > slack {
                        out.append(String(format: "‘%@’ 조건에 맞는 구간과 지우는 곳이 다릅니다(조건 밖 %.1f초를 지우고 조건 안 %.1f초가 남음).", item.text, max(0, extra), max(0, left))
                                   + (advice(item).map { " " + $0 + "." } ?? ""))
                    }
                }
            }
        }
        return out
    }

    // MARK: 가상 타임라인 검증

    /// 타임라인 구간이 쓰는 원본 구간(원본 경로별).
    static func material(_ area: [Range<Double>], in project: VideoEditProject) -> [(path: String, span: Range<Double>)] {
        var out: [(String, Range<Double>)] = []
        for placement in EditTimelineEngine.clipPlacements(in: project.clips) where placement.clip.freezeFrame == nil {
            let clip = placement.clip
            let rate = clip.playbackRate > 0 ? clip.playbackRate : 1
            for r in area {
                let a = max(r.lowerBound, placement.timelineStart), b = min(r.upperBound, placement.timelineEnd)
                guard b - a > 0.05 else { continue }
                let s = clip.sourceStart + (a - placement.timelineStart) * rate
                let e = clip.sourceStart + (b - placement.timelineStart) * rate
                out.append((clip.sourcePath, clip.isReversed ? (clip.sourceEnd - (e - clip.sourceStart))..<(clip.sourceEnd - (s - clip.sourceStart)) : s..<e))
            }
        }
        return out
    }

    /// 편집 뒤(또는 미리 돌려 본) 타임라인에 금지 구간의 영상이 그대로 남았는지 원본 기준으로 확인합니다.
    public func preserved(before: VideoEditProject, after: VideoEditProject) -> [String] {
        var out: [String] = []
        for item in forbids where item.guardsFootage {
            guard let area = item.area, !area.isEmpty else { continue }
            let pieces = Self.material(area, in: before)
            let need = pieces.reduce(0) { $0 + $1.span.upperBound - $1.span.lowerBound }
            guard need > 0.2 else { continue }
            var kept = 0.0
            for piece in pieces {
                let present = after.clips.filter { $0.sourcePath == piece.path && $0.freezeFrame == nil }.map { $0.sourceStart..<max($0.sourceStart, $0.sourceEnd) }
                kept += EditMoments.shared([piece.span], present)
            }
            if kept < need * 0.9 - 0.1 {
                out.append(String(format: "‘%@’라고 하셨는데 그 구간(%@)의 영상 %.1f초가 사라졌습니다.", item.text, EditMoments.text(area, limit: 3), need - kept))
            }
        }
        return out
    }

    /// 계획을 실제 프로젝트를 건드리지 않고 미리 돌려 보고, 요청과 어긋나는 점을 모읍니다.
    public func rehearse(_ actions: [EditAgentAction], project: VideoEditProject, request: String = "", trackID: UUID? = nil) -> [String] {
        let preview = EditAgentVerifier.preview(actions, project: project, request: request, trackID: trackID)
        guard preview.problems.isEmpty else { return preview.problems }
        return problems(actions) + preserved(before: project, after: preview.project)
    }
}
