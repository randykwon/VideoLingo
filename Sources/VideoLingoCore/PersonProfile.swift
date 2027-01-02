import Foundation

// MARK: - 인물 정보 (누구인지)

/// 인물에 붙이는 공개 정보. 검색 결과에서 고르거나 직접 입력합니다.
public struct PersonProfile: Codable, Sendable, Equatable {
    public var occupation: String
    public var birth: String
    public var nationality: String
    public var summary: String
    public var link: String
    public var note: String
    /// 검색에서 가져왔으면 그 출처("위키백과" 등), 직접 입력했으면 빈 값.
    public var source: String

    public init(occupation: String = "", birth: String = "", nationality: String = "", summary: String = "",
                link: String = "", note: String = "", source: String = "") {
        self.occupation = occupation
        self.birth = birth
        self.nationality = nationality
        self.summary = summary
        self.link = link
        self.note = note
        self.source = source
    }

    public var isEmpty: Bool {
        [occupation, birth, nationality, summary, link, note].allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// 목록에 이름과 함께 보여 줄 한 줄.
    public var headline: String {
        let facts = [occupation, birth].filter { !$0.isEmpty }
        return facts.isEmpty ? (summary.isEmpty ? note : summary) : facts.joined(separator: " · ")
    }

    /// 눌러서 열어도 되는 웹 주소만 돌려줍니다.
    public var url: URL? {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = URL(string: text.contains("://") ? text : "https://" + text),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host()?.contains(".") == true else { return nil }
        return url
    }
}

/// 이름으로 공개 인물 정보를 찾는 규칙. 얼굴로 신원을 찾지 않습니다: 화면 글자로 이름 후보를 만들고 사용자가 고릅니다.
public enum PersonLookup {
    public struct Match: Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        public var profile: PersonProfile
        public var imageFile: String?
        public var portraits: [String] = []
        public var commonsCategory: String?
        public var exactAlias: String?
        /// 위키백과 문서 제목(소개글을 가져올 때 씀).
        public var articleTitle: String?
    }

    // MARK: 요청 읽기

    /// "인물 1 정보 찾아줘", "각 인물의 이름을 찾아줘", "이 사람 누구야?"인지. `named`는 색인한 이름을 부른 말인지입니다.
    public static func isRequest(_ text: String, named: Bool = false) -> Bool {
        let compact = text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        // 인물 목록의 단추 이름인 '정보 찾기'를 그대로 말한 경우.
        if compact.count <= 30, compact.range(of: "^(?:자동으로|알아서)?정보(?:를)?찾기(?:를|도|좀)?(?:자동|알아서|해|시작|부탁|$)", options: .regularExpression) != nil { return true }
        guard compact.count <= 60,
              named || compact.range(of: "인물|출연자|등장인물|출연진|사람|얼굴", options: .regularExpression) != nil,
              compact.range(of: "자막(?!에서|보고|을보고|으로(?:인물|이름|사람|찾))|타이틀|제목|효과|스티커|이름표|잘라|지워|삭제|모자이크|하지마|비율|색감|장면", options: .regularExpression) == nil
        else { return false }
        let ask = "(?:찾|검색|조회|매핑|맵핑|입력|추가|등록|붙여|알려|채워|수정)[가-힣]*$"
        let what = "정보|프로필|메타|이름|누구|누군지"
        if compact.range(of: "(?:\(what)).*\(ask)", options: .regularExpression) != nil { return true }
        return compact.range(of: "(?:누구(?:야|니|지|죠|예요|에요|인가요|입니까|일까)?|이름(?:이|은)?(?:뭐|무엇)[가-힣]*)$", options: .regularExpression) != nil
    }

    /// "이 사람 누구야?"처럼 지금 화면에 보이는 사람을 묻는지.
    public static func asksAboutScreen(_ text: String) -> Bool {
        let compact = text.filter { !$0.isWhitespace }
        return compact.range(of: "이사람(?!들)|저사람(?!들)|이인물(?!들)|지금|여기|현재|화면에(?:나오|있|보이)", options: .regularExpression) != nil
    }

