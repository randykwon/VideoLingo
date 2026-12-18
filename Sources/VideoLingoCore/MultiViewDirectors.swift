import Foundation

// MARK: - 음악 몽타주: 박자에 맞춰 늘어나는 그리드

public enum MusicBeatAnalyzer {
    /// 음량 곡선에서 박자를 찾습니다. 소리가 커지는 순간(onset)의 자기상관으로 템포를,
    /// 그 템포 간격의 합이 가장 큰 위치로 첫 박자를 정합니다.
    public static func beats(envelope: [Float], hz: Double, minBPM: Double = 70, maxBPM: Double = 180) -> (times: [Double], bpm: Double) {
        guard envelope.count > Int(hz * 4), hz > 0 else { return ([], 0) }
        let e = envelope.map { Double($0) }
        var onset = [0.0] + zip(e.dropFirst(), e).map { max(0, $0 - $1) }
        let mean = onset.reduce(0, +) / Double(onset.count)
        onset = onset.map { max(0, $0 - mean) }

        let minLag = max(1, Int((60 / maxBPM * hz).rounded())), maxLag = Int((60 / minBPM * hz).rounded())
        guard maxLag < onset.count / 2 else { return ([], 0) }
        var bestLag = minLag, bestScore = -1.0
        for lag in minLag...maxLag {
            var sum = 0.0
            for i in lag..<onset.count { sum += onset[i] * onset[i - lag] }
            // 사람이 자주 쓰는 120 BPM 근처를 조금 선호합니다.
            let bpm = 60 * hz / Double(lag)
            let prior = exp(-pow(log2(bpm / 120), 2) / 1.5)
            let score = sum / Double(onset.count - lag) * (0.6 + 0.4 * prior)
            if score > bestScore { bestScore = score; bestLag = lag }
        }
        var bestPhase = 0, phaseScore = -1.0
        for phase in 0..<bestLag {
            let score = stride(from: phase, to: onset.count, by: bestLag).reduce(0.0) { $0 + onset[$1] }
            if score > phaseScore { phaseScore = score; bestPhase = phase }
        }
        let duration = Double(e.count) / hz
        let times = stride(from: Double(bestPhase) / hz, to: duration, by: Double(bestLag) / hz).map { $0 }
        return (times, 60 * hz / Double(bestLag))
    }
}

public enum MusicGridDirector {
    /// 마디(4박)마다 컷하고, 음악이 커질수록 화면 수를 늘립니다.
    /// 조용함 → 단독(두 마디 유지), 중간 → 2분할, 클라이맥스 → 4분할.
    public static func plan(
        angles: [MulticamAngle],
        beats: [Double],
        energy: [Float],
        hz: Double,
        beatsPerBar: Int = 4,
        duration: TimeInterval? = nil
    ) -> [EditGrammarShot] {
        let total = duration ?? angles.map { max(0, $0.duration + $0.audioOffsetSeconds) }.max() ?? 0
        guard !angles.isEmpty, total > 0.2 else { return [] }
        var bars = stride(from: 0, to: beats.count, by: max(1, beatsPerBar)).map { beats[$0] }.filter { $0 < total - 0.3 }
        if bars.first.map({ $0 > 0.05 }) ?? true { bars.insert(0, at: 0) }
        bars.append(total)

        let sorted = energy.map { Double($0) }.sorted()
        let loud = max(1e-4, sorted.isEmpty ? 1 : sorted[min(sorted.count - 1, sorted.count * 9 / 10)])
        func level(_ a: Double, _ b: Double) -> Double {
            let lo = max(0, Int(a * hz)), hi = min(energy.count, max(lo + 1, Int(b * hz)))
            guard lo < hi else { return 0 }
            return energy[lo..<hi].reduce(0.0) { $0 + Double($1) } / Double(hi - lo) / loud
        }

        var shots: [EditGrammarShot] = []
        var rotation = 0
        var index = 0
        while index < bars.count - 1 {
            let start = bars[index]
            let value = level(start, bars[index + 1])
            let views = angles.count >= 3 && value >= 0.8 ? min(4, angles.count) : (angles.count >= 2 && value >= 0.5 ? 2 : 1)
            // 조용한 부분은 두 마디씩 길게 갑니다.
            let span = views == 1 && index + 2 < bars.count ? 2 : 1
            let end = bars[index + span]
            let order = (0..<angles.count).map { (rotation + $0) % angles.count }
            let label = { (a: Int) in angles[a].label }
            let energyText = "음량 \(Int((min(1.5, value) * 100).rounded()))%"
            switch views {
            case 1:
                shots.append(EditGrammarShot(start: start, end: end, layout: .single, angle: order[0], companion: nil, reason: "조용한 마디 · \(label(order[0])) (\(energyText))"))
            case 2:
                shots.append(EditGrammarShot(start: start, end: end, layout: .split, angle: order[0], companion: order[1], reason: "고조 · \(label(order[0]))·\(label(order[1])) 2분할 (\(energyText))"))
            default:
                shots.append(EditGrammarShot(start: start, end: end, layout: .grid, angle: order[0], companion: order[1], reason: "클라이맥스 · \(views)분할 (\(energyText))", extras: Array(order[2..<views])))
            }
            rotation += 1
            index += span
        }
        // 같은 화면이 이어지면 합칩니다.
        var merged: [EditGrammarShot] = []
        for shot in shots {
            if let last = merged.last, last.layout == shot.layout, last.visibleAngles == shot.visibleAngles {
                merged[merged.count - 1].end = shot.end
            } else {
                merged.append(shot)
            }
        }
        return merged
    }
}

