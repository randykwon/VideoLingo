import Foundation

/// 그래프에 넣는 값 하나. 숫자는 늘 대사에서 읽은 것이고 모델이 지어낸 값은 들어오지 않습니다.
public struct GraphicFigure: Codable, Sendable, Equatable {
    public var label: String
    public var value: Double
    public var unit: String
    public init(_ label: String = "", value: Double, unit: String = "") {
        self.label = label
        self.value = value
        self.unit = unit
    }

    /// 화면에 쓰는 글. `progress`는 숫자가 올라가는 동안의 비율입니다.
    public func shown(_ progress: Double = 1) -> String {
        let now = value * min(1, max(0, progress))
        let whole = value.rounded() == value
        func text(_ v: Double, _ digits: Int) -> String {
            v.formatted(.number.precision(.fractionLength(0...digits)).locale(Locale(identifier: "en_US")))
        }
        // 큰 수는 말한 대로 만·억으로 씁니다. 125,000,000 → 1.25억
        // 딱 떨어지지 않으면 반올림한 값이 되므로 줄이지 않습니다. 15,900원은 그대로 씁니다.
        for (scale, name, digits) in [(1e12, "조", 2), (1e8, "억", 2), (1e4, "만", 1)] where value >= scale && Self.isKorean(unit) {
            let parts = value / scale * pow(10, Double(digits))
            guard abs(parts - parts.rounded()) < 1e-6 else { continue }
            return text(progress >= 1 ? value / scale : (now / scale * 10).rounded() / 10, digits) + name + unit
        }
        return text(progress >= 1 ? value : (whole ? now.rounded() : now), whole ? 0 : 2) + unit
    }

    private static func isKorean(_ unit: String) -> Bool { unit.isEmpty || unit.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) } }
}

/// 대사에 나온 숫자 하나와 그 자리입니다.
public struct SpokenFigure: Sendable, Equatable {
    public var figure: GraphicFigure
    /// 대사 글에서 숫자가 시작하고 끝나는 글자 번호.
    public var start: Int
    public var end: Int
}

/// 대사에서 숫자를 읽습니다: "30%", "삼십 퍼센트", "3만 5천 명", "두 배", "절반", "10만에서 20만 명으로".
public enum FigureReader {
    private static let sino: [Character: Double] = ["일": 1, "이": 2, "삼": 3, "사": 4, "오": 5, "육": 6, "칠": 7, "팔": 8, "구": 9]
    private static let native: [String: Double] = [
        "두": 2, "세": 3, "네": 4, "다섯": 5, "여섯": 6, "일곱": 7, "여덟": 8, "아홉": 9, "열": 10, "스무": 20, "서른": 30, "마흔": 40, "쉰": 50,
    ]
    // 날짜와 시각(년·월·일·시·분·초·번째)은 크기를 견줄 값이 아니라서 뺍니다.
    private static let units = "%|퍼센트|프로(?!그램|젝트|듀서|필|야구|축구|선수|덕트)|percent|배(?!송|경|우|달|터|려|포|추|치|열)|명|원(?!래|인|형|칙|작|료|고)|달러|개(?!월|발|인|국|선|최|봉|념|편|척)|대(?!학|표|회|신|략|부분|로|한|형|비|전|구|출|통령)|곳|마리|잔|도(?!시|로|움|착|전|서|구)|톤|킬로그램|킬로미터|킬로|kg|km|미터|건(?!물|강|설|축|너)|점(?!심|점|차|수|포|원|검)|표(?!정|현|시|지|면)|평(?!균|가|일|소|생|범|화)"
    private static let pattern = try! NSRegularExpression(pattern:
        "(?<![0-9.,A-Za-z])(\\d[\\d,]*(?:\\.\\d+)?(?:\\s?(?:조|억|천만|백만|십만|만|천|백)(?:\\s?\\d[\\d,]*(?=\\s?(?:억|천만|백만|만|천|백)))?)*)\\s?(\(units))?"
        + "|(?<![가-힣])((?:(?:(?<=[만억천])\\s)?(?:[일이삼사오육칠팔구]?[십백천만억]|[일이삼사오육칠팔구]))+)\\s?(퍼센트|프로(?!그램|젝트|듀서|필|야구|축구|선수|덕트)|배(?!송|경|우|달|터|려|포|추|치|열)|명|원(?!래|인|형|칙|작|료|고)|달러|톤|킬로|점(?!심|점|차|수|포|원|검))"
        + "|(?<![가-힣])(두|세|네|다섯|여섯|일곱|여덟|아홉|열|스무|서른|마흔|쉰)\\s?(배(?!송|경|우|달|터|려|포|추|치|열)|명|개(?!월|발|인|국|선)|곳|마리|대(?!학|표|회|신|략|부분|로))"
        + "|(?<![가-힣])(절반)(?=이|은|을|만|가|에|정도|\\s|$)", options: [.caseInsensitive])

