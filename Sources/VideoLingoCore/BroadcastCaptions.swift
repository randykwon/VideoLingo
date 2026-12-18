import Foundation

/// 방송·OTT 자막 규칙(한 줄 글자 수, 줄 수, 읽기 속도, 표시 시간, 간격)입니다.
/// 수치는 국내 방송사와 주요 OTT 자막 지침에서 널리 쓰는 값을 따릅니다.
public struct BroadcastCaptionRules: Sendable, Equatable {
    public var maxCharsPerLine: Int
    public var maxLines: Int
    /// 초당 글자 수(공백 포함) 상한.
    public var maxCharsPerSecond: Double
    public var minDuration: TimeInterval
    public var maxDuration: TimeInterval
    /// 연속 자막 사이 최소 간격(프레임).
    public var minGapFrames: Int
    /// 자막 중심 세로 위치 상한(타이틀 세이프 90% 안쪽).
    public var maxPositionY: Double

    public static func forLanguage(_ language: String) -> BroadcastCaptionRules {
        let code = language.lowercased().prefix(2)
        switch code {
        case "ko": return BroadcastCaptionRules(maxCharsPerLine: 16, maxLines: 2, maxCharsPerSecond: 12, minDuration: 5.0 / 6.0, maxDuration: 7, minGapFrames: 2, maxPositionY: 0.88)
        case "ja": return BroadcastCaptionRules(maxCharsPerLine: 13, maxLines: 2, maxCharsPerSecond: 4 * 1.5, minDuration: 5.0 / 6.0, maxDuration: 7, minGapFrames: 2, maxPositionY: 0.88)
        case "zh": return BroadcastCaptionRules(maxCharsPerLine: 16, maxLines: 2, maxCharsPerSecond: 9, minDuration: 5.0 / 6.0, maxDuration: 7, minGapFrames: 2, maxPositionY: 0.88)
        default: return BroadcastCaptionRules(maxCharsPerLine: 42, maxLines: 2, maxCharsPerSecond: 17, minDuration: 5.0 / 6.0, maxDuration: 7, minGapFrames: 2, maxPositionY: 0.88)
        }
    }

    /// 화면에 보이는 글자 수(줄바꿈 제외)입니다.
    static func visibleCount(_ text: String) -> Int {
        text.replacingOccurrences(of: "\n", with: "").count
    }

    // MARK: 검사

    public static func review(_ track: EditableSubtitleTrack, rate: BroadcastFrameRate) -> [BroadcastQCIssue] {
        let rules = forLanguage(track.language)
        var issues: [BroadcastQCIssue] = []
        let name = track.name.isEmpty ? "자막" : track.name
        if track.style.positionY > rules.maxPositionY {
            issues.append(BroadcastQCIssue(.warning, .safeArea, "\(name): 자막 위치(\(Int(track.style.positionY * 100))%)가 타이틀 세이프(90%) 밖으로 나갈 수 있습니다"))
        }
        let cues = track.cues.sorted { $0.startTime < $1.startTime }
        let gap = rate.seconds(ofFrame: rules.minGapFrames)
        var counts = (long: 0, lines: 0, fast: 0, short: 0, longTime: 0, gap: 0)
        for (i, cue) in cues.enumerated() {
            let lines = cue.text.split(separator: "\n", omittingEmptySubsequences: false)
            let d = cue.endTime - cue.startTime
            func add(_ severity: BroadcastQCIssue.Severity, _ message: String) {
                // 같은 종류는 앞쪽 몇 개만 자세히 적습니다.
                issues.append(BroadcastQCIssue(severity, .caption, start: cue.startTime, end: cue.endTime, "\(name): \(message)"))
            }
            if lines.count > rules.maxLines {
                counts.lines += 1
                if counts.lines <= 5 { add(.error, "\(lines.count)줄 — 최대 \(rules.maxLines)줄") }
            }
            if let longest = lines.map({ $0.count }).max(), longest > rules.maxCharsPerLine {
                counts.long += 1
                if counts.long <= 5 { add(.warning, "한 줄 \(longest)자 — 최대 \(rules.maxCharsPerLine)자") }
            }
            if d > 0, Double(visibleCount(cue.text)) / d > rules.maxCharsPerSecond {
                counts.fast += 1
                if counts.fast <= 5 { add(.warning, String(format: "읽기 속도 초당 %.0f자 — 최대 %.0f자", Double(visibleCount(cue.text)) / d, rules.maxCharsPerSecond)) }
            }
            if d < rules.minDuration - 1e-6 {
                counts.short += 1
                if counts.short <= 5 { add(.warning, String(format: "%.2f초 표시 — 최소 %.2f초", d, rules.minDuration)) }
            }
            if d > rules.maxDuration + 1e-6 {
                counts.longTime += 1
                if counts.longTime <= 5 { add(.info, String(format: "%.1f초 표시 — 최대 %.0f초 권장", d, rules.maxDuration)) }
            }
            if i + 1 < cues.count {
                let g = cues[i + 1].startTime - cue.endTime
                if g < -1e-6 || (g > 1e-6 && g < gap - 1e-6) {
                    counts.gap += 1
                    if counts.gap <= 5 { add(.warning, g < 0 ? "다음 자막과 겹칩니다" : "다음 자막과 간격이 \(rules.minGapFrames)프레임보다 짧아 깜빡입니다") }
                }
            }
        }
        let extra = [(counts.lines, "줄 수"), (counts.long, "글자 수"), (counts.fast, "읽기 속도"), (counts.short, "짧은 표시"), (counts.longTime, "긴 표시"), (counts.gap, "간격")]
            .filter { $0.0 > 5 }
            .map { "\($0.1) \($0.0)개" }
        if !extra.isEmpty {
            issues.append(BroadcastQCIssue(.info, .caption, "\(name): 같은 문제가 더 있습니다 — \(extra.joined(separator: ", ")). '방송 자막 규칙 적용'으로 고칠 수 있습니다"))
        }
        return issues
    }

