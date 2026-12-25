import Foundation

/// 저장하는 대화 한 마디.
public struct ChatTurn: Codable, Sendable, Equatable, Identifiable {
    public struct Step: Codable, Sendable, Equatable {
        public var summary: String
        public var succeeded: Bool
        public var detail: String?
        public init(summary: String, succeeded: Bool, detail: String? = nil) {
            self.summary = summary
            self.succeeded = succeeded
            self.detail = detail
        }
    }

    public var id: UUID
    public var user: Bool
    public var text: String
    public var date: Date
    public var steps: [Step]
    public var options: [String]
    /// 인물 색인 답이면 보여 준 사람들.
    public var people: [UUID]
    /// 지난 대화 검색 답이면 찾은 대화들.
    public var chats: [UUID]
    /// nil for older turns whose input source was not recorded.
    public var voiceInput: Bool?
    /// 이 말이 알린 편집을 되돌렸는지.
    public var isUndone: Bool?

    public init(id: UUID = UUID(), user: Bool, text: String, date: Date = .now, steps: [Step] = [], options: [String] = [], people: [UUID] = [], chats: [UUID] = []) {
        self.id = id
        self.user = user
        self.text = text
        self.date = date
        self.steps = steps
        self.options = options
        self.people = people
        self.chats = chats
    }
}

/// 저장하는 대화 하나.
public struct ChatRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var title = ""
    public var isRenamed = false
    public var isPinned = false
    public var projectID: UUID
    public var sourcePath: String?
    public var created: Date
    public var updated: Date
    public var turns: [ChatTurn] = []
    /// 길어진 대화의 앞부분 요약과, 요약에 들어간 마디 수.
    public var summary = ""
    public var summarized = 0
    /// 기억으로 남길 것이 있는지 이미 살펴본 마디 수.
    public var memorized = 0
    /// 이 영상에서 정한 것이 있는지 이미 살펴본 마디 수.
    public var decided: Int?

    public init(id: UUID = UUID(), projectID: UUID, sourcePath: String? = nil, date: Date = .now) {
        self.id = id
        self.projectID = projectID
        self.sourcePath = sourcePath
        created = date
        updated = date
    }

    public var projectName: String {
        sourcePath.map { URL(filePath: $0).deletingPathExtension().lastPathComponent } ?? "영상 없음"
    }

    public mutating func append(_ turn: ChatTurn) {
        turns.append(turn)
        updated = turn.date
        if turn.user, title.isEmpty { title = Self.title(from: turn.text) }
    }

    public static func title(from text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let clean = line.trimmingCharacters(in: .whitespaces)
        return clean.count > 32 ? clean.prefix(31) + "…" : clean
    }

    public func belongs(to project: UUID, sourcePath path: String?) -> Bool {
        projectID == project || (path != nil && sourcePath == path)
    }
}

/// 대화를 넘어 이어지는 기억 하나.
public struct ChatMemoryItem: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var text: String
    /// nil이면 모든 영상에 씁니다.
    public var projectID: UUID?
    public var sourcePath: String?
    /// 앱이 대화에서 알아서 만든 기억이면 그 대화. 직접 알려 준 기억은 nil입니다.
    public var chatID: UUID?
    public var date: Date
    /// 있으면 이 영상에서 정한 중기 기억, 없으면 장기 기억입니다.
    public var decision: ChatDecision?

    public init(id: UUID = UUID(), text: String, projectID: UUID? = nil, sourcePath: String? = nil, chatID: UUID? = nil, date: Date = .now) {
        self.id = id
        self.text = text
        self.projectID = projectID
        self.sourcePath = sourcePath
        self.chatID = chatID
        self.date = date
    }

    public func applies(to project: UUID, sourcePath path: String?) -> Bool {
        projectID == nil || projectID == project || (path != nil && sourcePath == path)
    }
}

