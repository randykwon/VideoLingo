import Foundation

/// 번역할 때 알려 줄 화자 한 사람의 정보입니다. 틀린 정보는 없느니만 못하므로 모르는 것은 비워 둡니다.
public struct SpeakerCard: Codable, Sendable, Hashable {
    public enum Gender: String, Codable, Sendable, CaseIterable { case female, male }
    /// 번역문에서 쓸 말투입니다.
    public enum Level: String, Codable, Sendable, CaseIterable { case polite, casual }

    public var gender: Gender?
    public var level: Level?
    /// 사용자가 적은 역할이나 관계. 예: `팀장`, `화자 2의 언니`
    public var note: String?

    public init(gender: Gender? = nil, level: Level? = nil, note: String? = nil) {
        self.gender = gender
        self.level = level
        self.note = note
    }

    public static let maximumNote = 40
    public var isEmpty: Bool { line.isEmpty }

    /// 비어 있는 것만 `other`로 채웁니다.
    public func filled(with other: SpeakerCard?) -> SpeakerCard {
        .init(gender: gender ?? other?.gender, level: level ?? other?.level, note: note ?? other?.note)
    }

    /// 번역 요청에 넣는 한 줄입니다. 모르는 것은 적지 않습니다.
    public var line: String {
        let note = (note ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(Self.maximumNote)
        return [gender.map { $0 == .female ? "여성" : "남성" }, note.isEmpty ? nil : String(note),
                level.map { $0 == .polite ? "존댓말을 씀" : "반말을 씀" }].compactMap { $0 }.joined(separator: ", ")
    }

    /// 목소리 높이로 본 성별입니다. 남녀가 겹치는 높이나 섞인 목소리는 가르지 않습니다.
    public static func gender(_ tone: VoiceTone?) -> Gender? {
        guard let tone, !tone.isMixed, tone.pitch > 0 else { return nil }
        if let tract = tone.tract { return tract < VoiceMatch.tractBorder - 25 ? .male : tract > VoiceMatch.tractBorder + 25 ? .female : nil }
        return tone.pitch <= 150 ? .male : tone.pitch >= 180 ? .female : nil
    }

    /// 이름을 부르는 말로 본 성별입니다. `석삼이 형`, `지수 누나`처럼 부른 말이 두 번은 있고 거의 한쪽이어야 합니다.
    public static func gender(called name: String, in text: String) -> Gender? {
        let male = "(?:형(?!수|제|편|식|태|성|사)|오빠)", female = "(?:누나|누님|언니)"
        if name.range(of: "[가-힣]{1,4}\\s*(?:형|형님|오빠)$", options: .regularExpression) != nil { return .male }
        if name.range(of: "[가-힣]{1,4}\\s*\(female)$", options: .regularExpression) != nil { return .female }
        // 성까지 적힌 이름은 이름만으로도 부릅니다.
        guard (2...3).contains(name.count), name.allSatisfy({ ("가"..."힣").contains($0) }) else { return nil }
        let given = name.count == 3 ? String(name.dropFirst()) : name
        func count(_ title: String) -> Int {
            (try? NSRegularExpression(pattern: "\(given)이?\\s?\(title)"))?.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)) ?? 0
        }
        let men = count(male), women = count(female)
        guard max(men, women) >= 2, min(men, women) * 4 <= max(men, women) else { return nil }
        return men > women ? .male : .female
    }

    /// 말끝으로 본 말투입니다. 맞장구처럼 짧은 줄은 말투를 알려 주지 않아 세지 않고, 섞어 쓰면 비워 둡니다.
    /// 말끝에 높임이 드러나는 일본어와 한국어만 봅니다.
    public static func level(of lines: [String], language: String?) -> Level? {
        let polite = lines.filter { $0.count(where: { $0.isLetter || $0.isNumber }) >= 4 }.compactMap { isPolite($0, language: language) }
        guard polite.count >= 3 else { return nil }
        let share = Double(polite.count { $0 }) / Double(polite.count)
        return share >= 0.6 ? .polite : share <= 0.25 ? .casual : nil
    }

    /// 한 마디라도 높임으로 끝나는지 봅니다. 말끝으로 알 수 없는 언어면 nil입니다.
    static func isPolite(_ line: String, language: String?) -> Bool? {
        let ending: String
        switch language?.lowercased().prefix(2) {
        case "ja": ending = #"(です|ます|ました|ません|でした|でしょう|ましょう|ください|下さい|ございます|ませ)(か|ね|よ|よね|から|ので|が|けど)*[。.?？!！…~〜ー\s]*$"#
        case "ko": ending = #"(요|죠|니다|니까|시오)[.?!…~\s]*$"#
        default: return nil
        }
        return line.replacingOccurrences(of: #"([。.?？!！])"#, with: "$1\n", options: .regularExpression)
            .split(separator: "\n").contains { $0.range(of: ending, options: .regularExpression) != nil }
    }

    /// 목소리와 말끝으로 알아낸 화자 정보입니다. 영상 전체로 화자를 나눈 구간만 봅니다.
    /// 엔진이 1분마다 따로 붙인 번호는 구간마다 다른 사람이라 모으면 틀립니다.
    public static func heard(in transcripts: some Collection<TranscriptSegment>, timeline: SpeakerTimeline?) -> [String: SpeakerCard] {
        var lines: [String: [String: [String]]] = [:]
        for segment in transcripts where segment.qualityNotes?.contains(SpeakerTimeline.note) == true {
            for cue in segment.cues ?? [] {
                guard let label = SpeakerLines.leadingLabel(cue.text) else { continue }
                lines[label, default: [:]][segment.language ?? "", default: []].append(SpeakerLines.body(of: cue.text, labels: [label]))
            }
        }
        return lines.reduce(into: [:]) { cards, item in
            let most = item.value.max { $0.value.count < $1.value.count }
            let card = SpeakerCard(gender: gender(timeline?.tone(of: item.key)), level: most.flatMap { level(of: $0.value, language: $0.key) })
            if !card.isEmpty { cards[item.key] = card }
        }
    }

    /// 사용자가 정한 것이 먼저이고, 비어 있는 것만 알아낸 것으로 채웁니다.
    public static func merged(_ chosen: [String: SpeakerCard], with heard: [String: SpeakerCard]) -> [String: SpeakerCard] {
        chosen.merging(heard) { $0.filled(with: $1) }
    }
}

