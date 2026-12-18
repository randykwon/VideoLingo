import Foundation

// MARK: - 1단계 전문 수동 편집 코어 모델 · 보간 엔진 · FFmpeg 필터 생성기
// 1) 키프레임 애니메이션  2) 속도 곡선  3) 마스크 · 블렌딩 모드  4) 역재생 · 프리즈 프레임  5) 흔들림 보정

// MARK: - 1. 키프레임 애니메이션

public enum KeyframeEasing: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case linear
    case easeIn
    case easeOut
    case easeInOut

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .linear: "선형"
        case .easeIn: "서서히 가속"
        case .easeOut: "서서히 감속"
        case .easeInOut: "부드럽게 (S-커브)"
        }
    }

    public func apply(_ t: Double) -> Double {
        let x = min(1.0, max(0.0, t))
        switch self {
        case .linear:
            return x
        case .easeIn:
            return x * x
        case .easeOut:
            return 1.0 - (1.0 - x) * (1.0 - x)
        case .easeInOut:
            return x < 0.5 ? (2.0 * x * x) : (1.0 - pow(-2.0 * x + 2.0, 2.0) / 2.0)
        }
    }
}

public struct ClipTransformKeyframe: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UUID
    /// 클립 내 정규화 시각 (0.0 시작 ~ 1.0 끝).
    public var normalizedTime: Double
    /// 확대/축소 배율 (0.2 ~ 3.0, 기본 1.0).
    public var scale: Double
    /// 가로 이동 비율 (-1.0 ~ 1.0, 기본 0.0).
    public var offsetX: Double
    /// 세로 이동 비율 (-1.0 ~ 1.0, 기본 0.0).
    public var offsetY: Double
    /// 회전 각도(도, -180 ~ 180, 기본 0.0).
    public var rotationDegrees: Double
    /// 불투명도 (0.0 ~ 1.0, 기본 1.0).
    public var opacity: Double
    public var easing: KeyframeEasing

    public init(
        id: UUID = UUID(),
        normalizedTime: Double,
        scale: Double = 1.0,
        offsetX: Double = 0.0,
        offsetY: Double = 0.0,
        rotationDegrees: Double = 0.0,
        opacity: Double = 1.0,
        easing: KeyframeEasing = .easeInOut
    ) {
        self.id = id
        self.normalizedTime = min(1.0, max(0.0, normalizedTime.isFinite ? normalizedTime : 0.0))
        self.scale = min(3.0, max(0.2, scale.isFinite ? scale : 1.0))
        self.offsetX = min(1.0, max(-1.0, offsetX.isFinite ? offsetX : 0.0))
        self.offsetY = min(1.0, max(-1.0, offsetY.isFinite ? offsetY : 0.0))
        self.rotationDegrees = min(180.0, max(-180.0, rotationDegrees.isFinite ? rotationDegrees : 0.0))
        self.opacity = min(1.0, max(0.0, opacity.isFinite ? opacity : 1.0))
        self.easing = easing
    }
}

public struct EvaluatedClipTransform: Sendable, Equatable {
    public let scale: Double
    public let offsetX: Double
    public let offsetY: Double
    public let rotationDegrees: Double
    public let opacity: Double

    public static let identity = EvaluatedClipTransform(
        scale: 1.0, offsetX: 0.0, offsetY: 0.0, rotationDegrees: 0.0, opacity: 1.0
    )

    public var isIdentity: Bool {
        abs(scale - 1.0) < 0.002
            && abs(offsetX) < 0.002
            && abs(offsetY) < 0.002
            && abs(rotationDegrees) < 0.1
            && abs(opacity - 1.0) < 0.002
    }
}

