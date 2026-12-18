import Foundation

// MARK: - 영상 클립 전환 효과 (Video Transitions) 모델 & FFmpeg xfade 엔진

/// 영상 전환 효과 카테고리입니다.
public enum VideoTransitionCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case fade
    case wipe
    case slide
    case geometric
    case dynamic

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fade: "페이드"
        case .wipe: "와이프"
        case .slide: "밀기"
        case .geometric: "도형"
        case .dynamic: "특수"
        }
    }
}

/// 클립과 클립 사이(또는 클립 진입 시) 적용하는 영상 전환 효과 종류입니다.
public enum VideoTransitionType: String, Codable, Sendable, CaseIterable, Identifiable {
    case none
    // 페이드 · 빛
    case crossDissolve
    case fadeToBlack
    case fadeToWhite
    case fadeGrays
    case distance
    case hBlur
    // 와이프 · 방향
    case wipeLeft
    case wipeRight
    case wipeUp
    case wipeDown
    case wipeDiagonalTL
    case wipeDiagonalBR
    case smoothLeft
    case smoothRight
    // 슬라이드 · 밀기
    case slideLeft
    case slideRight
    case slideUp
    case slideDown
    // 도형 · 개폐
    case circleOpen
    case circleClose
    case circleCrop
    case rectCrop
    case radial
    case horzOpen
    case vertOpen
    // 다이내믹 · 특수
    case zoomIn
    case pixelize
    case dissolve
    case squeezeH
    case squeezeV

    public var id: String { rawValue }

    public var category: VideoTransitionCategory {
        switch self {
        case .none, .crossDissolve, .fadeToBlack, .fadeToWhite, .fadeGrays, .distance, .hBlur:
            return .fade
        case .wipeLeft, .wipeRight, .wipeUp, .wipeDown, .wipeDiagonalTL, .wipeDiagonalBR, .smoothLeft, .smoothRight:
            return .wipe
        case .slideLeft, .slideRight, .slideUp, .slideDown:
            return .slide
        case .circleOpen, .circleClose, .circleCrop, .rectCrop, .radial, .horzOpen, .vertOpen:
            return .geometric
        case .zoomIn, .pixelize, .dissolve, .squeezeH, .squeezeV:
            return .dynamic
        }
    }

    public var title: String {
        switch self {
        case .none: "없음 (컷)"
        case .crossDissolve: "크로스 디졸브"
        case .fadeToBlack: "암전 (블랙)"
        case .fadeToWhite: "화이트 플래시"
        case .fadeGrays: "흑백 페이드"
        case .distance: "컬러 디졸브"
        case .hBlur: "모션 블러 전환"
        case .wipeLeft: "왼쪽 와이프"
        case .wipeRight: "오른쪽 와이프"
        case .wipeUp: "위로 와이프"
        case .wipeDown: "아래로 와이프"
        case .wipeDiagonalTL: "대각선 좌상 와이프"
        case .wipeDiagonalBR: "대각선 우하 와이프"
        case .smoothLeft: "부드러운 왼쪽 와이프"
        case .smoothRight: "부드러운 오른쪽 와이프"
        case .slideLeft: "왼쪽 밀기"
        case .slideRight: "오른쪽 밀기"
        case .slideUp: "위로 밀기"
        case .slideDown: "아래로 밀기"
        case .circleOpen: "원형 열기"
        case .circleClose: "원형 닫기"
        case .circleCrop: "아이리스 원형 크롭"
        case .rectCrop: "사각 프레임 크롭"
        case .radial: "시계 회전 와이프"
        case .horzOpen: "커튼 가로 열기"
        case .vertOpen: "셔터 세로 열기"
        case .zoomIn: "줌 인 전환"
        case .pixelize: "픽셀 모자이크"
        case .dissolve: "스파클 디졸브"
        case .squeezeH: "가로 압축 전환"
        case .squeezeV: "세로 압축 전환"
        }
    }

