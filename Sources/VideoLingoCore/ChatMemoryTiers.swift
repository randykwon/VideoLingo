import Foundation

/// 편집 채팅의 기억은 세 층입니다.
/// - 단기: 이 대화의 최근 말 원문과, 넘친 앞부분의 요약(`ChatRecall.history`)
/// - 중기: 이 영상에서 정한 것(`ChatMemoryItem.decision`이 있음). 채팅방이 바뀌어도 이어지고, 같은 것을 다시 정하면 바뀌며, 오래 안 쓰면 사라집니다.
/// - 장기: 앞으로도 쓸 취향과 규칙. 사용자가 지울 때까지 남습니다.
///
/// 중기는 실제로 실행된 요청을 사용자가 한 말 그대로 남깁니다. 모델이 짓지 않으므로 틀린 기억이 섞이지 않습니다.
public struct ChatDecision: Codable, Sendable, Equatable {
    /// 무엇의 어떤 점을 정했는지. 예: "자막|색"
    public var keys: [String]
    /// 결과를 알린 말. 그 편집을 되돌리면 함께 지웁니다.
    public var turn: UUID
    /// 마지막으로 정했거나 요청에 쓴 때.
    public var used: Date

    public init(keys: [String], turn: UUID, used: Date) {
        self.keys = keys
        self.turn = turn
        self.used = used
    }

    public static let lifetime: TimeInterval = 30 * 86_400
    static let limit = 24

    public func daysLeft(_ now: Date = .now) -> Int {
        max(0, Int((used.addingTimeInterval(Self.lifetime).timeIntervalSince(now) / 86_400).rounded(.up)))
    }

    private static let subjects: [(String, String)] = [
        ("자막", "자막|글씨|글자"), ("로고", "로고|워터마크"), ("음악", "음악|배경음|브금|bgm"), ("효과음", "효과음"),
        ("전환", "전환|디졸브"), ("배경", "배경(?!음)"), ("제목", "제목|타이틀"), ("화면", "화면|영상|색감|색보정")
    ]
    private static let attributes: [(String, String)] = [
        ("색", "노란|노랑|흰색|하얀|하양|검은|검정|까만|빨간|빨강|파란|파랑|하늘색|초록|분홍|핑크|보라|주황|회색|금색|따뜻|차갑|흑백"),
        ("크기", "[0-9]+(?:pt|px|포인트)|크게|작게"),
        ("위치", "왼쪽|오른쪽|위쪽|위에|위로|아래|가운데|중앙|상단|하단"),
        ("글꼴", "글꼴|폰트|고딕|명조|굵게|볼드"),
        ("언어", "한국어|영어|일본어|중국어"),
        ("말투", "반말|존댓말|존대"),
        ("소리", "[0-9]+(?:%|퍼센트|db|데시벨)"),
        ("분위기", "재즈|잔잔|신나|경쾌|차분|웅장|밝은|어두운|클래식|힙합|로파이")
    ]

    /// 이 요청이 같은 대상을 다루는지.
    func concerns(_ request: String) -> Bool {
        let c = request.lowercased().filter { !$0.isWhitespace }
        return keys.contains { key in
            switch key {
            case "화면|비율": c.range(of: "비율|세로|가로|쇼츠|릴스|정사각|[0-9]:[0-9]", options: .regularExpression) != nil
            case "화면|길이": c.range(of: "길이|짧게|길게|(?:분|초)(?:짜리|이내|안으로|정도)", options: .regularExpression) != nil
            default: Self.subjects.contains { key.hasPrefix($0.0 + "|") && c.range(of: $0.0 == "화면" ? "화면색|색감|색보정|톤" : $0.1, options: .regularExpression) != nil }
            }
        }
    }

    static func subject(_ compact: String) -> String? {
        subjects.first { compact.range(of: $0.1, options: .regularExpression) != nil }?.0
    }