/// 한 구간을 번역할 때 글과 함께 알려 줄 것입니다.
public struct TranslationBrief: Sendable, Equatable {
    /// 화자 표시(`화자 1`)마다의 정보
    public var speakers: [String: SpeakerCard]
    /// 줄마다 말할 수 있는 음절 수. 시각을 모르면 비어 있습니다.
    public var limits: [ClosedRange<Int>]

    public init(speakers: [String: SpeakerCard] = [:], limits: [ClosedRange<Int>] = []) {
        self.speakers = speakers
        self.limits = limits
    }

    /// 음성 엔진이 1초에 읽는 한국어 음절 수입니다. 이 앱이 만든 더빙 1,978줄에서 쟀습니다.
    public static let koreanRate = 6.2

    /// 줄마다 원래 말의 길이에 맞는 음절 수입니다. 다음 줄 앞의 빈틈은 20%까지만 빌립니다.
    /// 재 둔 빠르기가 한국어뿐이라 다른 말로 옮길 때는 비워 둡니다.
    public static func limits(for segment: TranscriptSegment, next: TimeInterval?, language: String) -> [ClosedRange<Int>] {
        let cues = segment.cues ?? []
        guard language.lowercased().hasPrefix("ko"), cues.count == TranslationScript.split(segment.text).count else { return [] }
        return cues.indices.map { index in
            let cue = cues[index], length = max(0.2, cue.endTime - cue.startTime)
            let following = index + 1 < cues.count ? cues[index + 1].startTime : next ?? cue.endTime + 0.5
            // 겹쳐 말하면 다음 줄이 먼저 시작하기도 합니다. 그때는 제 길이를 씁니다.
            let room = following - cue.startTime
            let most = max(2, Int((min(length * 1.2, room >= length ? room : length) * koreanRate).rounded()))
            return min(most, max(1, Int((length * koreanRate * 0.7).rounded())))...most
        }
    }

    /// 소리 내어 읽을 때의 음절 수를 어림합니다.
    public static func syllables(_ text: String) -> Int {
        var count = 0, digits = 0, zeros = 0, inWord = false
        func number() -> Int {
            guard digits > 0 else { return 0 }
            // 2 → 이, 20 → 이십, 365 → 삼백육십오
            let read = max(1, 2 * (digits - zeros) - 1 + (digits > 1 && zeros > 0 ? 1 : 0))
            digits = 0; zeros = 0
            return read
        }
        for character in text {
            if let digit = character.wholeNumberValue, character.isNumber {
                digits += 1
                zeros = digit == 0 ? zeros + 1 : 0
                inWord = false
                continue
            }
            count += number()
            if character.isASCII, character.isLetter {
                if !inWord { count += 2 }
                inWord = true
            } else {
                inWord = false
                if character.isLetter { count += 1 }
            }
        }
        return count + number()
    }
}

