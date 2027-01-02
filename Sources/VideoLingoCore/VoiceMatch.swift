import Accelerate
import Foundation

/// 원본에서 들은 화자의 목소리입니다.
public struct VoiceTone: Codable, Sendable, Equatable {
    /// 대사들의 가운데 높이(Hz)입니다.
    public let pitch: Double
    /// 남자 목소리와 여자 목소리가 함께 들려, 두 사람이 한 화자로 묶였을 수 있습니다.
    public let isMixed: Bool
    /// 입과 목의 울림 간격(Hz)입니다. 소리를 높여도 거의 그대로라, 들뜬 남자 목소리를 높이보다 잘 가립니다.
    public let tract: Double?
    public var isLow: Bool { tract.map { $0 < VoiceMatch.tractBorder } ?? (pitch < VoiceMatch.border) }

    public init(pitch: Double, isMixed: Bool = false, tract: Double? = nil) {
        self.pitch = pitch
        self.isMixed = isMixed
        self.tract = tract
    }
}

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

    /// 엔진이 낸 음성이 `voice`의 원래 높이에서 얼마나 벗어났는지입니다(반음의 1/100). 높이를 잴 수 없으면 nil입니다.
    public static func drift(_ pitch: Double?, from voice: SpeechVoice) -> Double? {
        pitch.flatMap { $0 > 0 ? 1200 * log2($0 / voice.base.pitch) : nil }
    }

    /// 이만큼 벗어나면 다른 사람처럼 들려 다시 만듭니다.
    public static let farDrift = 300.0

    /// 엔진이 낸 음성을 `voice`로 만들려면 옮겨야 하는 높이입니다. 억양으로 달라지는 만큼은 남기고, 크게 옮기면 음색이 상하므로 한도를 둡니다.
    public static func shift(drift: Double?, to voice: SpeechVoice) -> Double {
        // 쉰 소리는 한 옥타브(1200) 어긋나게 재기 쉬워, 그만큼 다르면 잰 값을 믿지 않습니다.
        guard let drift, abs(drift) <= 900 else { return voice.cents }
        let kept = min(100, max(-100, drift))
        return voice.cents + min(500, max(-500, kept - drift))
    }

    /// 남녀 목소리를 가르는 높이(Hz)입니다.
    static let border = 165.0

    /// 남녀를 가르는 울림 간격(Hz)입니다. 예능에서 남자는 990~1095, 여자는 1185~1215쯤입니다.
    static let tractBorder = 1140.0

    /// 말소리의 울림 간격(Hz)입니다. 네 번째 울림까지 재서 입과 목의 길이를 어림합니다. 뚜렷한 말소리가 모자라면 nil입니다.
    public static func tract(_ samples: [Float], sampleRate: Double) -> Double? {
        let window = Int(sampleRate * 0.04), hop = Int(sampleRate * 0.02), order = Int(sampleRate / 1000) + 2
        let shortest = Int(sampleRate / 400), longest = Int(sampleRate / 70)
        guard sampleRate >= 12_000, samples.count > window + longest + 1 else { return nil }
        let loudest = vDSP.maximumMagnitude(samples)
        guard loudest > 0.003 else { return nil }
        let taper = (0..<window).map { 0.54 - 0.46 * cos(2 * .pi * Double($0) / Double(window - 1)) }
        let tones = Array(stride(from: 150.0, through: 5500, by: 25))
        let waves = tones.map { hz in (0...order).map { (cos(2 * .pi * hz / sampleRate * Double($0)), sin(2 * .pi * hz / sampleRate * Double($0))) } }
        var found: [Double] = []
        for start in stride(from: 1, to: samples.count - window - longest, by: hop) {
            let own = samples[start..<(start + window)], energy = vDSP.sumOfSquares(own)
            guard (energy / Float(window)).squareRoot() > loudest * 0.06 else { continue }
            // 목청이 울리는 소리만 봅니다.
            let isVoiced = (shortest...longest).contains { lag in
                let later = samples[(start + lag)..<(start + lag + window)]
                return vDSP.dot(own, later) > 0.75 * max(1e-9, (energy * vDSP.sumOfSquares(later)).squareRoot())
            }
            guard isVoiced else { continue }
            let frame = (0..<window).map { (Double(samples[start + $0]) - 0.97 * Double(samples[start + $0 - 1])) * taper[$0] }
            let match = (0...order).map { lag in vDSP.dot(frame[..<(window - lag)], frame[lag...]) }
            guard match[0] > 0 else { continue }
            var filter = [1.0] + [Double](repeating: 0, count: order), rest = match[0]
            for step in 1...order {
                let miss = (0..<step).reduce(0) { $0 + filter[$1] * match[step - $1] }, turn = -miss / rest, old = filter
                for index in 1...step { filter[index] = old[index] + turn * old[step - index] }
                rest *= 1 - turn * turn
                guard rest > 0 else { break }
            }
            guard rest > 0 else { continue }
            let level = waves.map { wave -> Double in
                var real = 0.0, imaginary = 0.0
                for index in 0...order { real += filter[index] * wave[index].0; imaginary += filter[index] * wave[index].1 }
                return -(real * real + imaginary * imaginary)
            }
            let peaks = (1..<(level.count - 1)).filter { level[$0] > level[$0 - 1] && level[$0] >= level[$0 + 1] }
            if peaks.count >= 4 { found.append(tones[peaks[3]] / 3.5) }
        }
        guard found.count >= 8 else { return nil }
        return found.sorted()[found.count / 2]
    }

    /// 대사마다 잰 높이로 이 화자가 남자 목소리인지 여자 목소리인지 봅니다. 잰 대사가 없으면 nil입니다.
    /// 울림 간격(`tracts`)도 쟀으면 그쪽을 믿습니다.
    public static func tone(_ pitches: [Double], tracts: [Double] = []) -> VoiceTone? {
        let heard = pitches.filter { $0.isFinite && $0 > 0 }.sorted()
        guard !heard.isEmpty else { return nil }
        // 한두 줄은 배경음이나 외침일 수 있어, 뚜렷이 낮은 줄과 높은 줄이 둘 이상씩 있을 때만 섞였다고 봅니다.
        let low = heard.count { $0 < 145 }, high = heard.count { $0 > 190 }
        let mixed = min(low, high) >= 2 && Double(min(low, high)) >= Double(heard.count) * 0.15
        let spaces = tracts.filter { $0.isFinite && $0 > 0 }.sorted()
        // 들뜬 남자는 높이만으로는 남녀가 섞인 것처럼 보입니다. 울림까지 양쪽일 때만 섞였다고 봅니다.
        let small = spaces.count { $0 < tractBorder - 20 }, large = spaces.count { $0 > tractBorder + 20 }
        let isMixed = mixed && (spaces.count < 3 || (min(small, large) >= 2 && Double(min(small, large)) >= Double(spaces.count) * 0.15))
        // 한두 줄로는 흔들립니다.
        return VoiceTone(pitch: heard[heard.count / 2], isMixed: isMixed, tract: spaces.count >= 3 ? spaces[spaces.count / 2] : nil)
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

    /// 같은 사람으로 보이는 얼굴끼리 묶습니다. 한 화면의 두 얼굴은 다른 사람이고, 묶음의 첫 번호가 가장 잘 나온 얼굴입니다.
    static func groups(_ sightings: [Sighting], threshold: Float) -> [[Int]] {
        // 가장 가까운 묶음부터 합칩니다. 평균 얼굴과 견주면 묶음이 커질수록 누구와도 닮아져, 얼굴끼리 잰 거리의 평균으로 견줍니다.
        var groups = sightings.indices.map { [$0] }
        var far = sightings.indices.map { a in
            sightings.indices.map { b in
                a == b || sightings[a].frame == sightings[b].frame ? Float.infinity : PersonStoryEngine.cosineDistance(sightings[a].embedding, sightings[b].embedding)
            }
        }
        while true {
            var best = (0, 0, Float.infinity)
            for a in groups.indices { for b in groups.indices where b > a && far[a][b] < best.2 { best = (a, b, far[a][b]) } }
            guard best.2 <= threshold else { break }
            let (a, b, _) = best, x = Float(groups[a].count), y = Float(groups[b].count)
            for other in groups.indices where other != a {
                // 한 화면에 함께 나온 두 얼굴은 다른 사람이라 거리가 끝없이 멉니다.
                far[a][other] = (far[a][other] * x + far[b][other] * y) / (x + y)
                far[other][a] = far[a][other]
            }
            groups[a] += groups[b]
            groups.remove(at: b)
            far.remove(at: b)
            for row in far.indices { far[row].remove(at: b) }
        }
        groups = groups.map { $0.sorted { (sightings[$1].quality, $0) < (sightings[$0].quality, $1) } }
        return groups
    }

    /// 화자마다 그 사람일 만한 얼굴을 앞에 놓습니다. 결과는 `sightings`의 번호(그 얼굴이 가장 잘 나온 것)입니다.
    /// 혼자 나온 화면을 더 믿고, 누가 말하든 늘 나오는 얼굴은 덜 믿습니다.
    public static func faces(_ sightings: [Sighting], threshold: Float) -> [String: [Int]] {
        let groups = groups(sightings, threshold: threshold)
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
