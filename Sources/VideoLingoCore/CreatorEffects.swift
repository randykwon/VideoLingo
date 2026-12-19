import Foundation

// MARK: - 3단계 콘텐츠 제작: 자동 줌인·줌아웃 · 움직이는 스티커
// 둘 다 이미 있는 렌더러를 씁니다: 줌은 클립 키프레임(미리보기·내보내기 공용), 스티커는 추적 부착물(trackedAttachments).

/// 대사에서 강조 지점(느낌표·강조어·웃음·질문)과 화자 전환을 찾아 클립 키프레임으로 줌인·줌아웃을 넣습니다.
public enum AutoZoomPlanner {
    public enum Style: String, CaseIterable, Identifiable, Sendable {
        case punch
        case smooth
        case variety

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .punch: "펀치 줌"
            case .smooth: "부드러운 줌"
            case .variety: "예능 줌"
            }
        }

        public var detail: String {
            switch self {
            case .punch: "강조하는 순간 빠르게 1.18배로 들어갔다 나옵니다. 쇼츠·토크에 맞습니다."
            case .smooth: "1.1배로 천천히 밀고 들어갑니다. 인터뷰·브이로그에 맞습니다."
            case .variety: "1.32배로 튀듯 들어가며 살짝 기울어집니다. 웃음·리액션에 맞습니다."
            }
        }

        var scale: Double { switch self { case .punch: 1.18; case .smooth: 1.10; case .variety: 1.32 } }
        var attack: Double { switch self { case .punch: 0.12; case .smooth: 0.6; case .variety: 0.08 } }
        var hold: Double { switch self { case .punch: 0.9; case .smooth: 1.6; case .variety: 0.6 } }
        var release: Double { switch self { case .punch: 0.25; case .smooth: 0.8; case .variety: 0.2 } }
        var tilt: Double { self == .variety ? -1.5 : 0 }
        var inEasing: KeyframeEasing { self == .smooth ? .easeInOut : .easeOut }
    }

    public struct Options: Sendable {
        public var style: Style
        /// 강조 줌 사이 최소 간격(초).
        public var minimumGap: TimeInterval
        /// 1분당 최대 줌 수.
        public var perMinute: Double
        /// 화자가 바뀌는 컷에서 살짝 당겨 있다가 풀어 주는 줌아웃.
        public var zoomOutOnSpeakerChange: Bool
        /// 이미 키프레임이 있는 클립도 덮어쓸지.
        public var replaceExisting: Bool

        public init(style: Style = .punch, minimumGap: TimeInterval = 3, perMinute: Double = 8,
                    zoomOutOnSpeakerChange: Bool = true, replaceExisting: Bool = false) {
            self.style = style
            self.minimumGap = minimumGap
            self.perMinute = perMinute
            self.zoomOutOnSpeakerChange = zoomOutOnSpeakerChange
            self.replaceExisting = replaceExisting
        }
    }

    public enum MomentKind: String, Sendable {
        case emphasis, laugh, question, speakerChange

        public var title: String {
            switch self {
            case .emphasis: "강조"
            case .laugh: "웃음"
            case .question: "질문"
            case .speakerChange: "화자 전환"
            }
        }
    }

    public struct Moment: Sendable, Equatable {
        public var time: TimeInterval
        public var kind: MomentKind
        public var score: Double
        public var text: String
    }

    public struct Result: Sendable {
        public var project: VideoEditProject
        public var zoomIns: [Moment]
        public var zoomOuts: [Moment]
        public var skippedClips: Int
    }

    static let emphasisWords = ["진짜", "정말", "대박", "완전", "최고", "절대", "핵심", "중요", "드디어", "충격", "미쳤", "헐", "와 ", "와!", "놀라",
                                "엄청", "무조건", "반드시", "꼭 ", "역대", "처음", "비밀", "really", "amazing", "never", "best"]
    static let laughWords = ["ㅋㅋ", "ㅎㅎ", "하하", "웃음", "(웃음)", "lol", "haha"]

    /// 보이는 첫 자막 트랙에서 강조 지점을 찾습니다(타임라인 초).
    public static func moments(in project: VideoEditProject) -> [Moment] {
        let track = project.subtitleTracks.first(where: { $0.isVisible && !$0.cues.isEmpty }) ?? project.subtitleTracks.first
        let cues = (track?.cues ?? []).sorted { $0.startTime < $1.startTime }
        var out: [Moment] = []
        var lastSpeaker: String?
        for cue in cues {
            let text = cue.text.replacingOccurrences(of: "\n", with: " ")
            let lower = text.lowercased()
            let length = max(0.2, cue.endTime - cue.startTime)
            // 강조어는 말이 시작되고 조금 뒤에 나오는 경우가 많아 앞 20% 지점(최대 0.4초)에 맞춥니다.
            let hit = cue.startTime + min(0.4, length * 0.2)
            var score = 0.0
            var kind = MomentKind.emphasis
            score += Double(min(2, text.filter { $0 == "!" || $0 == "！" }.count)) * 1.5
            score += Double(min(2, emphasisWords.filter { lower.contains($0) }.count)) * 1.0
            if laughWords.contains(where: { lower.contains($0) }) {
                score += 2
                kind = .laugh
            }
            if text.contains("?") || text.contains("？") {
                score += 0.8
                if kind != .laugh { kind = .question }
            }
            if text.range(of: #"\d+\s*(%|퍼센트|배|억|만|원|명|위|초)"#, options: .regularExpression) != nil { score += 1 }
            if score >= 1.5 {
                out.append(Moment(time: hit, kind: kind == .question && score >= 2.5 ? .emphasis : kind, score: score, text: text))
            }
            if let speaker = cue.speaker, !speaker.isEmpty {
                if let last = lastSpeaker, last != speaker {
                    out.append(Moment(time: cue.startTime, kind: .speakerChange, score: 1.2, text: "\(speaker): " + text))
                }
                lastSpeaker = speaker
            }
        }
        return out
    }

    public static func plan(project: VideoEditProject, options: Options = Options()) -> Result {
        let total = project.totalDuration
        let all = moments(in: project)
        let budget = max(1, Int((total / 60 * options.perMinute).rounded(.up)))
        // 점수 높은 순으로 간격을 지키며 고릅니다.
        var chosen: [Moment] = []
        for m in all.filter({ $0.kind != .speakerChange }).sorted(by: { $0.score > $1.score }) {
            guard chosen.count < budget else { break }
            if chosen.allSatisfy({ abs($0.time - m.time) >= options.minimumGap }) { chosen.append(m) }
        }
        let outs = options.zoomOutOnSpeakerChange ? all.filter { $0.kind == .speakerChange } : []

        // 클립별로 모읍니다.
        var placements: [(start: Double, end: Double)] = []
        var cursor = 0.0
        for clip in project.clips {
            placements.append((cursor, cursor + clip.effectiveDuration))
            cursor += clip.effectiveDuration
        }
        var next = project
        var usedIns: [Moment] = [], usedOuts: [Moment] = []
        var skipped = 0
        for (i, clip) in project.clips.enumerated() {
            let p = placements[i]
            let d = p.end - p.start
            let ins = chosen.filter { $0.time >= p.start && $0.time < p.end }.sorted { $0.time < $1.time }
            // 화자 전환 줌아웃은 컷 바로 그 클립의 시작에서만(중간에서 갑자기 당겨지지 않게).
            let out = outs.first { abs($0.time - p.start) < 0.6 }
            guard !ins.isEmpty || out != nil else { continue }
            guard d >= 1.0, clip.freezeFrame == nil, options.replaceExisting || clip.keyframes.isEmpty else {
                skipped += 1
                continue
            }
            let built = keyframes(duration: d, zoomIns: ins.map { $0.time - p.start }, zoomOutAtStart: out != nil, style: options.style)
            guard !built.keyframes.isEmpty else { continue }
            next.clips[i].keyframes = built.keyframes
            usedIns.append(contentsOf: ins.enumerated().filter { built.usedIns.contains($0.offset) }.map(\.element))
            if built.usedOut, let out { usedOuts.append(out) }
        }
        return Result(project: next, zoomIns: usedIns, zoomOuts: usedOuts, skippedClips: skipped)
    }

    /// 한 클립(길이 d초) 안의 줌 키프레임. 겹치는 줌은 건너뜁니다.
    static func keyframes(duration d: Double, zoomIns: [Double], zoomOutAtStart: Bool, style: Style)
        -> (keyframes: [ClipTransformKeyframe], usedIns: Set<Int>, usedOut: Bool) {
        var points: [(t: Double, scale: Double, tilt: Double, easing: KeyframeEasing)] = []
        var busyUntil = 0.0
        var usedOut = false
        let lift = -0.03   // 얼굴이 위쪽에 있는 경우가 많아 창을 살짝 올립니다.
        if zoomOutAtStart {
            let reveal = min(1.2, d * 0.6)
            points.append((0, 1.15, 0, .linear))
            points.append((reveal, 1.0, 0, .easeOut))
            busyUntil = reveal + 0.3
            usedOut = true
        } else {
            points.append((0, 1.0, 0, .linear))
        }
        var used = Set<Int>()
        for (i, t) in zoomIns.enumerated() {
            let start = t - style.attack
            let peakEnd = t + style.hold
            let end = peakEnd + style.release
            guard start >= busyUntil, end <= d - 0.05 || peakEnd <= d else { continue }
            points.append((max(0, start), 1.0, 0, .linear))
            points.append((t, style.scale, style.tilt, style.inEasing))
            if style == .variety {
                points.append((min(d, t + 0.12), style.scale - 0.04, 0, .easeOut))
            }
            points.append((min(d, peakEnd), style.scale - (style == .variety ? 0.04 : 0), 0, .linear))
            if end <= d {
                points.append((end, 1.0, 0, .easeInOut))
            }
            busyUntil = end + 0.2
            used.insert(i)
        }
        guard used.count > 0 || usedOut else { return ([], [], false) }
        if let last = points.last, last.t < d - 1e-3 { points.append((d, last.scale, 0, .linear)) }
        let frames = points.map { p in
            ClipTransformKeyframe(normalizedTime: p.t / d, scale: p.scale, offsetY: p.scale > 1.001 ? lift : 0,
                                  rotationDegrees: p.tilt, easing: p.easing)
        }
        return (frames, used, usedOut)
    }
}