    public static func read(_ text: String) -> [SpokenFigure] {
        let ns = text as NSString
        var found: [(figure: SpokenFigure, bare: Bool)] = []
        for m in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            func group(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
            var value: Double?, unit = ""
            if let digits = group(1) {
                value = number(digits)
                unit = group(2) ?? ""
            } else if let word = group(3) {
                value = korean(word)
                unit = group(4) ?? ""
            } else if let word = group(5) {
                value = native[word]
                unit = group(6) ?? ""
            } else if group(7) != nil {
                value = 50
                unit = "%"
            }
            guard let value, value > 0, value.isFinite, let range = Range(m.range, in: text) else { continue }
            if ["퍼센트", "프로", "percent"].contains(unit.lowercased()) { unit = "%" }
            let start = text.distance(from: text.startIndex, to: range.lowerBound)
            let end = text.distance(from: text.startIndex, to: range.upperBound)
            found.append((.init(figure: .init(value: value, unit: unit), start: start, end: end), unit.isEmpty))
        }
        // "10만에서 20만 명으로"의 앞 숫자는 뒤 숫자의 단위를 따릅니다.
        let letters = Array(text)
        var out: [SpokenFigure] = []
        for (i, item) in found.enumerated() {
            guard item.bare else { out.append(item.figure); continue }
            let after = String(letters[item.figure.end...].prefix(3))
            guard i + 1 < found.count, !found[i + 1].bare, after.hasPrefix("에서") || after.hasPrefix("부터") else { continue }
            var figure = item.figure
            figure.figure.unit = found[i + 1].figure.figure.unit
            out.append(figure)
        }
        return out
    }

    /// "3만 5천", "1,200", "1억 2천만"
    static func number(_ s: String) -> Double? {
        let scales: [(String, Double)] = [("조", 1e12), ("억", 1e8), ("천만", 1e7), ("백만", 1e6), ("십만", 1e5), ("만", 1e4), ("천", 1e3), ("백", 100)]
        var rest = Substring(s.filter { $0 != "," && !$0.isWhitespace }), total = 0.0, section = 0.0
        while !rest.isEmpty {
            let digits = rest.prefix { $0.isNumber || $0 == "." }
            guard let n = Double(digits) else { return nil }
            rest = rest.dropFirst(digits.count)
            guard let scale = scales.first(where: { rest.hasPrefix($0.0) }) else { return rest.isEmpty ? total + section + n : nil }
            rest = rest.dropFirst(scale.0.count)
            if scale.1 >= 1e4 {
                total += (section + n) * scale.1
                section = 0
            } else {
                section += n * scale.1
                // "3천 5백만"처럼 뒤에 만이 바로 붙은 때
                if rest.hasPrefix("만") { total += section * 1e4; section = 0; rest = rest.dropFirst() }
            }
        }
        return total + section
    }

    /// "삼십오", "이천", "만 오천"처럼 한글로 적은 수.
    static func korean(_ s: String) -> Double? {
        var total = 0.0, section = 0.0, digit = 0.0
        for ch in s {
            if let d = sino[ch] {
                guard digit == 0 else { return nil }
                digit = d
            } else if let small = ["십": 10.0, "백": 100, "천": 1000][ch] {
                section += (digit == 0 ? 1 : digit) * small
                digit = 0
            } else if let big = ["만": 1e4, "억": 1e8][ch] {
                total += max(1, section + digit) * big
                section = 0
                digit = 0
            }
        }
        return total + section + digit
    }
}

