import Foundation

/// 한 사람이 이어서 말한 구간(영상 기준 초)입니다.
public struct SpeakerTurn: Codable, Hashable, Sendable {
    /// 0부터 세는 화자 번호
    public var speaker: Int
    public var start: TimeInterval
    public var end: TimeInterval

    public init(speaker: Int, start: TimeInterval, end: TimeInterval) {
        self.speaker = speaker
        self.start = start
        self.end = end
    }
}

/// 영상 전체를 한 번에 분석해 얻은 "누가 언제 말했는지"입니다.
/// 자막에는 줄 맨 앞의 `[화자 1]` 표시로 저장하므로 예전 결과와 형식이 같습니다.
public struct SpeakerTimeline: Codable, Equatable, Sendable {
    /// 이 표시가 있는 구간은 영상 전체 기준의 화자가 이미 붙어 있습니다. 사용자가 고친 화자를 덮어쓰지 않게 합니다.
    public static let note = "화자 분리(영상 전체)"
    public static let filename = "speakers.json"

    public let version: Int
    /// 시작 시각 순서이며, 번호는 먼저 말한 사람부터 0입니다.
    public let turns: [SpeakerTurn]
    /// 사용자가 바꾼 이름. 구간을 다시 받아써도 같은 이름을 붙입니다.
    public private(set) var names: [String: String]
    /// 분석할 때 잰 목소리. 열쇠는 이름을 바꾸기 전의 `화자 1`입니다. 예전 결과에는 없습니다.
    public internal(set) var tones: [String: VoiceTone]?

    public init(turns raw: [SpeakerTurn], names: [String: String] = [:]) {
        version = 1
        self.names = names
        let valid = raw.filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
        var totals: [Int: TimeInterval] = [:]
        for turn in valid { totals[turn.speaker, default: 0] += turn.end - turn.start }
        // 다 합쳐 1초도 안 되는 화자는 기침이나 소음일 때가 많아 뺍니다. 모두 짧으면 그대로 둡니다.
        let heard = totals.filter { $0.value >= 1 }
        let kept = valid.filter { heard.isEmpty || heard[$0.speaker] != nil }
            .sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        var numbers: [Int: Int] = [:]
        turns = kept.map { turn in
            let number = numbers[turn.speaker] ?? numbers.count
            numbers[turn.speaker] = number
            return SpeakerTurn(speaker: number, start: turn.start, end: turn.end)
        }
    }

    public var speakerCount: Int { Set(turns.map(\.speaker)).count }

    public func label(_ speaker: Int) -> String {
        let label = "화자 \(speaker + 1)"
        return names[label] ?? label
    }

    /// 지금 이름이 `label`인 화자의 목소리
    public func tone(of label: String) -> VoiceTone? {
        tones?.first { (names[$0.key] ?? $0.key) == label }?.value
    }

    /// 화자마다 말한 곳을 골라 목소리 높이를 잽니다. 소리를 통째로 들고 있을 때 한 번만 합니다.
    public mutating func measureTones(_ samples: [Float], sampleRate: Double) {
        var measured: [String: VoiceTone] = [:]
        for (speaker, turns) in Dictionary(grouping: turns, by: \.speaker) {
            // 짧은 맞장구보다 길게 말한 곳이 정확합니다. 한 곳에서 4초면 충분합니다.
            let heard = turns.sorted { $0.end - $0.start > $1.end - $1.start }.prefix(12).compactMap { turn -> [Float]? in
                let from = max(0, Int(turn.start * sampleRate)), to = min(samples.count, Int(min(turn.end, turn.start + 4) * sampleRate))
                return from < to ? Array(samples[from..<to]) : nil
            }
            let pitches = heard.compactMap { VoiceMatch.pitch($0, sampleRate: sampleRate) }
            // 한두 번만 들린 높이는 믿지 않습니다.
            if pitches.count >= 3 { measured["화자 \(speaker + 1)"] = VoiceMatch.tone(pitches, tracts: heard.compactMap { VoiceMatch.tract($0, sampleRate: sampleRate) }) }
        }
        tones = measured
    }

    /// 다른 데서 들은 목소리를 적어 둡니다. 이미 잰 화자는 그대로 둡니다.
    public mutating func hear(_ heard: [String: VoiceTone]) {
        for number in 0..<speakerCount {
            let key = "화자 \(number + 1)"
            if tones?[key] == nil, let tone = heard[label(number)] { tones = (tones ?? [:]).merging([key: tone]) { $1 } }
        }
    }

    public mutating func rename(_ old: String, to new: String) {
        for number in 0..<max(1, speakerCount) where label(number) == old {
            names["화자 \(number + 1)"] = new
        }
    }

    // MARK: 저장