    // MARK: 자동 맞춤

    /// 줄 길이에 맞춰 단어 경계에서 줄을 나눕니다. 두 줄일 때는 길이를 비슷하게 맞춥니다.
    public static func wrap(_ text: String, maxChars: Int) -> [String] {
        let words = text.replacingOccurrences(of: "\n", with: " ").split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        let joined = words.joined(separator: " ")
        if joined.count <= maxChars { return [joined] }
        // 탐욕적으로 채운 줄 수를 구한 뒤, 같은 줄 수 안에서 줄 길이가 고르게 되도록 다시 나눕니다.
        var greedy: [String] = []
        var current = ""
        for word in words {
            var w = word
            while w.count > maxChars { // 띄어쓰기 없는 긴 낱말은 글자 단위로 자릅니다.
                if !current.isEmpty { greedy.append(current); current = "" }
                greedy.append(String(w.prefix(maxChars)))
                w = String(w.dropFirst(maxChars))
            }
            if current.isEmpty { current = w } else if current.count + 1 + w.count <= maxChars { current += " " + w } else { greedy.append(current); current = w }
        }
        if !current.isEmpty { greedy.append(current) }
        guard greedy.count == 2, !words.contains(where: { $0.count > maxChars }) else { return greedy }
        var best = greedy
        var bestScore = Int.max
        for split in 1..<words.count {
            let a = words[..<split].joined(separator: " "), b = words[split...].joined(separator: " ")
            guard a.count <= maxChars, b.count <= maxChars else { continue }
            let score = abs(a.count - b.count) + (a.count > b.count ? 1 : 0) // 아래 줄이 같거나 길게
            if score < bestScore { bestScore = score; best = [a, b] }
        }
        return best
    }