    public var shortTitle: String {
        switch self {
        case .none: "컷"
        case .crossDissolve: "디졸브"
        case .fadeToBlack: "암전"
        case .fadeToWhite: "화이트"
        case .fadeGrays: "흑백페이드"
        case .distance: "컬러디졸브"
        case .hBlur: "모션블러"
        case .wipeLeft: "와이프←"
        case .wipeRight: "와이프→"
        case .wipeUp: "와이프↑"
        case .wipeDown: "와이프↓"
        case .wipeDiagonalTL: "대각선↖"
        case .wipeDiagonalBR: "대각선↘"
        case .smoothLeft: "소프트←"
        case .smoothRight: "소프트→"
        case .slideLeft: "밀기←"
        case .slideRight: "밀기→"
        case .slideUp: "밀기↑"
        case .slideDown: "밀기↓"
        case .circleOpen: "원형열기"
        case .circleClose: "원형닫기"
        case .circleCrop: "아이리스"
        case .rectCrop: "사각크롭"
        case .radial: "시계회전"
        case .horzOpen: "커튼열기"
        case .vertOpen: "셔터열기"
        case .zoomIn: "줌인"
        case .pixelize: "모자이크"
        case .dissolve: "스파클"
        case .squeezeH: "가로압축"
        case .squeezeV: "세로압축"
        }
    }

    public var symbol: String {
        switch self {
        case .none: "scissors"
        case .crossDissolve: "circle.lefthalf.filled"
        case .fadeToBlack: "moon.fill"
        case .fadeToWhite: "sun.max.fill"
        case .fadeGrays: "circle.righthalf.filled"
        case .distance: "paintpalette"
        case .hBlur: "wind"
        case .wipeLeft: "arrow.left.to.line"
        case .wipeRight: "arrow.right.to.line"
        case .wipeUp: "arrow.up.to.line"
        case .wipeDown: "arrow.down.to.line"
        case .wipeDiagonalTL: "arrow.up.left"
        case .wipeDiagonalBR: "arrow.down.right"
        case .smoothLeft: "chevron.left.2"
        case .smoothRight: "chevron.right.2"
        case .slideLeft: "rectangle.lefthalf.inset.filled.arrow.left"
        case .slideRight: "rectangle.righthalf.inset.filled.arrow.right"
        case .slideUp: "rectangle.tophalf.inset.filled"
        case .slideDown: "rectangle.bottomhalf.inset.filled"
        case .circleOpen: "circle.circle"
        case .circleClose: "circle.inset.filled"
        case .circleCrop: "camera.aperture"
        case .rectCrop: "rectangle.center.inset.filled"
        case .radial: "clock.arrow.circlepath"
        case .horzOpen: "rectangle.split.2x1"
        case .vertOpen: "rectangle.split.1x2"
        case .zoomIn: "plus.magnifyingglass"
        case .pixelize: "square.grid.3x3.fill"
        case .dissolve: "sparkles"
        case .squeezeH: "arrow.left.and.right.righttriangle.left.righttriangle.right"
        case .squeezeV: "arrow.up.and.down.righttriangle.up.righttriangle.down"
        }
    }

    /// FFmpeg `xfade` 필터의 공식 transition 이름입니다.
    public var ffmpegXfadeName: String? {
        switch self {
        case .none: nil
        case .crossDissolve: "fade"
        case .fadeToBlack: "fadeblack"
        case .fadeToWhite: "fadewhite"
        case .fadeGrays: "fadegrays"
        case .distance: "distance"
        case .hBlur: "hblur"
        case .wipeLeft: "wipeleft"
        case .wipeRight: "wiperight"
        case .wipeUp: "wipeup"
        case .wipeDown: "wipedown"
        case .wipeDiagonalTL: "wipetl"
        case .wipeDiagonalBR: "wipebr"
        case .smoothLeft: "smoothleft"
        case .smoothRight: "smoothright"
        case .slideLeft: "slideleft"
        case .slideRight: "slideright"
        case .slideUp: "slideup"
        case .slideDown: "slidedown"
        case .circleOpen: "circleopen"
        case .circleClose: "circleclose"
        case .circleCrop: "circlecrop"
        case .rectCrop: "rectcrop"
        case .radial: "radial"
        case .horzOpen: "horzopen"
        case .vertOpen: "vertopen"
        case .zoomIn: "zoomin"
        case .pixelize: "pixelize"
        case .dissolve: "dissolve"
        case .squeezeH: "squeezeh"
        case .squeezeV: "squeezev"
        }
    }
}