    public static func load(from folder: URL) -> SpeakerTimeline? {
        guard let data = try? Data(contentsOf: folder.appending(path: filename)),
              let value = try? WireCodec.decode(SpeakerTimeline.self, from: data), value.version == 1 else { return nil }
        return value
    }

    public func save(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try WireCodec.encode(self).write(to: folder.appending(path: Self.filename), options: .atomic)
    }

    // MARK: 자막 줄과 맞추기

    /// 자막 줄마다 화자를 붙입니다. `splits`이면 한 줄에서 두 사람이 말했을 때 낱말 시각을 따라 줄을 나눕니다.
    /// 이미 번역된 줄은 번역과 줄 수가 어긋나지 않게 나누지 않습니다.
    public func labeled(_ cues: [TranscriptCue], removing labels: Set<String> = [], splits: Bool) -> [TranscriptCue] {
        guard !turns.isEmpty else { return cues }
        let longest = turns.map { $0.end - $0.start }.max() ?? 0
        return cues.flatMap { cue -> [TranscriptCue] in
            let body = SpeakerLines.body(of: cue.text, labels: labels)
            guard !body.isEmpty else { return [cue] }
            let pieces = splits ? split(cue, body: body, longest: longest) : nil
            return (pieces ?? [(speaker(from: cue.startTime, to: cue.endTime, longest: longest), cue.startTime, cue.endTime, body, cue.words)])
                .map { TranscriptCue(startTime: $0.1, endTime: $0.2, text: "[\(label($0.0))] \($0.3)", words: $0.4) }
        }
    }

    public func labeled(_ segment: TranscriptSegment, removing labels: Set<String> = [], splits: Bool) -> TranscriptSegment {
        guard !turns.isEmpty else { return segment }
        let cues = labeled(segment.cues ?? [], removing: labels, splits: splits)
        let notes = segment.qualityNotes ?? []
        return segment.replacing(cues: cues, notes: notes.contains(Self.note) ? notes : notes + [Self.note])
    }

    private typealias Piece = (speaker: Int, start: TimeInterval, end: TimeInterval, text: String, words: [SpokenWord]?)

    private func split(_ cue: TranscriptCue, body: String, longest: TimeInterval) -> [Piece]? {
        guard let words = cue.words, words.count > 1 else { return nil }
        // 낱말이 글의 어디인지 차례로 찾습니다. 하나라도 어긋나면 글이 바뀐 것이라 나누지 않습니다.
        var positions: [String.Index] = [], from = body.startIndex
        for word in words {
            guard let found = body.range(of: word.text, range: from..<body.endIndex) else { return nil }
            positions.append(found.lowerBound)
            from = found.upperBound
        }
        var runs: [(speaker: Int, range: Range<Int>)] = []
        var previous: Int?
        for (index, word) in words.enumerated() {
            let speaker = overlapping(from: word.start, to: word.end, longest: longest)
                ?? previous ?? nearest(to: (word.start + word.end) / 2)
            previous = speaker
            if runs.last?.speaker == speaker { runs[runs.count - 1].range = runs[runs.count - 1].range.lowerBound..<(index + 1) }
            else { runs.append((speaker, index..<(index + 1))) }
        }
        // 낱말 시각은 조금씩 어긋나므로, 아주 짧게 바뀐 화자는 옆 사람의 말로 봅니다.
        while runs.count > 1, let short = runs.firstIndex(where: { words[$0.range.upperBound - 1].end - words[$0.range.lowerBound].start < 0.35 }) {
            let into = short > 0 ? short - 1 : 1
            runs[into].range = min(runs[into].range.lowerBound, runs[short].range.lowerBound)..<max(runs[into].range.upperBound, runs[short].range.upperBound)
            runs.remove(at: short)
            runs = runs.reduce(into: []) { merged, run in
                if merged.last?.speaker == run.speaker { merged[merged.count - 1].range = merged[merged.count - 1].range.lowerBound..<run.range.upperBound }
                else { merged.append(run) }
            }
        }
        guard runs.count > 1 else { return [(runs[0].speaker, cue.startTime, cue.endTime, body, words)] }
        return runs.enumerated().map { index, run in
            let lower = index == 0 ? body.startIndex : positions[run.range.lowerBound]
            let upper = index == runs.count - 1 ? body.endIndex : positions[run.range.upperBound]
            let start = index == 0 ? cue.startTime : words[run.range.lowerBound].start
            let end = index == runs.count - 1 ? cue.endTime : words[run.range.upperBound - 1].end
            return (run.speaker, start, max(start + 0.01, end),
                    body[lower..<upper].trimmingCharacters(in: .whitespacesAndNewlines), Array(words[run.range]))
        }
    }

