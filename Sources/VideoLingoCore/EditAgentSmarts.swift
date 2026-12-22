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
        "cut_range": "잘라|자르|지워|지우|삭제|빼|없애|컷|남기|남겨|줄여|줄이|짧|정리|다듬|요약|하이라이트|쇼츠|숏|만들|추려|뽑|초로|분으로|덜어|날려|늘어|지루|건너|스킵|골라|압축|타이트|군더더기|필요없|편집|살려",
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