/// 예능·쇼츠용 스티커와 움직임. 추적 부착물의 위치·크기 점으로 움직임을 만들어 미리보기·내보내기에 그대로 그려집니다.
public enum StickerLibrary {
    public enum Animation: String, CaseIterable, Identifiable, Sendable {
        case pop, bounce, shake, float, slideIn, heartbeat

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .pop: "팡 튀어나오기"
            case .bounce: "통통 튀기"
            case .shake: "부르르 떨기"
            case .float: "둥실 떠 있기"
            case .slideIn: "옆에서 밀려 들어오기"
            case .heartbeat: "두근두근"
            }
        }
    }

    public struct Preset: Identifiable, Sendable, Equatable {
        public let id: String
        public let title: String
        public let emoji: String?
        public let text: String?
        public let animation: Animation
        /// 함께 넣을 내장 효과음 이름(whoosh·pop·ding·boom…).
        public let sound: String?

        public var isText: Bool { text != nil }
        public var label: String { emoji ?? text ?? "" }
    }

    public static let catalog: [Preset] = [
        Preset(id: "fire", title: "불꽃", emoji: "🔥", text: nil, animation: .heartbeat, sound: "boom"),
        Preset(id: "clap", title: "박수", emoji: "👏", text: nil, animation: .shake, sound: "pop"),
        Preset(id: "lol", title: "빵 터짐", emoji: "😂", text: nil, animation: .bounce, sound: "pop"),
        Preset(id: "shock", title: "충격", emoji: "😱", text: nil, animation: .shake, sound: "boom"),
        Preset(id: "heart", title: "하트", emoji: "❤️", text: nil, animation: .heartbeat, sound: "ding"),
        Preset(id: "like", title: "좋아요", emoji: "👍", text: nil, animation: .pop, sound: "pop"),
        Preset(id: "star", title: "반짝", emoji: "✨", text: nil, animation: .float, sound: "ding"),
        Preset(id: "idea", title: "아이디어", emoji: "💡", text: nil, animation: .pop, sound: "ding"),
        Preset(id: "point", title: "여기", emoji: "👉", text: nil, animation: .slideIn, sound: "whoosh"),
        Preset(id: "hundred", title: "100점", emoji: "💯", text: nil, animation: .pop, sound: "ding"),
        Preset(id: "what", title: "물음표", emoji: "❓", text: nil, animation: .bounce, sound: "beep"),
        Preset(id: "alert", title: "느낌표", emoji: "‼️", text: nil, animation: .shake, sound: "beep"),
        Preset(id: "kk", title: "ㅋㅋㅋ", emoji: nil, text: "ㅋㅋㅋㅋ", animation: .bounce, sound: "pop"),
        Preset(id: "huk", title: "헉!", emoji: nil, text: "헉!", animation: .shake, sound: "boom"),
        Preset(id: "daebak", title: "대박", emoji: nil, text: "대박 👍", animation: .pop, sound: "ding"),
        Preset(id: "tip", title: "꿀팁", emoji: nil, text: "🍯 꿀팁", animation: .slideIn, sound: "whoosh"),
        Preset(id: "real", title: "실화?", emoji: nil, text: "이거 실화?", animation: .float, sound: "glitch"),
        Preset(id: "sub", title: "구독", emoji: nil, text: "구독 ❤️ 좋아요", animation: .heartbeat, sound: "ding"),
    ]

    /// 움직임을 위치·크기 점으로 만듭니다(초당 약 20점, 긴 스티커는 반복 부분만 촘촘히).
    public static func points(_ animation: Animation, start: TimeInterval, duration: TimeInterval,
                              x: Double, y: Double, scale: Double = 1) -> [MotionTrackPoint] {
        let d = max(0.4, duration)
        let step = d > 12 ? 0.1 : 0.05
        let popIn = 0.16, settle = 0.12, popOut = 0.15
        var out: [MotionTrackPoint] = []
        // 튀어나오는 정점(popIn)을 꼭 샘플해 1.25배가 빠지지 않게 합니다.
        var times = Array(stride(from: 0.0, through: d + 1e-9, by: step))
        if popIn < d { times.append(popIn) }
        times.sort()
        for t in times {
            var px = x, py = y, s = scale
            // 공통: 끝날 때 작아지며 사라집니다.
            let exit = t > d - popOut ? max(0.2, (d - t) / popOut) : 1
            switch animation {
            case .pop, .bounce, .shake, .heartbeat:
                if t < popIn {
                    s = scale * (0.2 + 1.05 * (t / popIn))          // 0.2 → 1.25
                } else if t < popIn + settle {
                    s = scale * (1.25 - 0.25 * ((t - popIn) / settle))
                }
                if animation == .bounce, t >= popIn {
                    py = y - 0.035 * abs(sin((t - popIn) * .pi / 0.6))
                }
                if animation == .shake, t >= popIn, t < popIn + 0.7 {
                    px = x + 0.012 * sin((t - popIn) * 2 * .pi * 12) * (1 - (t - popIn) / 0.7)
                }
                if animation == .heartbeat, t >= popIn + settle {
                    let phase = (t - popIn - settle).truncatingRemainder(dividingBy: 0.8) / 0.8
                    s = scale * (1 + 0.18 * max(0, sin(phase * 2 * .pi)))
                }
            case .float:
                s = scale * min(1, 0.6 + t / 0.4)
                py = y - 0.015 * sin(t * 2 * .pi / 2.0)
            case .slideIn:
                let k = min(1, t / 0.35)
                let eased = 1 - (1 - k) * (1 - k) * (1 - k)
                px = 1.0 + (x - 1.0) * eased
            }
            out.append(MotionTrackPoint(time: start + t, x: px, y: py, scale: s * exit))
        }
        if let last = out.last, last.time < start + d - 1e-6 {
            out.append(MotionTrackPoint(time: start + d, x: x, y: y, scale: 0.2))
        }
        return out
    }

    /// 화면 위치 이름 → 정규화 좌표.
    public static func spot(_ id: String) -> (x: Double, y: Double) {
        switch id {
        case "topLeft": (0.22, 0.28)
        case "center": (0.5, 0.45)
        case "bottomRight": (0.78, 0.66)
        case "bottomLeft": (0.22, 0.66)
        default: (0.78, 0.28)
        }
    }

    public static func attachment(_ preset: Preset, animation: Animation? = nil, start: TimeInterval, duration: TimeInterval,
                                  x: Double = 0.78, y: Double = 0.3, scale: Double = 1) -> MotionTrackedAttachment {
        MotionTrackedAttachment(
            kind: preset.isText ? .text : .sticker,
            text: preset.text ?? "",
            stickerEmoji: preset.emoji ?? "",
            startTime: start,
            endTime: start + max(0.4, duration),
            fontSize: 30,
            points: points(animation ?? preset.animation, start: start, duration: duration, x: x, y: y, scale: scale)
        )
    }
}