// MARK: - 편집자·비평가 루프

/// 비평가가 찾은 문제와 다음 시도에 쓸 고친 스타일입니다.
public struct EditCritique: Sendable, Equatable {
    public var score: Double
    public var notes: [String]
    public var revisedStyle: EditGrammarStyle

    public var hasIssues: Bool { !notes.isEmpty }
}

public enum EditGrammarCritic {
    /// 규칙으로 컷 결과를 점검합니다. 점수는 0~100이며 높을수록 좋습니다.
    public static func review(shots: [EditGrammarShot], angles: [MulticamAngle], style rawStyle: EditGrammarStyle, hz: Double = 4) -> EditCritique {
        let style = rawStyle.clamped
        guard shots.count >= 2 else {
            return EditCritique(score: shots.isEmpty ? 0 : 70, notes: shots.isEmpty ? ["샷이 없습니다."] : [], revisedStyle: style)
        }
        var revised = style
        var notes: [String] = []
        var penalty = 0.0
        let total = shots.last!.end - shots.first!.start
        let durations = shots.map(\.duration)
        let average = durations.reduce(0, +) / Double(durations.count)

        // 말하는 사람이 화면에 보이는 비율.
        let track = EditGrammarDirector.speakerTrack(angles: angles, duration: total, hz: hz)
        var speech = 0, visible = 0
        for (s, speaker) in track.speakers.enumerated() {
            guard let speaker else { continue }
            let t = Double(s) / hz
            guard let shot = shots.first(where: { $0.start <= t && t < $0.end }) else { continue }
            speech += 1
            let louder = angles.indices.filter { track.energy[$0][s] >= track.energy[speaker][s] * 0.8 }
            if shot.visibleAngles.contains(where: louder.contains) { visible += 1 }
        }
        let visibleRatio = speech > 0 ? Double(visible) / Double(speech) : 1
        if visibleRatio < 0.65 {
            notes.append(String(format: "말하는 사람이 화면에 보이는 시간이 %.0f%%뿐입니다. 화자를 더 따라갑니다.", visibleRatio * 100))
            revised.speakerFocus += 0.2; revised.reaction -= 0.15
            penalty += (0.65 - visibleRatio) * 80
        }

        // 샷 길이.
        let target = (style.minShotSeconds + style.maxShotSeconds) / 2
        if average > target * 1.6 {
            notes.append(String(format: "평균 샷이 %.1f초로 깁니다. 컷을 늘립니다.", average))
            revised.pace += 0.15; revised.reaction += 0.1
            penalty += min(20, (average / target - 1.6) * 20)
        } else if average < style.minShotSeconds * 1.2 {
            notes.append(String(format: "평균 샷이 %.1f초로 너무 짧습니다. 호흡을 늘립니다.", average))
            revised.pace -= 0.15; revised.minShotSeconds += 0.5
            penalty += 12
        }
        if let longest = durations.max(), longest > style.maxShotSeconds * 1.8 {
            notes.append(String(format: "%.0f초짜리 샷이 있습니다. 반응 컷을 더 넣습니다.", longest))
            revised.reaction += 0.2
            penalty += 8
        }

        // 리듬이 너무 규칙적이면 단조롭습니다.
        if durations.count >= 6 {
            let variance = durations.map { pow($0 - average, 2) }.reduce(0, +) / Double(durations.count)
            if sqrt(variance) / average < 0.2 {
                notes.append("샷 길이가 거의 같아 리듬이 단조롭습니다. 길이에 변화를 줍니다.")
                revised.maxShotSeconds *= 1.25; revised.pace += 0.05
                penalty += 10
            }
        }

        // 분할·PiP 남용.
        let multi = shots.filter { $0.layout != .single }.map(\.duration).reduce(0, +)
        if multi / total > 0.45 {
            notes.append(String(format: "분할·PiP 화면이 %.0f%%로 많습니다. 꼭 필요한 곳에만 씁니다.", multi / total * 100))
            revised.split -= 0.25; revised.pip -= 0.25
            penalty += (multi / total - 0.45) * 40
        }

        // 한 카메라에 너무 오래 머무름.
        if angles.count >= 3 {
            var share = Array(repeating: 0.0, count: angles.count)
            for shot in shots where share.indices.contains(shot.angle) { share[shot.angle] += shot.duration }
            if let top = share.max(), top / total > 0.75 {
                notes.append(String(format: "한 카메라가 %.0f%%를 차지합니다. 다른 앵글도 씁니다.", top / total * 100))
                revised.reaction += 0.1; revised.speakerFocus -= 0.1
                penalty += 8
            }
        }

        // 짧게 다녀오는 깜빡임(A-B-A).
        let flicker = zip(zip(shots, shots.dropFirst()), shots.dropFirst(2)).filter { pair, next in
            pair.0.visibleAngles == next.visibleAngles && pair.0.layout == next.layout && pair.1.duration < style.minShotSeconds * 1.2
        }.count
        if flicker >= 2 {
            notes.append("짧게 다른 카메라로 갔다 돌아오는 컷이 \(flicker)번 있습니다. 컷을 줄입니다.")
            revised.pace -= 0.1
            penalty += Double(flicker) * 2
        }

        return EditCritique(score: max(0, min(100, 100 - penalty)), notes: notes, revisedStyle: revised.clamped)
    }