public struct ChatMemory: Codable, Sendable, Equatable {
    public var items: [ChatMemoryItem] = []
    /// 잊어 달라고 한 내용. 지난 대화에서 다시 만들어 넣지 않습니다.
    public var forgotten: [String] = []
    /// 대화에서 기억을 만들고 쓰기.
    public var isOn = true
    /// 지난 대화를 찾아 참고하기.
    public var searchesPast = true

    public init() {}

    static let maxItems = 60

    /// 새 기억을 더합니다. 이미 있으면 넣지 않고 false.
    @discardableResult
    public mutating func add(_ item: ChatMemoryItem, replacing old: UUID? = nil) -> Bool {
        var item = item
        item.text = String(item.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        guard !item.text.isEmpty else { return false }
        if item.chatID == nil {
            forgotten.removeAll { ChatRecall.isSame($0, item.text) }
        } else if forgotten.contains(where: { ChatRecall.isSame($0, item.text) }) {
            return false
        }
        // 이 영상에서 정한 것을 직접 기억해 달라고 하면 장기로 옮깁니다.
        items.removeAll { $0.isMidTerm && ($0.projectID == item.projectID || item.projectID == nil) && ChatRecall.isSame($0.text, item.text) }
        if items.contains(where: { !$0.isMidTerm && ($0.projectID == nil || $0.projectID == item.projectID) && ChatRecall.isSame($0.text, item.text) }) { return false }
        if let old { items.removeAll { $0.id == old } }
        items.append(item)
        // 넘치면 앱이 만든 오래된 것부터 뺍니다. 직접 알려 준 기억은 지우지 않습니다.
        while items.count(where: { !$0.isMidTerm }) > Self.maxItems, let n = items.firstIndex(where: { $0.chatID != nil && !$0.isMidTerm }) { items.remove(at: n) }
        return true
    }

    public mutating func forget(_ ids: Set<UUID>) {
        forgotten = Array((forgotten + items.filter { ids.contains($0.id) }.map(\.text)).suffix(100))
        items.removeAll { ids.contains($0.id) }
    }

    public func matching(_ query: String, among pool: [ChatMemoryItem]) -> [ChatMemoryItem] {
        let words = ChatRecall.words(query)
        guard !words.isEmpty else { return [] }
        let scored = pool.map { item in (item, words.filter { ChatRecall.compact(item.text).contains($0) }.count) }
        guard let best = scored.map(\.1).max(), best > 0 else { return [] }
        return scored.filter { $0.1 == best }.map(\.0)
    }
}

/// "기억해 줘", "잊어 줘" 같은 말.
public enum ChatMemoryCommand: Equatable, Sendable {
    case remember(String, onlyThisVideo: Bool)
    /// "방금 말한 거 기억해 줘"
    case rememberLast(onlyThisVideo: Bool)
    case forget(String)
    case show
    case searchChats(String)

    public static func parse(_ text: String) -> ChatMemoryCommand? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!~")))
        let compact = t.filter { !$0.isWhitespace }
        func first(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
                  let r = Range(m.range(at: 1), in: t) else { return nil }
            return t[r].trimmingCharacters(in: CharacterSet(charactersIn: " :,\"'‘’“”"))
        }
        func has(_ pattern: String) -> Bool { compact.range(of: pattern, options: .regularExpression) != nil }

        if has("^(?:나에대해|내취향을?|지금까지)?(?:뭘|뭐를|뭐|무엇을|어떤걸|어떤것을)?(?:기억하고있|기억하는게|기억한게)(?:어|니|나요|어요|는거|는게|뭐|뭐야|있어)*\\??$")
            || has("^(?:편집|내|저장한|저장된)?기억(?:을|를)?(?:보기|보여줘|보여주세요|목록|관리|열기|열어줘)$")
            || has("^나에대해(?:뭘|뭐|무엇을)알(?:고있)?(?:아|어|니|나요)\\??$") { return .show }

