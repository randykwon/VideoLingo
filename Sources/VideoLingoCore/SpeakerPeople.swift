import Foundation

/// 받아쓰기의 화자가 화면의 누구인지 얼굴, 입 움직임, 목소리를 함께 보고 추정합니다.
public enum SpeakerPeople {
    /// 화자가 말하는 동안 화면에 나온 얼굴 하나입니다.
    public struct Sighting: Sendable {
        public let face: VoiceMatch.Sighting
        /// 말하는 동안 입이 벌어진 정도가 얼마나 바뀌었는지입니다. 재지 못했으면 nil입니다.
        public let lips: Double?

        public init(face: VoiceMatch.Sighting, lips: Double? = nil) {
            self.face = face
            self.lips = lips
        }
    }

    /// 이 화자일 만한 사람입니다.
    public struct Candidate: Sendable, Equatable, Identifiable {
        /// 이 사람의 얼굴들(`sightings`의 번호). 첫 번호가 가장 잘 나온 얼굴입니다.
        public let faces: [Int]
        /// 이 화자의 대사 가운데 이 얼굴이 나온 대사 수입니다.
        public let lines: Int
        /// 0~1. 이 화자가 말할 때 자주, 그리고 이 화자가 말할 때만 나올수록 큽니다.
        public let score: Double
        /// 이 얼굴이 나온 때 가운데 이 화자가 말하던 비율입니다. 화자마다 본 대사 수가 달라도 견줄 수 있게 맞춘 값입니다.
        public let share: Double
        /// 다른 화자가 말할 때도 나온 얼굴입니다. 화면에 늘 나오는 사람일 수 있습니다.
        public var isCommon: Bool { share < 0.5 }
        /// 이 화자의 대사 때 입이 움직인 것이 보였습니다.
        public let isTalking: Bool
        public var id: Int { faces[0] }

        /// 같은 사람으로 확인한 얼굴들을 하나로 모읍니다. 첫 얼굴을 대표로 씁니다.
        public static func joined(_ all: [Candidate]) -> Candidate? {
            guard let first = all.first else { return nil }
            return .init(faces: all.flatMap(\.faces), lines: all.reduce(0) { $0 + $1.lines }, score: all.reduce(0) { $0 + $1.score },
                         share: all.map(\.share).max() ?? first.share, isTalking: all.contains(where: \.isTalking))
        }
    }

    public enum Confidence: Int, Sendable, Comparable {
        case none, low, medium, high
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    public struct Match: Sendable, Equatable {
        /// 가능성이 큰 순서입니다. 다른 화자에게 더 잘 맞는 얼굴은 뒤로 미룹니다.
        public var candidates: [Candidate]
        /// 살펴본 대사 수입니다.
        public var checked: Int
        /// 그 가운데 누구든 얼굴이 보인 대사 수입니다. 화면 밖에서 하는 말이 많아 확신은 이것으로 정합니다.
        public var visible: Int
        public var confidence: Confidence
        /// 얼굴도 목소리 높이도 비슷해 같은 사람이 둘로 나뉘었을 수 있는 화자입니다.
        public var sameAs: String?
    }

    /// 입이 이만큼 움직이면 말하는 것으로 봅니다. 얼굴 높이에 대한 비율입니다.
    static let talking = 0.012