    /// LLM 비평가 프롬프트입니다. 규칙 비평 결과와 샷 목록을 주고 스타일 수정을 받습니다.
    public static func llmPrompt(brief: String, style: EditGrammarStyle, shots: [EditGrammarShot], angles: [MulticamAngle], critique: EditCritique, maxShots: Int = 120) -> (system: String, user: String) {
        let system = """
        You are a strict film editing critic reviewing an automatic multi-camera cut against the director's brief.
        You cannot edit shots directly. You may only adjust the style weights the editor uses, then the editor re-cuts.
        Output ONLY one JSON object:
        {"verdict": "accept" | "revise",
         "notes": ["short Korean critique sentences, at most 4"],
         "style": {"pace":0-1,"speakerFocus":0-1,"reaction":0-1,"split":0-1,"pip":0-1,"emphasis":0-1,"openWide":0-1,"minShotSeconds":1-8,"maxShotSeconds":4-60}}
        Include in "style" only the keys you want to change. Use "accept" when the cut already fits the brief.
        """
        func styleText(_ s: EditGrammarStyle) -> String {
            String(format: "pace %.2f, speakerFocus %.2f, reaction %.2f, split %.2f, pip %.2f, emphasis %.2f, openWide %.2f, minShot %.1fs, maxShot %.1fs",
                   s.pace, s.speakerFocus, s.reaction, s.split, s.pip, s.emphasis, s.openWide, s.minShotSeconds, s.maxShotSeconds)
        }
        let rows = shots.prefix(maxShots).map { shot in
            String(format: "%6.1fs %5.1fs %@ %@", shot.start, shot.duration, shot.layout.rawValue, shot.reason)
        }.joined(separator: "\n")
        let user = """
        Brief: \(brief.isEmpty ? "자연스럽고 보기 좋은 멀티캠 편집" : brief)
        Cameras: \(angles.map { "\($0.label)=\($0.framing?.title ?? "?")" }.joined(separator: ", "))
        Current style: \(styleText(style))
        Rule check score: \(Int(critique.score))/100
        Rule findings: \(critique.notes.isEmpty ? "none" : critique.notes.joined(separator: " / "))
        Shots (\(shots.count)\(shots.count > maxShots ? ", first \(maxShots)" : "")): start, length, layout, reason
        \(rows)
        """
        return (system, user)
    }