/// 추천 하나: 도형을 띄우거나, 맞는 자료 화면을 덮습니다.
public struct PictureProposal: Identifiable, Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        case graphic(GraphicLayer)
        case bRoll(VideoOverlayClip)
    }
    public var content: Content
    /// 추천한 까닭으로 보여 줄 대사.
    public var line: String
    public init(_ content: Content, line: String = "") {
        self.content = content
        self.line = line
    }
    public var id: UUID {
        switch content {
        case .graphic(let g): g.id
        case .bRoll(let clip): clip.id
        }
    }
    public var start: Double {
        switch content {
        case .graphic(let g): g.start
        case .bRoll(let clip): clip.timelineStart
        }
    }
    public var end: Double {
        switch content {
        case .graphic(let g): g.end
        case .bRoll(let clip): clip.timelineEnd
        }
    }
    public var title: String {
        switch content {
        case .graphic(let g):
            ([g.kind.rawValue] + (g.kind == .place || g.text.isEmpty ? [] : [g.text]) + (g.figures ?? []).prefix(4).map { ($0.label.isEmpty ? "" : $0.label + " ") + $0.shown() } + (g.kind == .place ? [g.text] : []))
                .joined(separator: " · ")
        case .bRoll(let clip): "B-Roll · " + (clip.displayName as NSString).deletingPathExtension
        }
    }
}

/// 글자 대신 그림: 숫자·비교·장소를 말하는 대사에 그래프와 핀, 맞는 자료 화면을 추천합니다.
/// 어느 대사에 무엇을 보일지와 이름표는 모델이 고를 수 있지만, 숫자·시각·자리는 코드가 정합니다.
public enum PictureDirector {
    /// 대사 한 줄과 거기서 읽은 것.
    public struct Ask: Sendable, Equatable {
        public var id: UUID
        public var text: String
        public var figures: [SpokenFigure]
    }

    /// 한 줄에 보여 줄 그림.
    public struct Pick: Sendable, Equatable {
        public var id: UUID
        /// nil이면 그림을 넣지 않습니다.
        public var kind: GraphicKind?
        public var figures: [GraphicFigure] = []
        public var text = ""
    }

    static let rises = "늘어|늘었|늘고|늘면|증가|올랐|올라|오른|오르|상승|성장|인상|급증|높아"
    static let falls = "줄어|줄었|줄고|줄면|감소|내렸|내려|하락|떨어|급감|낮아|할인|절감"
    static let shareWords = "가운데|중에|중 |전체|절반|나머지|차지"
    static let partOfWords = "(?:명|개|곳|대|마리|건)\\s?(?:중|가운데)\\s?(?:에\\s?)?(?:\\d|한|두|세|네|다섯|여섯|일곱|여덟|아홉)"
    static let changeWords = "\(rises)|\(falls)"
    static let compareWords = "보다|반면|비해|비교|각각|대비|차이|에서.*(?:으로|로)|(?:은|는).*(?:은|는)"

    private static let places = [
        "서울", "부산", "대구", "인천", "광주", "대전", "울산", "세종", "제주", "제주도", "경기도", "강원도", "충청도", "전라도", "경상도", "수원", "춘천", "강릉", "속초", "전주", "경주", "포항", "여수", "목포", "안동", "울릉도", "독도",
        "강남", "홍대", "명동", "이태원", "여의도", "잠실", "성수동", "해운대", "미국", "일본", "중국", "대만", "홍콩", "베트남", "태국", "싱가포르", "인도", "영국", "프랑스", "독일", "이탈리아", "스페인", "호주", "캐나다", "브라질", "러시아", "우크라이나",
        "도쿄", "오사카", "교토", "후쿠오카", "베이징", "상하이", "방콕", "하노이", "다낭", "뉴욕", "로스앤젤레스", "샌프란시스코", "워싱턴", "런던", "파리", "베를린", "로마", "밀라노", "바르셀로나", "시드니",
    ]
    private static let placePattern = "(?<![가-힣])((?:" + places.sorted { $0.count > $1.count }.joined(separator: "|") + ")(?:\\s?[가-힣]{0,6}(?:시장|역|공항|해변|해수욕장|대학교|공원|마을|항구))?)(?=에서|에는|에 |에도|으로 |로 (?:가|떠|향|이동|여행))"

