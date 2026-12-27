import Foundation

/// 음성 인식이 알려 준 낱말 하나와 그 시각(초)입니다.
public struct SpokenWord: Codable, Hashable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double

    public init(_ text: String, _ start: Double, _ end: Double) {
        self.text = text
        self.start = (start * 1000).rounded() / 1000
        self.end = (max(start, end) * 1000).rounded() / 1000
    }

    private enum CodingKeys: String, CodingKey { case text = "t", start = "s", end = "e" }

    /// 시각을 배율대로 늘이고 옮깁니다.
    public func moved(by offset: Double, scale: Double = 1) -> SpokenWord { .init(text, start * scale + offset, end * scale + offset) }

    /// 글자를 견줄 때 쓰는 모양. 띄어쓰기와 문장부호는 받아쓴 뒤에 바뀔 수 있어 뺍니다.
    static func letters(_ text: String) -> [Character] {
        text.lowercased().filter { $0.isLetter || $0.isNumber }.map { $0 }
    }

    /// 앞에 붙은 `[화자 1]` 표시를 뺀 글.
    static func withoutSpeaker(_ text: String) -> String {
        text.replacingOccurrences(of: #"^\s*\[[^\]\n]{1,40}\]\s*(?=\S)"#, with: "", options: .regularExpression)
    }

    /// whisper.cpp 서버는 글자가 중간에 끊긴 토큰을 줍니다(한글 한 글자가 둘로 나뉘면 `�`).
    /// 온전한 토큰을 문장에서 차례로 찾고, 깨진 토큰은 그 사이의 글에 붙입니다.
    public static func aligned(_ tokens: [SpokenWord], to text: String) -> [SpokenWord] {
        var out: [SpokenWord] = [], from = text.startIndex
        var broken: (start: Double, end: Double)?
        func close(at index: String.Index) {
            let piece = text[from..<index].trimmingCharacters(in: .whitespacesAndNewlines)
            if let b = broken, !piece.isEmpty { out.append(.init(piece, b.start, b.end)) }
            broken = nil
        }
        for token in tokens {
            let word = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty, !word.hasPrefix("[_"), !word.hasPrefix("<|") else { continue }
            if !word.contains("\u{FFFD}"), let found = text.range(of: word, range: from..<text.endIndex) {
                close(at: found.lowerBound)
                out.append(.init(word, token.start, token.end))
                from = found.upperBound
            } else {
                broken = (broken?.start ?? token.start, token.end)
            }
        }
        close(at: text.endIndex)
        return out
    }
}

/// 자막 한 개에 딸린 낱말 시각입니다. 시각은 자막 시작을 0으로 봅니다.
/// 자막의 길이나 글이 그 뒤에 바뀌었으면 맞지 않으므로 쓰지 않습니다.
public struct CueSpeech: Codable, Hashable, Sendable {
    public var words: [SpokenWord]
    /// 낱말 시각을 적을 때의 자막 길이.
    public var span: Double

    public init(words: [SpokenWord], span: Double) {
        self.words = words
        self.span = span
    }

    /// 글의 앞에서부터 센 글자 수(띄어쓰기·문장부호 제외)를 말한 시각으로 바꿉니다.
    struct Clock {
        /// 글자마다 (시작, 끝).
        private let times: [(start: Double, end: Double)]

        init?(_ words: [SpokenWord], text: String) {
            var spoken: [Character] = [], at: [(start: Double, end: Double)] = []
            for word in words {
                let letters = SpokenWord.letters(word.text)
                let each = (word.end - word.start) / Double(max(1, letters.count))
                for (i, letter) in letters.enumerated() {
                    spoken.append(letter)
                    at.append((word.start + each * Double(i), word.start + each * Double(i + 1)))
                }
            }
            let shown = SpokenWord.letters(text)
            guard !spoken.isEmpty, !shown.isEmpty else { return nil }
            if spoken == shown { times = at; return }
            // 오타를 고친 정도면 같은 앞뒤를 그대로 쓰고, 바뀐 가운데만 고르게 나눕니다.
            let most = min(spoken.count, shown.count)
            let head = zip(spoken, shown).prefix { $0 == $1 }.count
            let tail = min(most - head, zip(spoken.reversed(), shown.reversed()).prefix { $0 == $1 }.count)
            guard Double(head + tail) >= Double(max(spoken.count, shown.count)) * 0.7 else { return nil }
            let middle = shown.count - head - tail
            let a = head > 0 ? at[head - 1].end : at[0].start, b = tail > 0 ? at[at.count - tail].start : at[at.count - 1].end
            let each = max(0, b - a) / Double(max(1, middle))
            times = at.prefix(head) + (0..<middle).map { (a + each * Double($0), a + each * Double($0 + 1)) } + at.suffix(tail)
        }

        /// `count`번째 글자가 시작하는 때.
        func start(_ count: Int) -> Double { times[min(times.count - 1, max(0, count))].start }
        /// `count`번째 글자까지 끝나는 때.
        func end(_ count: Int) -> Double { times[min(times.count - 1, max(0, count - 1))].end }
    }
}

extension EditableSubtitleCue {
    /// 지금도 맞는 낱말 시각(타임라인 초). 길이나 글이 바뀐 자막이면 nil입니다.
    public var spokenWords: [SpokenWord]? {
        guard let speech, !speech.words.isEmpty, abs(speech.span - (endTime - startTime)) < 0.02,
              CueSpeech.Clock(speech.words, text: SpokenWord.withoutSpeaker(text)) != nil else { return nil }
        return speech.words.map { $0.moved(by: startTime) }
    }

    /// 타임라인 시각으로 적힌 낱말을 이 자막에 붙입니다.
    public func speaking(_ words: [SpokenWord]?) -> EditableSubtitleCue {
        var cue = self
        cue.speech = words.flatMap { $0.isEmpty ? nil : .init(words: $0.map { $0.moved(by: -startTime) }, span: endTime - startTime) }
        return cue
    }
}
