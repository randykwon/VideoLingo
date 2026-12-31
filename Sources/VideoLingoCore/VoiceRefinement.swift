import Foundation

/// 받아쓴 글과 목소리 분석(누가 언제 말했는지)을 견줘 다시 들을 곳을 고르고, 다시 들은 글이 나을 때만 바꿉니다.
public enum VoiceRefinement {
    public static let note = "목소리 분석으로 다듬음"
    /// 이보다 자신 없게 받아쓴 구간은 말의 경계에 맞춰 통째로 다시 듣습니다.
    static let unsureConfidence = 0.7

    /// 다시 들을 곳입니다(영상 기준 초).
    public struct Listen: Equatable, Sendable {
        public enum Reason: Equatable, Sendable {
            /// 목소리는 들리는데 받아쓴 글이 없습니다.
            case missed
            /// 한 줄에 두 사람의 말이 섞였는데 낱말 시각이 없어 나누지 못했습니다.
            case mixed(cue: Int)
            /// 아무도 말하지 않은 곳에 글이 있습니다.
            case unheard(cue: Int)
            /// 구간 전체의 신뢰도가 낮습니다.
            case unsure
        }
        public let reason: Reason
        public let start: TimeInterval
        public let end: TimeInterval
    }

    /// 다시 들은 결과입니다. 글이 없으면 다시 들어도 말이 없었다는 뜻입니다.
    public struct Heard: Sendable {
        public let cues: [TranscriptCue]
        public let confidence: Double?

        public init(cues: [TranscriptCue], confidence: Double?) {
            self.cues = cues
            self.confidence = confidence
        }
    }

    // MARK: 고르기

    public static func plan(_ segment: TranscriptSegment, timeline: SpeakerTimeline, from chunkStart: TimeInterval, to chunkEnd: TimeInterval) -> [Listen] {
        let cues = segment.cues ?? []
        // 글은 있는데 줄 시각이 없으면 어디를 고쳐야 할지 알 수 없습니다.
        guard !timeline.turns.isEmpty, chunkEnd > chunkStart,
              !cues.isEmpty || segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let turns = timeline.turns.compactMap { turn -> SpeakerTurn? in
            let start = max(chunkStart, turn.start), end = min(chunkEnd, turn.end)
            return end > start ? SpeakerTurn(speaker: turn.speaker, start: start, end: end) : nil
        }
        if let confidence = segment.confidence, confidence < unsureConfidence, !cues.isEmpty, !turns.isEmpty,
           !hasEditedSpeakers(cues, timeline: timeline) {
            return windows(turns).map { Listen(reason: .unsure, start: $0.lowerBound, end: $0.upperBound) }
        }

        var found: [Listen] = []
        for (index, cue) in cues.enumerated() {
            let near = timeline.turns.contains { $0.start < cue.endTime + 0.5 && $0.end > cue.startTime - 0.5 }
            if !near {
                found.append(Listen(reason: .unheard(cue: index), start: cue.startTime, end: cue.endTime))
            } else if (cue.words?.count ?? 0) < 2 {
                found += speakerRuns(in: cue, turns).map { Listen(reason: .mixed(cue: index), start: $0.start, end: $0.end) }
            }
        }
        for gap in uncovered(merged(turns, gap: 0.3), by: cues) where gap.upperBound - gap.lowerBound >= 1 {
            found.append(Listen(reason: .missed, start: gap.lowerBound, end: gap.upperBound))
        }
        return found
    }

    /// 사용자가 줄의 화자를 직접 고쳤으면 통째로 바꾸지 않습니다.
    private static func hasEditedSpeakers(_ cues: [TranscriptCue], timeline: SpeakerTimeline) -> Bool {
        zip(cues, timeline.labeled(cues, splits: false)).contains { cue, again in
            guard let label = SpeakerLines.leadingLabel(cue.text) else { return false }
            return SpeakerLines.leadingLabel(again.text) != label
        }
    }

    /// 말을 끊지 않게, 쉬는 곳이나 화자가 바뀌는 곳에서만 나눕니다. 음성 인식이 한 번에 듣는 30초를 넘기지 않습니다.
    private static func windows(_ turns: [SpeakerTurn]) -> [Range<TimeInterval>] {
        var out: [Range<TimeInterval>] = []
        for turn in merged(turns, gap: 0) {
            if let last = out.last, turn.lowerBound - last.upperBound < 1, turn.upperBound - last.lowerBound <= 28 {
                out[out.count - 1] = last.lowerBound..<turn.upperBound
            } else { out.append(turn) }
        }
        return out
    }