/// 개별 클립의 진입 전환 효과 설정입니다.
public struct VideoClipTransition: Codable, Sendable, Equatable, Hashable {
    public var type: VideoTransitionType
    /// 전환 길이(초, 0.2 ~ 2.0, 기본 0.6).
    public var duration: TimeInterval

    public init(type: VideoTransitionType = .none, duration: TimeInterval = 0.6) {
        self.type = type
        self.duration = min(2.0, max(0.2, duration.isFinite ? duration : 0.6))
    }

    public var isActive: Bool {
        type != .none && duration >= 0.15
    }
}

/// 특정 타임라인 시각 `time`에서의 실시간 영상 전환 프리뷰 상태입니다.
public struct ActiveTransitionPreviewState: Sendable, Equatable {
    public let type: VideoTransitionType
    /// 0.0 (전환 시작) → 0.5 (경계 정중앙) → 1.0 (전환 완료).
    public let progress: Double
    /// 0.0 → 1.0(정중앙) → 0.0 형태의 전환 강도 곡선.
    public var intensity: Double {
        let clamped = min(1.0, max(0.0, progress))
        return clamped <= 0.5 ? (clamped * 2.0) : ((1.0 - clamped) * 2.0)
    }

    public init(type: VideoTransitionType, progress: Double) {
        self.type = type
        self.progress = min(1.0, max(0.0, progress))
    }
}

public enum VideoTransitionEngine {

    /// 현재 타임라인 시각 `time`이 클립 전환 효과 구간 안에 있으면 프리뷰 상태를 반환합니다.
    public static func activePreviewState(
        placements: [TimelineClipPlacement],
        at time: TimeInterval
    ) -> ActiveTransitionPreviewState? {
        for (idx, p) in placements.enumerated() {
            let tr = p.clip.transitionIn
            guard tr.isActive else { continue }
            let half = min(tr.duration * 0.5, p.clip.effectiveDuration * 0.45)
            guard half >= 0.05 else { continue }

            if idx == 0 {
                // 첫 클립 진입 페이드: [0 ... tr.duration]
                let dur = min(tr.duration, p.clip.effectiveDuration * 0.5)
                if time >= 0 && time <= dur {
                    let progress = 0.5 + 0.5 * (time / max(0.05, dur))
                    return ActiveTransitionPreviewState(type: tr.type, progress: progress)
                }
            } else {
                // 클립 경계 기준 좌우 대칭 [boundary - half ... boundary + half]
                let prevDur = placements[idx - 1].clip.effectiveDuration
                let safeHalf = min(half, prevDur * 0.45)
                let start = p.timelineStart - safeHalf
                let end = p.timelineStart + safeHalf
                if time >= start && time <= end {
                    let progress = (time - start) / max(0.05, end - start)
                    return ActiveTransitionPreviewState(type: tr.type, progress: progress)
                }
            }
        }
        return nil
    }