    /// `checked`는 화자마다 살펴본 대사 수이고, `sightings`의 `frame`은 대사마다 다른 번호입니다.
    public static func match(_ sightings: [Sighting], checked: [String: Int], tones: [String: VoiceTone] = [:], threshold: Float = 0.50) -> [String: Match] {
        let groups = VoiceMatch.groups(sightings.map(\.face), threshold: threshold)
        let frames = Dictionary(grouping: sightings.indices) { sightings[$0].face.frame }

        // 한 화면에 여럿이면 입이 많이 움직인 사람을 더 믿습니다. 혼자여도 입이 가만있으면 화면 밖 사람의 말일 수 있습니다.
        var weight = [Double](repeating: 0, count: sightings.count)
        for faces in frames.values {
            let lips = faces.map { sightings[$0].lips }
            let total = lips.reduce(0) { $0 + ($1 ?? 0) }
            for (index, moved) in zip(faces, lips) {
                let even = 1 / Double(faces.count)
                guard let moved, !lips.contains(nil) else { weight[index] = even; continue }
                weight[index] = total < talking ? even * 0.4 : even * 0.3 + moved / total * 0.7
            }
        }

        let speakers = checked.keys.sorted()
        let visible = Dictionary(grouping: sightings, by: \.face.speaker).mapValues { Set($0.map(\.face.frame)) }
        func rate(_ group: [Int], _ speaker: String) -> Double {
            group.filter { sightings[$0].face.speaker == speaker }.reduce(0) { $0 + weight[$1] } / Double(max(1, visible[speaker]?.count ?? 1))
        }
        var options: [(speaker: String, group: Int, candidate: Candidate)] = []
        for (number, group) in groups.enumerated() {
            let rates = speakers.map { rate(group, $0) }, total = rates.reduce(0, +)
            for (speaker, rate) in zip(speakers, rates) where rate > 0 {
                let own = group.filter { sightings[$0].face.speaker == speaker }
                let others = group.filter { sightings[$0].face.speaker != speaker }
                options.append((speaker, number, Candidate(
                    // 한두 줄에만 스친 얼굴은 그 화자가 말할 때만 나왔어도 우연일 수 있습니다.
                    faces: own + others, lines: own.count, score: rate * rate / total * min(1, Double(own.count) / 3), share: rate / total,
                    isTalking: own.contains { (sightings[$0].lips ?? 0) >= talking && weight[$0] >= 0.5 })))
            }
        }
        options.sort { ($1.candidate.score, $0.speaker, $0.group) < ($0.candidate.score, $1.speaker, $1.group) }

        // 한 얼굴은 가장 잘 맞는 화자 한 명에게만 먼저 줍니다. 남은 얼굴이 잠깐 스친 것뿐이면 그 얼굴을 대신 권하지 않습니다.
        let top = Dictionary(options.map { ($0.speaker, $0.candidate.score) }, uniquingKeysWith: max)
        var owner: [Int: String] = [:], chosen: [String: Int] = [:]
        for option in options where owner[option.group] == nil && chosen[option.speaker] == nil && option.candidate.score >= (top[option.speaker] ?? 0) * 0.5 {
            owner[option.group] = option.speaker
            chosen[option.speaker] = option.group
        }

        var result: [String: Match] = [:]
        for speaker in speakers {
            let own = options.filter { $0.speaker == speaker }
            let isTaken = chosen[speaker] == nil && !own.isEmpty
            if isTaken { chosen[speaker] = own[0].group }
            let first = own.filter { $0.group == chosen[speaker] }
            let ordered = first + own.filter { $0.group != chosen[speaker] }
            var match = Match(candidates: ordered.map(\.candidate), checked: checked[speaker] ?? 0,
                              visible: visible[speaker]?.count ?? 0, confidence: .none)
            if let best = own.first, let holder = owner[best.group], holder != speaker,
               best.candidate.lines >= 2, best.candidate.score > (own.dropFirst().first?.candidate.score ?? 0) * 2,
               let mine = tones[speaker], let theirs = tones[holder], !mine.isMixed, !theirs.isMixed,
               abs(log2(mine.pitch / theirs.pitch)) < 0.17 {
                match.sameAs = holder
            }
            if let pick = first.first?.candidate {
                let next = own.first { $0.group != chosen[speaker] }?.candidate.score ?? 0
                match.confidence = confidence(pick, next: next, visible: match.visible, isMixed: tones[speaker]?.isMixed == true, isShared: isTaken || match.sameAs != nil)
            }
            result[speaker] = match
        }
        return result
    }

    private static func confidence(_ pick: Candidate, next: Double, visible: Int, isMixed: Bool, isShared: Bool) -> Confidence {
        // 두 사람의 목소리가 섞인 화자는 얼굴이 뚜렷해도 한 사람의 이름을 붙이면 틀립니다.
        guard !isMixed, !isShared, pick.lines >= 2 else { return .low }
        let often = Double(pick.lines) / Double(max(1, visible))
        if pick.lines >= 3, often >= 0.5, pick.share >= 0.65, pick.score >= next * 1.8 { return .high }
        if often >= 0.3, pick.share >= 0.5, pick.score >= next * 1.3 { return .medium }
        return .low
    }

    /// 화자마다 살펴볼 대사입니다. 여러 말이 한 줄로 묶인 긴 줄은 화자 나누기가 찾은 시각으로 좁힙니다.
    public static func lines(in transcripts: [TranscriptSegment], timeline: SpeakerTimeline?) -> [DubbingLine] {
        let labels = SpeakerLines.labels(in: transcripts)
        return transcripts.flatMap { $0.cues ?? [] }.flatMap { cue -> [DubbingLine] in
            guard let speaker = SpeakerLines.leadingLabel(cue.text), labels.contains(speaker) else { return [] }
            let text = SpeakerLines.body(of: cue.text, labels: labels)
            let line = DubbingLine(start: cue.startTime, end: cue.endTime, text: text, speaker: speaker)
            guard cue.endTime - cue.startTime > 8, let timeline else { return [line] }
            let parts = timeline.turns.filter { $0.start < cue.endTime && $0.end > cue.startTime && timeline.label($0.speaker) == speaker }
                .map { (max($0.start, cue.startTime), min($0.end, cue.endTime)) }.filter { $1 - $0 > 0.5 }
            return parts.isEmpty ? [line] : parts.map { DubbingLine(start: $0, end: $1, text: text, speaker: speaker) }
        }
    }

    /// 여러 화자의 이름을 한 번에 바꿉니다. 이름을 서로 맞바꿔도 섞이지 않고, 같은 이름을 주면 합쳐집니다.
    public static func rename(_ names: [String: String], segments: inout [TranscriptSegment], translations: inout [TranslationSegment], timeline: inout SpeakerTimeline?) {
        let steps = names.sorted { $0.key < $1.key }.enumerated().map { (old: $1.key, middle: "\u{2063}\($0)\u{2063}", new: $1.value) }
        func apply(_ old: String, _ new: String) {
            segments = segments.map { SpeakerLines.rename(old, to: new, in: $0) }
            translations = translations.map { SpeakerLabelRewriter.rewrite($0, using: [old: new]) }
            timeline?.rename(old, to: new)
        }
        for step in steps { apply(step.old, step.middle) }
        for step in steps { apply(step.middle, step.new) }
    }
}
