import Foundation

public enum GraphicInk: String, Codable, Sendable, CaseIterable {
    case yellow = "노랑"
    case red = "빨강"
    case blue = "파랑"
    case mint = "민트"
    case white = "흰색"
    case pink = "분홍"
    case purple = "보라"
    case black = "검정"
    public var hex: String {
        switch self {
        case .yellow: "#FFE037"
        case .red: "#FF424E"
        case .blue: "#388AFF"
        case .mint: "#42E6BB"
        case .white: "#FFFFFF"
        case .pink: "#FF76C7"
        case .purple: "#B689FF"
        case .black: "#14151D"
        }
    }
}
public enum GraphicKind: String, Codable, Sendable, CaseIterable {
    case title = "제목"
    case pop = "예능 자막"
    case bubble = "말풍선"
    case callout = "설명선"
    case arrow = "화살표"
    case box = "사각형"
    case circle = "동그라미"
    case pen = "손그림"
    case lens = "돋보기"
    case spot = "스포트라이트"
    case adjust = "조정 레이어"
    case behind = "인물 뒤 제목"
    case mono = "흑백 배경"
    case blur = "배경 흐림"
    case person = "인물 보정"
    case lower = "이름표"
    case news = "뉴스 속보"
    case ticker = "흐르는 자막"
    case particles = "파티클"
    case pulse = "비트 강조"
    case gauge = "비율 그래프"
    case bars = "비교 막대"
    case count = "숫자 세기"
    case place = "장소 핀"
    public var usesText: Bool { [Self.title, .pop, .bubble, .callout, .behind, .lower, .news, .ticker].contains(self) || isPicture }
    public var usesPerson: Bool { [Self.behind, .mono, .blur, .person].contains(self) }
    public var filter: Bool { usesPerson || self == .adjust || self == .lens }
    public var category: String {
        switch self {
        case .title, .pop, .bubble: "자막"
        case .callout, .arrow, .box, .circle, .pen, .lens, .spot: "강조"
        case .adjust, .behind, .mono, .blur, .person: "보정·인물"
        case .gauge, .bars, .count, .place: "그림"
        default: "방송·음악"
        }
    }
}
public struct GraphicLayer: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var kind: GraphicKind
    public var text: String
    public var ink = GraphicInk.yellow
    public var start: Double
    public var duration: Double
    public var end: Double { start + duration }
    public var x = 0.5, y = 0.5, scale = 1.0, angle = 0.0, opacity = 1.0
    public var brightness = 0.08, saturation = 1.18, blur = 0.0
    /// 조정 레이어의 대비와 색온도. 이전 프로젝트에는 없으므로 nil이면 바꾸지 않습니다.
    public var contrast: Double?, warmth: Double?
    public var hidden = false, locked = false
    public var path: [MotionTrackPoint] = []
    public var tracking: [MotionTrackPoint] = []
    public var beats: [Double] = []
    /// 그림에 넣는 값과, 숫자가 늘었는지(1) 줄었는지(-1). 이전 프로젝트에는 없습니다.
    public var figures: [GraphicFigure]?
    public var trend: Int?
    public init(_ kind: GraphicKind, start: Double, duration: Double, text: String = "") {
        self.kind = kind
        self.start = start
        self.duration = duration
        self.text = text.isEmpty ? kind.rawValue : text
        switch kind {
        case .lower, .news, .ticker:
            y = 0.82
            x = kind == .lower ? 0.26 : 0.5
            ink = .blue
        case .behind:
            y = 0.31
            scale = 1.7
        case .circle, .arrow, .box, .pen: ink = .red
        default: break
        }
    }
    public func active(_ t: Double) -> Bool { !hidden && start <= t && t < end }
    public func center(_ t: Double) -> MotionTrackPoint {
        var p = MotionTrackPoint(time: t, x: x, y: y)
        if let first = tracking.first,
            let point = MotionTrackedAttachment(startTime: 0, endTime: duration, points: tracking).position(
                at: t - start)
        {
            p.x += point.x - first.x
            p.y += point.y - first.y
            p.scale = point.scale
        }
        return p
    }
}

extension GraphicLayer {
    /// 화면에서 고칠 때 쓰는 값. 바꾸지 않은 상태는 저장하지 않습니다.
    public var contrastValue: Double {
        get { contrast ?? 1 }
        set { contrast = abs(newValue - 1) < 0.001 ? nil : newValue }
    }
    public var warmthValue: Double {
        get { warmth ?? 0 }
        set { warmth = abs(newValue) < 0.001 ? nil : newValue }
    }
}

