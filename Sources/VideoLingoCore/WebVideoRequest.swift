import Foundation

/// "유튜브 핑계고 채널에서 이서진 나온 영상을 다운로드 받아 영어로 더빙해줘"처럼 영상을 구해 더빙까지 이어 하는 요청입니다.
/// 모델은 낱말을 나눠 적기만 하고, 사용자가 쓰지 않은 말은 앱이 버립니다.
public struct WebVideoRequest: Sendable, Equatable {
    public enum Order: String, Codable, Sendable, CaseIterable { case relevance, latest, oldest, popular }

    /// 사용자가 적은 영상 주소입니다. 있으면 찾지 않고 바로 받습니다.
    public var url: URL?
    /// 채널이나 프로그램 이름입니다.
    public var channel: String?
    /// 영상에 나와야 하는 사람입니다.
    public var people: [String] = []
    /// 그 밖의 찾을 말입니다.
    public var topic: String?
    public var order: Order = .relevance
    /// 더빙할 언어입니다. 없으면 더빙하지 않습니다.
    public var dubbing: String?
    /// 번역 자막만 바라는 언어입니다.
    public var subtitles: String?
    /// 지금 열린 영상에 하는 일이면 거짓입니다.
    public var fetches = true
    /// "최근 3달"처럼 말한 기간(일)입니다.
    public var days: Int?
    /// "5분씩 쪼개서"의 한 편 길이(초)입니다.
    public var partLength: Double?
    /// 더빙한 영상을 파일로 만들어 달라고 했습니다. 나눠 달라고 했으면 편마다 만듭니다.
    public var exports = false
    /// 하이라이트로 줄일 길이(초)입니다. 없으면 영상 전체를 씁니다.
    public var highlight: Double?

    public init() {}