/// 여러 줄을 번호를 붙여 보내고, 답을 줄마다 되찾습니다. 모델이 줄을 빠뜨리거나 합쳐도 어느 줄인지 알 수 있습니다.
public struct TranslationScript: Sendable {
    public let lines: [String]
    public let brief: TranslationBrief

    public init(_ text: String, brief: TranslationBrief = .init()) {
        lines = Self.split(text)
        var brief = brief
        if brief.limits.count != lines.count { brief.limits = [] }
        let labels = Set(lines.compactMap(SpeakerLines.leadingLabel))
        brief.speakers = brief.speakers.filter { labels.contains($0.key) && !$0.value.isEmpty }
        self.brief = brief
    }

    static func split(_ text: String) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: 보내기

    private var isNumbered: Bool { lines.count > 1 }

    /// 번호와 음절 범위를 붙인 글. `only`를 주면 그 줄만 적습니다.
    public func numbered(only: [Int]? = nil) -> String {
        (only ?? Array(lines.indices)).map { index in
            (isNumbered ? "\(index + 1)| " : "") + (brief.limits.isEmpty ? "" : "⟨\(brief.limits[index].lowerBound)~\(brief.limits[index].upperBound)⟩ ") + lines[index]
        }.joined(separator: "\n")
    }

    /// 화자 카드. 알려 줄 것이 없으면 nil입니다.
    public var speakers: String? {
        brief.speakers.isEmpty ? nil : SpeakerLines.sorted(Set(brief.speakers.keys)).map { "[\($0)] \(brief.speakers[$0]!.line)" }.joined(separator: "\n")
    }

    /// 지시문 끝에 붙일 규칙입니다.
    public var rules: String {
        var rules: [String] = []
        if isNumbered { rules.append("줄마다 앞에 붙은 번호(예: 3|)를 그대로 쓰고, 한 줄도 빠뜨리거나 합치지 마세요.") }
        if !brief.limits.isEmpty {
            rules.append("더빙 대본입니다. ⟨최소~최대⟩는 그 줄을 말할 수 있는 시간에 맞는 한국어 음절 수입니다. 최대를 넘기지 마세요. "
                + "길면 군말과 되풀이를 먼저 빼고, 이름·숫자·부정·핵심 뜻은 남기세요. 짧으면 억지로 늘리지 마세요. ⟨⟩ 표시는 출력하지 마세요.")
        }
        if speakers != nil { rules.append("SPEAKERS에 적힌 성별·역할·말투에 맞는 호칭과 말끝을 쓰고, 같은 사람의 말투를 끝까지 지키세요.") }
        return rules.map { "\n" + $0 }.joined()
    }

    // MARK: 받기