    static func has(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }

    static func place(in text: String) -> String? {
        text.range(of: placePattern, options: .regularExpression).map { text[$0].trimmingCharacters(in: .whitespaces) }
    }

    static func cues(_ project: VideoEditProject) -> [EditableSubtitleCue] {
        // 원문과 번역이 함께 보이면 같은 말에 두 번 추천하므로 첫 트랙만 봅니다.
        let track = project.subtitleTracks.first { $0.isVisible && !$0.cues.isEmpty && $0.name != BroadcastLowerThirds.trackName }
        return (track?.cues ?? []).sorted { $0.startTime < $1.startTime }
    }

    public static func asks(_ project: VideoEditProject) -> [Ask] {
        cues(project).compactMap { cue in
            let text = SpokenWord.withoutSpeaker(cue.text).replacingOccurrences(of: "\n", with: " ")
            let figures = FigureReader.read(text)
            guard !figures.isEmpty || place(in: text) != nil else { return nil }
            return Ask(id: cue.id, text: text, figures: figures)
        }
    }

    // MARK: 규칙

    /// 숫자 바로 앞의 이름("작년에는 30%" → "작년"). 이름으로 볼 수 없으면 빈 글입니다.
    static func label(before index: Int, from lower: Int, in text: String) -> String {
        let letters = Array(text)
        guard lower < index, index <= letters.count else { return "" }
        let part = String(letters[lower..<index])
        if let comma = part.lastIndex(where: { ",.!?".contains($0) }) { return label(part[part.index(after: comma)...]) }
        return label(part[...])
    }

    /// '은/는'이 붙은 마지막 낱말("작년에는 가입자가" → "작년").
    private static func topic(_ part: String) -> String {
        for word in part.split(whereSeparator: \.isWhitespace).reversed() where has(String(word), "[가-힣]{2,}(?:은|는)$") {
            let name = label(Substring(word))
            if !name.isEmpty { return name }
        }
        return ""
    }

    private static func label(_ part: Substring) -> String {
        for word in part.split(whereSeparator: \.isWhitespace).reversed().prefix(3) {
            var w = String(word)
            if has(w, "^(?:약|무려|최대|최소|거의|모두|전체|총|한|단|지난|또|그리고|대략|겨우|벌써|이제|바로|정도|이상|에서|으로|로|에|이|가|은|는)$") { continue }
            if has(w, "(?:고|서|면|며|다|지만|는데|니까|려고|하는|했던|있는|없는|였던)$") { return "" }
            for suffix in ["에서는", "에는", "에서", "까지", "부터", "보다", "이랑", "은", "는", "이", "가", "을", "를", "에", "의", "도", "와", "과"]
            where w.count > suffix.count + 1 && w.hasSuffix(suffix) {
                w.removeLast(suffix.count)
                break
            }
            return w.count >= 2 && w.count <= 10 && !w.contains(where: \.isNumber) ? w : ""
        }
        return ""
    }

    /// 모델 없이 고릅니다. 모델이 답하지 않거나 틀린 답을 낸 줄도 이것으로 정합니다.
    public static func rule(_ ask: Ask) -> Pick {
        let text = ask.text
        // "열 명 중 세 명"에서 숫자 하나만 크게 띄우면 뜻이 달라집니다.
        if has(text, partOfWords) { return Pick(id: ask.id, kind: nil) }
        if let pick = comparison(ask, using: Array(ask.figures.indices), labels: []) { return pick }
        if let f = ask.figures.first {
            if let pick = gauge(ask, f, label: nil) { return pick }
            if let big = ask.figures.first(where: { worthCounting($0.figure) }) { return count(ask, big, label: nil) }
        }
        if let place = place(in: text) { return Pick(id: ask.id, kind: .place, text: place) }
        return Pick(id: ask.id, kind: nil)
    }