    private static func merged(_ turns: [SpeakerTurn], gap: TimeInterval) -> [Range<TimeInterval>] {
        turns.sorted { $0.start < $1.start }.reduce(into: []) { out, turn in
            if let last = out.last, turn.start <= last.upperBound + gap {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, turn.end)
            } else { out.append(turn.start..<turn.end) }
        }
    }

    private static func uncovered(_ speech: [Range<TimeInterval>], by cues: [TranscriptCue]) -> [Range<TimeInterval>] {
        speech.flatMap { part -> [Range<TimeInterval>] in
            var left = [part]
            for cue in cues {
                // 줄의 앞뒤 시각은 조금씩 어긋나므로 바로 옆은 이미 받아쓴 것으로 봅니다.
                let from = cue.startTime - 0.3, to = cue.endTime + 0.3
                left = left.flatMap { piece -> [Range<TimeInterval>] in
                    guard from < piece.upperBound, to > piece.lowerBound else { return [piece] }
                    var out: [Range<TimeInterval>] = []
                    if from > piece.lowerBound { out.append(piece.lowerBound..<from) }
                    if to < piece.upperBound { out.append(to..<piece.upperBound) }
                    return out
                }
            }
            return left
        }
    }

    /// 한 줄 안에서 차례로 말한 사람들입니다. 동시에 말했거나 한 사람뿐이면 비어 있습니다.
    private static func speakerRuns(in cue: TranscriptCue, _ turns: [SpeakerTurn]) -> [SpeakerTurn] {
        var runs: [SpeakerTurn] = []
        for turn in turns {
            let start = max(cue.startTime, turn.start), end = min(cue.endTime, turn.end)
            guard end - start > 0 else { continue }
            if let last = runs.last, last.speaker == turn.speaker {
                runs[runs.count - 1].end = max(last.end, end)
            } else {
                if let last = runs.last, start < last.end - 0.3 { return [] }
                runs.append(SpeakerTurn(speaker: turn.speaker, start: start, end: end))
            }
        }
        runs.removeAll { $0.end - $0.start < 0.8 }
        return Set(runs.map(\.speaker)).count > 1 ? runs : []
    }

    // MARK: 바꾸기

    /// 다시 들은 글이 나은 곳만 바꿉니다. 바꾼 곳이 없으면 nil입니다. `heard`는 `plan`과 같은 순서이고, 듣지 못한 곳은 nil입니다.
    public static func apply(_ heard: [Heard?], for plan: [Listen], to segment: TranscriptSegment, timeline: SpeakerTimeline) -> (segment: TranscriptSegment, changes: Int)? {
        let results = Array(zip(plan, heard)), old = segment.cues ?? []
        if plan.contains(where: { $0.reason == .unsure }) { return replacing(results, segment: segment, timeline: timeline) }

        var replaced: [Int: [TranscriptCue]] = [:], added: [TranscriptCue] = [], changes = 0
        for (listen, answer) in results {
            guard let answer else { continue }
            switch listen.reason {
            case .unheard(let cue) where answer.cues.isEmpty:
                replaced[cue] = []
                changes += 1
            case .missed where answer.confidence ?? 1 >= 0.5:
                for new in answer.cues where isNew(new, among: old + added) {
                    added += timeline.labeled([new], splits: true)
                    changes += 1
                }
            default: break
            }
        }
        for (index, cue) in old.enumerated() {
            let parts = results.filter { $0.0.reason == .mixed(cue: index) }
            guard parts.count > 1 else { continue }
            let pieces = parts.map { listen, answer in
                TranscriptCue(startTime: listen.start, endTime: listen.end, text: (answer?.cues ?? []).map(\.text).joined(separator: " "),
                              words: answer?.cues.flatMap { $0.words ?? [] })
            }
            // 나눠 들은 글을 합치면 원래 글과 거의 같아야 같은 말을 제대로 나눈 것입니다.
            let body = SpeakerLines.body(of: cue.text, labels: SpeakerLines.labels(in: [segment]))
            guard pieces.allSatisfy({ !SpokenWord.letters($0.text).isEmpty }),
                  similarity(pieces.map(\.text).joined(separator: " "), body) >= 0.6 else { continue }
            replaced[index] = timeline.labeled(pieces, splits: false)
            changes += 1
        }
        guard changes > 0 else { return nil }
        let cues = (old.enumerated().flatMap { replaced[$0.offset] ?? [$0.element] } + added)
            .sorted { ($0.startTime, $0.endTime) < ($1.startTime, $1.endTime) }
        return (rebuilt(segment, cues: cues, confidence: segment.confidence, status: segment.qualityStatus), changes)
    }

    private static func replacing(_ results: [(Listen, Heard?)], segment: TranscriptSegment, timeline: SpeakerTimeline) -> (segment: TranscriptSegment, changes: Int)? {
        let old = segment.cues ?? []
        var cues: [TranscriptCue] = [], total = 0.0, length = 0.0
        for (listen, answer) in results {
            // 한 곳이라도 듣지 못했으면 그 말이 사라질 수 있어 바꾸지 않습니다.
            guard let answer else { return nil }
            guard !answer.cues.isEmpty else { continue }
            guard let confidence = answer.confidence else { return nil }
            cues += answer.cues
            total += confidence * (listen.end - listen.start)
            length += listen.end - listen.start
        }
        guard length > 0, let before = segment.confidence, total / length >= before + 0.03 else { return nil }
        let labels = SpeakerLines.labels(in: [segment])
        let oldLetters = SpokenWord.letters(old.map { SpeakerLines.body(of: $0.text, labels: labels) }.joined())
        let newLetters = SpokenWord.letters(cues.map(\.text).joined())
        guard newLetters != oldLetters, Double(newLetters.count) >= Double(oldLetters.count) * 0.7 else { return nil }
        let confidence = total / length
        return (rebuilt(segment, cues: timeline.labeled(cues, splits: true), confidence: confidence,
                        status: confidence < 0.45 ? .warning : .reviewed), 1)
    }

    private static func rebuilt(_ segment: TranscriptSegment, cues: [TranscriptCue], confidence: Double?, status: SegmentQualityStatus?) -> TranscriptSegment {
        var notes = (segment.qualityNotes ?? []).filter { !$0.contains("검토 권장") || status == .warning }
        for note in [SpeakerTimeline.note, note] where !notes.contains(note) { notes.append(note) }
        if cues.isEmpty {
            // 헛글만 있던 구간입니다. 다음에 또 받아쓰지 않게 무음으로 확인했다고 적습니다.
            for note in [TranscriptCoverage.verifiedSilenceNote, TranscriptCoverage.promptFreeVerificationNote] where !notes.contains(note) { notes.append(note) }
        }
        return TranscriptSegment(
            id: segment.id, jobID: segment.jobID, chunkIndex: segment.chunkIndex,
            startTime: min(segment.startTime, cues.first?.startTime ?? segment.startTime),
            endTime: max(segment.endTime, cues.map(\.endTime).max() ?? segment.endTime),
            text: cues.map(\.text).joined(separator: "\n"), language: segment.language, confidence: confidence, cues: cues,
            qualityStatus: status, retryCount: (segment.retryCount ?? 0) + 1, qualityNotes: notes)
    }

    /// 다시 들을 때 옆 말이 조금 섞여 들어오므로, 이미 있는 글과 겹치는 것은 뺍니다.
    private static func isNew(_ cue: TranscriptCue, among others: [TranscriptCue]) -> Bool {
        let letters = SpokenWord.letters(cue.text)
        guard !letters.isEmpty, !TranscriptTextSanitizer.isLikelyHallucination(cue.text, noSpeechProb: 0.5, avgLogprob: -0.8) else { return false }
        return !others.contains { other in
            let shared = min(cue.endTime, other.endTime) - max(cue.startTime, other.startTime)
            if shared > (cue.endTime - cue.startTime) * 0.5 { return true }
            guard shared > -2 else { return false }
            let known = SpokenWord.letters(SpokenWord.withoutSpeaker(other.text))
            return String(known).contains(String(letters)) || similarity(letters, known) >= 0.8
        }
    }

    static func similarity(_ a: String, _ b: String) -> Double { similarity(SpokenWord.letters(a), SpokenWord.letters(b)) }

    private static func similarity(_ a: [Character], _ b: [Character]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return a.isEmpty && b.isEmpty ? 1 : 0 }
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var corner = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let next = min(row[j + 1] + 1, row[j] + 1, corner + (x == y ? 0 : 1))
                corner = row[j + 1]
                row[j + 1] = next
            }
        }
        return 1 - Double(row[b.count]) / Double(max(a.count, b.count))
    }
}
