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

    /// 미리보기·내보내기·타임라인 길이가 같은 구간 분할을 씁니다.
    public static let segmentCount = 12

    /// 원본 길이(`rawDuration`)에 속도 곡선을 적용했을 때의 출력 길이. 구간별 배속의 합과 정확히 같습니다.
    public func effectiveDuration(for rawDuration: TimeInterval, steps: Int = SpeedCurveConfig.segmentCount) -> TimeInterval {
        guard isActive, rawDuration > 0.05 else { return max(0.1, rawDuration) }
        let total = segments(for: rawDuration, count: steps).reduce(0.0) { $0 + ($1.end - $1.start) / max(0.25, $1.rate) }
        return max(0.1, total)
    }

    /// 구간별 가변 배속(미리보기 scaleTimeRange · FFmpeg trim/setpts 공용).
    public func segments(for rawDuration: TimeInterval, count: Int = SpeedCurveConfig.segmentCount) -> [(start: TimeInterval, end: TimeInterval, rate: Double)] {
        let n = max(2, min(24, count))
        let slice = rawDuration / Double(n)
        var out: [(TimeInterval, TimeInterval, Double)] = []
        for i in 0..<n {
            let s = Double(i) * slice
            let e = (i == n - 1) ? rawDuration : Double(i + 1) * slice
            let mid = (Double(i) + 0.5) / Double(n)
            out.append((s, e, max(0.25, rate(at: mid))))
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

    /// 정규화 좌표(좌상단 원점)에서 보이는 정도 0~1. 미리보기·내보내기·오버레이가 같은 식을 씁니다.
    public func visibility(x: Double, y: Double) -> Double {
        let v: Double
        switch shape {
        case .none:
            return 1
        case .ellipse, .rectangle, .vignette:
            let g = ellipseGeometry
            let dx = abs(x - centerX) / g.rx, dy = abs(y - centerY) / g.ry
            let d = shape == .rectangle ? max(dx, dy) : (dx * dx + dy * dy).squareRoot()
            v = Self.ramp((1 - d) * min(g.rx, g.ry), feather: g.feather)
        case .splitHorizontal:
            v = Self.ramp(centerY - y, feather: feather)
        case .splitVertical:
            v = Self.ramp(centerX - x, feather: feather)
        }
        return inverted ? 1 - v : v
    }

    var ellipseGeometry: (rx: Double, ry: Double, feather: Double) {
        if shape == .vignette {
            return (max(0.05, width * 0.62), max(0.05, height * 0.62), max(feather, 0.22))
        }
        return (max(0.025, width * 0.5), max(0.025, height * 0.5), feather)
    }

    static func ramp(_ edge: Double, feather: Double) -> Double {
        guard feather > 0.001 else { return edge >= 0 ? 1 : 0 }
        return min(1, max(0, edge / feather + 0.5))
    }

    /// 마스크 래스터(행 우선, 좌상단 원점, 0~255).
    public func alphaRaster(width: Int, height: Int) -> [UInt8] {
        let w = max(1, width), h = max(1, height)
        var out = [UInt8](repeating: 0, count: w * h)
        for row in 0..<h {
            let y = (Double(row) + 0.5) / Double(h)
            for col in 0..<w {
                out[row * w + col] = UInt8((visibility(x: (Double(col) + 0.5) / Double(w), y: y) * 255).rounded())
            }
        }
        return out
    }

    /// FFmpeg `geq` 알파 식(같은 수학). X/W, Y/H 정규화 좌표.
    public var ffmpegAlphaExpression: String {
        func f(_ v: Double) -> String { String(format: "%.5f", v) }
        func ramp(_ edge: String, _ feather: Double) -> String {
            feather > 0.001 ? "clip((\(edge))/\(f(feather))+0.5,0,1)" : "gte(\(edge),0)"
        }
        let v: String
        switch shape {
        case .none:
            return "255"
        case .ellipse, .rectangle, .vignette:
            let g = ellipseGeometry
            let dx = "abs(X/W-\(f(centerX)))/\(f(g.rx))", dy = "abs(Y/H-\(f(centerY)))/\(f(g.ry))"
            let d = shape == .rectangle ? "max(\(dx),\(dy))" : "hypot(\(dx),\(dy))"
            v = ramp("(1-\(d))*\(f(min(g.rx, g.ry)))", g.feather)
        case .splitHorizontal:
            v = ramp("\(f(centerY))-Y/H", feather)
        case .splitVertical:
            v = ramp("\(f(centerX))-X/W", feather)
        }
        return inverted ? "255*(1-\(v))" : "255*\(v)"
    }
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

    /// 합성해도 아래 화면이 그대로인 색(오버레이 밖을 채움).
    public var neutralColor: String {
        switch self {
        case .multiply, .darken: "white"
        case .overlay, .softLight: "0x808080"
        default: "black"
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

    /// 키프레임 사이를 같은 완급(easing)으로 잇는 FFmpeg 식. `time`은 필터의 시간 변수(it·t·T).
    public static func curveExpression(
        _ keyframes: [ClipTransformKeyframe],
        duration: TimeInterval,
        time: String,
        value: (ClipTransformKeyframe) -> Double
    ) -> String {
        let k = keyframes.sorted { $0.normalizedTime < $1.normalizedTime }
        func f(_ v: Double) -> String { String(format: "%.5f", v) }
        guard let first = k.first, let last = k.last else { return "0" }
        let dur = max(0.05, duration)
        // pieces[i]는 ends[i] 전까지의 값이고, 마지막 조각은 그 뒤의 값입니다.
        var pieces = [f(value(first))], ends: [String] = []
        func add(_ piece: String, from start: Double) {
            if pieces[pieces.count - 1] == piece { return } // 값이 그대로인 구간은 합칩니다.
            ends.append(f(start))
            pieces.append(piece)
        }
        for (a, b) in zip(k, k.dropFirst()) {
            let ta = a.normalizedTime * dur, tb = b.normalizedTime * dur
            let va = value(a), vb = value(b)
            guard abs(vb - va) >= 1e-6, tb - ta >= 1e-4 else { add(f(vb), from: ta); continue }
            let u = "((\(time)-\(f(ta)))/\(f(tb - ta)))"
            let eased: String
            switch b.easing {
            case .linear: eased = u
            case .easeIn: eased = "\(u)*\(u)"
            case .easeOut: eased = "(1-(1-\(u))*(1-\(u)))"
            case .easeInOut: eased = "if(lt(\(u),0.5),2*\(u)*\(u),1-pow(2-2*\(u),2)/2)"
            }
            add("\(f(va))+(\(f(vb - va)))*\(eased)", from: ta)
        }
        add(f(value(last)), from: last.normalizedTime * dur)
        // FFmpeg 식은 100단계 가까이 중첩되면 실패하므로 반씩 나눠 깊이를 줄입니다.
        func branch(_ low: Int, _ high: Int) -> String {
            guard low < high else { return pieces[low] }
            let middle = (low + high) / 2
            return "if(lt(\(time),\(ends[middle])),\(branch(low, middle)),\(branch(middle + 1, high)))"
        }
        return branch(0, pieces.count - 1)
    }

    /// 축소(배율 < 1)를 위해 먼저 넣는 여백 배율.
    public static func padFactor(for keyframes: [ClipTransformKeyframe]) -> Double {
        let minScale = keyframes.map(\.scale).min() ?? 1
        return minScale < 0.999 ? 1 / max(0.2, minScale) : 1
    }

    /// 키프레임(배율·이동·회전·불투명도)을 모든 키프레임과 완급 그대로 FFmpeg 필터로 만듭니다.
    /// 출력 크기·프레임레이트는 입력과 같습니다. 미리보기(`ProEditingMath.frameTransform`)와 같은 기준입니다.
    public static func keyframeVideoFilters(
        keyframes: [ClipTransformKeyframe],
        clipDuration: TimeInterval,
        width: Int,
        height: Int,
        fps: Double
    ) -> [String] {
        guard !keyframes.isEmpty else { return [] }
        let samples = keyframes.map { ClipKeyframeEvaluator.evaluate(keyframes: keyframes, at: $0.normalizedTime) }
        let hasMotion = samples.contains { abs($0.scale - 1) > 0.002 || abs($0.offsetX) > 0.002 || abs($0.offsetY) > 0.002 }
        let hasRotation = samples.contains { abs($0.rotationDegrees) > 0.1 }
        let hasOpacity = samples.contains { $0.opacity < 0.998 }
        let w = max(2, width & ~1), h = max(2, height & ~1)
        let rate = String(format: "%.4f", fps.isFinite && fps >= 5 ? fps : 30)
        var filters: [String] = []

        if hasMotion {
            let pad = padFactor(for: keyframes)
            if pad > 1.0001 {
                filters.append(String(format: "pad=ceil(iw*%.5f/2)*2:ceil(ih*%.5f/2)*2:(ow-iw)/2:(oh-ih)/2:black", pad, pad))
            }
            let p = String(format: "%.5f", pad)
            let z = curveExpression(keyframes, duration: clipDuration, time: "it") { $0.scale * pad }
            let ox = curveExpression(keyframes, duration: clipDuration, time: "it") { $0.offsetX }
            let oy = curveExpression(keyframes, duration: clipDuration, time: "it") { $0.offsetY }
            filters.append("zoompan=z='min(10,max(1,\(z)))'"
                + ":x='max(0,min(iw-iw/zoom,(iw-iw/zoom)/2+(\(ox))*iw/\(p)))'"
                + ":y='max(0,min(ih-ih/zoom,(ih-ih/zoom)/2+(\(oy))*ih/\(p)))'"
                + ":d=1:fps=\(rate):s=\(w)x\(h)")
        }
        if hasRotation {
            let r = curveExpression(keyframes, duration: clipDuration, time: "t") { $0.rotationDegrees * .pi / 180 }
            filters.append("rotate=a='\(r)':fillcolor=black")
        }
        if hasOpacity {
            filters.append(contentsOf: opacityFilters(keyframes: keyframes, clipDuration: clipDuration))
        }
        return filters
    }

    /// 불투명도: 처음 페이드 인·끝 페이드 아웃만 있으면 가벼운 `fade`, 그 밖의 변화는 프레임별 `geq`.
    static func opacityFilters(keyframes: [ClipTransformKeyframe], clipDuration: TimeInterval) -> [String] {
        let k = keyframes.sorted { $0.normalizedTime < $1.normalizedTime }
        let dur = max(0.05, clipDuration)
        func f(_ v: Double) -> String { String(format: "%.4f", v) }
        // 0에서 1로 오르는 첫 구간, 1에서 0으로 내리는 마지막 구간만 있고 나머지는 1인지 봅니다.
        var fades: [String] = []
        var i = 0
        if k.count >= 2, k[0].opacity < 0.002, k[1].opacity > 0.998 {
            fades.append("fade=t=in:st=\(f(k[0].normalizedTime * dur)):d=\(f(max(0.01, (k[1].normalizedTime - k[0].normalizedTime) * dur)))")
            i = 1
        }
        var j = k.count - 1
        if k.count >= 2, k[j].opacity < 0.002, k[j - 1].opacity > 0.998, j - 1 >= i {
            fades.append("fade=t=out:st=\(f(k[j - 1].normalizedTime * dur)):d=\(f(max(0.01, (k[j].normalizedTime - k[j - 1].normalizedTime) * dur)))")
            j -= 1
        }
        if k[i...j].allSatisfy({ $0.opacity > 0.998 }) {
            return fades
        }
        let o = curveExpression(keyframes, duration: clipDuration, time: "T") { $0.opacity }
        return ["format=yuv420p", "geq=lum='lum(X,Y)*(\(o))':cb='128+(cb(X,Y)-128)*(\(o))':cr='128+(cr(X,Y)-128)*(\(o))'"]
    }

    /// 마스크 PNG(같은 크기·회색조)를 알파로 붙여 검은 배경 위에 합성하는 필터 그래프 조각.
    /// `chain`은 앞 필터들을 쉼표로 이은 문자열(빈 문자열 가능)입니다.
    public static func maskedGraph(chain: String, input: String, output: String, maskPath: String, width: Int, height: Int, fps: Double) -> String {
        let w = max(2, width & ~1), h = max(2, height & ~1)
        let path = maskPath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'").replacingOccurrences(of: ":", with: "\\:")
        let rate = String(format: "%.4f", fps.isFinite && fps >= 5 ? fps : 30)
        let head = chain.isEmpty ? "\(input)format=rgba" : "\(input)\(chain),format=rgba"
        return "\(head),scale=\(w):\(h)[mfg0];"
            + "movie='\(path)',loop=loop=-1:size=1:start=0,format=gray,scale=\(w):\(h)[mm];"
            + "[mfg0][mm]alphamerge[mfg];"
            + "color=c=black:s=\(w)x\(h):r=\(rate)[mbg];"
            + "[mbg][mfg]overlay=shortest=1,format=yuv420p\(output)"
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

// MARK: - 미리보기 변환 수학 (내보내기 zoompan·rotate와 같은 기준)

public enum ProEditingMath {
    public struct FrameTransform: Sendable, Equatable {
        /// 화면 배율.
        public var scale: Double
        /// 화면 픽셀 이동(오른쪽·아래가 +).
        public var translateX: Double
        public var translateY: Double
        /// 시계 방향 라디안.
        public var rotation: Double
        public var opacity: Double
    }

    /// 내보내기와 같은 의미: 이동값은 "보는 창"의 이동(창이 오른쪽으로 가면 그림은 왼쪽으로)이고,
    /// 창이 (여백 포함) 화면 밖으로 나가지 않게 막습니다.
    public static func frameTransform(_ e: EvaluatedClipTransform, width: Double, height: Double, padFactor: Double = 1) -> FrameTransform {
        let pad = max(1, padFactor)
        let s = min(10 / pad, max(1 / pad, e.scale))
        func shift(_ offset: Double, _ size: Double) -> Double {
            let window = size / s
            let limit = max(0, (size * pad - window) / 2)
            return -min(limit, max(-limit, offset * size)) * s
        }
        return FrameTransform(scale: s, translateX: shift(e.offsetX, width), translateY: shift(e.offsetY, height),
                              rotation: e.rotationDegrees * .pi / 180, opacity: e.opacity)
    }
}