public enum ClipKeyframePreset: String, CaseIterable, Identifiable, Sendable {
    case slowZoomIn
    case slowZoomOut
    case panLeftToRight
    case fadeInOut
    case dynamicPunch

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .slowZoomIn: "서서히 줌인"
        case .slowZoomOut: "서서히 줌아웃"
        case .panLeftToRight: "좌→우 패닝"
        case .fadeInOut: "페이드 인·아웃"
        case .dynamicPunch: "임팩트 펀치"
        }
    }

    public var keyframes: [ClipTransformKeyframe] {
        switch self {
        case .slowZoomIn:
            return [
                ClipTransformKeyframe(normalizedTime: 0.0, scale: 1.0, easing: .easeInOut),
                ClipTransformKeyframe(normalizedTime: 1.0, scale: 1.22, easing: .easeInOut)
            ]
        case .slowZoomOut:
            return [
                ClipTransformKeyframe(normalizedTime: 0.0, scale: 1.25, easing: .easeInOut),
                ClipTransformKeyframe(normalizedTime: 1.0, scale: 1.0, easing: .easeInOut)
            ]
        case .panLeftToRight:
            return [
                ClipTransformKeyframe(normalizedTime: 0.0, scale: 1.18, offsetX: -0.08, easing: .easeInOut),
                ClipTransformKeyframe(normalizedTime: 1.0, scale: 1.18, offsetX: 0.08, easing: .easeInOut)
            ]
        case .fadeInOut:
            return [
                ClipTransformKeyframe(normalizedTime: 0.0, opacity: 0.0, easing: .easeOut),
                ClipTransformKeyframe(normalizedTime: 0.15, opacity: 1.0, easing: .linear),
                ClipTransformKeyframe(normalizedTime: 0.85, opacity: 1.0, easing: .easeIn),
                ClipTransformKeyframe(normalizedTime: 1.0, opacity: 0.0, easing: .easeIn)
            ]
        case .dynamicPunch:
            return [
                ClipTransformKeyframe(normalizedTime: 0.0, scale: 1.0, easing: .easeOut),
                ClipTransformKeyframe(normalizedTime: 0.12, scale: 1.28, rotationDegrees: -2.0, easing: .easeOut),
                ClipTransformKeyframe(normalizedTime: 0.30, scale: 1.12, rotationDegrees: 0.0, easing: .easeInOut),
                ClipTransformKeyframe(normalizedTime: 1.0, scale: 1.0, easing: .easeInOut)
            ]
        }
    }
}

public enum ClipKeyframeEvaluator {
    public static func evaluate(
        keyframes: [ClipTransformKeyframe],
        at normalizedTime: Double
    ) -> EvaluatedClipTransform {
        guard !keyframes.isEmpty else { return .identity }
        let sorted = keyframes.sorted { $0.normalizedTime < $1.normalizedTime }
        let t = min(1.0, max(0.0, normalizedTime.isFinite ? normalizedTime : 0.0))

        if sorted.count == 1 || t <= sorted[0].normalizedTime {
            let k = sorted[0]
            return EvaluatedClipTransform(
                scale: k.scale, offsetX: k.offsetX, offsetY: k.offsetY,
                rotationDegrees: k.rotationDegrees, opacity: k.opacity
            )
        }
        if let last = sorted.last, t >= last.normalizedTime {
            return EvaluatedClipTransform(
                scale: last.scale, offsetX: last.offsetX, offsetY: last.offsetY,
                rotationDegrees: last.rotationDegrees, opacity: last.opacity
            )
        }

        for idx in 0..<(sorted.count - 1) {
            let a = sorted[idx]
            let b = sorted[idx + 1]
            if t >= a.normalizedTime && t <= b.normalizedTime {
                let span = max(1e-6, b.normalizedTime - a.normalizedTime)
                let u = b.easing.apply((t - a.normalizedTime) / span)
                return EvaluatedClipTransform(
                    scale: lerp(a.scale, b.scale, u),
                    offsetX: lerp(a.offsetX, b.offsetX, u),
                    offsetY: lerp(a.offsetY, b.offsetY, u),
                    rotationDegrees: lerp(a.rotationDegrees, b.rotationDegrees, u),
                    opacity: lerp(a.opacity, b.opacity, u)
                )
            }
        }
        return .identity
    }

    private static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }
}

// MARK: - 2. 속도 곡선 (Speed Ramp)

public struct SpeedCurvePoint: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UUID
    /// 클립 내 정규화 위치 (0.0 ~ 1.0).
    public var normalizedPosition: Double
    /// 해당 지점의 재생 배속 (0.25 ~ 4.0).
    public var rate: Double

    public init(id: UUID = UUID(), normalizedPosition: Double, rate: Double) {
        self.id = id
        self.normalizedPosition = min(1.0, max(0.0, normalizedPosition.isFinite ? normalizedPosition : 0.0))
        self.rate = min(4.0, max(0.25, rate.isFinite ? rate : 1.0))
    }
}