        if let q = first("^(?:지난|이전|예전|다른|옛날)\\s*(?:대화|채팅)(?:들)?\\s*(?:에서|중에서|중에|에)?\\s*(.+?)(?:을|를)?\\s*(?:찾아|검색)\\s*(?:해)?\\s*(?:줘|주세요|봐)?$") {
            return .searchChats(q)
        }

        let polite = "\\s*(?:줘|주세요|줄래|둬|두세요|놔|버려|버려줘|버려 줘)?$"
        if has("^(?:(?:전부|모두|다|싹)*잊어|(?:전부|모두|다|싹)*(?:모든)?기억(?:을|에서)?(?:전부|모두|다|싹)*(?:잊어|지워|삭제))(?:해|버려|줘|주세요|버려줘)*$") { return .forget("") }
        if let q = first("^(.+?)(?:에 대한|에 대해|라는|이라는|다는|은|는|을|를|도)?\\s*(?:거|것|걸|건)?(?:은|는|을|를)?\\s*(?:기억(?:은|을)?\\s*)?(?:이제\\s*)?(?:잊어|기억하지\\s*마|기억에서\\s*(?:지워|삭제해?|빼))\(polite)")
            ?? first("^(.+?)(?:에 대한|라는|이라는|다는)?\\s*기억(?:은|을)?\\s*(?:지워|삭제해?|빼)\(polite)") {
            return .forget(q)
        }

        // "…하고 앞으로도 이렇게 기억해 줘"는 편집 요청이 섞여 있으므로 평소대로 처리합니다(기억은 대화에서 만듭니다).
        guard !has("(?:고|서)(?:앞으로|다음부터|이제부터)"), !has("기억(?:해|하니|하지|나).*\\?$") else { return nil }
        let video = has("이영상|이번영상|이프로젝트|이번프로젝트|이번편|이작품|이번작품")
        guard let body = first("^(?:이걸|이거|이것을|이것|다음을|다음 내용을|꼭|잘)?\\s*기억해\\s*(?:줘|주세요|둬|두세요|놔)?\\s*[:：,]\\s*(.+)$")
            ?? first("^(.*?)\\s*(?:꼭|잘)?\\s*기억해\\s*(?:줘|주세요|줄래|둬|두세요|놔|놓아 줘|놔줘|둬줘)?$") else { return nil }
        var fact = body
        for tail in ["이라고", "라고", "라는 걸", "라는 것을", "다는 걸", "다는 것을", "다고"] where fact.hasSuffix(tail) {
            fact = String(fact.dropLast(tail.count)) + (tail.hasPrefix("다") ? "다" : "")
            break
        }
        if fact.hasSuffix("을") || fact.hasSuffix("를") { fact.removeLast() }
        fact = fact.trimmingCharacters(in: .whitespaces)
        let bare = fact.filter { !$0.isWhitespace }
        if bare.isEmpty || bare.range(of: "^(?:이|그|저|방금|위|아까|앞으로|이대로|이렇게|지금|말한|한|내용|거|것|걸|건|말|도|은|는|을|를|설정|요청|이영상|에서|만|의|에)+$", options: .regularExpression) != nil {
            return .rememberLast(onlyThisVideo: video)
        }
        return .remember(fact, onlyThisVideo: video)
    }
}