    /// "인물 2 이름을 하하로 바꿔줘", "인물 2는 하하야"에서 누구를 무엇으로 바꿀지.
    public static func rename(_ text: String, entries: [PersonIndex.Entry]) -> (id: UUID, name: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!")))
        // "인물 1"이 "인물 12"보다 먼저 걸리지 않게 긴 이름부터 봅니다.
        for entry in entries.sorted(by: { $0.name.count > $1.name.count }) {
            let who = entry.name.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s*")
            let change = "^\(who)(?![0-9])(?:의)?\\s*(?:이름)?(?:을|를|은|는)?\\s*(.{1,20}?)(?:으로|로)\\s*(?:이름)?(?:을|를)?\\s*(?:바꿔|바꾸|변경|수정|고쳐|저장|등록|지정|불러|해)\\s*[가-힣 ]{0,6}$"
            let tell = "^\(who)(?![0-9])(?:의)?\\s*(?:이름)?(?:은|는)\\s*([가-힣]{2,6}?)(?:이야|야|이에요|예요|입니다)$"
            for (n, pattern) in [change, tell].enumerated() {
                guard n == 0 || PersonIndex.isAutomaticName(entry.name),
                      let regex = try? NSRegularExpression(pattern: pattern),
                      let m = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                      let r = Range(m.range(at: 1), in: trimmed) else { continue }
                let name = trimmed[r].trimmingCharacters(in: CharacterSet(charactersIn: " '\"‘’“”"))
                // 이름이 아닌 말: "인물 2는 누구야", "인물 2를 흑백으로 바꿔줘"
                let notName = "^(?:누구|어디|언제|뭐|별로|가짜|남자|여자|사람|.*(?:흑백|컬러|모자이크|블러|크게|작게|배경|화면|영상|색|톤|비율|앞|뒤|위|아래|왼쪽|오른쪽|가운데|중앙|세로|가로|원래대|트랙.*|V[0-9]+))$"
                guard !name.isEmpty, name.range(of: notName, options: .regularExpression) == nil else { continue }
                return (entry.id, name)
            }
        }
        return nil
    }

    // MARK: 화면 글자에서 이름 후보

    private static let surnames = Set("김이박최정강조윤장임한오서신권황안송전홍유고문양손배백허남심노하곽성차주우구민류나진지엄채원천방공현함변염여추도소석선설마길연위표명기반왕금옥육인맹제모탁국어은편")
    private static let notNames: Set<String> = [
        "주인공", "강아지", "고양이", "신기한", "선수가", "선수는", "선수의", "선수와", "선수들", "가능한", "이것도", "진짜로", "가족과", "여행을", "날씨가", "이분은", "선생님", "감독님", "대표님", "안녕히", "잘못된", "이제는", "이렇게", "이것은", "이번에", "이거는", "이야기", "하지만", "하는데", "하세요", "한국의", "한마디", "정말로", "안녕하", "고맙다", "우리의", "우리는",
        "지금은", "지금도", "오늘은", "오늘도", "나에게", "나에요", "전국의", "전화번", "문자로", "공식적", "방송국", "방송중", "예고편", "구독과", "조회수", "대한민", "주세요",
        "어떻게", "어디에", "여러분", "유튜브", "인터넷", "인스타", "위하여", "최고의", "최초의", "기다려", "소리로", "선택한", "신청곡", "연습생", "원하는", "모두가", "모르는", "국민의",
        "가수들", "배우들", "성악가", "기상청", "서울시", "부산시", "진행자", "지원자", "참가자", "도전자", "우승자", "심사위", "제작진", "출연자", "안되는", "제공처", "명예의"
    ]

    /// 화면에서 읽은 글자 한 줄. 위치는 화면 크기에 대한 비율입니다.
    public struct ScreenLine: Sendable, Equatable {
        public var text: String
        public var x: Double
        public var y: Double
        public init(_ text: String, x: Double, y: Double) {
            self.text = text
            self.x = x
            self.y = y
        }
    }

    public struct NameHint: Sendable, Equatable {
        public var name: String
        /// 이 사람이 나올 때 유독 자주 뜬 이름인지. 아니면 말하는 다른 사람(진행자 등)의 이름일 수 있습니다.
        public var isLikely: Bool
        public init(name: String, isLikely: Bool) {
            self.name = name
            self.isLikely = isLikely
        }
    }