    /// 이날부터 올라온 영상만 맞습니다(`20261002`).
    public func since(_ now: Date = .now) -> String? {
        guard let days else { return nil }
        let day = Calendar.current.dateComponents([.year, .month, .day], from: now.addingTimeInterval(-Double(days) * 86_400))
        return String(format: "%04d%02d%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    /// 번역할 언어입니다. 더빙도 번역이 있어야 합니다.
    public var language: String? { dubbing ?? subtitles }
    public var canSearch: Bool { channel != nil || !people.isEmpty || topic != nil }

    // MARK: 요청 알아보기

    private static let languages: [(String, String)] = [
        ("한국어|한국말|우리말|korean", "ko"), ("영어|잉글리시|english", "en"), ("일본어|일어|japanese", "ja"), ("중국어|chinese", "zh-Hans"),
        ("독일어|german", "de"), ("프랑스어|불어|french", "fr"), ("러시아어|russian", "ru"), ("포르투갈어|portuguese", "pt"),
        ("스페인어|spanish", "es"), ("이탈리아어|italian", "it")]

    private static func squeezed(_ text: String) -> String { text.lowercased().precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace } }
    private static func has(_ text: String, _ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }

    /// 낱말 뒤의 "로"를 보고 바꿀 언어를 정합니다. "영어 영상을 한국어로 더빙"이면 한국어입니다.
    static func target(_ text: String, before job: String) -> String? {
        let s = squeezed(text)
        for pattern in ["(?:로|으로|버전으로)(?:[^,.]{0,14}?)\(job)", "(?:자막)?\(job)"] {
            for (names, code) in languages where has(s, "(?:\(names))\(pattern)") { return code }
        }
        return nil
    }

    /// 이 기능이 맡을 말이면 규칙만으로 읽은 요청을 돌려줍니다. 방법을 묻는 말이나 하지 말라는 말은 맡지 않습니다.
    public static func detect(_ text: String) -> WebVideoRequest? {
        let s = squeezed(text)
        guard !has(s, "(?:하|받|더빙하)?지(?:마|말)|방법|어떻게|할수있(?:어|나|을까|니)|되나요|가능해") else { return nil }
        let link = url(in: text), named = has(s, "유튜브|유튭|youtube|채널")
        let asksFetch = has(s, "다운(?:로드|받|해)|내려받|받아(?:줘|서|와|주|$)|받은|가져와|가져다|구해|찾아서?[^.]{0,12}더빙|저장해")
        let reel = has(s, highlights) && has(s, "만들|만드|뽑|골라|추려|편집|제작|모아|줄여|해줘|해주|부탁|더빙")
        let dubs = has(s, "더빙(?:\(highlights)|해|하|을|까지|본|된|버전|영상|좀|부탁|시켜|으로|테스트|작업|$)")
        guard !has(s, "더빙(?:을|은|된것|트랙|소리|음성)?(?:을|를)?(?:지워|삭제|빼|없애|꺼|취소|중지|멈|다시)") else { return nil }
        var request = WebVideoRequest()
        request.dubbing = dubs ? target(text, before: "더빙") : nil
        request.readDelivery(s)
        if reel {
            request.highlight = ChatHighlight.seconds(text) ?? 180
            request.partLength = nil
            request.exports = true
        }
        // "유튜브에 올릴 하이라이트"는 지금 열린 영상으로 만듭니다.
        let fromSite = !reel || link != nil || asksFetch || has(s, "(?:유튜브|유튭|youtube)(?:채널)?(?:에서|의|에있는)|채널(?:에서|의|최신|최근|영상)")
        if link != nil || named, fromSite, asksFetch || dubs || reel {
            request.url = link
        } else if dubs, request.dubbing != nil, request.exports || (EditAgentIntent.clauseCount(text) <= 1 && !EditAgentLocalParser.scoped(text)) {
            // 찾을 영상을 말하지 않았으면 지금 열린 영상을 더빙합니다.
            request.fetches = false
            return request
        } else {
            return nil
        }
        if !dubs, has(s, "번역|자막") { request.subtitles = target(text, before: "(?:번역|자막)") }
        // 어느 말로 더빙할지 말하지 않았으면 호출한 쪽이 앱에서 고른 언어를 씁니다.
        if dubs, request.dubbing == nil { request.dubbing = "" }
        if link == nil { request.readWords(text) }
        return request
    }

    /// "더빙하고 자막은 크게 해줘"처럼 더빙 뒤에 이어 부탁한 말입니다.
    public static func followUp(_ text: String) -> String? {
        guard let match = text.firstMatch(of: /(?:더빙|번역)(?:을|도)?\s*(?:까지\s*)?(?:하고\s*나서|한\s*다음에?|한\s*(?:뒤|후)에?|하고|해서|해주고)[,\s]+(.+)$/) else { return nil }
        let rest = String(match.1).trimmingCharacters(in: .whitespacesAndNewlines)
        guard rest.count >= 5, !has(rest, "더빙|번역"), !has(squeezed(rest), highlights), !has(squeezed(rest), exporting), !has(squeezed(rest), splitting), !has(squeezed(rest), "^(?:나한테|나에게)?(?:보여|들려|알려|저장해|올려|열어|틀어)") else { return nil }
        return rest
    }

    static func url(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let found = detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap(\.url)
        // 한국어 조사가 주소에 붙어 읽히기도 하므로 주소에 쓰는 글자까지만 봅니다.
        return found.lazy.compactMap { url -> URL? in
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let range = text.range(of: #"(?:https?://)?[A-Za-z0-9.-]+\.[A-Za-z]{2,}[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]*"#, options: .regularExpression) else { return nil }
            return StreamingMediaURL.normalize(String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,)")))
        }.first
    }

    private static let splitting = "([0-9]{1,3})분(?:짜리|씩|단위|간격|마다|길이)[^,.]{0,10}?(?:쪼개|쪼갠|나눠|나누|나눈|잘라|자르|자른|분할)"
    private static let exporting = "폴더(?:에|로|안에)[^.]{0,14}(?:만들|저장|넣|내보내|담|모아|보관|남겨)|(?:파일|mp4)(?:로|을|를)?(?:만들|저장|내보내|뽑)|내보내(?:줘|기|고|서|주)"

    private mutating func readDelivery(_ s: String) {
        if let range = s.range(of: Self.splitting, options: .regularExpression), let minutes = Double(s[range].prefix { $0.isNumber }), minutes > 0 { partLength = minutes * 60 }
        // 나눠 달라는 것은 나눈 파일을 바라는 말입니다.
        exports = partLength != nil || Self.has(s, Self.exporting)
    }

    private static let highlights = "(?:하[이일]라이트|highlight)"

    private static let amounts: [String: Int] = ["한": 1, "일": 1, "두": 2, "이": 2, "세": 3, "석": 3, "삼": 3, "네": 4, "넉": 4, "다섯": 5, "여섯": 6, "육": 6, "반": 6]

    /// "최근 3달간", "지난 일주일", "2주 이내"를 날 수로 읽습니다.
    static func days(_ s: String) -> Int? {
        let amount = "([0-9]{1,3}|한|두|세|석|네|넉|다섯|여섯|일|이|삼|육|반)", unit = "(개월|달|주일|주|년|일)"
        for pattern in ["(?:최근|지난|요)\(amount)\(unit)", "\(amount)\(unit)(?:이내|안에|사이|동안|간(?:의|에)?영상)"] {
            guard let match = (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let a = Range(match.range(at: 1), in: s), let b = Range(match.range(at: 2), in: s) else { continue }
            let word = String(s[a]), count = Int(word) ?? amounts[word] ?? 0
            guard count > 0 else { continue }
            if word == "반", s[b] == "년" { return 183 }
            return switch s[b] { case "개월", "달": Int((Double(count) * 30.5).rounded(.up)); case "주일", "주": count * 7; case "년": count * 365; default: count }
        }
        return has(s, "이번주") ? 7 : has(s, "이번달|최근한달") ? 31 : has(s, "올해") ? 365 : nil
    }

    private static let site = "(?:유튜브|유튭|[Yy]ou[Tt]ube)"

    private mutating func readWords(_ text: String) {
        func first(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return Self.clean(String(text[range]))
        }
        // "겸손은 힘들다 뉴스공장 유튜브에서", "침착맨 유튜브 채널에서"처럼 이름을 앞에 적기도 합니다.
        let ahead = first("^\\s*(?:(?:최근|최신|요즘|오늘|어제)\\s+)?(.{2,30}?)\\s*\(Self.site)\\s*(?:채널)?(?:에서|의|에)\\s").flatMap { Self.has($0, "나온|나오는|찾아|받아|있는|좋아하는|이영상|이 영상") ? nil : $0 }
        channel = ahead ?? first(#"[‘'"“]([^’'"”]{1,40})[’'"”]\s*채널"#) ?? first("(?:^|\(Self.site)(?:의|에서|에)?\\s+)([^\\s‘'\"]{1,30}(?:\\s[^\\s‘'\"]{1,20})?)\\s*채널")
        if let people = first("([^\\s]{2,12}(?:\\s*(?:,|와|과|하고|랑)\\s*[^\\s]{2,12})?)(?:이|가|씨가|씨)?\\s*(?:나온|나오는|출연한|출연하는|출연|등장하는|등장한|게스트)") {
            self.people = people.replacing(/\s*(?:,|와 |과 |하고 |랑 )\s*/, with: ",").split(separator: ",").map { Self.person(String($0)) }.filter { $0.count >= 2 && !Self.filler.contains($0) }
        }
        if channel == nil, people.isEmpty, let topic = first("\(Self.site)(?:의|에서|에)?\\s+(.{2,40}?)\\s*(?:중에서|중에|중|가운데|에서|최근|지난|최신|가장|제일|인기|조회|힛트|히트|[0-9]+\\s*(?:달|개월|주|일|년)|영상|동영상|편을|다운|내려)") {
            self.topic = topic
        }
        let s = Self.squeezed(text)
        days = Self.days(s)
        if Self.has(s, "인기|조회수|조회가|힛트|히트|핫한|(?:제일|가장)많이본|(?:제일|가장)잘나간") { order = .popular }
        else if Self.has(s, "최신|새로올라온|가장새") || days == nil && Self.has(s, "최근") { order = .latest }
        else if Self.has(s, "가장오래된|첫영상|첫번째영상|맨처음") { order = .oldest }
    }

    private static let filler: Set<String> = ["영상", "유튜브", "채널", "사람", "인물", "최신", "최근", "인기"]

    private static func clean(_ text: String) -> String? {
        let value = text.replacing(/^(?:유튜브|유튭|[Yy]ou[Tt]ube)(?:의|에서|에)?\s*/, with: "").trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return value.isEmpty || filler.contains(value) ? nil : value
    }

    /// "이서진이"처럼 붙은 조사를 뗍니다. 이름이 두 글자로 줄면 떼지 않습니다.
    private static func person(_ text: String) -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard value.count >= 4, let last = value.last, "이가".contains(last) else { return value }
        return String(value.dropLast())
    }

    // MARK: 모델이 나눠 적은 낱말

    public static let instructions = """
        사용자가 유튜브에서 찾으려는 영상을 낱말로 나눠 적습니다. 사용자가 쓴 말만 그대로 옮기고, 없으면 빈 글자로 둡니다. 지어내거나 번역하지 마세요.
        channel: 채널이나 프로그램 이름. people: 영상에 나와야 하는 사람 이름. topic: 그 밖에 찾을 주제나 제목. order: relevance(기본), latest(최신·최근), oldest(가장 오래된), popular(인기·조회수).
        다운로드, 더빙, 번역, 자막, 하이라이트, 언어 이름은 찾을 말이 아닙니다.
        예: "침착맨 채널 최신 영상 받아서 일본어로 더빙" → {"channel":"침착맨","people":[],"topic":"","order":"latest"}
        예: "유튜브에서 김연아가 나온 인터뷰 내려받아줘" → {"channel":"","people":["김연아"],"topic":"인터뷰","order":"relevance"}
        """
    public static let schema = LLMResponseSchema(name: "web_video", schemaJSON: """
        {"type":"object","properties":{"channel":{"type":"string"},"people":{"type":"array","maxItems":4,"items":{"type":"string"}},"topic":{"type":"string"},"order":{"type":"string","enum":["relevance","latest","oldest","popular"]}},"required":["channel","people","topic","order"],"additionalProperties":false}
        """)

    private struct Words: Decodable { let channel: String; let people: [String]; let topic: String; let order: String }

    /// 모델의 답 가운데 사용자가 정말 쓴 말만 받아들입니다. 규칙으로 분명히 읽은 것은 바꾸지 않습니다.
    public func merging(_ raw: String, from text: String) -> WebVideoRequest {
        guard let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"), a < b,
              let words = try? JSONDecoder().decode(Words.self, from: Data(raw[a...b].utf8)) else { return self }
        let source = Self.squeezed(text)
        func said(_ value: String) -> String? {
            guard let value = Self.clean(value), value.count >= 2, source.contains(Self.squeezed(value)),
                  !Self.has(Self.squeezed(value), "다운로드|더빙|번역|자막|하[이일]라이트|해줘|최근|조회수|힛트|히트|폴더|분짜리|쪼개") else { return nil }
            return value
        }
        var next = self
        if next.people.isEmpty { next.people = words.people.compactMap(said).map(Self.person) }
        if next.channel == nil { next.channel = said(words.channel) }
        // 모델은 사람을 채널로도 적곤 합니다. 같은 말을 두 번 조건으로 쓰지 않습니다.
        if let channel = next.channel { next.people.removeAll { Self.squeezed(channel).contains(Self.squeezed($0)) } }
        let used = ([next.channel].compactMap { $0 } + next.people).map(Self.squeezed)
        if let topic = said(words.topic), !used.contains(where: { Self.squeezed(topic).contains($0) || $0.contains(Self.squeezed(topic)) }),
           !["영상", "동영상", "비디오"].contains(topic) { next.topic = topic }
        else if next.channel != channel, let channel = next.channel, let topic = next.topic {
            // 규칙으로 읽은 "매불쇼 시네마 지옥"에서 모델이 가려낸 채널 이름을 뺍니다.
            next.topic = Self.clean(topic.replacingOccurrences(of: channel, with: ""))
        }
        next.people.removeAll { person in next.topic.map { Self.squeezed($0).contains(Self.squeezed(person)) } == true }
        return next
    }
}

/// yt-dlp가 찾은 영상 한 편입니다.
public struct WebVideoCandidate: Sendable, Equatable, Identifiable {
    public let id: String
    public var title: String
    public var channel: String
    public var channelID: String
    public var duration: Double?
    public var views: Int?
    public var text: String
    public var date: String?
    public var language: String?
    public var isVerified: Bool
    public var isPlayable: Bool

    public var url: URL { URL(string: "https://www.youtube.com/watch?v=\(id)")! }
}

public struct WebChannel: Sendable, Equatable {
    public let id: String
    public let name: String
    public let isVerified: Bool
}

/// 찾은 영상 가운데 요청에 맞는 것을 고릅니다. 조건에 맞는지는 모델이 아니라 제목과 설명 글로 확인합니다.
public enum WebVideoFinder {
    private struct List: Decodable { let entries: [Entry?]? }
    private struct Entry: Decodable {
        let id: String?, title: String?, channel: String?, uploader: String?, channel_id: String?, description: String?
        let duration: Double?, view_count: Int?, channel_is_verified: Bool?, live_status: String?, availability: String?, upload_date: String?, language: String?, timestamp: Double?
        /// 목록에는 날짜 대신 어림한 시각만 있습니다.
        var date: String? {
            upload_date ?? timestamp.map {
                let day = Calendar.current.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: $0))
                return String(format: "%04d%02d%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
            }
        }
    }

    private static func entries(_ data: Data) -> [Entry] {
        if let list = try? JSONDecoder().decode(List.self, from: data).entries { return list.compactMap(\.self) }
        // 영상마다 한 줄씩 적는 출력도 읽습니다.
        return data.split(separator: 0x0A).compactMap { try? JSONDecoder().decode(Entry.self, from: $0) }
    }

    public static func videos(_ data: Data, channel: WebChannel? = nil) -> [WebVideoCandidate] {
        entries(data).compactMap { entry in
            guard let id = entry.id, YouTubeURLValidator.isValidVideoID(id), let title = entry.title else { return nil }
            let open = entry.availability.map { ["public", "unlisted"].contains($0) } ?? true
            let live = entry.live_status.map { ["is_live", "is_upcoming", "post_live"].contains($0) } ?? false
            return WebVideoCandidate(id: id, title: title, channel: entry.channel ?? entry.uploader ?? channel?.name ?? "", channelID: entry.channel_id ?? channel?.id ?? "",
                                     duration: entry.duration, views: entry.view_count, text: entry.description ?? "", date: entry.date, language: entry.language,
                                     isVerified: entry.channel_is_verified ?? false, isPlayable: open && !live)
        }
    }

    public static func channels(_ data: Data) -> [WebChannel] {
        entries(data).compactMap { entry in
            guard let id = entry.id, id.hasPrefix("UC"), let name = entry.title ?? entry.channel else { return nil }
            return WebChannel(id: id, name: name, isVerified: entry.channel_is_verified ?? false)
        }
    }

    static func key(_ text: String) -> String { text.lowercased().precomposedStringWithCanonicalMapping.filter { $0.isLetter || $0.isNumber } }

    /// 이름이 똑같은 채널, 없으면 맨 위에 나온 인증 채널입니다. '핑계고'는 채널이 아니라 '뜬뜬'의 프로그램이라 이름이 달라도 됩니다.
    public static func channel(_ name: String, in found: [WebChannel]) -> WebChannel? {
        let name = key(name)
        return found.first { key($0.name) == name && $0.isVerified } ?? found.prefix(3).first(where: \.isVerified)
            ?? found.first { key($0.name) == name } ?? found.first { key($0.name).contains(name) }
    }

    /// 채널을 따로 말하지 않은 "매불쇼 시네마 지옥"에서 앞말이 채널 이름이면 채널과 주제로 나눕니다.
    public static func named(_ word: String, in found: [WebChannel]) -> WebChannel? {
        let word = key(word)
        guard word.count >= 2 else { return nil }
        return found.first { key($0.name) == word } ?? found.prefix(3).first { key($0.name).contains(word) }
    }

    /// 이름에 찾는 말이 모두 든 재생목록입니다. 프로그램의 영상은 제목에 프로그램 이름이 없을 때가 많아 재생목록이 가장 정확합니다.
    public static func playlist(_ topic: String, in data: Data) -> String? {
        let topic = key(topic)
        guard topic.count >= 2 else { return nil }
        return entries(data).first { ($0.id?.hasPrefix("PL") ?? false) && key($0.title ?? "").contains(topic) }?.id
    }

    /// 채널 이름이 곧 프로그램 이름이면 그 프로그램의 영상만 남깁니다. '뉴스공장' 채널에는 다른 방송도 올라옵니다.
    public static func program(_ name: String, in found: [WebVideoCandidate]) -> [WebVideoCandidate] {
        let name = key(name), own = found.filter { key($0.title).contains(name) }
        return own.isEmpty ? found : own
    }

    /// 조회수가 많은 순서입니다. 목록의 날짜는 "3개월 전"을 어림한 값이라 넉넉히 남기고, 정확한 날짜는 고른 뒤에 확인합니다.
    public static func shortlist(_ request: WebVideoRequest, in found: [WebVideoCandidate], now: Date = .now) -> [WebVideoCandidate] {
        var loose = request
        loose.days = request.days.map { $0 + max(7, $0 / 2) }
        let since = loose.since(now)
        var seen = Set<String>()
        let fitting = found.filter { video in
            guard video.isPlayable, (video.duration ?? 600) > 61, seen.insert(video.id).inserted else { return false }
            guard let since, let date = video.date else { return true }
            return date >= since
        }
        switch request.order {
        case .popular: return fitting.sorted { ($0.views ?? 0) > ($1.views ?? 0) }
        case .latest: return fitting.sorted { ($0.date ?? "") > ($1.date ?? "") }
        case .oldest: return fitting.sorted { ($0.date ?? "9") < ($1.date ?? "9") }
        case .relevance: return fitting
        }
    }

    /// 요청한 조건에 맞는 영상만 좋은 순서로 돌려줍니다.
    public static func matches(_ request: WebVideoRequest, channel: WebChannel?, in found: [WebVideoCandidate]) -> [WebVideoCandidate] {
        var seen = Set<String>()
        let since = request.since()
        let fitting = found.filter { video in
            guard video.isPlayable, seen.insert(video.id).inserted, (video.duration ?? 600) > 61 else { return false }
            if let since, let date = video.date, date < since { return false }
            let text = key(video.title + " " + video.text)
            if let channel { guard video.channelID == channel.id else { return false } }
            else if let name = request.channel.map(key) { guard key(video.channel).contains(name) || text.contains(name) else { return false } }
            return request.people.allSatisfy { text.contains(key($0)) }
        }
        func score(_ video: WebVideoCandidate) -> Int {
            let title = key(video.title)
            var score = request.people.count { title.contains(key($0)) } * 4
            // 프로그램 이름으로 찾았으면 그 프로그램의 영상이 먼저입니다.
            if let name = request.channel.map(key), channel.map({ key($0.name).contains(name) }) != true, (title + key(video.text)).contains(name) { score += 2 }
            if let topic = request.topic { score += topic.split(separator: " ").count { title.contains(key(String($0))) } }
            return score
        }
        let ranked = fitting.enumerated().sorted { (score($0.element), -$0.offset) > (score($1.element), -$1.offset) }.map(\.element)
        switch request.order {
        case .relevance: return ranked
        case .latest: return ranked.contains { $0.date != nil } ? ranked.sorted { ($0.date ?? "") > ($1.date ?? "") } : ranked
        case .oldest: return ranked.contains { $0.date != nil } ? ranked.sorted { ($0.date ?? "9") < ($1.date ?? "9") } : ranked
        case .popular: return ranked.sorted { ($0.views ?? 0) > ($1.views ?? 0) }
        }
    }
}