    private func speaker(from start: TimeInterval, to end: TimeInterval, longest: TimeInterval) -> Int {
        overlapping(from: start, to: end, longest: longest) ?? nearest(to: (start + end) / 2)
    }

    /// 겹치는 시간이 가장 긴 화자
    private func overlapping(from start: TimeInterval, to end: TimeInterval, longest: TimeInterval) -> Int? {
        var shared: [Int: TimeInterval] = [:]
        var index = firstTurn(startingAtOrAfter: start - longest)
        while index < turns.count, turns[index].start < end {
            let overlap = min(end, turns[index].end) - max(start, turns[index].start)
            if overlap > 0 { shared[turns[index].speaker, default: 0] += overlap }
            index += 1
        }
        return shared.max { ($0.value, -$0.key) < ($1.value, -$1.key) }?.key
    }

    private func nearest(to time: TimeInterval) -> Int {
        turns.min { distance($0, time) < distance($1, time) }?.speaker ?? 0
    }

    private func distance(_ turn: SpeakerTurn, _ time: TimeInterval) -> TimeInterval {
        max(0, turn.start - time, time - turn.end)
    }

    private func firstTurn(startingAtOrAfter time: TimeInterval) -> Int {
        var low = 0, high = turns.count
        while low < high {
            let middle = (low + high) / 2
            if turns[middle].start < time { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

/// 줄 맨 앞의 `[화자]` 표시를 읽고 고칩니다.
public enum SpeakerLines {
    /// 이 결과에서 실제로 화자를 뜻하는 표시들. `[웃음]` 같은 소리 설명은 화자로 보지 않습니다.
    public static func labels(in transcripts: [TranscriptSegment]) -> Set<String> {
        var labels = Set<String>(), unsure = Set<String>(), lines = 0, tagged = 0
        for segment in transcripts {
            let separated = segment.qualityNotes?.contains(SpeakerTimeline.note) == true
            for cue in segment.cues ?? [] {
                lines += 1
                guard let label = leadingLabel(cue.text) else { continue }
                tagged += 1
                if separated || isGeneric(label) { labels.insert(label) } else { unsure.insert(label) }
            }
        }
        // 예전 결과는 이름을 붙인 뒤 번호가 남지 않습니다. 거의 모든 줄에 표시가 있으면 화자 이름입니다.
        if lines >= 2, Double(tagged) >= Double(lines) * 0.9 { labels.formUnion(unsure) }
        return labels
    }

    /// 화자 1, 2, 10 순서이고 이름을 붙인 화자는 그 뒤입니다.
    public static func sorted(_ labels: Set<String>) -> [String] {
        labels.sorted {
            let left = isGeneric($0), right = isGeneric($1)
            return left == right ? $0.localizedStandardCompare($1) == .orderedAscending : left
        }
    }

    public static func leadingLabel(_ line: String) -> String? {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let label = line[line.index(after: line.startIndex)..<close].trimmingCharacters(in: .whitespaces)
        return label.isEmpty || label.count > 40 ? nil : label
    }

    public static func isGeneric(_ label: String) -> Bool {
        guard label.hasPrefix("화자 ") else { return false }
        let number = label.dropFirst(3).trimmingCharacters(in: .whitespaces)
        return number == "미확인" || (!number.isEmpty && number.allSatisfy(\.isNumber))
    }

    /// `화자 3`이나 `Speaker 3`처럼 번호만 있는 표시
    private static func isInvented(_ label: String) -> Bool {
        if isGeneric(label) { return true }
        let words = label.split(separator: " ")
        return words.count == 2 && words[0].lowercased() == "speaker" && words[1].allSatisfy(\.isNumber)
    }

    /// 화자 표시를 뺀 글
    public static func body(of line: String, labels: Set<String>) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let label = leadingLabel(trimmed), isGeneric(label) || labels.contains(label),
              let close = trimmed.firstIndex(of: "]") else { return trimmed }
        return trimmed[trimmed.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func removing(_ labels: Set<String>, from text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { body(of: String($0), labels: labels) }.joined(separator: "\n")
    }

    /// 번역문의 화자 표시를 원문과 똑같이 맞춥니다. 표시는 줄 맨 앞에만 남고, 모델이 번역하거나 글 속에 흘린 표시는 지웁니다.
    /// `renumbered`이면 번호의 뜻이 바뀐 것이라, 줄 수가 달라 짝을 모르는 번역에는 옛 표시를 남기지 않습니다.
    public static func matching(_ translation: String, to source: TranscriptSegment, removing old: Set<String> = [], renumbered: Bool = false) -> String {
        let current = labels(in: [source])
        guard !current.isEmpty else {
            // 원문에 화자가 없으면(화자 나누기 실패 등) 모델이 지어낸 번호 표시만 뺍니다.
            return translation.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                guard let label = leadingLabel(String(line)), isInvented(label), let close = line.firstIndex(of: "]") else { return String(line) }
                return line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            }.joined(separator: "\n")
        }
        let known = current.union(old)
        let sourceLines = (source.cues ?? []).map(\.text)
        let lines = translation.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let everyLineLabeled = sourceLines.allSatisfy { leadingLabel($0).map(current.contains) == true }
        let aligned = lines.count == sourceLines.count
        return lines.enumerated().map { index, line in
            var label = leadingLabel(line), text = line
            // 원문의 모든 줄에 화자가 있으면 번역 줄 맨 앞의 표시는 모두 화자 표시입니다. 단, 원문 글도 표시로 시작하면 남깁니다.
            if let found = label {
                let sourceBody = aligned ? body(of: sourceLines[index], labels: current) : ""
                if known.contains(found) || isGeneric(found) || (everyLineLabeled && aligned && leadingLabel(sourceBody) == nil) {
                    text = String(line[line.index(after: line.firstIndex(of: "]")!)...])
                } else { label = nil }
            }
            for stray in known { text = text.replacingOccurrences(of: "[\(stray)]", with: "") }
            text = text.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
            let wanted = aligned ? leadingLabel(sourceLines[index]).flatMap { current.contains($0) ? $0 : nil } : renumbered ? nil : label.flatMap { current.contains($0) ? $0 : nil }
            guard let wanted else { return text }
            return text.isEmpty ? "[\(wanted)]" : "[\(wanted)] \(text)"
        }.joined(separator: "\n")
    }

    /// 화자 이름을 바꿉니다. 고친 구간은 화자를 확인한 것으로 표시해, 몇 줄뿐이어도 바꾼 이름이 화자로 남습니다.
    public static func rename(_ old: String, to new: String, in segment: TranscriptSegment) -> TranscriptSegment {
        let renamed = SpeakerLabelRewriter.rewrite(segment, using: [old: new])
        guard renamed != segment else { return segment }
        let notes = renamed.qualityNotes ?? []
        return renamed.replacing(cues: renamed.cues ?? [], notes: notes.contains(SpeakerTimeline.note) ? notes : notes + [SpeakerTimeline.note])
    }

    /// 이 시간의 자막 줄이 말한 사람을 바꿉니다. 번역은 줄 수가 같을 때만 함께 바꿉니다.
    public static func assign(
        _ label: String, from start: TimeInterval, to end: TimeInterval,
        in segment: TranscriptSegment, translations: [TranslationSegment]
    ) -> (TranscriptSegment, [TranslationSegment]) {
        let label = SpeakerLabelRewriter.sanitizedSpeakerName(label)
        let cues = segment.cues ?? []
        let known = labels(in: [segment])
        let chosen = Set(cues.indices.filter {
            let overlap = min(end, cues[$0].endTime) - max(start, cues[$0].startTime)
            return overlap > 0 && overlap >= min(end - start, cues[$0].endTime - cues[$0].startTime) * 0.5
        })
        guard !label.isEmpty, !chosen.isEmpty else { return (segment, translations) }
        let changed = segment.replacing(cues: cues.enumerated().map { index, cue in
            guard chosen.contains(index) else { return cue }
            return TranscriptCue(startTime: cue.startTime, endTime: cue.endTime,
                                 text: "[\(label)] \(body(of: cue.text, labels: known))", words: cue.words)
        }, notes: (segment.qualityNotes ?? []).filter { $0 != SpeakerTimeline.note } + [SpeakerTimeline.note])
        return (changed, translations.map { translation in
            guard translation.transcriptID == segment.id, !translation.text.isEmpty else { return translation }
            return translation.replacing(text: matching(translation.text, to: changed, removing: known))
        })
    }
}

public extension TranscriptSegment {
    /// 줄을 바꾸고 전체 글도 거기에 맞춥니다.
    func replacing(cues: [TranscriptCue], notes: [String]) -> TranscriptSegment {
        TranscriptSegment(
            id: id, jobID: jobID, chunkIndex: chunkIndex, startTime: startTime, endTime: endTime,
            text: cues.isEmpty ? text : cues.map(\.text).joined(separator: "\n"),
            language: language, confidence: confidence, cues: cues,
            qualityStatus: qualityStatus, retryCount: retryCount, qualityNotes: notes)
    }
}

public extension TranslationSegment {
    func replacing(text: String) -> TranslationSegment {
        TranslationSegment(id: id, transcriptID: transcriptID, jobID: jobID, targetLanguage: targetLanguage,
                           modelID: modelID, text: text, qualityStatus: qualityStatus, qualityNotes: qualityNotes)
    }
}