    /// 다중 클립 FFmpeg 병합 시 `xfade`(비디오) + `acrossfade`(오디오) `filter_complex`를 생성합니다.
    /// - Parameters:
    ///   - clipDurations: 각 클립의 실효 길이(초) 배열 (최소 2개 이상)
    ///   - transitions: 각 클립의 `transitionIn` 배열 (clipDurations와 동일 길이)
    ///   - hasAudio: 모든 클립에 오디오 스트림이 있는지 여부
    /// - Returns: filter_complex 문자열 및 최종 비디오/오디오 라벨
    public static func buildFFmpegXfadeGraph(
        clipDurations: [TimeInterval],
        transitions: [VideoClipTransition],
        hasAudio: Bool
    ) -> (filterComplex: String, videoLabel: String, audioLabel: String?)? {
        guard clipDurations.count >= 2, clipDurations.count == transitions.count else { return nil }
        guard transitions.dropFirst().contains(where: { $0.isActive }) else { return nil }

        var parts: [String] = []
        // 각 입력 클립을 안정적인 fps/포맷/타임베이스로 정규화
        for i in clipDurations.indices {
            parts.append("[\(i):v]settb=AVTB,fps=30,format=yuv420p[xv\(i)]")
            if hasAudio {
                parts.append("[\(i):a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo[xa\(i)]")
            }
        }

        var currentV = "xv0"
        var currentA = "xa0"
        var runningDuration = max(0.2, clipDurations[0])

        for i in 1..<clipDurations.count {
            let tr = transitions[i]
            let nextDur = max(0.2, clipDurations[i])
            let xfadeName = tr.type.ffmpegXfadeName ?? "fade"
            let rawDur = tr.isActive ? tr.duration : 0.04
            let safeDur = min(rawDur, min(runningDuration * 0.45, nextDur * 0.45))
            let offset = max(0.0, runningDuration - safeDur)

            let outV = "xfv\(i)"
            let durStr = String(format: "%.3f", max(0.02, safeDur))
            let offStr = String(format: "%.3f", offset)
            parts.append("[\(currentV)][xv\(i)]xfade=transition=\(xfadeName):duration=\(durStr):offset=\(offStr)[\(outV)]")
            currentV = outV

            if hasAudio {
                let outA = "xfa\(i)"
                parts.append("[\(currentA)][xa\(i)]acrossfade=d=\(durStr):c1=tri:c2=tri[\(outA)]")
                currentA = outA
            }

            runningDuration = runningDuration + nextDur - safeDur
        }

        return (parts.joined(separator: ";"), currentV, hasAudio ? currentA : nil)
    }
}

/// V1의 두 클립이 맞닿는 쪽만 변경합니다. 길이는 양쪽을 합친 전환 시간입니다.
public enum ClipAudioTransition: String, CaseIterable, Sendable {
    case fade = "줄였다 키우기 · 무음"
    case dip = "줄였다 키우기 · 30%"
    case cross = "크로스페이드"
    case lead = "J컷 · 다음 소리 먼저"
    case tail = "L컷 · 앞 소리 연장"
    case fadeOut = "앞 소리만 줄이기"
    case fadeIn = "다음 소리만 키우기"
    case off = "음향 전환 해제"

    public static func current(_ left: VideoClipSegment, _ right: VideoClipSegment) -> (type: Self, duration: Double) {
        let lead = right.audioLeadIn, tail = left.audioTailOut
        if lead > 0 || tail > 0 { return (lead > 0 && tail > 0 ? .cross : lead > 0 ? .lead : .tail, lead + tail) }
        let a = left.fadeOutDuration, b = right.fadeInDuration
        if a > 0 && b > 0 { return ((left.fadeOutFloor ?? 0) > 0 ? .dip : .fade, a + b) }
        return (a > 0 ? .fadeOut : b > 0 ? .fadeIn : .off, a + b)
    }

    /// 양쪽의 사용 가능한 오디오 여유를 독립적으로 계산합니다.
    public static func capacity(_ left: VideoClipSegment, _ right: VideoClipSegment) -> (lead: Double, tail: Double) {
        guard left.detachedAudioID == nil, right.detachedAudioID == nil,
              abs(left.playbackRate - 1) < 0.005, abs(right.playbackRate - 1) < 0.005 else { return (0,0) }
        return (min(right.headHandle, left.effectiveDuration * 0.4), min(left.tailHandle, right.effectiveDuration * 0.4))
    }

    @discardableResult
    public func apply(to clips: inout [VideoClipSegment], at i: Int, duration: Double) -> Bool {
        guard i > 0, clips.indices.contains(i), duration.isFinite else { return false }
        var left = clips[i-1], right = clips[i]
        let seconds = min(6, max(0.05, duration))
        left.fadeOutDuration = 0
        right.fadeInDuration = 0
        left.fadeOutFloor = nil
        right.fadeInFloor = nil
        left.audioTailOut = 0
        right.audioLeadIn = 0
        let capacity = Self.capacity(left, right)
        let a = min(seconds / 2, left.effectiveDuration * 0.45)
        let b = min(seconds / 2, right.effectiveDuration * 0.45)
        var fallback = false
        switch self {
        case .off: break
        case .fade, .dip:
            left.fadeOutDuration = a
            right.fadeInDuration = b
            if self == .dip { left.fadeOutFloor = 0.3; right.fadeInFloor = 0.3 }
        case .fadeOut: left.fadeOutDuration = min(seconds, left.effectiveDuration * 0.45)
        case .fadeIn: right.fadeInDuration = min(seconds, right.effectiveDuration * 0.45)
        case .cross, .lead, .tail:
            let lead = self == .tail ? 0 : min(capacity.lead, self == .lead ? seconds : seconds / 2)
            let tail = self == .lead ? 0 : min(capacity.tail, seconds - lead)
            right.audioLeadIn = self == .cross ? min(capacity.lead, seconds - tail) : lead
            left.audioTailOut = tail
            if right.audioLeadIn + left.audioTailOut < 0.01 {
                left.audioTailOut = 0
                right.audioLeadIn = 0
                left.fadeOutDuration = a
                right.fadeInDuration = b
                fallback = true
            }
        }
        clips[i-1] = left
        clips[i] = right
        return fallback
    }
}

