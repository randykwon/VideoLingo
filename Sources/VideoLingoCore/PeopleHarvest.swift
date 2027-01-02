import Foundation

/// 영상에서 말하는 사람을 찾아, 얼굴과 목소리가 모두 그 사람의 것인 대목을 고르는 계산입니다.
/// 입이 움직인 얼굴로 말한 사람을 정하고, 그 대목들의 성문이 서로 닮은 것만 남깁니다. 듣는 얼굴이나 화면 밖의 목소리가 섞이지 않게 하려는 것입니다.
public enum PeopleHarvest {
    public struct Found: Sendable, Equatable {
        /// `faces`의 번호이고 잘 나온 얼굴이 앞입니다.
        public var faces: [Int]
        /// 이 사람이 말한 대목의 번호입니다.
        public var lines: [Int]
        /// 클립으로 남길 대목입니다. 좋은 순서입니다.
        public var clips: [Int]
        /// 이 사람의 성문입니다. 목소리를 확인하지 못했으면 비어 있습니다.
        public var print: [Float]
    }

    /// 스쳐 지나간 사람을 빼려고, 말하는 모습이 이만큼 보인 사람만 남깁니다.
    static let enough = 3

    /// 대목이 너무 많으면 영상 전체에서 고르게 고릅니다.
    public static func sample(_ lines: [HighlightReel.Line], limit: Int) -> [HighlightReel.Line] {
        let usable = lines.filter { $0.end - $0.start >= 1.5 }.map { line in
            var line = line
            line.end = min(line.end, line.start + 10)
            return line
        }
        guard usable.count > limit, limit > 0 else { return usable }
        return (0..<limit).map { usable[$0 * usable.count / limit] }
    }

    /// 자막이 없는 영상은 일정한 간격으로 봅니다.
    public static func windows(duration: Double, limit: Int) -> [HighlightReel.Line] {
        guard duration > 4, limit > 0 else { return [] }
        let step = max(4, duration / Double(limit))
        return stride(from: 0, to: duration - 4, by: step).map { .init(start: $0, end: $0 + 4, text: "") }
    }

    /// `groups`는 같은 사람의 얼굴 묶음, `voices`는 대목마다의 성문입니다(없으면 빈 배열).
    public static func people(_ lines: [HighlightReel.Line], faces: [CastEngine.Face], groups: [[Int]], voices: [[Float]], clips: Int = 4) -> [Found] {
        let talkers = CastEngine.talkers(faces, groups: groups, lines: lines.count)
        let shown = Dictionary(grouping: faces.indices) { faces[$0].line }
        let heard = voices.count == lines.count && voices.contains { !$0.isEmpty }
        var result: [Found] = []
        for (number, group) in groups.enumerated() {
            let own = lines.indices.filter { talkers[$0] == number }
            guard own.count >= enough else { continue }
            var kept = own, print: [Float] = []
            if heard {
                let sounding = own.filter { !voices[$0].isEmpty }
                func near(_ voice: [Float]) -> [Int] { sounding.filter { (FaceBank.alike(voices[$0], voice) ?? -1) >= 0.45 } }
                // 가장 많은 대목과 닮은 목소리에서 시작해 가운데로 모읍니다.
                if let start = sounding.max(by: { near(voices[$0]).count < near(voices[$1]).count }) {
                    kept = near(voices[start])
                    for _ in 0..<4 { if let center = FaceBank.center(kept.map { voices[$0] }) { kept = near(center) } }
                } else { kept = [] }
                // 얼굴은 한 사람인데 목소리가 제각각이면 누구의 목소리인지 모릅니다. 얼굴만 남깁니다.
                if kept.count >= enough, kept.count * 2 >= sounding.count { print = FaceBank.center(kept.map { voices[$0] }) ?? [] } else { kept = [] }
            }
            let quality = Dictionary(group.map { (faces[$0].line, faces[$0].quality) }, uniquingKeysWith: max)
            func score(_ line: Int) -> Double {
                let length = lines[line].end - lines[line].start, alone = shown[line]?.count == 1
                return (quality[line] ?? 0) + min(length, 7) / 7 + (alone ? 1 : 0) - (length < 2.5 ? 0.5 : 0)
            }
            var chosen: [Int] = []
            for line in kept.sorted(by: { (score($1), $0) < (score($0), $1) }) where chosen.count < clips {
                // 비슷한 장면만 모이지 않게 떨어진 대목을 고릅니다.
                if chosen.allSatisfy({ abs(lines[$0].start - lines[line].start) >= 20 }) { chosen.append(line) }
            }
            result.append(.init(faces: group.sorted { faces[$0].quality > faces[$1].quality }, lines: own, clips: chosen, print: print))
        }
        // 각도가 달라 얼굴이 둘로 나뉘어도 목소리가 같고 함께 나온 적이 없으면 한 사람입니다.
        var index = 0
        while index < result.count {
            let seen = Set(result[index].faces.map { faces[$0].line })
            if let other = result.indices.first(where: { other in
                other > index && seen.isDisjoint(with: result[other].faces.map { faces[$0].line })
                    && (FaceBank.alike(result[index].print, result[other].print) ?? 0) >= 0.75
            }) {
                let b = result.remove(at: other), a = result[index]
                result[index] = .init(faces: (a.faces + b.faces).sorted { faces[$0].quality > faces[$1].quality }, lines: (a.lines + b.lines).sorted(),
                                      clips: Array((a.clips + b.clips).sorted { (quality(faces, $1)) < (quality(faces, $0)) }.prefix(clips)),
                                      print: FaceBank.center([a.print, b.print]) ?? a.print)
            } else { index += 1 }
        }
        return result.sorted { ($1.lines.count, $0.faces.first ?? 0) < ($0.lines.count, $1.faces.first ?? 0) }
    }

