import CoreGraphics
import Foundation

/// 영상 화면에 보이는 글자를 자막 구간으로 묶습니다. 화면을 읽는 일은 앱이 하고, 여기서는 읽은 결과만 다룹니다.
public enum ScreenCaptions {
    /// 한 화면에서 읽은 글자입니다. 시각은 원본 기준 초, 위치는 왼쪽 위가 원점인 0~1 값입니다.
    public struct Frame: Sendable, Equatable {
        public let time: Double
        public var lines: [ScreenTextSample]

        public init(time: Double, lines: [ScreenTextSample]) {
            self.time = time
            self.lines = lines
        }
    }

    public struct Caption: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var text: String

        public init(start: Double, end: Double, text: String) {
            self.start = start
            self.end = end
            self.text = text
        }
    }

    /// 서로 떨어진 글자 덩어리를 나누는 표시입니다. 번역이 끝나면 줄바꿈으로 바꿉니다.
    public static let separator = " / "

    /// 화면을 읽는 간격(초). 긴 타임라인은 성기게 읽습니다.
    public static func step(total: Double) -> Double {
        total <= 600 ? 0.5 : total <= 2400 ? 1 : 2
    }

    /// 클립에서 읽을 원본 시각입니다. 정지 화면은 한 장이면 됩니다.
    public static func times(for clip: VideoClipSegment, step: Double) -> [Double] {
        if let freeze = clip.freezeFrame { return [freeze.sourceTime] }
        let length = clip.sourceEnd - clip.sourceStart
        guard length > step else { return [clip.sourceStart + max(0, length) / 2] }
        return stride(from: clip.sourceStart + step / 2, to: clip.sourceEnd, by: step).map { $0 }
    }

    /// 읽을 필요가 없는 줄을 뺍니다: 흐릿하거나 아주 작은 글자, 숫자·기호뿐인 줄(시계 등), 이미 번역할 언어인 줄.
    public static func readable(_ lines: [ScreenTextSample], targetLanguage: String?) -> [ScreenTextSample] {
        lines.filter { line in
            line.confidence >= 0.4 && line.bounds.height >= 0.018
                && line.text.unicodeScalars.filter(CharacterSet.letters.contains).count >= (line.text.unicodeScalars.contains(where: isEastAsian) ? 1 : 2)
                && !(targetLanguage.map { isWritten(line.text, in: $0) } ?? false)
        }
    }

    /// 같은 자리에 계속 떠 있는 글자(채널 로고·워터마크)를 뺍니다. 20초보다 짧게 읽었으면 판단하지 않습니다.
    public static func withoutLogos(_ frames: [Frame], step: Double) -> [Frame] {
        guard Double(frames.count) * step >= 20 else { return frames }
        var groups: [(line: ScreenTextSample, seen: Int)] = []
        for frame in frames {
            var counted = Set<Int>()
            for line in frame.lines {
                if let i = groups.firstIndex(where: { isSameSpot($0.line, line) }) {
                    if counted.insert(i).inserted { groups[i].seen += 1 }
                } else {
                    counted.insert(groups.count)
                    groups.append((line, 1))
                }
            }
        }
        let logos = groups.filter { Double($0.seen) >= Double(frames.count) * 0.7 }.map(\.line)
        guard !logos.isEmpty else { return frames }
        return frames.map { frame in
            Frame(time: frame.time, lines: frame.lines.filter { line in !logos.contains { isSameSpot($0, line) } })
        }
    }

    /// 이어지는 화면에서 같은 글자를 한 구간으로 묶습니다. 인식이 한두 글자 흔들리거나 한 장 놓쳐도 끊지 않습니다.
    public static func captions(from frames: [Frame], step: Double, within range: ClosedRange<Double>) -> [Caption] {
        struct Run { var first: Double; var last: Double; var texts: [(text: String, confidence: Float)] }
        var runs: [Run] = []
        for frame in frames.sorted(by: { $0.time < $1.time }) {
            let text = joined(frame.lines)
            guard !text.isEmpty else { continue }
            let confidence = frame.lines.map(\.confidence).reduce(0, +) / Float(frame.lines.count)
            // 바로 앞, 또는 한 장만 다르게 읽힌 경우 그 앞의 구간에 잇습니다.
            if let i = runs.indices.suffix(2).last(where: { frame.time - runs[$0].last <= step * 2.1 && isSimilar(best(runs[$0].texts), text) }) {
                runs[i].last = frame.time
                runs[i].texts.append((text, confidence))
                runs.removeSubrange((i + 1)...)
            } else {
                runs.append(Run(first: frame.time, last: frame.time, texts: [(text, confidence)]))
            }
        }
        // 촘촘히 읽을 때 한 장에만 나온 글자는 지나가는 화면이거나 잘못 읽은 것입니다.
        if step <= 0.5, frames.count > 2 { runs.removeAll { $0.texts.count == 1 } }
        var result = runs.map {
            Caption(start: max(range.lowerBound, $0.first - step / 2), end: min(range.upperBound, $0.last + step / 2), text: best($0.texts))
        }
        for i in result.indices {
            let limit = i + 1 < result.count ? result[i + 1].start : range.upperBound
            result[i].end = min(max(result[i].end, result[i].start + 1), max(limit, result[i].start + 0.1))
        }
        return result
    }

    /// 원본 시각의 구간을 타임라인 자막으로 옮깁니다. 배속·역재생·정지 화면도 맞춥니다.
    public static func cues(_ captions: [Caption], in placement: TimelineClipPlacement) -> [EditableSubtitleCue] {
        captions.compactMap { caption in
            guard let span = placement.clip.sceneInterval(start: caption.start, end: caption.end) else { return nil }
            let start = placement.timelineStart + span.lowerBound, end = min(placement.timelineEnd, placement.timelineStart + span.upperBound)
            guard end - start >= 0.1 else { return nil }
            return EditableSubtitleCue(startTime: start, endTime: end, text: caption.text)
        }.sorted { $0.startTime < $1.startTime }
    }

    /// 자막 문구에서 덩어리 표시를 줄바꿈으로 바꿉니다.
    public static func display(_ text: String) -> String {
        text.components(separatedBy: "/").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// 가까이 붙은 줄을 한 덩어리로 묶은 글자입니다.
    public struct Block: Sendable, Equatable {
        public let lines: [ScreenTextSample]
        public var bounds: CGRect { lines.dropFirst().reduce(lines.first?.bounds ?? .zero) { $0.union($1.bounds) } }
        public var text: String {
            lines.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.reduce("") { text, next in
                guard let a = text.unicodeScalars.last, let b = next.unicodeScalars.first else { return text + next }
                return text + (isEastAsian(a) && isEastAsian(b) ? "" : " ") + next
            }
        }
    }

    /// 여러 줄로 쓴 한 문장은 잇고, 떨어진 글자는 나눠 읽는 순서대로 돌려줍니다.
    public static func blocks(_ lines: [ScreenTextSample]) -> [Block] {
        var blocks: [[ScreenTextSample]] = []
        for line in lines.sorted(by: { ($0.bounds.minY, $0.bounds.minX) < ($1.bounds.minY, $1.bounds.minX) }) {
            if let i = blocks.lastIndex(where: { block in
                guard let last = block.last else { return false }
                let height = max(last.bounds.height, line.bounds.height)
                return min(last.bounds.height, line.bounds.height) > height * 0.6
                    && line.bounds.minY - last.bounds.maxY < height * 0.8 && line.bounds.midY > last.bounds.midY + height * 0.5
                    && line.bounds.minX < last.bounds.maxX && last.bounds.minX < line.bounds.maxX
            }) {
                blocks[i].append(line)
            } else {
                blocks.append([line])
            }
        }
        return blocks.map(Block.init)
    }

    /// 한 화면의 글자를 자막 한 개의 문구로 적습니다. 글자가 많은 화면은 큰 덩어리 네 개까지만 씁니다.
    static func joined(_ lines: [ScreenTextSample]) -> String {
        let blocks = blocks(lines)
        func size(_ block: Block) -> CGFloat { block.lines.map { $0.bounds.width * $0.bounds.height }.reduce(0, +) }
        let kept = Set(blocks.indices.sorted { size(blocks[$0]) > size(blocks[$1]) }.prefix(4))
        return joined(blocks.indices.filter(kept.contains).map { blocks[$0].text })
    }

    /// 여러 문구를 번역에 보낼 한 줄로 잇습니다.
    public static func joined(_ texts: [String]) -> String {
        texts.map { $0.replacingOccurrences(of: "/", with: "／").split(whereSeparator: \.isNewline).joined(separator: " ") }.joined(separator: separator)
    }

    /// 고른 글자가 `time` 앞뒤로 계속 보이는 구간입니다. 한 장 놓친 것은 이어진 것으로 봅니다.
    public static func visibleRange(
        of lines: [ScreenTextSample], around time: Double, frames: [Frame], step: Double, within range: ClosedRange<Double>
    ) -> ClosedRange<Double> {
        let seen = frames.sorted { $0.time < $1.time }.map { frame in
            (time: frame.time, hit: frame.lines.contains { line in lines.contains { isSimilar($0.text, line.text) } })
        }
        func reach(_ side: [(time: Double, hit: Bool)]) -> Double? {
            var last: Double?, missed = 0
            for frame in side {
                if frame.hit { last = frame.time; missed = 0 } else { missed += 1 }
                if missed > 1 { break }
            }
            return last
        }
        let first = reach(seen.filter { $0.time <= time }.reversed()).map { $0 - step / 2 } ?? time
        let last = reach(seen.filter { $0.time > time }).map { $0 + step / 2 } ?? time + step / 2
        let start = min(max(range.lowerBound, min(first, time)), range.upperBound)
        return start...max(start, min(range.upperBound, max(last, start + 1)))
    }

    /// 클립 안의 위치(타임라인 초)에 보이는 원본 시각입니다. 배속 곡선·역재생·정지 화면도 맞춥니다.
    public static func sourceTime(at offset: Double, in clip: VideoClipSegment) -> Double {
        if let freeze = clip.freezeFrame { return freeze.sourceTime }
        var low = clip.sourceStart, high = clip.sourceEnd
        for _ in 0..<40 {
            let middle = (low + high) / 2
            if (clip.sceneOffset(for: middle) < offset) != clip.isReversed { low = middle } else { high = middle }
        }
        return (low + high) / 2
    }

    static func isSimilar(_ a: String, _ b: String) -> Bool {
        let x = letters(a), y = letters(b)
        if x == y { return true }
        guard min(x.count, y.count) >= 3 else { return false }
        let changes = y.difference(from: x).count
        return Double(changes) <= Double(x.count + y.count) * 0.25
    }

    private static func isSameSpot(_ a: ScreenTextSample, _ b: ScreenTextSample) -> Bool {
        abs(a.bounds.midX - b.bounds.midX) < 0.03 && abs(a.bounds.midY - b.bounds.midY) < 0.03 && isSimilar(a.text, b.text)
    }

    private static func letters(_ text: String) -> [Character] {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// 가장 자주 읽힌 문구를 씁니다. 같으면 더 또렷하게 읽힌 쪽입니다.
    private static func best(_ texts: [(text: String, confidence: Float)]) -> String {
        Dictionary(grouping: texts, by: \.text).max { a, b in
            (a.value.count, a.value.map(\.confidence).max() ?? 0, b.key) < (b.value.count, b.value.map(\.confidence).max() ?? 0, a.key)
        }?.key ?? ""
    }

    private static func isHangul(_ s: Unicode.Scalar) -> Bool { (0xAC00...0xD7A3).contains(s.value) || (0x3131...0x318E).contains(s.value) }
    private static func isKana(_ s: Unicode.Scalar) -> Bool { (0x3041...0x30FF).contains(s.value) }
    private static func isHan(_ s: Unicode.Scalar) -> Bool { (0x3400...0x9FFF).contains(s.value) }
    private static func isEastAsian(_ s: Unicode.Scalar) -> Bool { isKana(s) || isHan(s) }

    /// 글자 모양으로 이미 그 언어인지 봅니다. 한자만으로는 일본어와 중국어를 가릴 수 없어, 확실할 때만 참입니다.
    static func isWritten(_ text: String, in language: String) -> Bool {
        let scalars = text.unicodeScalars.filter(CharacterSet.letters.contains)
        guard !scalars.isEmpty else { return false }
        switch language.lowercased() {
        case "ko": return scalars.filter(isHangul).count * 2 >= scalars.count
        case "ja": return scalars.contains(where: isKana)
        case "en": return scalars.allSatisfy(\.isASCII)
        default: return false
        }
    }
}