extension EditableSubtitleCue {
    public var graphicSpeaker: String? {
        if let speaker, !speaker.isEmpty { return speaker }
        guard text.hasPrefix("["), let end = text.firstIndex(of: "]") else { return nil }
        let tag = String(text[text.index(after: text.startIndex)..<end])
        return tag.hasPrefix("화자") || tag.lowercased().hasPrefix("speaker") ? tag : nil
    }
    public func styled(_ base: SubtitleRenderStyle) -> SubtitleRenderStyle {
        var style = base
        if let ink { style.textColorHex = ink.hex }
        if wordStarts != nil { style.animation = .karaokeWord }
        return style
    }
    public func wordIndex(_ fraction: Double, count: Int) -> Int? {
        guard let m = wordStarts, m.count == count, m.first == 0, m.last ?? 1 < 1,
            zip(m, m.dropFirst()).allSatisfy({ $0 < $1 })
        else { return nil }
        return m.lastIndex(where: { $0 <= fraction })
    }
}
extension VideoEditProject {
    public func graphicSignals(_ profile: VideoEditSignalProfile?, beats: Bool) -> [Double] {
        guard let profile else { return [] }
        let marks = beats ? profile.audioBeats : profile.sceneCuts.map(\.time)
        var times: [Double] = []
        if beats,
            let audio = mixTracks.first(where: { !$0.isMuted && $0.volume > 0 && $0.sourcePath == profile.sourcePath }),
            audio.effectiveDuration > 0.01
        {
            let offsets = marks.filter { $0 >= audio.sourceStart && $0 < audio.sourceEnd }
                .map { ($0 - audio.sourceStart) / audio.playbackRate }
            guard !offsets.isEmpty else { return [] }
            var base = audio.timelineStart
            let end = totalDuration
            while base < end {
                times += offsets.map { base + $0 }.filter { $0 < end }
                if !audio.isLooping { break }
                base += audio.effectiveDuration
            }
            return times.sorted()
        }
        for p in EditTimelineEngine.clipPlacements(in: clips) where p.clip.sourcePath == profile.sourcePath {
            let c = p.clip
            for t in marks where t >= c.sourceStart && t < c.sourceEnd {
                times.append(p.timelineStart + (t - c.sourceStart) / c.playbackRate)
            }
        }
        return times.sorted()
    }
    public func recommendations(profile: VideoEditSignalProfile?, laughsOnly: Bool = false, picks: [PictureDirector.Pick] = []) -> [GraphicLayer] {
        // 숫자·비교·장소를 말하는 대사는 글자 대신 그림으로 보여 줍니다.
        var result: [GraphicLayer] = laughsOnly ? [] : PictureDirector.plan(self, picks: picks).compactMap {
            if case .graphic(let g) = $0.content { g } else { nil }
        }
        let cues = subtitleTracks.filter(\.isVisible).flatMap(\.cues).sorted { $0.startTime < $1.startTime }
        for cue in cues {
            let laugh = ["ㅋㅋ", "하하", "웃음", "🤣", "ㅎㅎ"].contains(where: cue.text.contains)
            guard laugh || (!laughsOnly && !cue.highlightedKeywords.isEmpty),
                !result.contains(where: { $0.kind.isPicture && $0.start < cue.endTime && $0.end > cue.startTime }) else { continue }
            var g = GraphicLayer(
                laugh ? .pop : .bubble, start: cue.startTime, duration: min(2, cue.duration),
                text: laugh ? "ㅋㅋㅋ" : cue.highlightedKeywords.joined(separator: " "))
            g.y = 0.24
            result.append(g)
            if result.count >= 40 { break }
        }
        if !laughsOnly {
            let starts = Set(
                graphicSignals(profile, beats: false)
                    + EditTimelineEngine.clipPlacements(in: clips).map(\.timelineStart))
            for t in starts.sorted() where result.count < 40 && t + 0.5 < totalDuration {
                guard !result.contains(where: { abs($0.start - t) < 2 }) else { continue }
                let speaker = cues.first(where: { $0.startTime >= t && $0.startTime < t + 1.5 })?.graphicSpeaker
                var g = GraphicLayer(
                    speaker == nil ? .particles : .lower, start: t,
                    duration: min(speaker == nil ? 0.8 : 2, totalDuration - t), text: speaker ?? "")
                if speaker == nil { g.opacity = 0.55 }
                result.append(g)
            }
        }
        return result.filter { g in !graphicLayers.contains { $0.kind == g.kind && abs($0.start - g.start) < 0.05 } }
            .sorted { $0.start < $1.start }
    }
}