    private static func quality(_ faces: [CastEngine.Face], _ line: Int) -> Double { faces.filter { $0.line == line }.map(\.quality).max() ?? 0 }

    /// 제목과 설명에 적힌 이름과 화면에 뜬 이름표에서 이름 후보를 고릅니다. 둘 다에 있는 이름이 앞입니다. 누구인지는 사용자가 정합니다.
    public static func names(hints: [PersonLookup.NameHint], title: String, text: String, known: [String] = []) -> [String] {
        let written = key(title + " " + text)
        let both = hints.filter { written.contains(key($0.name)) }.map(\.name)
        let listed = known.filter { $0.count >= 2 && written.contains(key($0)) }
        return Array(PeopleWiki.list(both + hints.filter(\.isLikely).map(\.name) + listed).prefix(5))
    }

    private static func key(_ text: String) -> String { text.precomposedStringWithCanonicalMapping.lowercased().filter { $0.isLetter || $0.isNumber } }
}

/// 편집 채팅에서 인물 위키를 부르는 말입니다.
public enum PeopleWikiCommand: Sendable, Equatable {
    /// 유튜브에서 인물을 모읍니다. 찾을 말이나 주소입니다.
    case collect(String)
    /// 그 사람의 클립을 타임라인에 넣습니다.
    case insert(String)
    case open(String?)

    public static func parse(_ text: String) -> PeopleWikiCommand? {
        let s = text.lowercased().filter { !$0.isWhitespace }
        func has(_ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
        guard !has("(?:하|받|넣|모으)?지(?:마|말)|방법|어떻게") else { return nil }
        let wiki = has("인물(?:위키|백과|사전)")
        if has("(?:인물|얼굴|출연자|사람들?|목소리)[^.]{0,20}(?:수집|모아|모으)"), wiki || has("유튜브|유튭|youtu\\.?be|채널") {
            if let url = text.firstMatch(of: /https?:\/\/[^\s]+/) { return .collect(String(url.0)) }
            var query = text
            for pattern in [#"인물\s*(?:위키|백과|사전)\s*(?:에|로|으로)?"#, #"(?:유튜브|유튭|youtube)\s*(?:채널)?\s*(?:에서|의|에)?"#, #"(?:나온|나오는|출연한|출연하는)?\s*(?:인물|얼굴|출연자|사람들?|목소리)(?:들)?(?:의)?(?:\s*(?:과|와|,|및|을|를|이랑|하고)?\s*(?:인물|얼굴|목소리|영상))*\s*(?:을|를|도)?\s*(?:모두|전부|다|좀|자동으로)?\s*(?:수집|모아|모으).*$"#, #"(?:영상|동영상|채널)\s*(?:들)?\s*(?:에서|에|의)\s*$"#] {
                query = query.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
            }
            return .collect(query.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        }
        guard wiki else { return nil }
        let rest = text.replacingOccurrences(of: #"인물\s*(?:위키|백과|사전)\s*(?:에서|에|의|을|를)?"#, with: " ", options: .regularExpression)
        let name = rest.replacingOccurrences(of: #"\s*(?:의|이|가|을|를)?\s*(?:짧은)?\s*(?:영상|클립|정보|문서|페이지|목소리)?\s*(?:을|를|도)?\s*(?:하나|좀)?\s*(?:타임라인에|편집에|여기에)?\s*(?:넣|추가|붙여|열|보여|찾아|띄워|알려).*$"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if has("넣어|추가해|붙여"), !name.isEmpty { return .insert(name) }
        return has("열어|보여|찾아|띄워|알려") ? .open(name.isEmpty ? nil : name) : nil
    }
}