    /// 이 요청이 영상 전체에 걸친 결정이면 무엇을 정했는지. "3초에 자막 넣어줘"나 "조금 더 크게"처럼 그때만 뜻이 있는 말은 빈 배열입니다.
    static func keys(_ text: String) -> [String] {
        let c = text.lowercased().filter { !$0.isWhitespace }
        func has(_ pattern: String) -> Bool { c.range(of: pattern, options: .regularExpression) != nil }
        guard c.count <= 80, !ChatRecall.isQuestion(text), !ChatRecall.isLasting(text), ChatMemoryCommand.parse(text) == nil else { return [] }
        var keys: [String] = []
        if has("9:16|16:9|1:1|4:5|세로(?:로|영상|화면)|가로(?:로|영상|화면)|정사각") { keys.append("화면|비율") }
        if has("(?:[0-9]+|한|두|세)(?:분|초)(?:짜리|이내|안으로|안쪽|넘지|미만|정도로|길이)") { keys.append("화면|길이") }
        // 시각·번호·가리키는 말·상대적인 정도는 나중에 다시 쓸 수 없습니다.
        let once = c.replacingOccurrences(of: "(?:[0-9]+|한|두|세)(?:분|초)(?:짜리|이내|안으로|안쪽|넘지|미만|정도로|길이)|9:16|16:9|1:1|4:5", with: "", options: .regularExpression)
        guard once.range(of: "[0-9]+(?:초|분|번|:[0-9])|여기|이부분|이장면|이클립|이자막|이것|이거|그거|그것|현재|지금|첫번째|마지막|앞부분|뒷부분|다음|더|조금|살짝|약간|덜", options: .regularExpression) == nil else { return [] }
        if let subject = subject(c) {
            for (name, pattern) in attributes where has(pattern) { keys.append("\(subject)|\(name)") }
        }
        return keys
    }

    /// "로고 빼줘"처럼 없애 달라는 말이면 무엇을.
    static func removed(_ text: String) -> String? {
        let c = text.lowercased().filter { !$0.isWhitespace }
        guard c.count <= 30, keys(text).isEmpty, c.range(of: "[0-9]+(?:초|분|번)|이자막|이장면", options: .regularExpression) == nil,
              c.range(of: "(?:빼|없애|지워|삭제해?|제거해?)(?:줘|주세요|버려|줄래|라)?[.!~]*$", options: .regularExpression) != nil else { return nil }
        return subject(c)
    }

    /// 말끝과 조사가 달라도 같은 결정인지 보는 데 씁니다.
    static func core(_ text: String) -> Set<String> {
        Set(ChatRecall.words(text).filter { $0.range(of: "(?:줘|주세요|줄래|해라|하자)$", options: .regularExpression) == nil })
    }
}

public extension ChatMemoryItem {
    var isMidTerm: Bool { decision != nil }
}

public extension ChatMemory {
    /// 서로 다른 영상 몇 개에서 똑같이 정하면 취향으로 보고 장기로 올릴지.
    static let promotion = 3

    /// 대화에서 아직 살펴보지 않은 부분을 읽어 정한 것을 중기에 넣습니다.
    mutating func digest(_ chat: inout ChatRecord, now: Date = .now) {
        let turns = chat.turns
        var n = min(chat.decided ?? 0, turns.count)
        while n < turns.count {
            guard turns[n].user else { n += 1; continue }
            let end = turns[(n + 1)...].firstIndex(where: \.user)
            let done = turns[(n + 1)..<(end ?? turns.count)].first { $0.steps.contains { $0.succeeded && !$0.summary.hasPrefix("결과 확인") } }
            // 아직 결과가 없으면 다음에 다시 봅니다.
            if done == nil, end == nil { break }
            if let done, done.isUndone != true { settle(turns[n].text, answer: done, chat: chat, now: now) }
            n += 1
        }
        if chat.decided != n { chat.decided = n }
        expire(now: now)
    }