    /// 이 사람이 나오는 화면(`own`)의 이름을 다른 화면(`others`)과 견줘, 이 사람에게만 유독 자주 뜨는 것부터 돌려줍니다.
    /// 자막 이름표는 '말하는 사람'이라 그냥 많이 뜬 순서로 고르면 누구에게나 진행자 이름이 나옵니다.
    public static func nameHints(own: [[ScreenLine]], others: [[ScreenLine]], title: String = "", limit: Int = 6) -> [NameHint] {
        let frames = own + others
        let all = frames.enumerated().flatMap { f, lines in lines.map { (frame: f, line: $0, key: $0.text.lowercased().filter { $0.isLetter || $0.isNumber }) } }
        func near(_ a: ScreenLine, _ b: ScreenLine) -> Bool { abs(a.x - b.x) < 0.03 && abs(a.y - b.y) < 0.03 }

        var perFrame = [Set<String>](repeating: [], count: frames.count)
        for item in all {
            let short = hangulLabel(item.line.text)
            let latin = item.line.text.wholeMatch(of: /\s*[A-Z][a-z]{1,14} [A-Z][a-z]{1,14}\s*/) != nil
            let words = names(in: item.line.text)
            guard short != nil || latin || !words.isEmpty else { continue }
            let around = all.filter { near($0.line, item.line) }
            // 늘 같은 자리에 비슷한 글자가 떠 있으면 로고나 고정 자막입니다.
            let alike = around.filter { similar($0.key, item.key) }
            let isFixed = frames.count >= 4 && Set(alike.map(\.frame)).count * 2 >= frames.count
            if latin, !isFixed { perFrame[item.frame].insert(item.line.text.trimmingCharacters(in: .whitespaces)) }
            // 여러 이름이 번갈아 뜨는 자리는 이름표 자리이므로 두 글자·네 글자 이름도 믿습니다.
            if let short, Set(around.compactMap { hangulLabel($0.line.text) }).count >= 3, !notNames.contains(short), !isFixed {
                perFrame[item.frame].insert(short)
                continue
            }
            for word in words {
                // 고정 글자를 어쩌다 잘못 읽은 것("시상식"→"서상식")은 버리고, 가장 많이 읽힌 것만 씁니다.
                if isFixed {
                    let hits = alike.filter { $0.line.text.contains(word) }.count
                    guard hits * 2 > alike.count else { continue }
                }
                perFrame[item.frame].insert(word)
            }
        }

        var mine: [String: Int] = [:], theirs: [String: Int] = [:], order: [String] = []
        for (f, names) in perFrame.enumerated() {
            for name in names.sorted() {
                if f < own.count {
                    if mine[name] == nil { order.append(name) }
                    mine[name, default: 0] += 1
                } else {
                    theirs[name, default: 0] += 1
                }
            }
        }
        func score(_ name: String) -> Double {
            let n = Double(max(1, own.count)), m = Double(others.count)
            let a = Double(mine[name] ?? 0), b = Double(theirs[name] ?? 0)
            guard m > 0 else { return a }
            let p = (a + b + 0.5) / (n + m + 1)
            return (a / n - b / m) / (p * (1 - p) * (1 / n + 1 / m)).squareRoot()
        }
        let ranked = order.enumerated().map { (name: $0.element, score: score($0.element), offset: $0.offset) }
            .sorted { ($0.score, Double(mine[$0.name]!), -$0.offset) > ($1.score, Double(mine[$1.name]!), -$1.offset) }
        var out = ranked.map { item -> NameHint in
            let here = Double(mine[item.name]!) / Double(max(1, own.count)), elsewhere = Double(theirs[item.name] ?? 0) / Double(max(1, others.count))
            return NameHint(name: item.name, isLikely: mine[item.name]! >= 2 && (others.isEmpty || (item.score >= 1.5 && here >= elsewhere * 1.8)))
        }
        for name in names(in: title) where !out.contains(where: { $0.name == name }) { out.append(NameHint(name: name, isLikely: false)) }
        return Array(out.prefix(limit))
    }