    static func worthCounting(_ f: GraphicFigure) -> Bool { f.unit == "배" || f.unit == "%" || (f.value >= 10 && !f.unit.isEmpty) }

    /// 같은 단위의 값이 둘 이상이고 견주는 말일 때만 막대로 그립니다.
    static func comparison(_ ask: Ask, using indices: [Int], labels: [String]) -> Pick? {
        // 모델이 값마다 대사에 있는 이름을 붙였으면 견주는 말이 없어도 됩니다.
        let named = labels.count >= indices.count && labels.allSatisfy { !$0.isEmpty }
        let used = indices.filter(ask.figures.indices.contains).map { ask.figures[$0] }
        guard used.count >= 2, used.count <= 4, Set(used.map(\.figure.unit)).count == 1, used[0].figure.unit != "배",
              named || has(ask.text, compareWords), Set(used.map(\.figure.value)).count > 1 else { return nil }
        let letters = Array(ask.text)
        let between = String(letters[used[0].end..<max(used[0].end, used[1].start)])
        let change = used.count == 2 && has(between, "^\\s?(?:에서|부터)")
        // "30%에서 20% 늘었다"의 20%는 결과가 아니라 바뀐 양입니다. 막대로 그리면 거짓 그림이 됩니다.
        if change, !has(String(letters[used[1].end...].prefix(4)), "^\\s?(?:으로|로|까지)") { return nil }
        // "작년에는 가입자가 30만 명, 올해는 50만 명"은 값마다 '는'이 붙은 말끼리 견줍니다.
        let topics = used.enumerated().map { i, item in topic(String(letters[(i == 0 ? 0 : used[i - 1].end)..<max(i == 0 ? 0 : used[i - 1].end, item.start)])) }
        let byTopic = topics.allSatisfy { !$0.isEmpty }
        var figures: [GraphicFigure] = []
        for (i, item) in used.enumerated() {
            var f = item.figure
            let own = byTopic ? topics[i] : label(before: item.start, from: i == 0 ? 0 : used[i - 1].end, in: ask.text)
            f.label = labels.indices.contains(i) && !labels[i].isEmpty ? labels[i] : change ? ["이전", "이후"][i] : own
            figures.append(f)
        }
        // 무엇을 견주는지 모르는 막대는 뜻이 없습니다.
        guard figures.allSatisfy({ !$0.label.isEmpty }), Set(figures.map(\.label)).count == figures.count else { return nil }
        return Pick(id: ask.id, kind: .bars, figures: figures)
    }

    /// 전체 가운데 몫일 때만 원으로 그립니다. "30% 늘었다"는 몫이 아닙니다.
    static func gauge(_ ask: Ask, _ item: SpokenFigure, label given: String?) -> Pick? {
        let after = String(Array(ask.text)[item.end...].prefix(14))
        guard item.figure.unit == "%", item.figure.value <= 100, !has(after, changeWords) else { return nil }
        var name = given ?? label(before: item.start, from: 0, in: ask.text)
        // "답한 사람 가운데 72%", "예산의 절반"에서 사람과 예산은 전체이지 72%의 이름이 아닙니다.
        if !name.isEmpty, has(ask.text, NSRegularExpression.escapedPattern(for: name) + "들?(?:의|\\s?가운데|\\s?중)") { name = "" }
        return Pick(id: ask.id, kind: .gauge, figures: [item.figure], text: name)
    }

    static func count(_ ask: Ask, _ item: SpokenFigure, label given: String?) -> Pick {
        Pick(id: ask.id, kind: .count, figures: [item.figure], text: given ?? label(before: item.start, from: 0, in: ask.text))
    }

    // MARK: 모델

