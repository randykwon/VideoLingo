import Foundation

/// 받아쓴 한 줄을 낱말 시각으로 실제 말한 때에 맞춥니다. 오래 쉰 곳과 너무 긴 줄은 나눕니다.
/// 글은 바꾸거나 버리지 않습니다. 낱말 시각이 없거나 글과 맞지 않으면 받은 그대로 둡니다.
public enum SpokenLines {
    /// 이만큼 쉬면 다른 말입니다.
    static let pause = 0.8
    /// 이보다 긴 줄은 문장이 끝나는 곳이나 가장 오래 쉰 곳에서 나눕니다.
    static let longest = 8.0
    /// 나눈 줄이 이보다 짧아지지 않게 합니다.
    static let shortest = 1.0

    public static func lines(_ text: String, from start: Double, to end: Double, words tokens: [SpokenWord]) -> [TranscriptCue] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let whole = TranscriptCue(startTime: start, endTime: end, text: text)
        let found = SpokenWord.aligned(tokens.filter { $0.start.isFinite && $0.end.isFinite && $0.end > start - 1 && $0.start < end + 1 }, to: text)
        // 낱말이 많이 빠졌거나 글과 다르면 어디서 말했는지 알 수 없습니다. 깨진 글자를 메운 짧은 조각은 맞은 것으로 봅니다.
        let given = Set(tokens.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        let heard = found.map { ($0.text, SpokenWord.letters($0.text).count) }.filter { given.contains($0.0) || $0.1 <= 3 }.reduce(0) { $0 + $1.1 }
        let written = SpokenWord.letters(text).count
        guard !found.isEmpty, written > 0, Double(heard) >= Double(written) * 0.8,
              zip(found, found.dropFirst()).allSatisfy({ $0.start <= $1.start }) else { return [whole] }
        let words = tightened(found)
        var positions: [String.Index] = [], from = text.startIndex
        for word in words {
            guard let range = text.range(of: word.text, range: from..<text.endIndex) else { return [whole] }
            positions.append(range.lowerBound)
            from = range.upperBound
        }

        // 1. 오래 쉰 곳
        var parts: [Range<Int>] = [], first = 0
        for index in words.indices.dropFirst() where words[index].start - words[index - 1].end >= pause {
            parts.append(first..<index)
            first = index
        }
        parts.append(first..<words.count)
        // 2. 아직 긴 줄
        parts = parts.flatMap { shortened($0, words) }

        return parts.enumerated().compactMap { number, part in
            let lower = number == 0 ? text.startIndex : positions[part.lowerBound]
            let upper = number == parts.count - 1 ? text.endIndex : positions[part.upperBound]
            let piece = text[lower..<upper].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { return nil }
            let begin = words[part.lowerBound].start
            return TranscriptCue(startTime: begin, endTime: max(begin + 0.05, words[part.upperBound - 1].end), text: piece, words: Array(words[part]))
        }
    }

    /// 말이 없는 동안까지 늘어난 낱말을 줄입니다. 첫 낱말은 앞의 침묵을, 나머지는 뒤의 침묵을 삼킨 것입니다.
    private static func tightened(_ words: [SpokenWord]) -> [SpokenWord] {
        words.enumerated().map { index, word in
            let most = max(1.2, Double(SpokenWord.letters(word.text).count) * 0.35)
            guard word.end - word.start > most else { return word }
            return index == 0 && words.count > 1 ? SpokenWord(word.text, word.end - most, word.end) : SpokenWord(word.text, word.start, word.start + most)
        }
    }

    private static func shortened(_ part: Range<Int>, _ words: [SpokenWord]) -> [Range<Int>] {
        guard words[part.upperBound - 1].end - words[part.lowerBound].start > longest else { return [part] }
        let begin = words[part.lowerBound].start, finish = words[part.upperBound - 1].end, middle = (begin + finish) / 2
        var best: (index: Int, score: Double)?
        for index in part.dropFirst() where words[index - 1].end - begin >= shortest && finish - words[index].start >= shortest {
            let gap = max(0, words[index].start - words[index - 1].end), last = words[index - 1].text.last
            let sentence = last.map { "。．.!?！？…".contains($0) } ?? false, comma = last.map { "、,，;:".contains($0) } ?? false
            // 낱말 한가운데를 자르지 않도록, 말이 끊긴 흔적이 있는 곳만 고릅니다.
            guard sentence || comma || gap >= 0.2 else { continue }
            let score = (sentence ? 3 : comma ? 1 : 0) + min(gap, 1) * 2 - abs((words[index - 1].end + words[index].start) / 2 - middle) / (finish - begin)
            if score > best?.score ?? -.infinity { best = (index, score) }
        }
        guard let best else { return [part] }
        return shortened(part.lowerBound..<best.index, words) + shortened(best.index..<part.upperBound, words)
    }
}
