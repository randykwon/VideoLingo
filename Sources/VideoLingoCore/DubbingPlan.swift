import Foundation

/// 더빙할 자막 한 줄입니다.
public struct DubbingLine: Equatable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval
    /// 소리 내어 읽을 글. 화자 표시와 소리 설명은 뺐습니다.
    public let text: String
    public let speaker: String?

    public init(start: TimeInterval, end: TimeInterval, text: String, speaker: String? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.speaker = speaker
    }
}

/// 번역한 자막 줄을 영상의 말하는 때에 맞춰 놓습니다.
public enum DubbingPlan {
    /// 말이 다음 줄까지 넘칠 때 빠르게 하는 한도. 이보다 빠르면 알아듣기 어렵습니다.
    public static let maximumSpeed = 1.4
    /// 이미 많이 밀렸을 때만 쓰는 한도
    public static let catchUpSpeed = 1.7

    public struct Placement: Equatable, Sendable {
        public let line: Int
        public let start: TimeInterval
        /// 빠르기를 반영한, 영상에서 차지하는 길이
        public let duration: TimeInterval
        public let speed: Double

        public var end: TimeInterval { start + duration }
    }

    public static func lines(transcript: [TranscriptSegment], translations: [UUID: TranslationSegment]) -> [DubbingLine] {
        let labels = SpeakerLines.labels(in: transcript)
        return transcript.sorted { $0.startTime < $1.startTime }.flatMap { segment -> [DubbingLine] in
            guard let translated = translations[segment.id]?.text else { return [] }
            let texts = translated.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !texts.isEmpty else { return [] }
            let cues = segment.cues ?? []
            let times: [(TimeInterval, TimeInterval)]
            if cues.count == texts.count {
                times = cues.map { ($0.startTime, $0.endTime) }
            } else {
                // 줄 수가 다르면 말한 구간 안에서 글 길이대로 나눕니다.
                let start = cues.map(\.startTime).min() ?? segment.startTime
                let end = max(start, cues.map(\.endTime).max() ?? segment.endTime)
                let total = Double(max(1, texts.reduce(0) { $0 + $1.count }))
                var cursor = start
                times = texts.map { text in
                    let from = cursor
                    cursor += (end - start) * Double(text.count) / total
                    return (from, cursor)
                }
            }
            return zip(texts, times).compactMap { text, time in
                let spoken = spokenText(text, labels: labels)
                guard !spoken.isEmpty, time.0.isFinite, time.1.isFinite else { return nil }
                let speaker = SpeakerLines.leadingLabel(text).flatMap { labels.contains($0) ? $0 : nil }
                return DubbingLine(start: max(0, time.0), end: max(0, time.1), text: spoken, speaker: speaker)
            }
        }.sorted { $0.start < $1.start }
    }

    /// `[웃음]`, `(한숨)`, `♪`처럼 읽으면 안 되는 표시를 뺍니다. 읽을 글자가 없으면 빈 글입니다.
    public static func spokenText(_ line: String, labels: Set<String>) -> String {
        let text = SpeakerLines.body(of: line, labels: labels)
            .replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|（[^）]*）|【[^】]*】|[♪♫♬]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return text.contains { $0.isLetter || $0.isNumber } ? text : ""
    }

    /// 만든 음성의 길이로 줄마다 시작 시각과 빠르기를 정합니다. 음성이 없는 줄(`nil`)은 건너뜁니다.
    /// 줄끼리 겹치지 않고, 밀리면 다음 쉬는 곳에서 제자리로 돌아옵니다.
    public static func place(_ lines: [DubbingLine], durations: [TimeInterval?], total: TimeInterval) -> [Placement] {
        let spoken = zip(lines.indices, durations).compactMap { index, duration in
            duration.flatMap { $0.isFinite && $0 > 0 ? (index: index, duration: $0) : nil }
        }
        var cursor: TimeInterval = 0
        var placed: [Placement] = []
        for (order, item) in spoken.enumerated() {
            let line = lines[item.index]
            let start = max(line.start, cursor)
            guard start < total else { break }
            let next = order + 1 < spoken.count ? min(total, lines[spoken[order + 1].index].start) : total
            let room = next - start
            let limit = start - line.start > 1.5 ? catchUpSpeed : maximumSpeed
            let speed = room > 0 ? min(limit, max(1, item.duration / room)) : limit
            let duration = min(item.duration / speed, total - start)
            placed.append(Placement(line: item.index, start: start, duration: duration, speed: speed))
            cursor = start + duration
        }
        return placed
    }
}
