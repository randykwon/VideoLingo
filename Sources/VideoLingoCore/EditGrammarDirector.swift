import Foundation

// MARK: - 편집 문법 감독
//
// 대사(또는 발화 구간)마다 어떤 카메라를 어떤 배치(단독 · 2분할 · PiP)로 보여줄지
// 편집 관용구를 비용으로 바꿔 동적 계획법으로 고릅니다. LLM은 컷을 직접 고르지 않고
// 관용구 가중치(`EditGrammarStyle`)와 감정이 강한 대사만 정합니다.
// 참고: Leake et al., "Computational Video Editing for Dialogue-Driven Scenes" (SIGGRAPH 2017).

/// 카메라 앵글의 화면 크기입니다. Vision 얼굴 크기로 추정합니다.
public enum MulticamFraming: String, Codable, Sendable, CaseIterable {
    case wide
    case medium
    case close

    public var title: String {
        switch self {
        case .wide: "넓은 샷"
        case .medium: "미디엄"
        case .close: "클로즈업"
        }
    }

    /// 가장 큰 얼굴의 화면 비율과 얼굴 수로 화면 크기를 정합니다.
    public static func classify(largestFaceArea: Double, faceCount: Int) -> MulticamFraming {
        if faceCount >= 2 && largestFaceArea < 0.06 { return .wide }
        if largestFaceArea >= 0.07 { return .close }
        if largestFaceArea >= 0.015 { return .medium }
        return .wide
    }
}

/// 멀티캠 컷 하나가 보여주는 화면 배치입니다.
public enum MulticamShotLayout: String, Codable, Sendable, CaseIterable {
    case single
    case split
    case pip
    case grid

    public var title: String {
        switch self {
        case .single: "단독"
        case .split: "2분할"
        case .pip: "PiP"
        case .grid: "4분할"
        }
    }
}

/// 편집 관용구의 가중치입니다. 값은 0...1이며 길이는 초 단위입니다.
public struct EditGrammarStyle: Codable, Sendable, Equatable {
    /// 컷 빈도. 높을수록 자주 자릅니다.
    public var pace: Double
    /// 말하는 사람을 화면에 두는 정도.
    public var speakerFocus: Double
    /// 듣는 사람의 반응을 보여주는 정도.
    public var reaction: Double
    /// 대화가 빠르게 오갈 때 2분할을 쓰는 정도.
    public var split: Double
    /// 말하는 사람 위에 반응을 작게 띄우는 정도.
    public var pip: Double
    /// 감정이 강한 대사를 클로즈업으로 보여주는 정도.
    public var emphasis: Double
    /// 넓은 샷으로 시작하고 침묵에 넓은 샷을 쓰는 정도.
    public var openWide: Double
    public var minShotSeconds: Double
    public var maxShotSeconds: Double

    public init(
        pace: Double = 0.5,
        speakerFocus: Double = 0.8,
        reaction: Double = 0.4,
        split: Double = 0.3,
        pip: Double = 0.2,
        emphasis: Double = 0.6,
        openWide: Double = 0.6,
        minShotSeconds: Double = 2.5,
        maxShotSeconds: Double = 9
    ) {
        self.pace = pace
        self.speakerFocus = speakerFocus
        self.reaction = reaction
        self.split = split
        self.pip = pip
        self.emphasis = emphasis
        self.openWide = openWide
        self.minShotSeconds = minShotSeconds
        self.maxShotSeconds = maxShotSeconds
    }

    /// 범위를 벗어난 값을 맞춥니다. 가장 긴 샷은 가장 짧은 샷의 두 배 이상입니다.
    public var clamped: EditGrammarStyle {
        func unit(_ v: Double) -> Double { v.isFinite ? min(1, max(0, v)) : 0.5 }
        var s = self
        s.pace = unit(pace); s.speakerFocus = unit(speakerFocus); s.reaction = unit(reaction)
        s.split = unit(split); s.pip = unit(pip); s.emphasis = unit(emphasis); s.openWide = unit(openWide)
        s.minShotSeconds = minShotSeconds.isFinite ? min(8, max(1, minShotSeconds)) : 2.5
        s.maxShotSeconds = maxShotSeconds.isFinite ? min(60, max(s.minShotSeconds * 2, maxShotSeconds)) : s.minShotSeconds * 4
        return s
    }
}