    public static let instructions = """
        당신은 방송 자막 대신 그림을 고르는 편집자입니다. 대사마다 어떤 그림이 알맞은지 하나만 고르세요.
        비율: "답한 사람 가운데 72%", "예산의 절반"처럼 전체 가운데 몫을 말할 때. numbers에 퍼센트 하나.
        비교: 같은 단위의 값 둘에서 넷을 견주거나 바뀐 전후를 말할 때. numbers에 견줄 값의 번호를 모두, labels에 값마다 서로 다른 이름. 보기: "사과는 3개, 배는 5개"는 numbers [1,2], labels ["사과","배"].
        숫자: 놀랄 만한 값 하나를 말하거나, "35% 늘었다"처럼 얼마나 늘고 줄었는지 말할 때. numbers에 하나.
        장소: 숫자보다 어디인지가 중요한 대사일 때. place에 장소 이름.
        없음: 그림이 도움이 되지 않을 때. 지나가는 말이나 신경 쓰지 말라는 숫자는 없음입니다.
        numbers에는 숫자 자체가 아니라 대괄호 안의 번호를 쓰세요. labels와 place는 대사에 나온 낱말만 그대로 쓰고 조사는 빼세요. 비율과 숫자의 labels에는 그 값이 무엇인지 나타내는 이름말 하나만 쓰세요. 보기: "덕분에 매출이 35% 늘었습니다"는 ["매출"].
        모든 줄에 답하세요. JSON만 답하세요.
        """

    public static let schema = LLMResponseSchema(name: "pictures", schemaJSON: """
        {"type":"object","properties":{"lines":{"type":"array","items":{"type":"object","properties":{\
        "line":{"type":"integer"},"kind":{"type":"string","enum":["비율","비교","숫자","장소","없음"]},\
        "numbers":{"type":"array","items":{"type":"integer"}},"labels":{"type":"array","items":{"type":"string"}},"place":{"type":"string"}},\
        "required":["line","kind","numbers","labels","place"],"additionalProperties":false}}},"required":["lines"],"additionalProperties":false}
        """, ordered: true)

    public static func prompt(_ asks: [Ask]) -> String {
        asks.enumerated().map { i, ask in
            let numbers = ask.figures.enumerated().map { "[\($0.offset + 1)] \($0.element.figure.shown())" }.joined(separator: ", ")
            return "\(i + 1)줄: \(ask.text)" + (numbers.isEmpty ? "" : "\n   숫자: \(numbers)")
        }.joined(separator: "\n")
    }