extension VideoClipSegment {
    public var hasAudioEnvelope: Bool {
        fadeInDuration > 0 || fadeOutDuration > 0 || audioLeadIn > 0 || audioTailOut > 0
    }
    public var effectiveFadeIn: Double { min(fadeInDuration, effectiveDuration * 0.45) }
    public var effectiveFadeOut: Double { min(fadeOutDuration, effectiveDuration * 0.45) }
    public var incomingGain: Double { min(1, max(0, fadeInFloor ?? 0)) }
    public var outgoingGain: Double { min(1, max(0, fadeOutFloor ?? 0)) }
}

extension VideoTransitionEngine {
    /// 음향 전환이 지정된 경우 화면과 소리의 겹침 길이를 분리합니다.
    /// 화면은 경계 양쪽의 끝 프레임을 연장하고 소리는 원본 여유만 겹쳐 V1 시간을 유지합니다.
    public static func joinedGraph(clips: [VideoClipSegment], splits: [(lead: Double, tail: Double)])
        -> (filterComplex: String, videoLabel: String, audioLabel: String?)? {
        guard clips.count > 1, clips.count == splits.count, clips.contains(where: \.hasAudioEnvelope),
              clips.dropFirst().contains(where: { $0.transitionIn.isActive }) ||
              splits.contains(where: { $0.lead + $0.tail > 0 }) else { return nil }
        var parts = [String]()
        func sec(_ n: Double) -> String { String(format: "%.6f", n) }
        func half(_ i: Int) -> Double {
            guard i > 0, i < clips.count, clips[i].transitionIn.isActive else { return 0 }
            return min(clips[i].transitionIn.duration / 2, clips[i-1].effectiveDuration * 0.45, clips[i].effectiveDuration * 0.45)
        }
        for (i, clip) in clips.enumerated() {
            let length = clip.effectiveDuration
            let audio = sec(length + splits[i].lead + splits[i].tail)
            parts.append("[\(i):v]fps=30,format=yuv420p,trim=duration=\(sec(length)),setpts=PTS-STARTPTS,tpad=start_mode=clone:start_duration=\(sec(half(i))):stop_mode=clone:stop_duration=\(sec(half(i+1))),settb=AVTB[v\(i)]")
            parts.append("[\(i):a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,apad,atrim=duration=\(audio),asetpts=PTS-STARTPTS[a\(i)]")
        }
        var v = "v0", a = "a0", cursor = clips[0].effectiveDuration
        for i in 1..<clips.count {
            let join = half(i)
            let visual = join > 0
                ? "xfade=transition=\(clips[i].transitionIn.type.ffmpegXfadeName ?? "fade"):duration=\(sec(2 * join)):offset=\(sec(cursor - join))"
                : "concat=n=2:v=1:a=0"
            parts.append("[\(v)][v\(i)]\(visual)[outv\(i)]")
            let overlap = splits[i-1].tail + splits[i].lead
            let sound = overlap > 0.001 ? "acrossfade=d=\(sec(overlap)):c1=tri:c2=tri" : "concat=n=2:v=0:a=1"
            parts.append("[\(a)][a\(i)]\(sound)[outa\(i)]")
            v = "outv\(i)"
            a = "outa\(i)"
            cursor += clips[i].effectiveDuration
        }
        return (parts.joined(separator: ";"), v, a)
    }
}