public enum SpeedCurvePreset: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case none
    case montage
    case heroMoment
    case bulletTime
    case jumpIn
    case jumpOut
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: "균일 (없음)"
        case .montage: "몽타주 (빠름→느림→빠름)"
        case .heroMoment: "히어로 (보통→슬로우→빠름)"
        case .bulletTime: "불릿 타임 (급감속→가속)"
        case .jumpIn: "점프 인 (빠르게 진입)"
        case .jumpOut: "점프 아웃 (빠르게 퇴장)"
        case .custom: "사용자 지정"
        }
    }

    public var defaultPoints: [SpeedCurvePoint] {
        switch self {
        case .none:
            return [
                SpeedCurvePoint(normalizedPosition: 0.0, rate: 1.0),
                SpeedCurvePoint(normalizedPosition: 1.0, rate: 1.0)
            ]
        case .montage:
            return [
                SpeedCurvePoint(normalizedPosition: 0.0, rate: 2.2),
                SpeedCurvePoint(normalizedPosition: 0.35, rate: 0.6),
                SpeedCurvePoint(normalizedPosition: 0.65, rate: 0.6),
                SpeedCurvePoint(normalizedPosition: 1.0, rate: 2.2)
            ]
        case .heroMoment:
            return [
                SpeedCurvePoint(normalizedPosition: 0.0, rate: 1.2),
                SpeedCurvePoint(normalizedPosition: 0.30, rate: 0.4),
                SpeedCurvePoint(normalizedPosition: 0.70, rate: 0.45),
                SpeedCurvePoint(normalizedPosition: 1.0, rate: 2.4)
            ]
        case .bulletTime:
            return [
                SpeedCurvePoint(normalizedPosition: 0.0, rate: 2.8),
                SpeedCurvePoint(normalizedPosition: 0.25, rate: 0.3),
                SpeedCurvePoint(normalizedPosition: 0.75, rate: 0.3),
                SpeedCurvePoint(normalizedPosition: 1.0, rate: 2.8)
            ]
        case .jumpIn:
            return [
                SpeedCurvePoint(normalizedPosition: 0.0, rate: 2.6),
                SpeedCurvePoint(normalizedPosition: 0.35, rate: 1.0),
                SpeedCurvePoint(normalizedPosition: 1.0, rate: 1.0)
            ]
        case .jumpOut:
            return [
                SpeedCurvePoint(normalizedPosition: 0.0, rate: 1.0),
                SpeedCurvePoint(normalizedPosition: 0.65, rate: 1.0),
                SpeedCurvePoint(normalizedPosition: 1.0, rate: 2.6)
            ]
        case .custom:
            return [
                SpeedCurvePoint(normalizedPosition: 0.0, rate: 1.0),
                SpeedCurvePoint(normalizedPosition: 0.5, rate: 0.5),
                SpeedCurvePoint(normalizedPosition: 1.0, rate: 1.8)
            ]
        }
    }
}

public struct SpeedCurveConfig: Codable, Sendable, Equatable, Hashable {
    public var preset: SpeedCurvePreset
    public var points: [SpeedCurvePoint]

    public init(preset: SpeedCurvePreset = .none, points: [SpeedCurvePoint]? = nil) {
        self.preset = preset
        let resolved = (points ?? preset.defaultPoints).sorted { $0.normalizedPosition < $1.normalizedPosition }
        self.points = resolved.count >= 2 ? resolved : SpeedCurvePreset.none.defaultPoints
    }

    public var isActive: Bool {
        guard preset != .none, points.count >= 2 else { return false }
        return points.contains { abs($0.rate - 1.0) > 0.02 }
    }

    public func rate(at normalizedPosition: Double) -> Double {
        let sorted = points.sorted { $0.normalizedPosition < $1.normalizedPosition }
        guard !sorted.isEmpty else { return 1.0 }
        let p = min(1.0, max(0.0, normalizedPosition))
        if p <= sorted[0].normalizedPosition { return sorted[0].rate }
        if let last = sorted.last, p >= last.normalizedPosition { return last.rate }
        for i in 0..<(sorted.count - 1) {
            let a = sorted[i]
            let b = sorted[i + 1]
            if p >= a.normalizedPosition && p <= b.normalizedPosition {
                let span = max(1e-6, b.normalizedPosition - a.normalizedPosition)
                let u = (p - a.normalizedPosition) / span
                return a.rate + (b.rate - a.rate) * u
            }
        }
        return 1.0
    }