/// 대화 맥락·기억·지난 대화를 모델에 넘길 글로 만듭니다.
public enum ChatRecall {
    static func compact(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// 거의 같은 내용인지(두 글자씩 끊어 80% 이상 겹침).
    static func isSame(_ a: String, _ b: String) -> Bool {
        let x = Array(compact(a)), y = Array(compact(b))
        if x == y { return true }
        guard x.count > 3, y.count > 3 else { return false }
        var left = zip(x, x.dropFirst()).map { "\($0)\($1)" }
        let right = zip(y, y.dropFirst()).map { "\($0)\($1)" }
        let total = left.count + right.count
        var shared = 0
        for pair in right { if let n = left.firstIndex(of: pair) { left.remove(at: n); shared += 1 } }
        return Double(2 * shared) / Double(total) >= 0.8
    }

    private static let stop: Set<String> = ["지난번", "저번", "지난", "이전", "예전", "예전에", "대화", "채팅", "전에", "아까", "방금", "내가", "제가", "나는", "우리", "뭐라고", "뭐", "뭘", "어떤", "무엇", "했지", "했어", "했던", "말한", "말했", "말했지", "말했던", "얘기", "얘기한", "그때", "그거", "그", "이", "저", "기억", "기억나", "기억해", "대로", "것처럼", "거처럼", "해줘", "해주세요", "줘", "주세요", "찾아줘", "알려줘", "보여줘", "다시", "똑같이", "부탁", "요청", "요청한", "거", "것", "전부", "모두", "다", "싹", "잊어", "잊어줘", "지워", "지워줘", "삭제해", "삭제", "버려", "좀"]

    /// 찾기에 쓸 낱말. 조사를 떼어 "자막은"과 "자막을"이 같게 합니다.
    static func words(_ text: String) -> [String] {
        var out: [String] = []
        for raw in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            var w = String(raw)
            if stop.contains(w) { continue }
            for tail in ["에서", "으로", "처럼", "이랑", "하고", "까지", "부터", "은", "는", "이", "가", "을", "를", "에", "의", "로", "도", "만", "와", "과"] where w.hasSuffix(tail) && w.count - tail.count >= 2 {
                w.removeLast(tail.count)
                break
            }
            if w.count >= 2, !stop.contains(w), !out.contains(w) { out.append(w) }
        }
        return out
    }

    /// 지난 대화나 기억을 떠올려 달라는 말인지.
    public static func refersToPast(_ text: String) -> Bool {
        let c = text.filter { !$0.isWhitespace }
        return c.range(of: "지난번|저번|(?:지난|이전|예전|다른|옛날)(?:대화|채팅)|예전에|(?<![초분])전에(?:도|는)?(?:내가|제가)?(?:말|했|한것|한거|얘기|이야기|부탁|요청|알려|정한|정했)|기억나|기억(?:하지|하니|해)\\?|내가(?:좋아하|싫어하|선호하|말했|말한|뭐라고)|내취향|(?:늘|평소|원래|항상)(?:하던|처럼|대로|쓰던)|하던대로", options: .regularExpression) != nil
    }

    /// "지난번처럼 해줘"처럼 무엇을 할지는 지난 이야기를 봐야만 알 수 있는 말인지.
    public static func isVague(_ text: String) -> Bool { words(text).isEmpty }

    /// 편집해 달라는 말이 아니라 답을 바라는 물음인지.
    public static func isQuestion(_ text: String) -> Bool {
        let c = text.filter { !$0.isWhitespace }
        guard c.range(of: "(?:줘|주세요|줄래|해라|하자)[.!?]*$", options: .regularExpression) == nil else { return false }
        return c.hasSuffix("?") || c.range(of: "(?:뭐|뭘|무엇|무슨|어디|언제|누구|몇|어떤|어떻게|왜).*(?:지|어|야|니|까|나|요|라고|더라)[.!]*$|(?:기억나|했지|였지|했더라|였더라)[.!]*$", options: .regularExpression) != nil
    }

    /// "나는 빠른 컷을 좋아해"처럼 취향만 말하고 지금 편집을 부탁하지는 않은 말인지.
    public static func isStatement(_ text: String) -> Bool {
        guard isLasting(text), !isQuestion(text) else { return false }
        let c = text.filter { !$0.isWhitespace }.trimmingCharacters(in: CharacterSet(charactersIn: ".!~"))
        if c.range(of: "(?:말아|말아줘|말아주세요|마|마세요|말것)$", options: .regularExpression) != nil { return true }
        return c.range(of: "(?:줘|주세요|줄래|해라|하자|바꿔|넣어|만들어|적용|해봐|부탁해)", options: .regularExpression) == nil
    }