/// LLM 없이 고를 수 있는 연출 프리셋입니다.
public enum EditGrammarPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case interview
    case talkShow
    case tension
    case documentary

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .interview: "인터뷰"
        case .talkShow: "토크쇼"
        case .tension: "긴장감"
        case .documentary: "차분한 다큐"
        }
    }

    public var subtitle: String {
        switch self {
        case .interview: "말하는 사람 중심, 반응은 가끔"
        case .talkShow: "빠른 대화는 2분할, 반응을 자주"
        case .tension: "짧은 컷과 클로즈업"
        case .documentary: "긴 호흡, 넓은 샷과 PiP"
        }
    }

    public var style: EditGrammarStyle {
        switch self {
        case .interview:
            EditGrammarStyle(pace: 0.35, speakerFocus: 0.9, reaction: 0.3, split: 0.2, pip: 0.3, emphasis: 0.6, openWide: 0.8, minShotSeconds: 3, maxShotSeconds: 10)
        case .talkShow:
            EditGrammarStyle(pace: 0.6, speakerFocus: 0.8, reaction: 0.6, split: 0.85, pip: 0.2, emphasis: 0.5, openWide: 0.6, minShotSeconds: 2, maxShotSeconds: 7)
        case .tension:
            EditGrammarStyle(pace: 0.85, speakerFocus: 0.7, reaction: 0.7, split: 0.25, pip: 0.1, emphasis: 1, openWide: 0.2, minShotSeconds: 1.5, maxShotSeconds: 5)
        case .documentary:
            EditGrammarStyle(pace: 0.15, speakerFocus: 0.6, reaction: 0.2, split: 0, pip: 0.5, emphasis: 0.3, openWide: 1, minShotSeconds: 4, maxShotSeconds: 14)
        }
    }
}

/// 감독이 참고하는 대사 한 줄입니다(멀티캠 타임라인 시각).
public struct EditGrammarLine: Sendable, Equatable {
    public var start: TimeInterval
    public var end: TimeInterval
    public var text: String
    /// 감정·강조 세기 0...1. nil이면 음량으로 추정합니다.
    public var emphasis: Double?

    public init(start: TimeInterval, end: TimeInterval, text: String, emphasis: Double? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.emphasis = emphasis
    }
}

/// 감독이 고른 샷 하나입니다.
public struct EditGrammarShot: Sendable, Equatable {
    public var start: TimeInterval
    public var end: TimeInterval
    public var layout: MulticamShotLayout
    /// 주 앵글. 2분할에서는 왼쪽, PiP에서는 큰 화면입니다.
    public var angle: Int
    /// 2분할 오른쪽 또는 PiP 작은 화면의 앵글.
    public var companion: Int?
    public var reason: String
    /// 4분할의 나머지 칸 앵글.
    public var extras: [Int] = []

    public var duration: TimeInterval { end - start }
    public var visibleAngles: [Int] { [angle] + (companion.map { [$0] } ?? []) + extras }
}

public enum EditGrammarDirector {

    // MARK: 발화 분석