    /// 원본 길이(`rawDuration`)에 속도 곡선을 적용했을 때의 실효 출력 길이를 수치 적분으로 계산합니다.
    public func effectiveDuration(for rawDuration: TimeInterval, steps: Int = 40) -> TimeInterval {
        guard isActive, rawDuration > 0.05 else { return max(0.1, rawDuration) }
        let n = max(8, steps)
        let dt = rawDuration / Double(n)
        var total: TimeInterval = 0
        for i in 0..<n {
            let mid = (Double(i) + 0.5) / Double(n)
            let r = max(0.25, rate(at: mid))
            total += dt / r
        }
        return max(0.1, total)
    }

    /// FFmpeg 구간 분할(4~6개 세그먼트) 속도 램프 정보를 반환합니다.
    public func segments(for rawDuration: TimeInterval, count: Int = 6) -> [(start: TimeInterval, end: TimeInterval, rate: Double)] {
        let n = max(2, min(8, count))
        let slice = rawDuration / Double(n)
        var out: [(TimeInterval, TimeInterval, Double)] = []
        for i in 0..<n {
            let s = Double(i) * slice
            let e = (i == n - 1) ? rawDuration : Double(i + 1) * slice
            let mid = (Double(i) + 0.5) / Double(n)
            out.append((s, e, rate(at: mid)))
        }
        return out
    }
}

// MARK: - 3. 마스크 & 블렌딩 모드

public enum ClipMaskShape: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case none
    case rectangle
    case ellipse
    case splitHorizontal
    case splitVertical
    case vignette

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: "없음"
        case .rectangle: "사각형"
        case .ellipse: "원형 · 타원"
        case .splitHorizontal: "상하 분할"
        case .splitVertical: "좌우 분할"
        case .vignette: "시네마 비네트"
        }
    }
}

public struct ClipMaskConfig: Codable, Sendable, Equatable, Hashable {
    public var shape: ClipMaskShape
    public var centerX: Double
    public var centerY: Double
    public var width: Double
    public var height: Double
    public var feather: Double
    public var inverted: Bool

    public init(
        shape: ClipMaskShape = .none,
        centerX: Double = 0.5,
        centerY: Double = 0.5,
        width: Double = 0.7,
        height: Double = 0.7,
        feather: Double = 0.08,
        inverted: Bool = false
    ) {
        self.shape = shape
        self.centerX = min(1.0, max(0.0, centerX.isFinite ? centerX : 0.5))
        self.centerY = min(1.0, max(0.0, centerY.isFinite ? centerY : 0.5))
        self.width = min(1.0, max(0.05, width.isFinite ? width : 0.7))
        self.height = min(1.0, max(0.05, height.isFinite ? height : 0.7))
        self.feather = min(0.5, max(0.0, feather.isFinite ? feather : 0.08))
        self.inverted = inverted
    }

    public var isActive: Bool { shape != .none }
}

public enum ClipBlendMode: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case normal
    case screen
    case multiply
    case overlay
    case lighten
    case darken
    case difference
    case softLight

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .normal: "표준 (Normal)"
        case .screen: "스크린 (밝게 합성)"
        case .multiply: "곱하기 (어둡게 합성)"
        case .overlay: "오버레이 (대비 강조)"
        case .lighten: "밝기 비교"
        case .darken: "어둡기 비교"
        case .difference: "차이 (네거티브)"
        case .softLight: "소프트 라이트"
        }
    }

    public var ffmpegBlendMode: String? {
        switch self {
        case .normal: nil
        case .screen: "screen"
        case .multiply: "multiply"
        case .overlay: "overlay"
        case .lighten: "lighten"
        case .darken: "darken"
        case .difference: "difference"
        case .softLight: "softlight"
        }
    }
}

// MARK: - 4. 프리즈 프레임 & 5. 흔들림 보정

public struct FreezeFrameConfig: Codable, Sendable, Equatable, Hashable {
    /// 정지시킬 원본 영상 시각(초).
    public var sourceTime: TimeInterval
    /// 정지 화면 유지 시간(초, 0.5 ~ 30.0, 기본 3.0).
    public var duration: TimeInterval