extension VideoClipSegment {
    public func monitorGain(at offset: Double) -> Double {
        guard !isMuted, detachedAudioID == nil else { return 0 }
        let gain = min(1, max(0, volume))
        if effectiveFadeIn > 0, offset < effectiveFadeIn {
            return gain * (incomingGain + (1 - incomingGain) * max(0, offset) / effectiveFadeIn)
        }
        if effectiveFadeOut > 0, effectiveDuration - offset < effectiveFadeOut {
            return gain * (outgoingGain + (1 - outgoingGain) * max(0, effectiveDuration - offset) / effectiveFadeOut)
        }
        return gain
    }
}

/// LLM에는 컷 번호만 노출하며 실제 클립 순서, 소스와 길이는 변경할 수 없습니다.
public enum AITransitionPlanner {
    public struct Options: Sendable {
        public var video = true
        public var audio = true
        public var preserve = true
        public init() {}
    }

    public struct Choice: Decodable, Sendable {
        public let cut: Int
        public let video: VideoTransitionType
        public let videoMS: Int
        public let audio: Sound
        public let audioMS: Int
    }

    public enum Sound: String, Decodable, Sendable, CaseIterable {
        case off, fade, dip, cross, lead, tail, fadeOut, fadeIn
        var effect: ClipAudioTransition {
            switch self {
            case .off: .off
            case .fade: .fade
            case .dip: .dip
            case .cross: .cross
            case .lead: .lead
            case .tail: .tail
            case .fadeOut: .fadeOut
            case .fadeIn: .fadeIn
            }
        }
    }

    public struct Result: Sendable {
        public let clips: [VideoClipSegment]
        public let videoCount: Int
        public let audioCount: Int
        public let fallbackCount: Int
    }

    public static func available(_ left: VideoClipSegment, _ right: VideoClipSegment,
                                 options: Options) -> (video: Bool, audio: Bool) {
        let video = options.video && (!options.preserve || !right.transitionIn.isActive)
            && min(left.effectiveDuration, right.effectiveDuration) >= 0.45
        let audio = options.audio && left.detachedAudioID == nil && right.detachedAudioID == nil
            && !left.isMuted && !right.isMuted && left.volume > 0 && right.volume > 0
            && (!options.preserve || ClipAudioTransition.current(left, right).type == .off)
        return (video, audio)
    }

    public static func decode(_ raw: String, expecting cuts: [Int]) throws -> [Choice] {
        struct Response: Decodable { let joins: [Choice] }
        let json = AIEditPlanParser.extractJSONObject(from: raw)
        guard let result = try? JSONDecoder().decode(Response.self, from: Data(json.utf8)),
              result.joins.map(\.cut).sorted() == cuts.sorted(),
              result.joins.allSatisfy({ $0.videoMS >= 0 && $0.audioMS >= 0 }) else {
            throw VideoLingoError.modelUnavailable("전환 응답에서 누락되거나 잘못된 컷이 있습니다.")
        }
        return result.joins
    }

    public static func apply(_ choices: [Choice], to clips: [VideoClipSegment], options: Options) -> Result {
        var output = clips
        var video = 0, audio = 0, fallback = 0
        for choice in choices {
            let i = choice.cut
            guard i > 0, clips.indices.contains(i) else { continue }
            let left = clips[i-1], right = clips[i]
            let allowed = available(left, right, options: options)
            if allowed.video {
                let seconds = min(1.5, Double(choice.videoMS) / 1000, min(left.effectiveDuration, right.effectiveDuration) * 0.45)
                let fx = choice.video == .none ? VideoClipTransition() : VideoClipTransition(type: choice.video, duration: seconds)
                if fx != right.transitionIn {
                    output[i].transitionIn = fx
                    output[i].autoCutTransition = nil
                    video += 1
                }
            }
            if allowed.audio {
                let seconds = min(2, Double(choice.audioMS) / 1000)
                if choice.audio.effect.apply(to: &output, at: i, duration: seconds) { fallback += 1 }
                if ClipAudioTransition.current(output[i-1], output[i]) != ClipAudioTransition.current(left, right) {
                    audio += 1
                }
            }
        }
        return Result(clips: output, videoCount: video, audioCount: audio, fallbackCount: fallback)
    }
}
