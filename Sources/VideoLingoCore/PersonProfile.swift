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
        /// 위키백과 문서 제목(소개글을 가져올 때 씀).
        public var articleTitle: String?
    }

    // MARK: 요청 읽기

    /// "인물 1 정보 찾아줘", "각 인물 정보를 인터넷에서 찾아 매핑해줘"인지. `named`는 색인한 이름을 부른 말인지입니다.
    public static func isRequest(_ text: String, named: Bool = false) -> Bool {
        let compact = text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        guard compact.count <= 60,
              compact.range(of: "정보|프로필|메타|누구인지|누군지", options: .regularExpression) != nil,
              named || compact.range(of: "인물|출연자|등장인물|출연진|사람|얼굴", options: .regularExpression) != nil,
              compact.range(of: "(?:찾|검색|조회|매핑|맵핑|입력|추가|등록|붙여|알려|채워|수정)[가-힣]*$", options: .regularExpression) != nil
        else { return false }
        return compact.range(of: "자막|타이틀|제목|효과|스티커|이름표|잘라|지워|삭제|모자이크|하지마|비율|색감", options: .regularExpression) == nil
    }

    // MARK: 화면 글자에서 이름 후보

    private static let surnames = Set("김이박최정강조윤장임한오서신권황안송전홍유고문양손배백허남심노하곽성차주우구민류나진지엄채원천방공현함변염여추도소석선설마길연위표명기반왕금옥육인맹제모탁국어은편")
    private static let notNames: Set<String> = [
        "이제는", "이렇게", "이것은", "이번에", "이거는", "이야기", "하지만", "하는데", "하세요", "한국의", "한마디", "정말로", "안녕하", "고맙다", "우리의", "우리는",
        "지금은", "지금도", "오늘은", "오늘도", "나에게", "나에요", "전국의", "전화번", "문자로", "공식적", "방송국", "방송중", "예고편", "구독과", "조회수", "대한민", "주세요",
        "어떻게", "어디에", "여러분", "유튜브", "인터넷", "인스타", "위하여", "최고의", "최초의", "기다려", "소리로", "선택한", "신청곡", "연습생", "원하는", "모두가", "모르는", "국민의",
        "가수들", "배우들", "성악가", "기상청", "서울시", "부산시", "진행자", "지원자", "참가자", "도전자", "우승자", "심사위", "제작진", "출연자", "안되는", "제공처", "명예의"
    ]

    /// 화면마다 읽은 글자에서 이름처럼 보이는 말을, 여러 화면에 나온 것부터 돌려줍니다.
    public static func nameHints(frames: [[String]], title: String = "", limit: Int = 6) -> [String] {
        var count: [String: Int] = [:]
        var order: [String] = []
        func add(_ texts: [String], weight: Int) {
            var seen = Set<String>()
            for text in texts { for name in names(in: text) where seen.insert(name).inserted {
                if count[name] == nil { order.append(name) }
                count[name, default: 0] += weight
            } }
        }
        for frame in frames { add(frame, weight: 1) }
        // 제목은 영상 전체에 해당하므로 화면 글자를 뒷받침하는 정도로만 씁니다.
        add([title], weight: 1)
        return Array(order.enumerated().sorted { (count[$0.element]!, -$0.offset) > (count[$1.element]!, -$1.offset) }.map(\.element).prefix(limit))
    }

    private static func names(in text: String) -> [String] {
        var out: [String] = []
        for word in text.split(whereSeparator: { !$0.isLetter }) {
            let w = String(word)
            guard w.count == 3, w.unicodeScalars.allSatisfy({ (0xAC00...0xD7A3).contains($0.value) }),
                  let first = w.first, surnames.contains(first), !notNames.contains(w),
                  // 세 글자 말끝이 조사·어미면 이름이 아닌 경우가 대부분입니다.
                  !"는을를에의요다죠까네도로".contains(w.last!) else { continue }
            out.append(w)
        }
        for m in text.matches(of: /\b[A-Z][a-z]{1,14} [A-Z][a-z]{1,14}\b/) { out.append(String(m.output)) }
        return out
    }

    // MARK: 검색 결과 읽기

    /// 검색어를 다듬습니다. 빈 말과 자동 이름("인물 3")은 찾지 않습니다.
    public static func query(_ raw: String) -> String? {
        let text = String(raw.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60))
        return text.count < 2 || PersonIndex.isAutomaticName(text) ? nil : text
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
            ), imageFile: item.values("P18").first?.text, articleTitle: article)))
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