    /// 이번 요청에 쓸 기억. 관련 없는 취향까지 넘기면 작은 모델이 시키지 않은 편집을 더합니다.
    public static func relevant(_ items: [ChatMemoryItem], to request: String) -> [ChatMemoryItem] {
        if isOpenEnded(request) { return items }
        let asked = words(request)
        return items.filter { item in
            // 정한 것은 "바꿔줘" 같은 명령문이라 낱말로 견주면 아무 요청에나 걸립니다. 대상이 같은지 봅니다.
            if let decision = item.decision { return decision.concerns(request) }
            let body = compact(item.text), mine = words(item.text)
            return asked.contains { body.contains($0) } || mine.contains { compact(request).contains($0) }
        }
    }

    /// 취향 전체가 필요한 말인지("알아서 편집해줘").
    static func isOpenEnded(_ request: String) -> Bool {
        let c = request.filter { !$0.isWhitespace }
        return c.range(of: "편집해|편집하|편집을|만들|다듬|꾸며|알아서|하던|평소|취향|좋아하|싫어하|선호|스타일|느낌|추천|기억하", options: .regularExpression) != nil
    }

    /// 물음에 답만 할 때의 지시. 편집 도구를 주지 않으므로 타임라인이 바뀌지 않습니다.
    public static let answerInstructions = """
    /no_think
    당신은 영상 편집 앱의 도우미입니다. 아래 기억·지난 대화·지금까지의 대화·프로젝트 상태만 근거로 사용자의 물음에 한국어로 짧게 답하세요. 편집은 하지 않습니다. 어긋나는 내용이 있으면 가장 최근 것을 따르세요. 근거가 없으면 모른다고 하세요.
    JSON으로만 답하세요: {"reply":"…"}
    """
    public static let answerSchema = LLMResponseSchema(name: "chat_answer", schemaJSON: #"{"type":"object","additionalProperties":false,"required":["reply"],"properties":{"reply":{"type":"string"}}}"#)

    // MARK: 지금 대화

    /// 한 마디를 한 줄로.
    static func line(_ turn: ChatTurn, limit: Int) -> String {
        var text = turn.text.split(whereSeparator: \.isNewline).joined(separator: " / ")
        if text.count > limit { text = text.prefix(limit) + "…" }
        let done = turn.steps.filter(\.succeeded).map(\.summary).filter { !$0.hasPrefix("결과 확인") }
        let failed = turn.steps.filter { !$0.succeeded && $0.summary != "확인 필요" }.map(\.summary)
        if !done.isEmpty { text += " (실행함: \(done.prefix(6).joined(separator: ", ")))" }
        if !failed.isEmpty { text += " (실패: \(failed.prefix(3).joined(separator: ", ")))" }
        return "- \(turn.user ? "사용자" : "도우미"): \(text)"
    }

    /// 최근 말부터 글자 수 안에서 담고, 넘친 앞부분은 요약과 관련 있는 말로 대신합니다. `omitted`는 담지 못한 앞 마디 수입니다.
    public static func history(_ record: ChatRecord, request: String, budget: Int) -> (text: String, omitted: Int) {
        // 마지막 사용자 말은 지금 요청이므로 뺍니다.
        let turns = record.turns.last?.user == true ? Array(record.turns.dropLast()) : record.turns
        var kept: [String] = [], used = 0, start = turns.count
        while start > 0 {
            let turn = turns[start - 1]
            let text = line(turn, limit: turns.count - start < 4 ? 500 : (turn.user ? 300 : 160))
            guard used + text.count <= budget else { break }
            kept.insert(text, at: 0)
            used += text.count + 1
            start -= 1
        }
        guard start > 0 else { return (kept.joined(separator: "\n"), 0) }
        var head: [String] = []
        if !record.summary.isEmpty { head.append("- 앞부분 요약: \(record.summary.prefix(max(200, budget / 4)))") }
        let words = words(request)
        let related = turns[..<start].filter { t in t.user && words.contains { compact(t.text).contains($0) } }.suffix(3)
        let tail = related.map { "- (이번 말과 관련 있는 앞선 말) 사용자: \($0.text.prefix(160))" }
        return ((head + kept + tail).joined(separator: "\n"), start)
    }

    // MARK: 지난 대화

    public struct Hit: Sendable, Equatable {
        public var chat: UUID
        public var title: String
        public var date: Date
        public var text: String
    }

    /// 다른 대화에서 관련 있는 말을 찾습니다. 찾을 낱말이 없는 말("지난번처럼 해줘")이면 가장 최근 대화의 마지막 요청들을 돌려줍니다.
    public static func search(_ chats: [ChatRecord], query: String, excluding current: UUID?, limit: Int = 6) -> [Hit] {
        let words = words(query)
        let pool = chats.filter { $0.id != current }.sorted { $0.updated > $1.updated }
        func hit(_ chat: ChatRecord, _ n: Int) -> Hit {
            var text = line(chat.turns[n], limit: 240)
            if chat.turns[n].user, n + 1 < chat.turns.count, !chat.turns[n + 1].user { text += "\n  " + line(chat.turns[n + 1], limit: 160) }
            return Hit(chat: chat.id, title: chat.title, date: chat.turns[n].date, text: text)
        }
        guard !words.isEmpty else {
            guard let last = pool.first else { return [] }
            return last.turns.indices.filter { last.turns[$0].user }.suffix(3).map { hit(last, $0) }
        }
        var scored: [(score: Double, hit: Hit)] = []
        for chat in pool {
            for (n, turn) in chat.turns.enumerated() {
                // 답은 바로 앞 요청과 함께 보여 주므로 사용자 말을 먼저 칩니다.
                let body = compact(turn.text + turn.steps.map(\.summary).joined())
                let found = words.filter { body.contains($0) }
                guard !found.isEmpty else { continue }
                let index = turn.user || n == 0 || !chat.turns[n - 1].user ? n : n - 1
                let item = hit(chat, index)
                let score = Double(found.count) * (turn.user ? 1.2 : 1)
                if let old = scored.firstIndex(where: { $0.hit == item }) { scored[old].score = max(scored[old].score, score) }
                else { scored.append((score, item)) }
            }
        }
        // 낱말 여럿 중 하나만 겹친 것은 더 잘 맞는 것이 있으면 뺍니다.
        let best = scored.map(\.score).max() ?? 0
        return scored.filter { $0.score * 2 > best }.sorted { ($0.score, $0.hit.date) > ($1.score, $1.hit.date) }.prefix(limit).map(\.hit)
    }

    /// 모델에 넘길 기억과 지난 대화.
    public static func block(memories: [ChatMemoryItem], hits: [Hit], now: Date = .now) -> String? {
        var lines: [String] = []
        let decisions = memories.filter(\.isMidTerm), memories = memories.filter { !$0.isMidTerm }
        if !memories.isEmpty {
            lines.append("## 기억 (사용자가 전에 알려 준 취향과 사실. 이번 요청과 관련 있는 것만 따르고, 기억 때문에 요청에 없는 편집을 더하지 마세요. 지금 요청이 기억과 다르면 지금 요청이 우선)")
            lines += memories.suffix(40).map { "- \($0.projectID == nil ? "" : "(이 영상) ")\($0.text)" }
        }
        if !decisions.isEmpty {
            lines.append("## 이 영상에서 정한 것 (이미 실행한 요청. 뒤에 적힌 것이 최신이고 위의 기억보다 우선. 다시 실행하지 말고, 이번 요청에 필요한 색·위치·크기만 여기에 맞추세요)")
            lines += decisions.suffix(ChatDecision.limit).map { "- \($0.text.prefix(120))" }
        }
        if !hits.isEmpty {
            lines.append("## 지난 대화에서 찾은 내용 (다른 대화의 말. 시각과 클립 번호는 지금과 다를 수 있음)")
            let day = Date.FormatStyle(date: .numeric, time: .omitted, locale: Locale(identifier: "ko_KR"))
            for hit in hits { lines.append("- \(hit.date.formatted(day)) ‘\(hit.title)’\n  \(hit.text)") }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: 대화에서 기억 만들기

    /// 한 번 쓰고 마는 편집 지시가 아니라 앞으로도 쓸 취향·사실을 말한 것 같은지.
    public static func isLasting(_ text: String) -> Bool {
        guard ChatMemoryCommand.parse(text) == nil, !text.hasSuffix("?"), !text.hasPrefix("💡") else { return false }
        let cue = "(?<![초분클립번]\\s?)앞으로(?:도|는)?(?!\\s*(?:가|이동|옮|당|돌|넘|빨리|보내|밀|[0-9]))|항상|언제나|매번|다음부터|이제부터|평소|기본(?:으로|은|적으로)|좋아해|좋아하|좋아합|좋아한|싫어|선호|원칙|취향(?:은|이야|입니다)|(?:나는|난|저는|우리는|우린)\\s|(?:내|제|우리)\\s*(?:유튜브\\s*)?(?:채널|스타일|이름|브랜드|로고)"
        return text.range(of: cue, options: .regularExpression) != nil
    }

    public static let memorySchema = LLMResponseSchema(name: "chat_memory", schemaJSON: #"{"type":"object","additionalProperties":false,"required":["remember"],"properties":{"remember":{"type":"array","maxItems":8,"items":{"type":"object","additionalProperties":false,"required":["from","text","replaces"],"properties":{"from":{"type":"integer"},"text":{"type":"string"},"replaces":{"type":"integer"}}}}}}"#)

    public static let memoryInstructions = """
    /no_think
    당신은 영상 편집 앱의 기억 담당입니다. 사용자가 한 말에서 다음 대화에도 쓸 취향·습관·사실만 골라 짧은 한국어 문장으로 적습니다.
    규칙:
    1) 사용자가 말한 내용만 적고, 짐작을 더하지 마세요.
    2) 그때 한 번만 할 편집 지시는 적지 마세요. 예: "5초 앞으로 옮겨줘".
    3) 문장 하나에 사실 하나. 색·숫자·이름은 그대로 살리세요.
    4) from은 근거가 된 말의 번호입니다.
    5) 이미 있는 기억과 어긋나면 새 내용으로 적고 replaces에 그 기억 번호를 넣으세요. 아니면 replaces는 0입니다. 이미 있는 기억과 같은 내용이면 적지 마세요.
    JSON으로만 답하세요: {"remember":[{"from":1,"text":"로고는 오른쪽 위에 두기","replaces":0}]}. 적을 것이 없으면 {"remember":[]}.
    """

    public static func memoryPrompt(says: [String], known: [ChatMemoryItem]) -> String {
        "이미 있는 기억:\n" + (known.isEmpty ? "(없음)" : known.enumerated().map { "\($0.offset + 1). \($0.element.text)" }.joined(separator: "\n"))
            + "\n\n사용자가 한 말:\n" + says.enumerated().map { "\($0.offset + 1). \($0.element.prefix(300))" }.joined(separator: "\n")
    }

    public struct Learned: Equatable, Sendable {
        /// 근거가 된 말의 순서(0부터).
        public var from: Int
        public var text: String
        public var replaces: UUID?
    }

    /// 모델 답을 읽습니다. 근거가 된 말에 없는 낱말이 든 문장은 지어낸 것으로 보고 버립니다. 답을 못 읽으면 nil.
    public static func learned(from raw: String, says: [String], known: [ChatMemoryItem]) -> [Learned]? {
        struct Answer: Decodable {
            struct Item: Decodable { var from: Int; var text: String; var replaces: Int? }
            var remember: [Item]
        }
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
              let answer = try? JSONDecoder().decode(Answer.self, from: Data(raw[start...end].utf8)) else { return nil }
        return answer.remember.compactMap { item in
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard says.indices.contains(item.from - 1), (4...160).contains(text.count) else { return nil }
            let said = compact(says[item.from - 1])
            let mine = words(text)
            // 말에 없던 낱말이 하나라도 있으면 지어냈거나 지시문의 예시를 베낀 것입니다(뜻만 정리하는 말은 괜찮음).
            let own = mine.filter { $0.range(of: "^(?:사용자|좋아|싫어|선호|원함|원해|사용|항상|언제나|매번|앞으로|기본|취향|쓰기|쓰지|않|없|있)", options: .regularExpression) == nil }
            guard !own.isEmpty, own.allSatisfy({ said.contains($0.prefix(2)) }) else { return nil }
            // 숫자를 바꿔 적으면 버립니다.
            guard text.matches(of: /[0-9]+/).allSatisfy({ said.contains($0.output) }) else { return nil }
            let old = item.replaces.flatMap { known.indices.contains($0 - 1) ? known[$0 - 1] : nil }
            // 같은 것을 두고 한 말일 때만 바꿉니다.
            let replaces = old.flatMap { o in words(o.text).contains { compact(text).contains($0) } ? o.id : nil }
            return Learned(from: item.from - 1, text: text, replaces: replaces)
        }
    }

    // MARK: 긴 대화 요약

    public static let summarySchema = LLMResponseSchema(name: "chat_summary", schemaJSON: #"{"type":"object","additionalProperties":false,"required":["summary"],"properties":{"summary":{"type":"string"}}}"#)

    public static let summaryInstructions = """
    /no_think
    영상 편집 대화의 앞부분을 뒤에서 이어 쓸 수 있게 한국어로 요약합니다. 사용자가 원한 것, 실제로 실행한 편집, 정한 기준과 이름·색·숫자를 남기고 인사말은 뺍니다. 비슷한 요청이 되풀이되면 한 번만 적으세요. 대화에 없는 내용은 쓰지 마세요. 200자 이내.
    JSON으로만 답하세요: {"summary":"…"}
    """

    /// `through`는 이번에 요약에 넣은 마지막 마디의 다음 번호입니다. 길면 여러 번 나눠 요약합니다.
    public static func summaryPrompt(_ record: ChatRecord, upTo end: Int, budget: Int) -> (text: String, through: Int) {
        var out = "대화:\n"
        var n = min(record.summarized, end)
        let first = n
        while n < end {
            let text = line(record.turns[n], limit: 240)
            if n > first, out.count + text.count > budget { break }
            out += text + "\n"
            n += 1
        }
        return (out, n)
    }

    /// 나눠 만든 요약을 잇습니다. 작은 모델에게 전체를 다시 쓰게 하면 처음 내용을 잃으므로, 넘칠 때만 가운데를 줄입니다.
    public static func joined(_ old: String, _ new: String) -> String {
        let all = old.isEmpty ? new : old + " / " + new
        return all.count <= 1500 ? all : all.prefix(700) + " … " + all.suffix(780)
    }

    public static func summary(from raw: String) -> String? {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(raw[start...end].utf8)) as? [String: Any],
              let text = (object["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(400))
    }
}


public extension ChatRecord {
    struct Exchange: Identifiable, Sendable {
        public let question: ChatTurn
        public var replies: [ChatTurn]
        public var id: UUID { question.id }
    }

    /// Keep replies next to the originating request even if only the reply matches.
    func exchanges(voiceOnly: Bool, query: String = "") -> [Exchange] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let wholeRoom = q.isEmpty || title.localizedCaseInsensitiveContains(q)
        var items: [Exchange] = []
        var include = false
        for turn in turns {
            if turn.user {
                include = !voiceOnly || turn.voiceInput == true
                if include { items.append(.init(question: turn, replies: [])) }
            } else if include {
                items[items.count - 1].replies.append(turn)
            }
        }
        return items.reversed().filter { item in
            wholeRoom || item.question.text.localizedCaseInsensitiveContains(q) ||
            item.replies.contains { $0.text.localizedCaseInsensitiveContains(q) }
        }
    }
}