    /// 4Hz 단위로 말하는 앵글을 추정합니다. 침묵이거나 애매하면 nil입니다.
    static func speakerTrack(angles: [MulticamAngle], duration: TimeInterval, hz: Double) -> (speakers: [Int?], energy: [[Double]], available: [[Bool]]) {
        let steps = max(1, Int((duration * hz).rounded(.up)))
        var energy = Array(repeating: Array(repeating: 0.0, count: steps), count: angles.count)
        var available = Array(repeating: Array(repeating: false, count: steps), count: angles.count)
        // 카메라마다 마이크 감도가 달라서 상위 95% 값으로 맞춥니다. 거의 조용한 카메라가
        // 커 보이지 않도록 가장 큰 카메라의 30%보다 작게는 맞추지 않습니다.
        let p95 = angles.map { angle -> Double in
            let sorted = angle.energyEnvelope.map { Double($0) }.sorted()
            return sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        }
        let loudest = p95.max() ?? 0
        for (a, angle) in angles.enumerated() {
            let env = angle.energyEnvelope.map { Double($0) }
            let ref = max(1e-4, p95[a], loudest * 0.3)
            for s in 0..<steps {
                let t = Double(s) / hz
                let src = t - angle.audioOffsetSeconds
                guard src >= -0.05, src <= angle.duration else { continue }
                available[a][s] = true
                guard !env.isEmpty else { continue }
                let i = min(env.count - 1, max(0, Int(src * hz)))
                let lo = max(0, i - 1), hi = min(env.count - 1, i + 1)
                let mean = env[lo...hi].reduce(0, +) / Double(hi - lo + 1)
                energy[a][s] = min(1.5, mean / ref) * angle.speakerWeight
            }
        }
        var raw: [Int?] = (0..<steps).map { s in
            let ranked = angles.indices.filter { available[$0][s] }.sorted { energy[$0][s] > energy[$1][s] }
            guard let best = ranked.first, energy[best][s] >= 0.12 else { return nil }
            return best
        }
        // 앞뒤 1초 다수결로 순간 잡음을 지웁니다.
        let window = max(1, Int(hz))
        raw = raw.indices.map { s in
            var votes: [Int: Int] = [:]
            var silent = 0
            for k in max(0, s - window)...min(raw.count - 1, s + window) {
                if let v = raw[k] { votes[v, default: 0] += 1 } else { silent += 1 }
            }
            guard let top = votes.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }), top.value > silent else { return nil }
            return top.key
        }
        return (raw, energy, available)
    }

    struct Segment: Equatable {
        var start: TimeInterval
        var end: TimeInterval
        var speaker: Int?
        /// 말하는 사람을 비추는 앵글들. 같은 사람을 여러 크기로 찍으면 둘 이상입니다.
        var speakerAngles: Set<Int> = []
        var participants: Set<Int>
        var emphasis: Double
        var isExchange = false
        var isContinuation = false
        var text = ""
        /// 듣는 앵글별 반응 세기 0...1 (얼굴 움직임).
        var reactions: [Int: Double] = [:]

        var duration: TimeInterval { end - start }
    }

    /// 대사 줄(없으면 발화 구간)로 장면을 나누고, 짧은 구간은 합치고 긴 구간은 나눕니다.
    static func segments(
        angles: [MulticamAngle],
        lines: [EditGrammarLine],
        duration: TimeInterval,
        style: EditGrammarStyle,
        hz: Double
    ) -> [Segment] {
        let track = speakerTrack(angles: angles, duration: duration, hz: hz)
        let steps = track.speakers.count

        func step(_ t: TimeInterval) -> Int { min(steps, max(0, Int((t * hz).rounded()))) }
        func dominant(_ a: TimeInterval, _ b: TimeInterval) -> (speaker: Int?, participants: Set<Int>) {
            var counts: [Int: Int] = [:]
            let lo = step(a), hi = max(lo + 1, step(b))
            for s in lo..<min(hi, steps) { if let v = track.speakers[s] { counts[v, default: 0] += 1 } }
            let total = max(1, hi - lo)
            let participants = Set(counts.filter { Double($0.value) / Double(total) >= 0.2 }.keys)
            let top = counts.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }
            guard let top, Double(top.value) / Double(total) >= 0.25 else { return (nil, participants) }
            return (top.key, participants)
        }
        func loudness(_ a: TimeInterval, _ b: TimeInterval, speaker: Int?) -> Double {
            guard let speaker else { return 0 }
            let lo = step(a), hi = min(steps, max(lo + 1, step(b)))
            guard lo < hi else { return 0 }
            let peak = track.energy[speaker][lo..<hi].max() ?? 0
            return min(1, max(0, (peak - 0.85) / 0.5))
        }

        var parts: [Segment] = []
        let ordered = lines
            .filter { $0.end > $0.start && $0.start < duration }
            .sorted { $0.start < $1.start }
        if !ordered.isEmpty {
            var cursor = 0.0
            for line in ordered {
                let start = max(cursor, line.start)
                let end = min(duration, line.end)
                guard end - start > 0.05 else { continue }
                if start - cursor >= 0.6 {
                    parts.append(Segment(start: cursor, end: start, speaker: nil, participants: [], emphasis: 0))
                } else if let last = parts.indices.last {
                    parts[last].end = start
                } else if start > 0 {
                    parts.append(Segment(start: 0, end: start, speaker: nil, participants: [], emphasis: 0))
                }
                let who = dominant(start, end)
                parts.append(Segment(
                    start: parts.isEmpty ? 0 : start, end: end, speaker: who.speaker, participants: who.participants,
                    emphasis: line.emphasis ?? loudness(start, end, speaker: who.speaker), text: line.text
                ))
                cursor = end
            }
            if duration - cursor >= 0.05 {
                if duration - cursor < 0.6, let last = parts.indices.last { parts[last].end = duration }
                else { parts.append(Segment(start: cursor, end: duration, speaker: nil, participants: [], emphasis: 0)) }
            }
        } else {
            var s = 0
            while s < steps {
                var e = s
                while e < steps, track.speakers[e] == track.speakers[s] { e += 1 }
                let a = Double(s) / hz, b = min(duration, Double(e) / hz)
                if b > a {
                    let who = track.speakers[s]
                    parts.append(Segment(start: a, end: b, speaker: who, participants: who.map { [$0] } ?? [], emphasis: loudness(a, b, speaker: who)))
                }
                s = e
            }
        }
        guard !parts.isEmpty else { return [Segment(start: 0, end: duration, speaker: nil, participants: [], emphasis: 0)] }

        // 짧은 구간은 이웃과 합칩니다. 서로 다른 화자가 합쳐지면 빠른 대화입니다.
        let minShot = style.minShotSeconds
        var merged = parts
        while merged.count > 1, let i = merged.indices.filter({ merged[$0].duration < minShot }).min(by: { merged[$0].duration < merged[$1].duration }) {
            let j: Int
            if i == 0 { j = 1 }
            else if i == merged.count - 1 { j = i - 1 }
            else { j = merged[i - 1].duration <= merged[i + 1].duration ? i - 1 : i + 1 }
            let (a, b) = (min(i, j), max(i, j))
            var joined = merged[a]
            let other = merged[b]
            let speakers = Set([merged[a].speaker, other.speaker].compactMap { $0 })
            joined.participants.formUnion(other.participants)
            joined.participants.formUnion(speakers)
            if speakers.count >= 2 || merged[a].isExchange || other.isExchange { joined.isExchange = joined.participants.count >= 2 }
            if other.duration > merged[a].duration || joined.speaker == nil { joined.speaker = other.speaker ?? joined.speaker }
            joined.emphasis = max(joined.emphasis, other.emphasis)
            joined.end = other.end
            joined.text = [joined.text, other.text].filter { !$0.isEmpty }.joined(separator: " ")
            merged[a] = joined
            merged.remove(at: b)
        }

        // 말하는 사람과 거의 같은 크기로 들리는 앵글은 같은 사람을 찍는 앵글로 봅니다.
        for i in merged.indices {
            guard let k = merged[i].speaker else { continue }
            let lo = step(merged[i].start), hi = min(steps, max(lo + 1, step(merged[i].end)))
            func mean(_ a: Int) -> Double { lo < hi ? track.energy[a][lo..<hi].reduce(0, +) / Double(hi - lo) : 0 }
            let top = mean(k)
            merged[i].speakerAngles = Set(angles.indices.filter { $0 == k || (top > 0 && mean($0) >= top * 0.8) })
        }

        // 긴 구간은 반응 컷을 넣을 수 있게 나눕니다. 나누는 지점은 목표 근처에서 가장 조용한 순간(숨 쉬는 곳)입니다.
        let chunkLength = max(minShot, min(style.maxShotSeconds * 0.7, style.maxShotSeconds - minShot))
        func quietest(near t: TimeInterval, after lower: TimeInterval, before upper: TimeInterval) -> TimeInterval {
            let lo = max(step(lower + minShot), step(t - 1.5)), hi = min(step(upper - minShot), step(t + 1.5))
            guard lo <= hi else { return t }
            let level = { (s: Int) in angles.indices.reduce(0.0) { $0 + (s < steps ? track.energy[$1][s] : 0) } }
            let best = (lo...hi).min { level($0) == level($1) ? abs(Double($0) / hz - t) < abs(Double($1) / hz - t) : level($0) < level($1) } ?? lo
            return Double(best) / hz
        }
        var result: [Segment] = []
        for seg in merged {
            let count = max(1, Int((seg.duration / chunkLength).rounded(.down)))
            guard count > 1 else { result.append(seg); continue }
            var bounds = [seg.start]
            for k in 1..<count {
                let target = seg.start + seg.duration * Double(k) / Double(count)
                bounds.append(quietest(near: target, after: bounds[k - 1], before: seg.end))
            }
            bounds.append(seg.end)
            for k in 0..<count where bounds[k + 1] - bounds[k] > 0.05 {
                var piece = seg
                piece.start = bounds[k]
                piece.end = bounds[k + 1]
                piece.isContinuation = k > 0
                if k > 0 { piece.emphasis *= 0.5 }
                result.append(piece)
            }
        }

        // 듣는 사람의 얼굴 움직임이 평소보다 크면 반응으로 봅니다.
        let motion: [[Double]?] = angles.map { angle in
            guard let env = angle.motionEnvelope, env.count >= 4 else { return nil }
            let values = env.map { Double($0) }
            let sorted = values.sorted()
            let typical = max(1e-4, sorted[sorted.count * 3 / 4])
            return values.map { $0 / typical }
        }
        for i in result.indices {
            let seg = result[i]
            for (a, series) in motion.enumerated() {
                guard let series, !seg.speakerAngles.contains(a) else { continue }
                let lo = max(0, Int((seg.start - angles[a].audioOffsetSeconds).rounded(.down)))
                let hi = min(series.count, Int((seg.end - angles[a].audioOffsetSeconds).rounded(.up)))
                guard lo < hi else { continue }
                let peak = series[lo..<hi].sorted(by: >).prefix(2).reduce(0, +) / Double(min(2, hi - lo))
                let strength = min(1, max(0, (peak - 1.4) / 1.6))
                if strength > 0.05 { result[i].reactions[a] = strength }
            }
        }
        return result
    }

    // MARK: 샷 후보

    struct Candidate: Hashable {
        var layout: MulticamShotLayout
        var angle: Int
        var companion: Int?
        var visible: [Int] { [angle] + (companion.map { [$0] } ?? []) }
    }

    static func candidates(count: Int, style: EditGrammarStyle) -> [Candidate] {
        var list = (0..<count).map { Candidate(layout: .single, angle: $0, companion: nil) }
        guard count >= 2 else { return list }
        if style.split > 0.05 {
            for a in 0..<count { for b in (a + 1)..<count { list.append(Candidate(layout: .split, angle: a, companion: b)) } }
        }
        if style.pip > 0.05 {
            for a in 0..<count { for b in 0..<count where a != b { list.append(Candidate(layout: .pip, angle: a, companion: b)) } }
        }
        return list
    }

    // MARK: 비용

    static func cost(
        of c: Candidate,
        segment seg: Segment,
        index: Int,
        angles: [MulticamAngle],
        style: EditGrammarStyle,
        hasWide: Bool
    ) -> Double {
        let framing = { (a: Int) in angles[a].framing ?? .medium }
        var cost = 0.0

        if seg.speaker != nil {
            let speaking = { (a: Int?) in a.map { seg.speakerAngles.contains($0) } ?? false }
            switch c.layout {
            case .single where speaking(c.angle): break
            case .single: cost += style.speakerFocus * 1.2
            case .split: cost += c.visible.contains(where: speaking) ? style.speakerFocus * 0.15 : style.speakerFocus * 1.2
            case .pip: cost += speaking(c.angle) ? 0.05 : (speaking(c.companion) ? style.speakerFocus * 0.6 : style.speakerFocus * 1.2)
            case .grid: cost += c.visible.contains(where: speaking) ? style.speakerFocus * 0.3 : style.speakerFocus * 1.2
            }
            // 리액션: 듣는 사람이 크게 반응하면 그 사람을 함께 또는 따로 보여줍니다.
            for (listener, strength) in seg.reactions {
                switch c.layout {
                case .single where c.angle == listener: cost -= style.reaction * 1.5 * strength
                case .split where c.visible.contains(listener) && c.visible.contains(where: speaking):
                    cost -= style.reaction * (0.9 + style.split * 0.9) * strength
                case .pip where speaking(c.angle) && c.companion == listener: cost -= style.reaction * (0.6 + style.pip * 0.8) * strength
                default: break
                }
            }
            // 반응: 대사가 길어지면 듣는 사람을 보여줍니다.
            if seg.isContinuation {
                if c.layout == .single, !speaking(c.angle), framing(c.angle) != .wide { cost -= style.reaction * 1.3 }
                if c.layout == .pip, speaking(c.angle), !speaking(c.companion) { cost -= style.reaction * 0.8 }
            }
            // 감정 강조: 강한 대사는 말하는 사람 클로즈업으로.
            if seg.emphasis > 0.45, c.layout == .single, speaking(c.angle) {
                switch framing(c.angle) {
                case .close: cost -= style.emphasis * seg.emphasis * 1.0
                case .wide: cost += style.emphasis * seg.emphasis * 0.5
                case .medium: cost -= style.emphasis * seg.emphasis * 0.3
                }
            }
        } else if c.layout == .single, framing(c.angle) == .wide {
            cost -= style.openWide * 0.5
        }

        // 빠른 대화: 대화하는 두 사람을 함께 보여줍니다.
        if seg.isExchange, seg.participants.count >= 2 {
            let shown = Set(c.visible).intersection(seg.participants).count
            if c.layout == .split, shown >= 2 { cost -= style.split * 1.6 }
            if c.layout == .pip, shown >= 2 { cost -= style.split * 0.4 + style.pip * 0.4 }
            if c.layout == .single, framing(c.angle) == .wide { cost -= style.openWide * 0.3 }
        }

        // 분할과 PiP는 이유가 있을 때만 씁니다.
        switch c.layout {
        case .single: break
        case .split: cost += 0.2 + 0.6 * (1 - style.split)
        case .pip: cost += 0.2 + 0.6 * (1 - style.pip)
        case .grid: cost += 1
        }

        // 넓은 샷으로 시작합니다.
        if index == 0, hasWide {
            cost += (c.layout == .single && framing(c.angle) == .wide) ? -style.openWide * 1.5 : style.openWide * 0.3
        }
        return cost * (0.6 + min(seg.duration, 8) / 10)
    }

    // MARK: 계획

    /// 편집 관용구에 맞춰 멀티캠 샷 목록을 만듭니다.
    public static func plan(
        angles: [MulticamAngle],
        lines: [EditGrammarLine] = [],
        style rawStyle: EditGrammarStyle,
        duration: TimeInterval? = nil,
        envelopeHz: Double = 4
    ) -> [EditGrammarShot] {
        let style = rawStyle.clamped
        let total = duration ?? angles.map { max(0, $0.duration + $0.audioOffsetSeconds) }.max() ?? 0
        guard !angles.isEmpty, total > 0.2 else { return [] }
        guard angles.count >= 2 else {
            return [EditGrammarShot(start: 0, end: total, layout: .single, angle: 0, companion: nil, reason: "\(angles[0].label) 단독")]
        }
        let segs = segments(angles: angles, lines: lines, duration: total, style: style, hz: envelopeHz)
        let options = candidates(count: angles.count, style: style)
        let hasWide = angles.contains { $0.framing == .wide }
        let track = speakerTrack(angles: angles, duration: total, hz: envelopeHz)

        func availableThroughout(_ c: Candidate, _ seg: Segment) -> Bool {
            let lo = Int(seg.start * envelopeHz), hi = max(lo + 1, Int(seg.end * envelopeHz))
            return c.visible.allSatisfy { a in
                let span = track.available[a][min(lo, track.available[a].count - 1)..<min(hi, track.available[a].count)]
                return span.filter { $0 }.count * 10 >= span.count * 9
            }
        }

        // 상태 = (후보, 같은 샷을 유지한 시간 0.5초 단위).
        let bucket = 0.5
        let holdBuckets = Int((style.maxShotSeconds * 2) / bucket) + 1
        let cutCost = 0.05 + 0.45 * (1 - style.pace)
        let n = options.count
        let inf = Double.infinity
        var best = Array(repeating: inf, count: n * holdBuckets)
        var back: [[Int]] = []

        for (k, seg) in segs.enumerated() {
            let unary = options.map { availableThroughout($0, seg) ? cost(of: $0, segment: seg, index: k, angles: angles, style: style, hasWide: hasWide) : inf }
            var next = Array(repeating: inf, count: n * holdBuckets)
            var from = Array(repeating: -1, count: n * holdBuckets)
            let segBuckets = Int((seg.duration / bucket).rounded())
            if k == 0 {
                for c in 0..<n where unary[c] < inf {
                    let h = min(holdBuckets - 1, segBuckets)
                    next[c * holdBuckets + h] = unary[c]
                }
            } else {
                for prev in 0..<(n * holdBuckets) where best[prev] < inf {
                    let pc = prev / holdBuckets, ph = prev % holdBuckets
                    let held = Double(ph) * bucket
                    for c in 0..<n where unary[c] < inf {
                        var total = best[prev] + unary[c]
                        let h: Int
                        if c == pc {
                            h = min(holdBuckets - 1, ph + segBuckets)
                            let over = Double(h) * bucket - style.maxShotSeconds
                            if over > 0 { total += min(over, seg.duration) / style.maxShotSeconds * (0.4 + style.pace) }
                        } else {
                            h = min(holdBuckets - 1, segBuckets)
                            let sameAngle = options[pc].angle == options[c].angle
                            total += sameAngle ? cutCost * 0.5 : cutCost
                            if held < style.minShotSeconds { total += 1.0 }
                        }
                        let idx = c * holdBuckets + h
                        if total < next[idx] { next[idx] = total; from[idx] = prev }
                    }
                }
            }
            best = next
            back.append(from)
        }

        guard var state = best.indices.min(by: { best[$0] < best[$1] }), best[state] < inf else {
            return [EditGrammarShot(start: 0, end: total, layout: .single, angle: 0, companion: nil, reason: "\(angles[0].label) 단독")]
        }
        var chosen = Array(repeating: 0, count: segs.count)
        for k in stride(from: segs.count - 1, through: 0, by: -1) {
            chosen[k] = state / holdBuckets
            state = back[k][state]
            if state < 0 { break }
        }

        var shots: [EditGrammarShot] = []
        for (k, seg) in segs.enumerated() {
            let c = options[chosen[k]]
            if k > 0, chosen[k - 1] == chosen[k], !shots.isEmpty {
                shots[shots.count - 1].end = seg.end
                continue
            }
            var angle = c.angle, companion = c.companion
            // 2분할에서는 말하는 사람을 왼쪽에 둡니다.
            if c.layout == .split, let other = companion, seg.speakerAngles.contains(other), !seg.speakerAngles.contains(angle) {
                companion = angle
                angle = other
            }
            shots.append(EditGrammarShot(
                start: seg.start, end: seg.end, layout: c.layout, angle: angle, companion: companion,
                reason: reason(for: c, angle: angle, companion: companion, segment: seg, index: k, angles: angles)
            ))
        }
        return shots
    }

    static func reason(for c: Candidate, angle: Int, companion: Int?, segment seg: Segment, index: Int, angles: [MulticamAngle]) -> String {
        let label = { (a: Int) in angles[a].label }
        let framing = angles[angle].framing
        switch c.layout {
        case .split:
            let other = companion.map(label) ?? ""
            if let companion, let strength = seg.reactions[companion], strength > 0.3, seg.speakerAngles.contains(angle) {
                return "리액션 분할 · \(label(angle)) 발화 | \(other) 반응"
            }
            return seg.isExchange ? "빠른 대화 · \(label(angle))·\(other) 2분할" : "\(label(angle))·\(other) 2분할"
        case .grid:
            return "4분할"
        case .pip:
            let inset = companion.map(label) ?? ""
            if seg.speakerAngles.contains(angle) { return "\(label(angle)) 발화 · \(inset) 반응 PiP" }
            return "\(label(angle)) · \(inset) PiP"
        case .single:
            if index == 0, framing == .wide { return "넓은 샷으로 시작 · \(label(angle))" }
            guard let k = seg.speaker else {
                return framing == .wide ? "침묵 · 넓은 샷 \(label(angle))" : "침묵 · \(label(angle))"
            }
            if !seg.speakerAngles.contains(angle) {
                if let strength = seg.reactions[angle], strength > 0.3 { return "크게 반응 · \(label(angle)) (\(label(k)) 발화 중)" }
                return "반응 · \(label(angle)) (\(label(k)) 발화 중)"
            }
            if seg.emphasis > 0.45, framing == .close { return "감정 강조 · \(label(angle)) 클로즈업" }
            return "발화 · \(label(angle))"
        }
    }

    /// 샷 목록을 멀티캠 컷 이벤트로 바꿉니다.
    public static func cuts(from shots: [EditGrammarShot]) -> [MulticamCutEvent] {
        shots.map { shot in
            MulticamCutEvent(
                timelineTime: shot.start,
                angleIndex: shot.angle,
                reason: shot.reason,
                layout: shot.layout == .single ? nil : shot.layout,
                companionAngle: shot.layout == .single ? nil : shot.companion,
                extraAngles: shot.layout == .grid ? shot.extras : nil
            )
        }
    }

    /// 사람이 읽을 짧은 요약입니다.
    public static func summary(of shots: [EditGrammarShot]) -> String {
        guard !shots.isEmpty else { return "샷이 없습니다." }
        let splits = shots.filter { $0.layout == .split }.count
        let pips = shots.filter { $0.layout == .pip }.count
        let grids = shots.filter { $0.layout == .grid }.count
        let reactions = shots.filter { $0.reason.contains("반응") }.count
        let average = shots.map(\.duration).reduce(0, +) / Double(shots.count)
        var parts = ["샷 \(shots.count)개", String(format: "평균 %.1f초", average)]
        if reactions > 0 { parts.append("반응 \(reactions)") }
        if splits > 0 { parts.append("2분할 \(splits)") }
        if pips > 0 { parts.append("PiP \(pips)") }
        if grids > 0 { parts.append("4분할 \(grids)") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - LLM 연출 지시

public struct EditGrammarDirection: Sendable, Equatable {
    public var style: EditGrammarStyle
    /// 대사 번호(0부터)별 감정·강조 세기.
    public var emphasis: [Int: Double]
    public var summary: String

    public init(style: EditGrammarStyle, emphasis: [Int: Double] = [:], summary: String = "") {
        self.style = style
        self.emphasis = emphasis
        self.summary = summary
    }
}

public enum EditGrammarPrompt {
    /// LLM에게 연출 가중치와 강조할 대사를 묻는 프롬프트입니다.
    public static func build(
        brief: String,
        angles: [MulticamAngle],
        lines: [EditGrammarLine],
        duration: TimeInterval,
        maxLines: Int = 160
    ) -> (system: String, user: String) {
        let system = """
        You are a film editor directing an automatic multi-camera cut. You do NOT choose cuts yourself.
        You translate the user's brief into weights for classic editing idioms, and mark emotionally strong lines.
        Output ONLY one JSON object:
        {
          "style": {
            "pace": 0-1,          // how often to cut
            "speakerFocus": 0-1,  // keep the speaking person on screen
            "reaction": 0-1,      // show listeners' reactions during long lines
            "split": 0-1,         // side-by-side split screen when people talk back and forth quickly
            "pip": 0-1,           // small reaction window over the speaker
            "emphasis": 0-1,      // close-ups for emotionally strong lines
            "openWide": 0-1,      // open on a wide shot, wide shots during silence
            "minShotSeconds": 1-8,
            "maxShotSeconds": 4-60
          },
          "emphasisLines": [ { "index": 12, "strength": 0.0-1.0 } ],
          "summary": "One or two Korean sentences explaining the directing choices"
        }
        Reference styles: interview {pace .35, speakerFocus .9, reaction .3, split .2, pip .3, emphasis .6, openWide .8, min 3, max 10};
        talk show {pace .6, speakerFocus .8, reaction .6, split .85, pip .2, emphasis .5, openWide .6, min 2, max 7};
        tension {pace .85, speakerFocus .7, reaction .7, split .25, pip .1, emphasis 1, openWide .2, min 1.5, max 5};
        calm documentary {pace .15, speakerFocus .6, reaction .2, split 0, pip .5, emphasis .3, openWide 1, min 4, max 14}.
        Mark at most 15% of lines in emphasisLines. Use only indexes that appear in the transcript.
        """
        let cams = angles.enumerated().map { i, a in
            "- \(a.label) (index \(i)): \(a.framing?.title ?? "알 수 없음")"
        }.joined(separator: "\n")
        let shown = lines.prefix(maxLines).enumerated().map { i, l in
            "[\(i)] \(String(format: "%.1f", l.start))s \(l.text.replacingOccurrences(of: "\n", with: " ").prefix(90))"
        }.joined(separator: "\n")
        let user = """
        Brief: \(brief.isEmpty ? "자연스럽고 보기 좋은 멀티캠 편집" : brief)
        Duration: \(Int(duration.rounded())) seconds
        Cameras:
        \(cams)
        Transcript (\(lines.count) lines\(lines.count > maxLines ? ", first \(maxLines) shown" : "")):
        \(shown.isEmpty ? "(no transcript)" : shown)
        """
        return (system, user)
    }

    /// LLM 응답을 읽습니다. 빠진 값은 `fallback`에서 가져옵니다.
    public static func parse(_ raw: String, lineCount: Int, fallback: EditGrammarStyle) throws -> EditGrammarDirection {
        let json = AIEditPlanParser.extractJSONObject(from: raw)
        guard let data = json.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VideoLingoError.invalidPayload
        }
        let s = root["style"] as? [String: Any] ?? [:]
        func value(_ key: String, _ base: Double) -> Double {
            if let n = s[key] as? NSNumber { return n.doubleValue }
            if let str = s[key] as? String, let d = Double(str) { return d }
            return base
        }
        let style = EditGrammarStyle(
            pace: value("pace", fallback.pace),
            speakerFocus: value("speakerFocus", fallback.speakerFocus),
            reaction: value("reaction", fallback.reaction),
            split: value("split", fallback.split),
            pip: value("pip", fallback.pip),
            emphasis: value("emphasis", fallback.emphasis),
            openWide: value("openWide", fallback.openWide),
            minShotSeconds: value("minShotSeconds", fallback.minShotSeconds),
            maxShotSeconds: value("maxShotSeconds", fallback.maxShotSeconds)
        ).clamped
        var emphasis: [Int: Double] = [:]
        for item in root["emphasisLines"] as? [[String: Any]] ?? [] {
            guard let index = (item["index"] as? NSNumber)?.intValue, (0..<lineCount).contains(index) else { continue }
            let strength = (item["strength"] as? NSNumber)?.doubleValue ?? 0.8
            emphasis[index] = min(1, max(0, strength))
        }
        let summary = (root["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return EditGrammarDirection(style: style, emphasis: emphasis, summary: summary)
    }
}