    /// 모델 답을 검사합니다. 대사에 없는 이름이나 맞지 않는 그림이면 그 줄은 규칙으로 정합니다.
    public static func read(_ raw: String, for asks: [Ask]) -> [Pick] {
        struct Answer: Decodable {
            struct Line: Decodable {
                var line: Int
                var kind: String
                var numbers: [Int]?
                var labels: [String]?
                var place: String?
            }
            var lines: [Line]
        }
        guard let from = raw.firstIndex(of: "{"), let to = raw.lastIndex(of: "}"), from < to,
              let answer = try? JSONDecoder().decode(Answer.self, from: Data(raw[from...to].utf8)) else { return [] }
        var done: Set<Int> = [], picks: [Pick] = []
        for line in answer.lines where asks.indices.contains(line.line - 1) && done.insert(line.line).inserted {
            let ask = asks[line.line - 1]
            func said(_ s: String) -> String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.count <= 14 && !t.isEmpty && ask.text.contains(t) && !t.contains(where: \.isNumber) ? t : ""
            }
            let numbers = (line.numbers ?? []).map { $0 - 1 }.filter(ask.figures.indices.contains)
            let labels = (line.labels ?? []).map(said)
            let one = numbers.first.map { ask.figures[$0] }
            let label = labels.first.flatMap { $0.isEmpty ? nil : $0 }
            switch line.kind {
            case "없음": picks.append(Pick(id: ask.id, kind: nil))
            case "비율": picks.append(one.flatMap { gauge(ask, $0, label: label) } ?? rule(ask))
            case "비교":
                // 모델은 번호를 빠뜨리곤 합니다. 고른 값과 단위가 같은 값을 모두 견줍니다.
                let unit = (one ?? ask.figures.first)?.figure.unit
                let same = ask.figures.indices.filter { ask.figures[$0].figure.unit == unit }
                let sorted = labels.count == same.count && numbers == numbers.sorted() && Set(labels).count == labels.count
                picks.append(comparison(ask, using: same, labels: sorted ? labels : []) ?? rule(ask))
            // 전체 가운데 몫이라고 말했으면 숫자보다 비율 그림이 맞습니다.
            case "숫자" where has(ask.text, shareWords) && one.flatMap({ gauge(ask, $0, label: label) }) != nil:
                picks.append(one.flatMap { gauge(ask, $0, label: label) } ?? rule(ask))
            case "숫자" where has(ask.text, partOfWords): picks.append(Pick(id: ask.id, kind: nil))
            case "숫자": picks.append(one.map { count(ask, $0, label: label) } ?? rule(ask))
            case "장소":
                let name = said(line.place ?? "")
                picks.append(name.count >= 2 ? Pick(id: ask.id, kind: .place, text: name) : rule(ask))
            default: picks.append(rule(ask))
            }
        }
        return picks
    }

    // MARK: 배치

    /// 고른 그림을 말하는 때에 놓습니다. 이미 있는 그래픽과 겹치거나 너무 붙은 것은 뺍니다.
    public static func plan(_ project: VideoEditProject, picks given: [Pick] = []) -> [PictureProposal] {
        let total = project.totalDuration
        guard total > 1 else { return [] }
        let chosen = Dictionary(given.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let byID = Dictionary(cues(project).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let portrait = (project.aspectPreset.targetAspectRatio ?? 16.0 / 9) < 1
        let assets = project.mediaBin.filter { ($0.role == .bRoll || $0.role == .graphic) && !project.clips.map(\.sourcePath).contains($0.sourcePath) }
        var seenPlaces = Set(project.graphicLayers.filter { $0.kind == .place }.map(\.text))
        var usedAssets: Set<UUID> = [], found: [(rank: Int, proposal: PictureProposal)] = []
        for ask in asks(project) {
            guard let cue = byID[ask.id] else { continue }
            let pick = chosen[ask.id] ?? rule(ask)
            guard let kind = pick.kind else { continue }
            let at = pick.figures.first.flatMap { f in ask.figures.first { $0.figure.value == f.value && $0.figure.unit == f.unit }?.start }
                ?? (pick.text.isEmpty ? 0 : ask.text.range(of: pick.text).map { ask.text.distance(from: ask.text.startIndex, to: $0.lowerBound) } ?? 0)
            let start = min(time(ofLetter: at, in: ask.text, cue: cue), max(0, total - 1))
            if kind == .place {
                guard seenPlaces.insert(pick.text).inserted else { continue }
                if let clip = bRoll(for: cue, text: ask.text, assets: assets.filter { !usedAssets.contains($0.id) }, project: project, used: &usedAssets) {
                    found.append((3, .init(.bRoll(clip), line: ask.text)))
                    continue
                }
            }
            var g = GraphicLayer(kind, start: start, duration: min(total - start, min(5, max(2.5, cue.endTime - start + 0.6))))
            g.text = pick.text
            g.figures = pick.figures.isEmpty ? nil : pick.figures
            if kind == .count, let item = ask.figures.first(where: { $0.figure == pick.figures.first }) {
                let after = String(Array(ask.text)[item.end...].prefix(14))
                g.trend = has(after, rises) ? 1 : has(after, falls) ? -1 : nil
            }
            // 얼굴이 많은 가운데와 자막이 있는 아래를 피합니다.
            (g.x, g.y) = portrait ? (0.5, 0.24) : (0.78, 0.32)
            found.append(([.bars: 0, .gauge: 1, .count: 2][kind] ?? 3, .init(.graphic(g), line: ask.text)))
        }
        let busy = project.graphicLayers.filter { !$0.hidden && !$0.kind.filter && $0.duration < total * 0.8 }.map { ($0.start, $0.end) }
        var kept: [PictureProposal] = []
        for item in found.sorted(by: { ($0.rank, $0.proposal.start) < ($1.rank, $1.proposal.start) }).map(\.proposal) where kept.count < 40 {
            guard !busy.contains(where: { $0.0 < item.end && $0.1 > item.start }),
                  !kept.contains(where: { $0.start < item.end + 1.5 && $0.end + 1.5 > item.start }) else { continue }
            kept.append(item)
        }
        return kept.sorted { $0.start < $1.start }
    }

    /// 그 낱말을 말한 때. 음성 인식이 알려 준 시각이 없으면 글자 자리로 어림합니다.
    static func time(ofLetter index: Int, in text: String, cue: EditableSubtitleCue) -> Double {
        let before = text.prefix(index).filter { !$0.isWhitespace }.count
        if let words = cue.spokenWords {
            var passed = 0
            for word in words {
                let length = word.text.filter { !$0.isWhitespace }.count
                if passed + length > before { return max(cue.startTime, min(cue.endTime, word.start)) }
                passed += length
            }
        }
        let all = max(1, text.filter { !$0.isWhitespace }.count)
        return cue.startTime + (cue.endTime - cue.startTime) * Double(before) / Double(all)
    }

    private static func bRoll(for cue: EditableSubtitleCue, text: String, assets: [MediaBinAsset], project: VideoEditProject, used: inout Set<UUID>) -> VideoOverlayClip? {
        guard let best = assets.map({ ($0, BRollPlanner.score(text: text, asset: $0)) }).filter({ $0.1 >= 1 }).max(by: { $0.1 < $1.1 })?.0 else { return nil }
        let available = best.isImage ? 5 : (best.outPoint > best.inPoint ? best.outPoint : best.duration) - best.inPoint
        let length = min(5, available, max(2, cue.endTime - cue.startTime), project.totalDuration - cue.startTime)
        guard length >= 2, !project.overlayClips.contains(where: { $0.videoHidden != true && $0.timelineStart < cue.startTime + length && $0.timelineEnd > cue.startTime }) else { return nil }
        used.insert(best.id)
        var clip = VideoOverlayClip(
            sourcePath: best.sourcePath, displayName: best.displayName, isImage: best.isImage,
            sourceDuration: best.isImage ? max(length, best.duration) : best.duration,
            sourceStart: best.isImage ? 0 : best.inPoint, sourceEnd: (best.isImage ? 0 : best.inPoint) + length,
            timelineStart: cue.startTime, layout: .fullCutaway, cornerRadius: 0,
            volume: best.isImage ? 0 : BRollPlanner.Options().ambienceVolume, isMuted: best.isImage,
            layerOrder: (project.overlayClips.map(\.layerOrder).max() ?? 0) + 1)
        clip.laneID = BRollPlanner.laneID
        return clip
    }
}

extension GraphicKind {
    /// 대사의 숫자나 장소로 그리는 그림인지.
    public var isPicture: Bool { [Self.gauge, .bars, .count, .place].contains(self) }
}

extension GraphicLayer {
    /// 글에 적힌 숫자로 그림을 채웁니다("찬성 70%", "작년 30% 올해 50%"). 쓸 숫자가 없으면 false입니다.
    public mutating func fill(from text: String) -> Bool {
        let said = SpokenWord.withoutSpeaker(text).replacingOccurrences(of: "\n", with: " ")
        if kind == .place {
            let name = PictureDirector.place(in: said) ?? (said.count <= 14 ? said : "")
            self.text = name
            return !name.isEmpty
        }
        let found = FigureReader.read(said)
        let named = found.enumerated().map { i, item in
            var f = item.figure
            f.label = PictureDirector.label(before: item.start, from: i == 0 ? 0 : found[i - 1].end, in: said)
            return f
        }
        switch kind {
        case .gauge:
            guard let f = named.first(where: { $0.unit == "%" && $0.value <= 100 }) else { return false }
            figures = [.init(value: f.value, unit: f.unit)]
            self.text = f.label
        case .bars:
            guard let unit = named.first?.unit else { return false }
            let same = Array(named.filter { $0.unit == unit }.prefix(4))
            guard same.count >= 2 else { return false }
            figures = same
            self.text = ""
        case .count:
            guard let f = named.first else { return false }
            figures = [.init(value: f.value, unit: f.unit)]
            self.text = f.label
        default: return false
        }
        return true
    }
}