    public init(sourceTime: TimeInterval, duration: TimeInterval = 3.0) {
        self.sourceTime = max(0, sourceTime.isFinite ? sourceTime : 0)
        self.duration = min(30.0, max(0.5, duration.isFinite ? duration : 3.0))
    }
}

public enum StabilizationStrength: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case subtle
    case medium
    case strong

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .subtle: "약함 (자연스럽게)"
        case .medium: "보통 (권장)"
        case .strong: "강함 (액션캠·핸드헬드)"
        }
    }

    var rxRy: Int {
        switch self {
        case .subtle: 16
        case .medium: 32
        case .strong: 48
        }
    }

    var cropScale: Double {
        switch self {
        case .subtle: 1.04
        case .medium: 1.08
        case .strong: 1.14
        }
    }
}

public struct VideoStabilizationConfig: Codable, Sendable, Equatable, Hashable {
    public var isEnabled: Bool
    public var strength: StabilizationStrength

    public init(isEnabled: Bool = false, strength: StabilizationStrength = .medium) {
        self.isEnabled = isEnabled
        self.strength = strength
    }

    public var isActive: Bool { isEnabled }
}

// MARK: - FFmpeg 필터 빌더 (1단계 효과 통합)

public enum ProEditingFFmpegBuilder {

    /// 흔들림 보정(deshake + 테두리 크롭 확대) 필터 문자열을 반환합니다.
    public static func stabilizationFilter(for config: VideoStabilizationConfig?) -> String? {
        guard let config, config.isActive else { return nil }
        let r = config.strength.rxRy
        let z = String(format: "%.3f", config.strength.cropScale)
        return "deshake=rx=\(r):ry=\(r):edge=mirror,crop=iw/\(z):ih/\(z),scale=iw*\(z):ih*\(z)"
    }

    /// 키프레임(시작→끝 줌/패닝/회전/투명도)을 FFmpeg 필터 체인으로 생성합니다.
    public static func keyframeVideoFilters(
        keyframes: [ClipTransformKeyframe],
        clipDuration: TimeInterval
    ) -> [String] {
        guard !keyframes.isEmpty else { return [] }
        let start = ClipKeyframeEvaluator.evaluate(keyframes: keyframes, at: 0.0)
        let end = ClipKeyframeEvaluator.evaluate(keyframes: keyframes, at: 1.0)
        guard !start.isIdentity || !end.isIdentity || keyframes.count >= 2 else { return [] }

        let dur = max(0.1, clipDuration)
        var filters: [String] = []

        // 1) 동적 확대/이동 (시간 t에 따른 선형/부드러운 스케일 + 오프셋)
        let hasMotion = abs(start.scale - 1.0) > 0.005 || abs(end.scale - 1.0) > 0.005
            || abs(start.offsetX) > 0.005 || abs(end.offsetX) > 0.005
            || abs(start.offsetY) > 0.005 || abs(end.offsetY) > 0.005
        if hasMotion {
            let avgScale = max(1.0, (start.scale + end.scale) * 0.5)
            let s0 = String(format: "%.4f", max(1.0, start.scale))
            let ds = String(format: "%.4f", max(1.0, end.scale) - max(1.0, start.scale))
            let ox0 = String(format: "%.4f", start.offsetX)
            let dox = String(format: "%.4f", end.offsetX - start.offsetX)
            let oy0 = String(format: "%.4f", start.offsetY)
            let doy = String(format: "%.4f", end.offsetY - start.offsetY)
            let durStr = String(format: "%.3f", dur)
            if abs(start.scale - end.scale) < 0.005 && abs(start.offsetX - end.offsetX) < 0.005 && abs(start.offsetY - end.offsetY) < 0.005 {
                let z = String(format: "%.4f", avgScale)
                filters.append("scale=iw*\(z):ih*\(z),crop=iw/\(z):ih/\(z):(iw-ow)/2+\(ox0)*iw:(ih-oh)/2+\(oy0)*ih")
            } else {
                // zoompan 기반 동적 줌·패닝 (30fps, 원본 해상도 유지)
                filters.append("zoompan=z='min(3.0,max(1.0,\(s0)+(\(ds))*min(1,it/\(durStr))))':x='max(0,min(iw-iw/zoom,(iw-iw/zoom)/2+(\(ox0)+(\(dox))*min(1,it/\(durStr)))*iw))':y='max(0,min(ih-ih/zoom,(ih-ih/zoom)/2+(\(oy0)+(\(doy))*min(1,it/\(durStr)))*ih))':d=1:fps=30:s=hd1080")
            }
        }

        // 2) 회전
        if abs(start.rotationDegrees) > 0.2 || abs(end.rotationDegrees) > 0.2 {
            let r0 = start.rotationDegrees * .pi / 180.0
            let dr = (end.rotationDegrees - start.rotationDegrees) * .pi / 180.0
            let durStr = String(format: "%.3f", dur)
            filters.append(String(format: "rotate='%.5f+(%.5f)*min(1,t/%@)':fillcolor=black", r0, dr, durStr))
        }

        // 3) 투명도 페이드 (시작/끝 불투명도 변화 반영)
        if start.opacity < 0.95 {
            let fadeInDur = min(dur * 0.35, max(0.2, dur * 0.18))
            filters.append(String(format: "fade=t=in:st=0:d=%.3f", fadeInDur))
        }
        if end.opacity < 0.95 {
            let fadeOutDur = min(dur * 0.35, max(0.2, dur * 0.18))
            filters.append(String(format: "fade=t=out:st=%.3f:d=%.3f", max(0, dur - fadeOutDur), fadeOutDur))
        }

        return filters
    }