    private mutating func settle(_ text: String, answer: ChatTurn, chat: ChatRecord, now: Date) {
        func mine(_ item: ChatMemoryItem) -> Bool { item.isMidTerm && item.projectID != nil && item.applies(to: chat.projectID, sourcePath: chat.sourcePath) }
        if let gone = ChatDecision.removed(text) {
            items.removeAll { mine($0) && $0.decision!.keys.contains { $0.hasPrefix(gone + "|") } }
            return
        }
        let keys = ChatDecision.keys(text)
        guard !keys.isEmpty, now.timeIntervalSince(answer.date) < ChatDecision.lifetime else { return }
        let text = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !forgotten.contains(text) else { return }
        // 이미 장기에 있으면 두 번 적지 않습니다.
        guard !items.contains(where: { !$0.isMidTerm && $0.applies(to: chat.projectID, sourcePath: chat.sourcePath) && ChatRecall.isSame($0.text, text) }) else { return }
        // 같은 것을 다시 정했으면 앞의 결정을 대신합니다.
        items.removeAll { mine($0) && Set($0.decision!.keys).isSubset(of: keys) }
        var item = ChatMemoryItem(text: text, projectID: chat.projectID, sourcePath: chat.sourcePath, chatID: chat.id, date: answer.date)
        item.decision = ChatDecision(keys: keys, turn: answer.id, used: answer.date)

        // 여러 영상에서 똑같이 정한 것은 취향입니다.
        let core = ChatDecision.core(text)
        let twins = items.filter { $0.isMidTerm && !mine($0) && ChatDecision.core($0.text) == core }
        if Set(twins.map { $0.sourcePath ?? $0.projectID?.uuidString ?? "" }).count >= Self.promotion - 1,
           add(ChatMemoryItem(text: text, chatID: chat.id, date: now)) {
            let ids = Set(twins.map(\.id))
            items.removeAll { ids.contains($0.id) }
            return
        }
        items.append(item)
        let all = items.filter(mine)
        if all.count > ChatDecision.limit, let oldest = all.min(by: { $0.decision!.used < $1.decision!.used }) { items.removeAll { $0.id == oldest.id } }
    }

    /// 편집을 되돌렸습니다. 그 결정을 지우고, 이 대화에서 그 전에 정한 것이 있으면 되살립니다.
    mutating func undo(_ turn: UUID, in chat: inout ChatRecord, now: Date = .now) {
        guard let n = chat.turns.firstIndex(where: { $0.id == turn }), chat.turns[n].isUndone != true else { return }
        chat.turns[n].isUndone = true
        guard items.contains(where: { $0.decision?.turn == turn }) else { return }
        // 직접 계속 기억하기로 한 것은 이미 장기라 남습니다.
        let id = chat.id
        items.removeAll { $0.isMidTerm && $0.chatID == id }
        chat.decided = 0
        digest(&chat, now: now)
    }

    /// 오래 쓰지 않은 중기 기억을 지웁니다.
    mutating func expire(now: Date = .now) {
        items.removeAll { $0.decision.map { now.timeIntervalSince($0.used) >= ChatDecision.lifetime } == true }
    }

    /// 요청에 쓴 중기 기억은 다시 30일 동안 남깁니다.
    mutating func touch(_ ids: Set<UUID>, now: Date = .now) {
        for n in items.indices where ids.contains(items[n].id) && items[n].isMidTerm { items[n].decision!.used = now }
    }

    /// 중기 기억을 사라지지 않게 장기로 옮깁니다.
    mutating func keep(_ id: UUID, everywhere: Bool) {
        guard let n = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items.remove(at: n)
        item.decision = nil
        item.chatID = nil
        if everywhere { item.projectID = nil; item.sourcePath = nil }
        add(item)
    }
}

public extension ChatRecall {
    /// 이번 요청에 붙일 중기·장기 기억. 단기(최근 말 원문)에 이미 그대로 있는 결정은 두 번 넣지 않습니다.
    static func recall(_ items: [ChatMemoryItem], for request: String, in chat: ChatRecord, budget: Int) -> [ChatMemoryItem] {
        let visible = Set(chat.turns.dropFirst(history(chat, request: request, budget: budget).omitted).map(\.id))
        return relevant(items, to: request).filter { item in item.decision.map { !visible.contains($0.turn) } ?? true }
    }

    /// "로고 어디에 두기로 했지?"처럼 이 영상에서 정한 것을 묻는지.
    static func asksDecision(_ text: String) -> Bool {
        isQuestion(text) && text.filter { !$0.isWhitespace }.range(of: "기로(?:했|한|정)|정했|정한|바꿨|했었|였지|였더라", options: .regularExpression) != nil
    }
}