    /// 한 줄 전체가 두~다섯 글자 한글이면 그 글자("최 현욱"은 붙여서).
    private static func hangulLabel(_ text: String) -> String? {
        let parts = text.split(separator: " ")
        let joined = parts.joined()
        guard (2...5).contains(joined.count), parts.count == 1 || (parts.count == 2 && parts[0].count == 1),
              joined.unicodeScalars.allSatisfy({ (0xAC00...0xD7A3).contains($0.value) }) else { return nil }
        return joined
    }

    /// 글자를 조금 다르게 읽었을 뿐 같은 글인지(편집 거리 40% 이내).
    static func similar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let x = Array(a), y = Array(b), longest = max(x.count, y.count), allowed = longest * 2 / 5
        guard longest > 0, abs(x.count - y.count) <= allowed else { return false }
        var row = Array(0...y.count)
        for i in 1...max(1, x.count) where i <= x.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...max(1, y.count) where j <= y.count {
                let next = min(row[j] + 1, row[j - 1] + 1, diagonal + (x[i - 1] == y[j - 1] ? 0 : 1))
                diagonal = row[j]
                row[j] = next
            }
        }
        return row[y.count] <= allowed
    }

    /// 글자를 읽을 시각. 얼굴을 실제로 본 순간(구간의 처음과 끝)을 고르고, 여러 구간에 고루 나눕니다.
    public static func readingTimes(for person: RecognizedPerson, limit: Int = 48) -> [(path: String, time: TimeInterval)] {
        let times = person.appearances.flatMap { s -> [(path: String, time: TimeInterval)] in
            let pad = min(0.4, s.duration / 2)
            return s.duration < 2 ? [(s.sourcePath, (s.startTime + s.endTime) / 2)] : [(s.sourcePath, s.startTime + pad), (s.sourcePath, s.endTime - pad)]
        }
        return PersonStoryEngine.stratifiedSample(times, limit: limit)
    }

    /// Rank explicit speaker labels and mentions during appearances ahead of names elsewhere.
    public static func subtitleNames(in project: VideoEditProject, spans: [PersonIndex.Span], limit: Int = 12, localOnly: Bool = false) -> [String] {
        let windows = spans.sorted { $0.start < $1.start }
        var stats: [String: (name: String, local: Int, total: Int, order: Int)] = [:]
        let labels = /^(?:\s*[-–]\s*)?(?:[\[【(]([가-힣]{2,5})[\]】)]|([가-힣]{2,5})\s*[:：])/
        let english = /\b[A-Z][a-z]{1,24}(?: [A-Z][a-z]{1,24}){1,2}\b/
        let aliases: Set<String> = ["아이유", "뷔", "카리나", "제니", "로제", "지수", "정국", "슈가", "지민", "리사", "윈터", "닝닝", "지젤", "태연", "윤아", "수지", "선미", "화사", "보아", "싸이", "지드래곤"]
        let endings = ["입니다", "이라는", "씨에게", "님에게", "이가", "이는", "이랑", "하고", "씨를", "님을", "씨와", "님과","이라고","씨가","님이","님은","씨는","에게","님","씨","은","는","이","가","을","를","와","과","의","도"]
        for track in project.subtitleTracks {
            var cursor = 0
            for cue in track.cues.sorted(by: { $0.startTime < $1.startTime }) {
                while cursor < windows.count, windows[cursor].end <= cue.startTime { cursor += 1 }
                let local = cursor < windows.count && windows[cursor].start < cue.endTime
                if localOnly && !local { continue }
                var seen = Set<String>()
                func add(_ raw: String, weight: Int) {
                    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = name.lowercased()
                    guard !notNames.contains(name), !["화자","남자","여자","음악","박수","웃음","해설","진행자","내레이션","자막","노래","사회자","관객","대화","효과음","Speaker","Unknown"].contains(name),
                          (aliases.contains(name) || query(name) != nil), seen.insert(key).inserted else { return }
                    var value = stats[key] ?? (name, 0, 0, stats.count)
                    value.total += weight
                    if local { value.local += weight }
                    stats[key] = value
                }
                if let speaker = cue.speaker, speaker.wholeMatch(of: /[가-힣]{2,5}|[A-Z][a-z]{1,24}(?: [A-Z][a-z]{1,24}){1,2}/) != nil {
                    add(speaker, weight: 5)
                }
                let text = String(cue.text.prefix(1200))
                if let m = text.firstMatch(of: labels), let name = m.1 ?? m.2 { add(String(name), weight: 4) }
                for token in text.split(whereSeparator: { !$0.isLetter }) {
                    let word = String(token)
                    if aliases.contains(word) {
                        add(word, weight: 2)
                    } else if let suffix = endings.first(where: { word.hasSuffix($0) && aliases.contains(String(word.dropLast($0.count))) }) {
                        add(String(word.dropLast(suffix.count)), weight: 2)
                    } else if let ending = endings.first(where: { word.count == 3 + $0.count && word.hasSuffix($0) }) {
                        for name in names(in: String(word.dropLast(ending.count))) { add(name, weight: 2) }
                    } else {
                        for name in names(in: word) { add(name, weight: 1) }
                    }
                }
                for match in text.matches(of: english) { add(String(match.0), weight: 1) }
            }
        }
        return stats.values.sorted { a, b in
            if a.local != b.local { return a.local > b.local }
            if a.total != b.total { return a.total > b.total }
            return a.order < b.order
        }.prefix(max(0, limit)).map(\.name)
    }

    /// One row per public photo, one distance per video frame. A single close
    /// frame cannot outvote the rest. Only Wikidata portraits can stand alone.
    public struct PortraitScore: Sendable, Equatable {
        public let distance: Float
        public let votes: Int
        public let eligible: Bool
    }

    public static func portraitScore(rows: [[Float]], linked: Int, dedicated: Bool) -> PortraitScore? {
        guard let count = rows.first?.count, count > 0,
              rows.allSatisfy({ $0.count == count && $0.allSatisfy { $0.isFinite && (-0.001...2.001).contains($0) } }) else { return nil }
        let medians = rows.map { $0.sorted()[count / 2] }
        guard let best = medians.min() else { return nil }
        let loose: Float = dedicated ? 0.54 : 0.105
        let strict: Float = dedicated ? 0.39 : 0.055
        let hits = medians.filter { $0 <= loose }.sorted()
        let strong = medians.prefix(max(0, linked)).contains { $0 <= strict }
        let score = hits.count >= 2 ? (hits[0] + hits[1]) / 2 : best
        return .init(distance: score, votes: hits.count, eligible: strong || hits.count >= 2)
    }

    public static func winner(_ scores: [String: PortraitScore], dedicated: Bool) -> String? {
        let sorted = scores.sorted { $0.value.distance < $1.value.distance }
        guard let best = sorted.first, best.value.eligible else { return nil }
        if sorted.count > 1, sorted[1].value.distance - best.value.distance < (dedicated ? 0.07 : 0.025) { return nil }
        return best.key
    }

    public static func webNameHits(_ names: [String], descriptions: [String]) -> [String] {
        let texts = descriptions.map { $0.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ") }
        return names.filter { name in
            let key = name.lowercased()
            return texts.contains { (" " + $0 + " ").contains(" " + key + " ") }
        }
    }

    /// 글 속에서 성으로 시작하는 세 글자 이름을 고릅니다.
    private static func names(in text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { w in
            // 세 글자 말끝이 조사·어미면 이름이 아닌 경우가 대부분입니다.
            w.count == 3 && w.unicodeScalars.allSatisfy { (0xAC00...0xD7A3).contains($0.value) }
                && surnames.contains(w.first!) && !notNames.contains(w) && !"는을를에의요다죠까네도로".contains(w.last!)
        }
    }

    /// 한글 이름 모양인지만 봅니다. 누구인지는 모릅니다.
    static func looksLikeName(_ text: String) -> Bool {
        (2...4).contains(text.count) && text.unicodeScalars.allSatisfy { (0xAC00...0xD7A3).contains($0.value) }
            && surnames.contains(text.first!) && !notNames.contains(text) && !"는을에의요다죠까네".contains(text.last!)
    }

    // MARK: 검색 결과 읽기

    /// 검색어를 다듬습니다. 빈 말과 자동 이름("인물 3")은 찾지 않습니다.
    public static func query(_ raw: String) -> String? {
        let text = String(raw.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60))
        return (text.count < 2 && text != "뷔") || PersonIndex.isAutomaticName(text) ? nil : text
    }

    public static func searchIDs(wikidata: Data, wikipedia: Data?) throws -> [String] {
        struct W: Decodable { struct I: Decodable { let id: String }; let search: [I] }
        struct P: Decodable {
            struct Q: Decodable { let pages: [Page] }
            struct Page: Decodable { let index: Int?; let pageprops: Props? }
            struct Props: Decodable { let wikibase_item: String? }
            let query: Q?
        }
        var ids = try JSONDecoder().decode(W.self, from: wikidata).search.map(\.id)
        if let wikipedia, let pages = try? JSONDecoder().decode(P.self, from: wikipedia).query?.pages {
            ids += pages.sorted { ($0.index ?? 99) < ($1.index ?? 99) }.compactMap(\.pageprops?.wikibase_item)
        }
        var seen = Set<String>()
        return ids.filter { $0.range(of: "^Q[0-9]+$", options: .regularExpression) != nil && seen.insert($0).inserted }
    }

    private struct Entities: Decodable {
        struct Text: Decodable { let value: String }
        struct Site: Decodable { let title: String }
        struct Claim: Decodable { let mainsnak: Snak }
        struct Snak: Decodable { let datavalue: Value? }
        struct Value: Decodable {
            var text: String?, item: String?, time: String?, precision: Int?
            enum K: String, CodingKey { case value, id, time, precision }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: K.self)
                if let s = try? c.decode(String.self, forKey: .value) { text = s; return }
                guard let v = try? c.nestedContainer(keyedBy: K.self, forKey: .value) else { return }
                item = try? v.decode(String.self, forKey: .id)
                time = try? v.decode(String.self, forKey: .time)
                precision = try? v.decode(Int.self, forKey: .precision)
            }
        }
        struct Item: Decodable {
            var labels: [String: Text], descriptions: [String: Text], aliases: [String: [Text]], claims: [String: [Claim]], sitelinks: [String: Site]
            enum K: String, CodingKey { case labels, descriptions, aliases, claims, sitelinks }
            init(from decoder: Decoder) throws {
                // 위키데이터는 빈 사전을 []로 보내기도 합니다.
                let c = try decoder.container(keyedBy: K.self)
                labels = (try? c.decode([String: Text].self, forKey: .labels)) ?? [:]
                descriptions = (try? c.decode([String: Text].self, forKey: .descriptions)) ?? [:]
                aliases = (try? c.decode([String: [Text]].self, forKey: .aliases)) ?? [:]
                claims = (try? c.decode([String: [Claim]].self, forKey: .claims)) ?? [:]
                sitelinks = (try? c.decode([String: Site].self, forKey: .sitelinks)) ?? [:]
            }
            func values(_ p: String) -> [Value] { (claims[p] ?? []).compactMap(\.mainsnak.datavalue) }
            var label: String? { (labels["ko"] ?? labels["en"])?.value }
        }
        let entities: [String: Item]
    }

    /// 실제 사람이면서 이름이 검색어와 맞는 것만 남깁니다. `labelIDs`는 직업·국적 이름을 받아 올 번호입니다.
    public static func matches(entities data: Data, order: [String], query: String) throws -> (matches: [Match], labelIDs: [String]) {
        let all = try JSONDecoder().decode(Entities.self, from: data).entities
        func key(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let whole = key(query)
        let words = query.split(separator: " ").map { key(String($0)) }.filter { $0.count >= 2 }
        var labelIDs: [String] = []
        var found: [(rank: Int, match: Match)] = []
        for id in order {
            guard let item = all[id], item.values("P31").contains(where: { $0.item == "Q5" }), let label = item.label else { continue }
            let names = ([label] + item.labels.values.map(\.value) + item.aliases.values.flatMap { $0.map(\.value) }).map(key)
            // 위키백과 검색은 비슷한 글자의 다른 사람도 돌려주므로 이름이 맞는지 다시 봅니다. "가수 유이"처럼 설명을 붙여도 됩니다.
            let rank = names.contains(whole) ? 0 : names.contains(where: { words.contains($0) }) ? 1 : names.contains(where: { $0.contains(whole) }) ? 2 : 9
            guard rank < 9 else { continue }
            let jobs = item.values("P106").compactMap(\.item).prefix(3), nations = item.values("P27").compactMap(\.item).prefix(2)
            labelIDs += jobs + nations
            let article = item.sitelinks["kowiki"]?.title
            let page = article.map { ("ko", $0) } ?? item.sitelinks["enwiki"].map { ("en", $0.title) }
            let link = page.flatMap { p in p.1.replacingOccurrences(of: " ", with: "_").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed).map { "https://\(p.0).wikipedia.org/wiki/\($0)" } }
            found.append((rank, Match(id: id, name: label, profile: PersonProfile(
                occupation: jobs.joined(separator: ", "), birth: item.values("P569").first.map(date) ?? "", nationality: nations.joined(separator: ", "),
                summary: (item.descriptions["ko"] ?? item.descriptions["en"])?.value ?? "",
                link: link ?? "https://www.wikidata.org/wiki/\(id)", source: page == nil ? "위키데이터" : "위키백과"
            ), imageFile: item.values("P18").first?.text,
               portraits: item.values("P18").compactMap(\.text), commonsCategory: item.values("P373").first?.text,
               exactAlias: rank == 0 ? query : nil, articleTitle: article)))
        }
        // 이름이 똑같은 사람이 여럿이면 일부만 같은 사람은 뺍니다("유이" → "유이스 야흐").
        if found.count(where: { $0.rank < 2 }) >= 3 { found.removeAll { $0.rank == 2 } }
        var seen = Set<String>()
        return (found.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element.match),
                labelIDs.filter { seen.insert($0).inserted })
    }

    /// 직업·국적 번호를 이름으로 바꿉니다. 이름을 모르는 번호는 뺍니다.
    public static func naming(_ matches: [Match], labels data: Data) throws -> [Match] {
        let labels = try JSONDecoder().decode(Entities.self, from: data).entities.compactMapValues(\.label)
        func named(_ ids: String) -> String { ids.components(separatedBy: ", ").compactMap { labels[$0] }.joined(separator: ", ") }
        return matches.map { m in
            var m = m
            m.profile.occupation = named(m.profile.occupation)
            m.profile.nationality = named(m.profile.nationality)
            return m
        }
    }

    /// 위키백과 첫 문장을 소개로 씁니다.
    public static func adding(extracts data: Data, to matches: [Match]) -> [Match] {
        struct R: Decodable {
            struct Q: Decodable { let pages: [Page] }
            struct Page: Decodable { let title: String; let extract: String? }
            let query: Q?
        }
        let pages = (try? JSONDecoder().decode(R.self, from: data))?.query?.pages ?? []
        let texts = Dictionary(pages.compactMap { p in p.extract.map { (p.title, $0.trimmingCharacters(in: .whitespacesAndNewlines)) } }, uniquingKeysWith: { a, _ in a })
        return matches.map { m in
            var m = m
            if let title = m.articleTitle, let text = texts[title], !text.isEmpty { m.profile.summary = String(text.prefix(300)) }
            return m
        }
    }

    private static func date(_ value: Entities.Value) -> String {
        guard let time = value.time, let m = time.firstMatch(of: /^([+-])([0-9]+)-([0-9]{2})-([0-9]{2})/), let year = Int(m.2) else { return "" }
        let y = (m.1 == "-" ? "기원전 " : "") + "\(year)년"
        switch value.precision ?? 9 {
        case 11...: return "\(y) \(Int(m.3) ?? 0)월 \(Int(m.4) ?? 0)일"
        case 10: return "\(y) \(Int(m.3) ?? 0)월"
        case 9: return y
        default: return ""
        }
    }
}