    private static let marker = #"^\s*⟨[^⟩\n]*⟩\s*"#
    private static func number(of row: String) -> (Int, String)? {
        // 작은 모델은 `[지수] 3| [지수] 안녕`처럼 번호 앞에 화자를 한 번 더 적기도 합니다.
        if let match = row.range(of: #"^\s*\[[^\[\]\n]{1,40}\]\s*\d{1,3}\s*[|｜]\s*"#, options: .regularExpression) {
            let label = row[match].prefix { $0 != "]" } + "]", rest = String(row[match.upperBound...])
            guard let value = Int(row[match].dropFirst(label.count).filter(\.isNumber)) else { return nil }
            return (value, SpeakerLines.leadingLabel(rest) == nil ? "\(label.trimmingCharacters(in: .whitespaces)) \(rest)" : rest)
        }
        guard let match = row.range(of: #"^\s*\d{1,3}\s*([|｜]|[.):](?!\d))\s*"#, options: .regularExpression),
              let value = Int(row[match].filter(\.isNumber)) else { return nil }
        return (value, String(row[match.upperBound...]))
    }
    /// 음절 표시와, 줄 번호로 쓰지 못한 번호 찌꺼기(`1/S|`)를 뗍니다. `|`는 대사에 쓰지 않는 글자입니다.
    private static func plain(_ row: String) -> String {
        var text = row.replacingOccurrences(of: marker, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^\s*(\[[^\[\]\n]{1,40}\]\s*)?\d{1,3}(/\w{1,3})?[|｜]\s*(?=\[)"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^(\s*(?:\[[^\[\]\n]{1,40}\]\s*)?)\d{1,3}(/\w{1,3})?[|｜]\s*"#, with: "$1", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// 답에서 찾은 줄(0부터). 번호를 잃었어도 줄 수가 같으면 차례대로 봅니다. 어느 줄인지 알 수 없으면 비어 있습니다.
    /// `strict`이면 화자가 원문과 다른 줄을 뺍니다. 번호가 밀린 답에서 남의 말이 들어간 줄입니다.
    public func read(_ answer: String, only: [Int]? = nil, strict: Bool = false) -> [Int: String] {
        let asked = only ?? Array(lines.indices), rows = Self.split(answer)
        let labels = Set(lines.compactMap(SpeakerLines.leadingLabel))
        func kept(_ pairs: [(Int, String)]) -> [Int: String] {
            Dictionary(pairs.filter { index, text in
                guard asked.contains(index), !Self.isRunaway(text) else { return false }
                if strict, let label = SpeakerLines.leadingLabel(text), labels.contains(label), label != SpeakerLines.leadingLabel(lines[index]) { return false }
                return !SpeakerLines.body(of: text, labels: SpeakerLines.leadingLabel(text).map { [$0] } ?? []).isEmpty
            }) { first, _ in first }
        }
        guard isNumbered else { return rows.count == 1 ? kept([(0, Self.plain(rows[0].replacingOccurrences(of: #"^1\s*[|｜]\s*"#, with: "", options: .regularExpression)))]) : [:] }
        let marked = rows.map { Self.number(of: $0) }
        let numbers = marked.compactMap { $0?.0 }
        if !numbers.isEmpty, numbers.count * 2 >= rows.count, Set(numbers).count == numbers.count {
            return kept(marked.compactMap { $0.map { ($0.0 - 1, Self.plain($0.1)) } })
        }
        guard rows.count == asked.count else { return [:] }
        return kept(zip(asked, rows).map { ($0, Self.plain($1)) })
    }

    /// 모델이 같은 말을 끝없이 되풀이한 글입니다. 못 받은 것으로 보고 다시 묻습니다. `ㅋㅋㅋㅋ`나 `아아아` 같은 짧은 되풀이는 괜찮습니다.
    public static func isRunaway(_ text: String) -> Bool {
        text.count > 60 && text.range(of: #"(.{1,16}?)\1{9,}"#, options: .regularExpression).map { text.distance(from: $0.lowerBound, to: $0.upperBound) > 40 } == true
    }

    /// 사용자에게 보일 글. 번호와 음절 표시를 뺍니다.
    public func shown(_ answer: String) -> String {
        guard isNumbered || !brief.limits.isEmpty else { return answer }
        let rows = answer.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // `10. 안내` 같은 번역을 번호로 잘못 보지 않게, 줄 대부분에 번호가 있을 때만 뗍니다.
        let numbered = isNumbered && rows.count { Self.number(of: $0) != nil } * 2 >= rows.count
        return rows.map { Self.plain(numbered ? Self.number(of: $0)?.1 ?? $0 : $0) }.joined(separator: "\n")
    }

    /// 줄을 모두 채운 글. 끝내 못 받은 줄은 `…`로 두어 다음 줄들의 시각이 밀리지 않게 합니다. 더빙은 이 줄을 읽지 않습니다.
    public func joined(_ found: [Int: String]) -> String {
        lines.indices.map { index in
            found[index] ?? (SpeakerLines.leadingLabel(lines[index]).map { "[\($0)] …" } ?? "…")
        }.joined(separator: "\n")
    }

    // MARK: 번역되지 않은 줄

    /// 옮길 말에는 쓰지 않는데 남아 있는 원문 글자 수입니다. 정해 둔 용어와 화자 표시는 세지 않습니다.
    public static func leftover(_ text: String, target: String, glossary: [GlossaryEntry] = []) -> Int {
        var body = body(text)
        for entry in glossary where !entry.target.isEmpty { body = body.replacingOccurrences(of: entry.target, with: "") }
        let target = target.lowercased().prefix(2)
        return body.unicodeScalars.count {
            switch $0.value {
            case 0xAC00...0xD7A3, 0x3131...0x318E: target != "ko"
            case 0x3041...0x30FA: target != "ja"
            case 0x4E00...0x9FFF: !["ja", "zh", "ko"].contains(target)
            default: false
            }
        }
    }

    /// 원문 글자가 남은 줄들. 1분 묶음 전체로 보면 반이 남아도 지나칠 수 있어 줄마다 봅니다.
    public func untranslated(_ texts: [Int: String], target: String, glossary: [GlossaryEntry] = []) -> [Int] {
        texts.filter { lines.indices.contains($0.key) && Self.leftover($0.value, target: target, glossary: glossary) > 0 }.keys.sorted()
    }

    /// 여러 줄을 함께 물으면 작은 모델이 원문을 베낄 때가 있어, 남은 줄은 앞뒤 없이 한 줄만 묻습니다.
    public static func lineInstructions(from source: String, to target: String) -> String {
        "Translate the \(source) line into \(target). Output only the \(target) translation on one line. "
            + "Write names and titles in \(target) letters. Never leave any \(source) letters."
    }

    public func linePrompt(_ index: Int) -> String { Self.body(lines[index]) }

    /// 한 줄 답이 전보다 나으면 바꿔 넣을 줄입니다.
    public func retranslated(_ old: String, with answer: String, line index: Int, target: String, glossary: [GlossaryEntry] = []) -> String? {
        let new = Self.split(answer).map { Self.body(Self.plain($0)) }.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " \"“”"))
        guard new.contains(where: \.isLetter), !Self.isRunaway(new), new.count <= 60 + Self.body(lines[index]).count * 6,
              Self.leftover(new, target: target, glossary: glossary) < Self.leftover(old, target: target, glossary: glossary) else { return nil }
        return (SpeakerLines.leadingLabel(lines[index]).map { "[\($0)] " } ?? "") + new
    }

    // MARK: 넘친 줄

    private static func body(_ line: String) -> String { DubbingPlan.spokenText(line, labels: SpeakerLines.leadingLabel(line).map { [$0] } ?? []) }

    /// 말할 수 있는 시간을 넘긴 줄들
    public func overlong(_ texts: [Int: String]) -> [Int] {
        guard !brief.limits.isEmpty else { return [] }
        return texts.filter { TranslationBrief.syllables(Self.body($0.value)) > brief.limits[$0.key].upperBound }.keys.sorted()
    }

    /// 여러 줄을 한꺼번에 물으면 작은 모델은 그대로 베껴 내서, 한 줄씩 예시와 함께 묻습니다.
    public static let shortenInstructions = """
        더빙 대사가 말할 시간보다 깁니다. 말투와 이름·숫자·부정은 지키고, 군말·되풀이·조사를 빼서 정해 준 음절 수 안으로 줄이세요. 줄인 대사 한 줄만 출력하세요.
        예: 내일 아침까지는 꼭 끝내도록 하겠습니다 (17음절 → 11음절 이하) => 내일 아침까지 끝낼게요
        예: 네, 그것은 제가 이미 말씀드렸습니다 (15음절 → 8음절 이하) => 네, 말씀드렸어요
        """

    public func shortenPrompt(_ text: String, line index: Int) -> String {
        let now = Self.body(text)
        return "원문: \(SpeakerLines.body(of: lines[index], labels: SpeakerLines.leadingLabel(lines[index]).map { [$0] } ?? []))\n"
            + "\(now) (\(TranslationBrief.syllables(now))음절 → \(brief.limits[index].upperBound)음절 이하) =>"
    }

    /// 짧게 고친 답이 믿을 만하면 바꿔 넣을 줄입니다. 숫자나 정해 둔 용어를 잃었거나, 말투가 바뀌었거나, 지나치게 줄었거나,
    /// 지시문을 베낀 답이면 nil이고 옛 줄을 그대로 씁니다.
    public func shortened(_ text: String, with answer: String, line index: Int, glossary: [GlossaryEntry] = []) -> String? {
        let now = Self.body(text), rows = Self.split(answer)
        guard rows.count == 1, !rows[0].contains(where: { "⟨⟩→|".contains($0) }), !rows[0].contains("=>"),
              !rows[0].contains("음절") || now.contains("음절") else { return nil }
        let new = Self.body(rows[0]).trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'"))
        let size = TranslationBrief.syllables(new)
        guard new.contains(where: { ("가"..."힣").contains($0) }), size < TranslationBrief.syllables(now), size * 2 >= brief.limits[index].lowerBound,
              Self.numbers(now).isSubset(of: Self.numbers(new)), SpeakerCard.isPolite(now, language: "ko") == SpeakerCard.isPolite(new, language: "ko"),
              glossary.allSatisfy({ $0.target.isEmpty || !now.contains($0.target) || new.contains($0.target) }) else { return nil }
        return (SpeakerLines.leadingLabel(text).map { "[\($0)] " } ?? "") + new
    }

    private static func numbers(_ text: String) -> Set<Substring> { Set(text.split { !$0.isNumber }) }
}