    /// LLM 비평을 읽습니다. 바꾸지 않은 값은 `base`를 따릅니다.
    public static func parseLLM(_ raw: String, base: EditGrammarStyle) throws -> (accept: Bool, notes: [String], style: EditGrammarStyle) {
        let direction = try EditGrammarPrompt.parse(raw, lineCount: 0, fallback: base)
        let json = AIEditPlanParser.extractJSONObject(from: raw)
        let root = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        let notes = (root["notes"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let accept = (root["verdict"] as? String)?.lowercased() == "accept"
        return (accept, Array(notes.prefix(4)), direction.style)
    }
}

// MARK: - 다국어 멀티 보기: 2분할 자막 배치

public enum SubtitleZone: String, Codable, Sendable, CaseIterable {
    case left
    case right
}

public enum MultiViewSubtitlePlacement {
    public enum Mode: String, Sendable, CaseIterable, Identifiable {
        /// 말하는 사람 쪽 화면 아래에 둡니다.
        case speaker
        /// 첫 번째 자막 트랙은 왼쪽, 두 번째는 오른쪽에 둡니다(원문·번역 나란히).
        case language
        /// 모두 가운데로 되돌립니다.
        case center

        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .speaker: "말하는 사람 쪽"
            case .language: "언어별 좌우"
            case .center: "가운데 (원래대로)"
            }
        }
    }

    /// 좌우 2분할 구간에 걸친 자막의 위치를 정합니다. 바뀐 자막 수를 함께 돌려줍니다.
    /// 말하는 사람 모드는 멀티캠 발화 분석이 있어야 하며, 판단할 수 없으면 트랙 순서로 나눕니다.
    public static func apply(_ mode: Mode, to project: VideoEditProject) -> (project: VideoEditProject, changed: Int) {
        var result = project
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        let splits = project.overlayClips.filter { $0.layout == .splitLeftRight && $0.videoHidden != true }
        let angles = project.multicamSession?.angles ?? []
        let visibleTracks = project.subtitleTracks.indices.filter { project.subtitleTracks[$0].isVisible }
        var changed = 0

        func loudness(path: String, sourceTime: Double, length: Double) -> Double? {
            guard let angle = angles.first(where: { $0.sourcePath == path }), !angle.energyEnvelope.isEmpty else { return nil }
            let lo = max(0, Int(sourceTime * 4)), hi = min(angle.energyEnvelope.count, max(lo + 1, Int((sourceTime + length) * 4)))
            guard lo < hi else { return nil }
            return angle.energyEnvelope[lo..<hi].reduce(0.0) { $0 + Double($1) } / Double(hi - lo) * angle.speakerWeight
        }

        for t in result.subtitleTracks.indices {
            let order = visibleTracks.firstIndex(of: t)
            for c in result.subtitleTracks[t].cues.indices {
                let cue = result.subtitleTracks[t].cues[c]
                let mid = (cue.startTime + cue.endTime) / 2
                var zone: SubtitleZone?
                if mode != .center, let split = splits.first(where: { $0.timelineStart <= mid && mid < $0.timelineEnd }) {
                    let byTrack: SubtitleZone? = order.flatMap { $0 == 0 ? .left : ($0 == 1 ? .right : nil) }
                    if mode == .language {
                        zone = byTrack
                    } else if let base = placements.first(where: { $0.timelineStart <= mid && mid < $0.timelineEnd }) {
                        let start = max(cue.startTime, split.timelineStart)
                        let length = max(0.25, min(cue.endTime, split.timelineEnd) - start)
                        let baseTime = base.clip.sourceStart + (start - base.timelineStart) * base.clip.playbackRate
                        let leftLevel = loudness(path: base.clip.sourcePath, sourceTime: baseTime, length: length)
                        let rightLevel = loudness(path: split.sourcePath, sourceTime: split.sourceStart + (start - split.timelineStart), length: length)
                        if let leftLevel, let rightLevel, max(leftLevel, rightLevel) > 0, abs(leftLevel - rightLevel) > max(leftLevel, rightLevel) * 0.15 {
                            zone = leftLevel >= rightLevel ? .left : .right
                        } else {
                            zone = byTrack
                        }
                    }
                }
                if result.subtitleTracks[t].cues[c].zone != zone {
                    result.subtitleTracks[t].cues[c].zone = zone
                    changed += 1
                }
            }
        }
        return (result, changed)
    }
}