    /// 마스크 필터(비네트 / 사각·분할 크롭 마스킹) 문자열을 반환합니다.
    public static func maskVideoFilter(for mask: ClipMaskConfig?) -> String? {
        guard let mask, mask.isActive else { return nil }
        switch mask.shape {
        case .none:
            return nil
        case .vignette:
            let angle = String(format: "%.3f", 0.35 + (1.0 - mask.width) * 0.9)
            return "vignette=angle=\(angle)"
        case .rectangle:
            let w = String(format: "%.4f", mask.width)
            let h = String(format: "%.4f", mask.height)
            let x = String(format: "%.4f", max(0, mask.centerX - mask.width * 0.5))
            let y = String(format: "%.4f", max(0, mask.centerY - mask.height * 0.5))
            return "crop=iw*\(w):ih*\(h):iw*\(x):ih*\(y),pad=iw/\(w):ih/\(h):(ow-iw)/2:(oh-ih)/2:black"
        case .splitHorizontal:
            let cutY = String(format: "%.4f", mask.centerY)
            return mask.inverted
                ? "drawbox=x=0:y=0:w=iw:h=ih*\(cutY):color=black:t=fill"
                : "drawbox=x=0:y=ih*\(cutY):w=iw:h=ih*(1-\(cutY)):color=black:t=fill"
        case .splitVertical:
            let cutX = String(format: "%.4f", mask.centerX)
            return mask.inverted
                ? "drawbox=x=0:y=0:w=iw*\(cutX):h=ih:color=black:t=fill"
                : "drawbox=x=iw*\(cutX):y=0:w=iw*(1-\(cutX)):h=ih:color=black:t=fill"
        case .ellipse:
            let cx = String(format: "%.4f", mask.centerX)
            let cy = String(format: "%.4f", mask.centerY)
            let rx = String(format: "%.4f", max(0.05, mask.width * 0.5))
            let ry = String(format: "%.4f", max(0.05, mask.height * 0.5))
            let cond = mask.inverted ? "gt" : "lte"
            return "format=rgba,geq=r='r(X,Y)':g='g(X,Y)':b='b(X,Y)':a='if(\(cond)(pow((X/W-\(cx))/\(rx),2)+pow((Y/H-\(cy))/\(ry),2),1),255,0)'"
        }
    }

    /// FFmpeg `atempo` 필터 체인을 0.25x ~ 4.0x 전 범위에서 안전하게 생성합니다.
    public static func atempoChain(for rate: Double) -> [String] {
        var remaining = min(4.0, max(0.25, rate))
        var filters: [String] = []
        while remaining < 0.5 {
            filters.append("atempo=0.5")
            remaining /= 0.5
        }
        while remaining > 2.0 {
            filters.append("atempo=2.0")
            remaining /= 2.0
        }
        filters.append(String(format: "atempo=%.4f", remaining))
        return filters
    }
}