    /// 자막 트랙을 방송 규칙에 맞춥니다: 줄 나눔, 긴 자막 나누기, 최소 표시 시간, 최소 간격, 프레임 정렬.
    public static func conform(_ track: EditableSubtitleTrack, rate: BroadcastFrameRate) -> (track: EditableSubtitleTrack, changed: Int) {
        let rules = forLanguage(track.language)
        var out: [EditableSubtitleCue] = []
        var changed = 0
        for cue in track.cues.sorted(by: { $0.startTime < $1.startTime }) {
            let lines = wrap(cue.text, maxChars: rules.maxCharsPerLine)
            guard !lines.isEmpty else { continue }
            if lines.count <= rules.maxLines {
                var c = cue
                c.text = lines.joined(separator: "\n")
                if c.text != cue.text { changed += 1 }
                out.append(c)
                continue
            }
            // 두 줄씩 묶어 여러 자막으로 나누고, 글자 수 비율로 시간을 나눕니다.
            changed += 1
            let groups = stride(from: 0, to: lines.count, by: rules.maxLines).map { Array(lines[$0..<min(lines.count, $0 + rules.maxLines)]) }
            let total = Double(groups.map { $0.joined().count }.reduce(0, +))
            var t = cue.startTime
            for (k, group) in groups.enumerated() {
                let share = Double(group.joined().count) / max(1, total)
                let end = k == groups.count - 1 ? cue.endTime : t + (cue.endTime - cue.startTime) * share
                var piece = cue
                if k > 0 { piece.id = UUID() }
                piece.startTime = t
                piece.endTime = end
                piece.text = group.joined(separator: "\n")
                out.append(piece)
                t = end
            }
        }
        // 프레임 정렬 → 최소 표시 시간(뒤·앞 간격으로 늘림) → 최소 간격.
        let gap = rate.seconds(ofFrame: rules.minGapFrames)
        for i in out.indices {
            let s = rate.snap(out[i].startTime), e = max(rate.snap(out[i].endTime), s + rate.seconds(ofFrame: 1))
            if abs(s - out[i].startTime) > 1e-6 || abs(e - out[i].endTime) > 1e-6 { out[i].startTime = s; out[i].endTime = e }
        }
        for i in out.indices {
            let need = rules.minDuration - (out[i].endTime - out[i].startTime)
            guard need > 1e-6 else { continue }
            let nextStart = i + 1 < out.count ? out[i + 1].startTime : .infinity
            let room = max(0, nextStart - gap - out[i].endTime)
            let extend = min(need, room)
            out[i].endTime = rate.snap(out[i].endTime + extend)
            let still = rules.minDuration - (out[i].endTime - out[i].startTime)
            if still > 1e-6 {
                let prevEnd = i > 0 ? out[i - 1].endTime : 0
                out[i].startTime = rate.snap(max(prevEnd + gap, out[i].startTime - still))
            }
            changed += 1
        }
        for i in out.indices.dropLast() {
            let g = out[i + 1].startTime - out[i].endTime
            if g < gap - 1e-6 {
                let newEnd = rate.snap(out[i + 1].startTime - gap)
                if newEnd > out[i].startTime + rate.seconds(ofFrame: 1) {
                    out[i].endTime = newEnd
                    changed += 1
                }
            }
        }
        var result = track
        result.cues = out
        if result.style.positionY > rules.maxPositionY {
            result.style.positionY = rules.maxPositionY
            changed += 1
        }
        return (result, changed)
    }
}

/// 말하는 사람 이름을 화면 왼쪽 아래에 띄우는 인물 하단 자막(로어서드)입니다.
public enum BroadcastLowerThirds {
    public static let trackName = "인물 하단 자막"

    /// 자막의 화자 이름으로 처음 나올 때(그리고 오래 안 나오다 다시 나올 때) 4초씩 이름을 띄웁니다.
    /// 화자 문자열이 "이름 | 직함" 또는 "이름, 직함"이면 두 줄로 씁니다.
    public static func generate(from tracks: [EditableSubtitleTrack], rate: BroadcastFrameRate, holdSeconds: TimeInterval = 4, reintroduceAfter: TimeInterval = 300) -> EditableSubtitleTrack? {
        let lines = tracks.filter { $0.name != trackName }
            .flatMap(\.cues)
            .filter { !($0.speaker ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.startTime < $1.startTime }
        guard !lines.isEmpty else { return nil }
        var lastSeen: [String: TimeInterval] = [:]
        var cues: [EditableSubtitleCue] = []
        for line in lines {
            let speaker = line.speaker!.trimmingCharacters(in: .whitespaces)
            defer { lastSeen[speaker] = line.endTime }
            if let seen = lastSeen[speaker], line.startTime - seen < reintroduceAfter { continue }
            let start = rate.snap(line.startTime + 0.3)
            if let previous = cues.last, previous.endTime > start - rate.seconds(ofFrame: 2) {
                // 앞 사람 자막이 2초 넘게 떴으면 줄이고 새 사람을 띄웁니다. 아니면 앞 사람을 끝까지 보여줍니다.
                let shortened = rate.snap(start - rate.seconds(ofFrame: 2))
                guard shortened - previous.startTime >= 2 else { continue }
                cues[cues.count - 1].endTime = shortened
            }
            let parts = speaker.components(separatedBy: CharacterSet(charactersIn: "|,")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            cues.append(EditableSubtitleCue(startTime: start, endTime: rate.snap(start + holdSeconds), text: parts.prefix(2).joined(separator: "\n"), speaker: speaker))
        }
        guard !cues.isEmpty else { return nil }
        for i in cues.indices { cues[i].zone = .left }
        var style = SubtitleRenderStyle()
        style.fontSize = 24
        style.isBold = true
        style.backgroundOpacity = 0.8
        style.backgroundColorHex = "#0A2A5C"
        style.textColorHex = "#FFFFFF"
        style.outlineWidth = 0
        style.positionY = 0.8
        return EditableSubtitleTrack(name: trackName, language: "ko", style: style, cues: cues)
    }
}
