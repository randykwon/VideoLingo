import Accelerate
import Foundation

/// 원본 목소리와 더빙 목소리를 비교할 때 쓰는 계산입니다.
public enum VoiceMatch {
    /// 비교하며 듣기 좋은 대사를 고릅니다. 너무 짧거나 긴 줄, 다른 사람 말과 겹치는 줄은 뒤로 미룹니다.
    public static func samples(for speaker: String, in lines: [DubbingLine], limit: Int = 3) -> [DubbingLine] {
        let own = lines.filter { ($0.speaker ?? "") == speaker && $0.end - $0.start > 0.3 }
        let others = lines.filter { ($0.speaker ?? "") != speaker }.sorted { $0.start < $1.start }
        func score(_ line: DubbingLine) -> Double {
            let length = line.end - line.start
            var score = min(length, 5) - max(0, length - 8) * 0.5
            if line.text.count < 6 { score -= 3 }
            if line.text.count > 120 { score -= 2 }
            if others.contains(where: { $0.start < line.end - 0.1 && $0.end > line.start + 0.1 }) { score -= 4 }
            return score
        }
        return own.map { ($0, score($0)) }.sorted { ($1.1, $0.0.start) < ($0.1, $1.0.start) }
            .prefix(max(0, limit)).map(\.0).sorted { $0.start < $1.start }
    }

    /// 말소리의 대표 높이(Hz)입니다. 뚜렷한 말소리가 모자라면 nil입니다.
    public static func pitch(_ samples: [Float], sampleRate: Double) -> Double? {
        let window = Int(sampleRate * 0.04), hop = Int(sampleRate * 0.02)
        let shortest = Int(sampleRate / 400), longest = Int(sampleRate / 70)
        guard shortest > 1, samples.count > window + longest else { return nil }
        let loudest = vDSP.maximumMagnitude(samples)
        guard loudest > 0.003 else { return nil }
        var found: [Double] = []
        samples.withUnsafeBufferPointer { buffer in
            for start in stride(from: 0, to: samples.count - window - longest, by: hop) {
                let base = buffer.baseAddress! + start
                var energy: Float = 0
                vDSP_svesq(base, 1, &energy, vDSP_Length(window))
                guard (energy / Float(window)).squareRoot() > loudest * 0.06 else { continue }
                var scores = [Float](repeating: 0, count: longest + 1)
                for lag in shortest...longest {
                    var product: Float = 0, shifted: Float = 0
                    vDSP_dotpr(base, 1, base + lag, 1, &product, vDSP_Length(window))
                    vDSP_svesq(base + lag, 1, &shifted, vDSP_Length(window))
                    scores[lag] = product / max(1e-9, (energy * shifted).squareRoot())
                }
                guard let best = scores.max(), best > 0.6 else { continue }
                // 두 배, 세 배 긴 주기도 똑같이 잘 맞습니다. 가장 짧은 봉우리가 진짜 높이입니다.
                guard let lag = (shortest + 1..<longest).first(where: {
                    scores[$0] >= best * 0.92 && scores[$0] >= scores[$0 - 1] && scores[$0] >= scores[$0 + 1]
                }) else { continue }
                found.append(sampleRate / Double(lag))
            }
        }
        guard found.count >= 8 else { return nil }
        return found.sorted()[found.count / 2]
    }

    /// 높이가 가장 가까운 목소리입니다. 귀는 비율로 들으므로 비율로 견줍니다.
    public static func closest(to pitch: Double, among voices: [SpeechVoice: Double]) -> SpeechVoice? {
        guard pitch > 0 else { return nil }
        return SpeechVoice.allCases.filter { (voices[$0] ?? 0) > 0 }.min { abs(log2(voices[$0]! / pitch)) < abs(log2(voices[$1]! / pitch)) }
    }

    /// 화자가 말하는 동안 화면에 나온 얼굴 하나입니다.
    public struct Sighting: Sendable {
        public let speaker: String
        /// 같은 화면에서 나온 얼굴끼리 같은 번호입니다.
        public let frame: Int
        public let embedding: [Float]
        public let quality: Double

        public init(speaker: String, frame: Int, embedding: [Float], quality: Double) {
            self.speaker = speaker
            self.frame = frame
            self.embedding = embedding
            self.quality = quality
        }
    }

    /// 화자마다 그 사람일 만한 얼굴을 앞에 놓습니다. 결과는 `sightings`의 번호(그 얼굴이 가장 잘 나온 것)입니다.
    /// 혼자 나온 화면을 더 믿고, 누가 말하든 늘 나오는 얼굴은 덜 믿습니다.
    public static func faces(_ sightings: [Sighting], threshold: Float) -> [String: [Int]] {
        var groups: [[Int]] = []
        for index in sightings.indices.sorted(by: { sightings[$0].quality > sightings[$1].quality }) {
            let item = sightings[index]
            let near = groups.indices.filter { group in !groups[group].contains { sightings[$0].frame == item.frame } }
                .map { ($0, PersonStoryEngine.cosineDistance(sightings[groups[$0][0]].embedding, item.embedding)) }
                .min { $0.1 < $1.1 }
            if let near, near.1 <= threshold { groups[near.0].append(index) } else { groups.append([index]) }
        }
        let crowd = Dictionary(sightings.map { ($0.frame, 1.0) }, uniquingKeysWith: +)
        func weight(_ group: [Int], _ speaker: String? = nil) -> Double {
            group.filter { speaker == nil || sightings[$0].speaker == speaker }.reduce(0) { $0 + 1 / (crowd[sightings[$1].frame] ?? 1) }
        }
        var result: [String: [Int]] = [:]
        for speaker in Set(sightings.map(\.speaker)) {
            result[speaker] = groups.compactMap { group -> (Int, Double)? in
                guard let shown = group.first(where: { sightings[$0].speaker == speaker }) else { return nil }
                let own = weight(group, speaker)
                return (shown, own * own / weight(group))
            }.sorted { ($1.1, $0.0) < ($0.1, $1.0) }.map(\.0)
        }
        return result
    }
}
