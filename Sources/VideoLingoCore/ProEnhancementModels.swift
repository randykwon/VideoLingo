import Foundation

// MARK: - 보강 기능 A/B/C 코어 모델 & FFmpeg 필터 빌더
// A: 4K·60fps / LUT·HSL·컬러휠·곡선 / AI 대사복원·잔향제거 / 채널별 EQ
// B: 동적 리프레임 추적 / 모션 트래킹 자막·스티커 부착
// C: 영상 전체 디자인 템플릿 / 온라인 스톡·효과음 모델

// MARK: - 1. 명시적 프레임레이트 출력 프리셋

public enum VideoEditFrameRatePreset: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case original
    case fps24
    case fps30
    case fps60

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .original: "원본 FPS 유지"
        case .fps24: "24 fps (시네마)"
        case .fps30: "30 fps (표준)"
        case .fps60: "60 fps (부드럽게)"
        }
    }

    public var numericValue: Int? {
        switch self {
        case .original: nil
        case .fps24: 24
        case .fps30: 30
        case .fps60: 60
        }
    }
}

// MARK: - 2. 고급 색상 보정 (LUT · HSL · 컬러 휠 · 색상 곡선)

public enum BuiltInLUTPreset: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case none
    case tealOrange
    case kodakFilm
    case monoNoir
    case vividShorts
    case pastelVlog

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: "LUT 없음"
        case .tealOrange: "시네마 틸 & 오렌지"
        case .kodakFilm: "필름 코닥 웜톤"
        case .monoNoir: "모노크롬 느와르"
        case .vividShorts: "비비드 숏폼 팝"
        case .pastelVlog: "파스텔 감성 브이로그"
        }
    }

    public var ffmpegFilter: String? {
        switch self {
        case .none: nil
        case .tealOrange: "colorbalance=rs=-0.08:gs=0.02:bs=0.10:rh=0.10:gh=0.02:bh=-0.08,eq=contrast=1.08:saturation=1.12"
        case .kodakFilm: "colorbalance=rs=0.04:gs=0.02:bs=-0.05:rm=0.05:gm=0.02:bm=-0.04:rh=0.06:gh=0.03:bh=-0.05,eq=contrast=1.06:saturation=1.08"
        case .monoNoir: "hue=s=0,eq=contrast=1.25:brightness=-0.03"
        case .vividShorts: "eq=contrast=1.12:saturation=1.28:brightness=0.02"
        case .pastelVlog: "colorbalance=rs=0.04:gs=0.02:bs=0.04:rh=0.05:gh=0.04:bh=0.02,eq=contrast=0.94:saturation=0.92:brightness=0.04"
        }
    }
}

public struct ColorWheelRGB: Codable, Sendable, Equatable, Hashable {
    public var r: Double
    public var g: Double
    public var b: Double

    public init(r: Double = 0, g: Double = 0, b: Double = 0) {
        self.r = min(0.5, max(-0.5, r.isFinite ? r : 0))
        self.g = min(0.5, max(-0.5, g.isFinite ? g : 0))
        self.b = min(0.5, max(-0.5, b.isFinite ? b : 0))
    }

    public var isZero: Bool {
        abs(r) < 0.005 && abs(g) < 0.005 && abs(b) < 0.005
    }
}

public struct ToneCurveConfig: Codable, Sendable, Equatable, Hashable {
    public var blacks: Double
    public var shadows: Double
    public var midtones: Double
    public var highlights: Double
    public var whites: Double

    public init(
        blacks: Double = 0.0,
        shadows: Double = 0.25,
        midtones: Double = 0.50,
        highlights: Double = 0.75,
        whites: Double = 1.0
    ) {
        self.blacks = min(0.25, max(0.0, blacks))
        self.shadows = min(0.45, max(0.05, shadows))
        self.midtones = min(0.75, max(0.25, midtones))
        self.highlights = min(0.95, max(0.55, highlights))
        self.whites = min(1.0, max(0.75, whites))
    }

    public var isIdentity: Bool {
        abs(blacks) < 0.01 && abs(shadows - 0.25) < 0.01 && abs(midtones - 0.50) < 0.01
            && abs(highlights - 0.75) < 0.01 && abs(whites - 1.0) < 0.01
    }

    public var ffmpegFilter: String? {
        guard !isIdentity else { return nil }
        return String(
            format: "curves=all='0/%.3f 0.25/%.3f 0.5/%.3f 0.75/%.3f 1/%.3f'",
            blacks, shadows, midtones, highlights, whites
        )
    }
}

public struct AdvancedColorGradingConfig: Codable, Sendable, Equatable, Hashable {
    public var lutPreset: BuiltInLUTPreset
    public var customCubeLUTPath: String?
    /// HSL 색조 회전 (-180 ~ 180도).
    public var hueShiftDegrees: Double
    /// HSL 채도 보정 (-1.0 ~ 1.0, 0이 기본).
    public var hslSaturationDelta: Double
    /// HSL 명도 보정 (-0.5 ~ 0.5, 0이 기본).
    public var hslLuminanceDelta: Double
    /// 3-Way 컬러 휠 (Shadows / Midtones / Highlights).
    public var shadowsWheel: ColorWheelRGB
    public var midtonesWheel: ColorWheelRGB
    public var highlightsWheel: ColorWheelRGB
    /// 5포인트 톤 커브.
    public var toneCurve: ToneCurveConfig

    public init(
        lutPreset: BuiltInLUTPreset = .none,
        customCubeLUTPath: String? = nil,
        hueShiftDegrees: Double = 0,
        hslSaturationDelta: Double = 0,
        hslLuminanceDelta: Double = 0,
        shadowsWheel: ColorWheelRGB = ColorWheelRGB(),
        midtonesWheel: ColorWheelRGB = ColorWheelRGB(),
        highlightsWheel: ColorWheelRGB = ColorWheelRGB(),
        toneCurve: ToneCurveConfig = ToneCurveConfig()
    ) {
        self.lutPreset = lutPreset
        self.customCubeLUTPath = customCubeLUTPath
        self.hueShiftDegrees = min(180, max(-180, hueShiftDegrees.isFinite ? hueShiftDegrees : 0))
        self.hslSaturationDelta = min(1.0, max(-1.0, hslSaturationDelta.isFinite ? hslSaturationDelta : 0))
        self.hslLuminanceDelta = min(0.5, max(-0.5, hslLuminanceDelta.isFinite ? hslLuminanceDelta : 0))
        self.shadowsWheel = shadowsWheel
        self.midtonesWheel = midtonesWheel
        self.highlightsWheel = highlightsWheel
        self.toneCurve = toneCurve
    }

    public var isIdentity: Bool {
        lutPreset == .none
            && (customCubeLUTPath?.isEmpty ?? true)
            && abs(hueShiftDegrees) < 0.5
            && abs(hslSaturationDelta) < 0.01
            && abs(hslLuminanceDelta) < 0.01
            && shadowsWheel.isZero && midtonesWheel.isZero && highlightsWheel.isZero
            && toneCurve.isIdentity
    }

    public func ffmpegFilters() -> [String] {
        var out: [String] = []
        if let customPath = customCubeLUTPath, !customPath.isEmpty {
            let escaped = customPath
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: ":", with: "\\:")
                .replacingOccurrences(of: "'", with: "\\'")
            out.append("lut3d='\(escaped)'")
        } else if let presetFilter = lutPreset.ffmpegFilter {
            out.append(presetFilter)
        }
        if abs(hueShiftDegrees) >= 0.5 || abs(hslSaturationDelta) >= 0.01 || abs(hslLuminanceDelta) >= 0.01 {
            let sat = max(0.0, 1.0 + hslSaturationDelta)
            out.append(String(format: "hue=h=%.1f:s=%.3f:b=%.3f", hueShiftDegrees, sat, hslLuminanceDelta))
        }
        if !shadowsWheel.isZero || !midtonesWheel.isZero || !highlightsWheel.isZero {
            out.append(String(
                format: "colorbalance=rs=%.3f:gs=%.3f:bs=%.3f:rm=%.3f:gm=%.3f:bm=%.3f:rh=%.3f:gh=%.3f:bh=%.3f",
                shadowsWheel.r, shadowsWheel.g, shadowsWheel.b,
                midtonesWheel.r, midtonesWheel.g, midtonesWheel.b,
                highlightsWheel.r, highlightsWheel.g, highlightsWheel.b
            ))
        }
        if let curveFilter = toneCurve.ffmpegFilter {
            out.append(curveFilter)
        }
        return out
    }
}

// MARK: - 3. AI 대사 복원 · 잔향 제거 & 4. 채널별 오디오 EQ 믹서

public struct VoiceEnhancementConfig: Codable, Sendable, Equatable, Hashable {
    public var enableNoiseReduction: Bool
    public var enableVoiceRestoration: Bool
    public var enableDereverb: Bool
    /// 처리 강도 (0.2 ~ 1.0, 기본 0.65).
    public var strength: Double

    public init(
        enableNoiseReduction: Bool = false,
        enableVoiceRestoration: Bool = false,
        enableDereverb: Bool = false,
        strength: Double = 0.65
    ) {
        self.enableNoiseReduction = enableNoiseReduction
        self.enableVoiceRestoration = enableVoiceRestoration
        self.enableDereverb = enableDereverb
        self.strength = min(1.0, max(0.2, strength.isFinite ? strength : 0.65))
    }

    public var isActive: Bool {
        enableNoiseReduction || enableVoiceRestoration || enableDereverb
    }

    public func ffmpegAudioFilters() -> [String] {
        guard isActive else { return [] }
        var filters: [String] = []
        if enableNoiseReduction {
            let nr = Int((8 + strength * 18).rounded())
            filters.append("highpass=f=75")
            filters.append("afftdn=nr=\(nr):nf=-38:tn=1")
        }
        if enableDereverb {
            let dip = String(format: "%.1f", -(2.0 + strength * 4.5))
            filters.append("equalizer=f=240:t=q:w=1.4:g=\(dip)")
            filters.append("agate=threshold=0.015:ratio=2.2:attack=12:release=140")
        }
        if enableVoiceRestoration {
            let presence = String(format: "%.1f", 2.0 + strength * 4.0)
            let air = String(format: "%.1f", 1.0 + strength * 2.5)
            filters.append("highpass=f=85")
            filters.append("equalizer=f=2800:t=q:w=1.2:g=\(presence)")
            filters.append("equalizer=f=7500:t=q:w=1.0:g=\(air)")
            filters.append("acompressor=threshold=-20dB:ratio=3.2:attack=8:release=120:makeup=3")
        }
        return filters
    }
}

public enum AudioChannelEQPreset: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case flat
    case vocalClarity
    case broadcastRadio
    case bassBoost
    case softBackground

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .flat: "기본 (Flat)"
        case .vocalClarity: "보컬·대사 명료"
        case .broadcastRadio: "라디오·팟캐스트"
        case .bassBoost: "저음 부스트"
        case .softBackground: "배경음 부드럽게"
        }
    }

    public var gains: (bass: Double, mid: Double, treble: Double, lowCutHz: Int) {
        switch self {
        case .flat: (0, 0, 0, 0)
        case .vocalClarity: (-2, 4, 3, 85)
        case .broadcastRadio: (3, 3.5, 2, 70)
        case .bassBoost: (6, 0, 1, 0)
        case .softBackground: (-3, -4, -2, 60)
        }
    }
}

public struct AudioChannelEQConfig: Codable, Sendable, Equatable, Hashable {
    public var trimDB: Double?
    public var stereoBalance: Double?
    public var preset: AudioChannelEQPreset
    /// 저음(120Hz) dB (-12 ~ +12).
    public var bassDB: Double
    /// 중음(1.5kHz) dB (-12 ~ +12).
    public var midDB: Double
    /// 고음(6kHz) dB (-12 ~ +12).
    public var trebleDB: Double
    /// 하이패스 컷 주파수(Hz, 0이면 비활성).
    public var lowCutHz: Int

    public init(
        preset: AudioChannelEQPreset = .flat,
        bassDB: Double = 0,
        midDB: Double = 0,
        trebleDB: Double = 0,
        lowCutHz: Int = 0
    ) {
        self.preset = preset
        self.bassDB = min(12, max(-12, bassDB.isFinite ? bassDB : 0))
        self.midDB = min(12, max(-12, midDB.isFinite ? midDB : 0))
        self.trebleDB = min(12, max(-12, trebleDB.isFinite ? trebleDB : 0))
        self.lowCutHz = min(300, max(0, lowCutHz))
    }

    public static func from(preset: AudioChannelEQPreset) -> AudioChannelEQConfig {
        let g = preset.gains
        return AudioChannelEQConfig(preset: preset, bassDB: g.bass, midDB: g.mid, trebleDB: g.treble, lowCutHz: g.lowCutHz)
    }

    public var isIdentity: Bool {
        abs(stereoBalance ?? 0) < 0.01 && abs(trimDB ?? 0) < 0.01 && abs(bassDB) < 0.2 && abs(midDB) < 0.2 && abs(trebleDB) < 0.2 && lowCutHz <= 10
    }

    public func ffmpegAudioFilters() -> [String] {
        guard !isIdentity else { return [] }
        var out: [String] = []
        if let trimDB, abs(trimDB) >= 0.01 {
            out.append(String(format: "volume=%.2fdB", min(6, max(-60, trimDB))))
        }
        if lowCutHz > 10 {
            out.append("highpass=f=\(lowCutHz)")
        }
        if abs(bassDB) >= 0.2 {
            out.append(String(format: "equalizer=f=120:t=q:w=1.0:g=%.1f", bassDB))
        }
        if abs(midDB) >= 0.2 {
            out.append(String(format: "equalizer=f=1500:t=q:w=1.1:g=%.1f", midDB))
        }
        if abs(trebleDB) >= 0.2 {
            out.append(String(format: "equalizer=f=6000:t=q:w=1.0:g=%.1f", trebleDB))
        }
        return out
    }
}

// MARK: - 5. 동적 리프레임 (움직이는 인물 실시간 추적)

public struct DynamicReframePoint: Codable, Sendable, Equatable, Hashable {
    public var time: TimeInterval
    /// 가로 추적 중심 (0.0 왼쪽 ~ 0.5 중앙 ~ 1.0 오른쪽).
    public var focusX: Double
    /// 세로 추적 중심 (0.0 상단 ~ 0.5 중앙 ~ 1.0 하단).
    public var focusY: Double

    public init(time: TimeInterval, focusX: Double, focusY: Double = 0.45) {
        self.time = max(0, time.isFinite ? time : 0)
        self.focusX = min(1.0, max(0.0, focusX.isFinite ? focusX : 0.5))
        self.focusY = min(1.0, max(0.0, focusY.isFinite ? focusY : 0.45))
    }
}

public struct DynamicReframeTrack: Codable, Sendable, Equatable, Hashable {
    public var isEnabled: Bool
    public var points: [DynamicReframePoint]

    public init(isEnabled: Bool = false, points: [DynamicReframePoint] = []) {
        self.isEnabled = isEnabled
        self.points = points.sorted { $0.time < $1.time }
    }

    public var isActive: Bool { isEnabled && !points.isEmpty }

    public func focusX(at time: TimeInterval) -> Double {
        guard !points.isEmpty else { return 0.5 }
        if points.count == 1 || time <= points[0].time { return points[0].focusX }
        if let last = points.last, time >= last.time { return last.focusX }
        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            if time >= a.time && time <= b.time {
                let u = (time - a.time) / max(1e-5, b.time - a.time)
                return a.focusX + (b.focusX - a.focusX) * u
            }
        }
        return 0.5
    }

    /// 급격한 카메라 튐을 줄이기 위해 지수 이동 평균(EMA) 스무딩을 적용합니다.
    public static func smoothed(_ raw: [DynamicReframePoint], alpha: Double = 0.28) -> [DynamicReframePoint] {
        let sorted = raw.sorted { $0.time < $1.time }
        guard sorted.count > 1 else { return sorted }
        let a = min(0.9, max(0.05, alpha))
        var out: [DynamicReframePoint] = [sorted[0]]
        for i in 1..<sorted.count {
            let prev = out[i - 1]
            let cur = sorted[i]
            out.append(DynamicReframePoint(
                time: cur.time,
                focusX: prev.focusX * (1 - a) + cur.focusX * a,
                focusY: prev.focusY * (1 - a) + cur.focusY * a
            ))
        }
        return out
    }

    /// FFmpeg `crop` 필터의 동적 x 표현식(구간별 선형 보간)을 생성합니다.
    public func ffmpegDynamicCropFilter(targetAspectRatio: Double, maxKnots: Int = 16) -> String? {
        guard isActive else { return nil }
        let knots = PersonStoryEngine.stratifiedSample(points, limit: max(2, min(maxKnots, points.count)))
        let ratioStr = String(format: "%.6f", targetAspectRatio)

        // 구간별 focusX 표현식 구축 (우측부터 중첩 if)
        var expr = String(format: "%.4f", knots.last?.focusX ?? 0.5)
        if knots.count >= 2 {
            for i in stride(from: knots.count - 2, through: 0, by: -1) {
                let a = knots[i]
                let b = knots[i + 1]
                let dt = max(0.05, b.time - a.time)
                let segExpr = String(
                    format: "(%.4f+(%.4f)*max(0,min(1,(t-%.3f)/%.3f)))",
                    a.focusX, b.focusX - a.focusX, a.time, dt
                )
                expr = String(format: "if(lt(t,%.3f),%@,%@)", b.time, segExpr, expr)
            }
        }
        return "crop='if(gt(iw/ih,\(ratioStr)),ih*\(ratioStr),iw)':'if(gt(iw/ih,\(ratioStr)),ih,iw/\(ratioStr))':'(iw-out_w)*\(expr)':'(ih-out_h)/2'"
    }
}

// MARK: - 6. 모션 트래킹 부착물 (자막 · 스티커 · 이미지를 물체에 부착)

public enum MotionAttachmentKind: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case text
    case sticker
    case image

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .text: "추적 자막"
        case .sticker: "추적 스티커"
        case .image: "추적 이미지"
        }
    }
}

public struct MotionTrackPoint: Codable, Sendable, Equatable, Hashable {
    public var time: TimeInterval
    /// 정규화 중심 좌표 (0.0~1.0, 좌상단 원점).
    public var x: Double
    public var y: Double
    public var scale: Double

    public init(time: TimeInterval, x: Double, y: Double, scale: Double = 1.0) {
        self.time = max(0, time)
        self.x = min(1, max(0, x))
        self.y = min(1, max(0, y))
        self.scale = min(3.0, max(0.2, scale))
    }
}

public struct MotionTrackedAttachment: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var kind: MotionAttachmentKind
    public var text: String
    public var stickerEmoji: String
    public var imagePath: String?
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var fontSize: Double
    public var accentColorHex: String
    public var points: [MotionTrackPoint]

    public init(
        id: UUID = UUID(),
        kind: MotionAttachmentKind = .text,
        text: String = "여기에 주목!",
        stickerEmoji: String = "🔥",
        imagePath: String? = nil,
        startTime: TimeInterval,
        endTime: TimeInterval,
        fontSize: Double = 24,
        accentColorHex: String = "#FACC15",
        points: [MotionTrackPoint] = []
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.stickerEmoji = stickerEmoji
        self.imagePath = imagePath
        self.startTime = max(0, startTime)
        self.endTime = max(self.startTime + 0.2, endTime)
        self.fontSize = min(72, max(12, fontSize))
        self.accentColorHex = accentColorHex
        self.points = points.sorted { $0.time < $1.time }
    }

    public func position(at time: TimeInterval) -> MotionTrackPoint? {
        guard time >= startTime && time <= endTime, !points.isEmpty else { return nil }
        if points.count == 1 || time <= points[0].time { return points[0] }
        if let last = points.last, time >= last.time { return last }
        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            if time >= a.time && time <= b.time {
                let u = (time - a.time) / max(1e-5, b.time - a.time)
                return MotionTrackPoint(
                    time: time,
                    x: a.x + (b.x - a.x) * u,
                    y: a.y + (b.y - a.y) * u,
                    scale: a.scale + (b.scale - a.scale) * u
                )
            }
        }
        return points.last
    }
}

// MARK: - 7. 영상 전체 디자인 템플릿 (원클릭 풀패키지)

public enum VideoDesignTemplate: String, CaseIterable, Identifiable, Sendable {
    case shortsViral
    case varietyPop
    case cinematicVlog
    case techReview
    case documentaryFilm
    case retroVHS

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .shortsViral: "쇼츠 임팩트 (9:16)"
        case .varietyPop: "예능 · 하이라이트"
        case .cinematicVlog: "시네마 브이로그"
        case .techReview: "깔끔 테크 리뷰"
        case .documentaryFilm: "다큐멘터리 필름"
        case .retroVHS: "레트로 팝 컷"
        }
    }

    public var subtitle: String {
        switch self {
        case .shortsViral: "9:16 크롭 · 비비드 LUT · 팝 자막 · 줌인 전환 · 대사 복원"
        case .varietyPop: "16:9 · 경쾌한 슬라이드 전환 · 펀치 키프레임 · 보컬 EQ"
        case .cinematicVlog: "16:9 · 파스텔 LUT · 디졸브 전환 · 서서히 줌인 · 24fps"
        case .techReview: "16:9 · 4K 60fps · 대사 복원 + 잔향 제거 · 깔끔 화이트 자막"
        case .documentaryFilm: "16:9 · 코닥 필름 LUT · 암전 전환 · 시네마 비네트"
        case .retroVHS: "16:9 · 틸&오렌지 · 픽셀/원형 전환 · 몽타주 리듬"
        }
    }

    public var symbol: String {
        switch self {
        case .shortsViral: "flame.fill"
        case .varietyPop: "sparkles.tv.fill"
        case .cinematicVlog: "film.fill"
        case .techReview: "desktopcomputer"
        case .documentaryFilm: "camera.aperture"
        case .retroVHS: "sparkles"
        }
    }

    /// 프로젝트 전체(화면비율·색감·LUT·전환·키프레임·자막스타일·음성복원·출력옵션)에 템플릿을 일괄 적용합니다.
    public func apply(to project: inout VideoEditProject) {
        switch self {
        case .shortsViral:
            project.aspectPreset = .shortForm9x16
            project.colorEffect.isEnabled = true
            project.colorEffect.advanced = AdvancedColorGradingConfig(lutPreset: .vividShorts)
            project.exportOptions.voiceEnhancement = VoiceEnhancementConfig(enableNoiseReduction: true, enableVoiceRestoration: true, enableDereverb: false, strength: 0.7)
            for idx in project.clips.indices {
                if idx > 0 { project.clips[idx].transitionIn = VideoClipTransition(type: .zoomIn, duration: 0.35) }
                if idx == 0 { project.clips[idx].keyframes = ClipKeyframePreset.dynamicPunch.keyframes }
            }
            for idx in project.subtitleTracks.indices {
                project.subtitleTracks[idx].style.fontSize = 36
                project.subtitleTracks[idx].style.textColorHex = "#FFD60A"
                project.subtitleTracks[idx].style.positionY = 0.76
            }

        case .varietyPop:
            project.aspectPreset = .landscape16x9
            project.colorEffect.isEnabled = true
            project.colorEffect.advanced = AdvancedColorGradingConfig(lutPreset: .vividShorts, hslSaturationDelta: 0.1)
            project.exportOptions.voiceEnhancement = VoiceEnhancementConfig(enableNoiseReduction: true, enableVoiceRestoration: true, enableDereverb: false, strength: 0.6)
            for idx in project.clips.indices where idx > 0 {
                project.clips[idx].transitionIn = VideoClipTransition(type: idx % 2 == 0 ? .slideLeft : .wipeRight, duration: 0.4)
            }
            for idx in project.subtitleTracks.indices {
                project.subtitleTracks[idx].style.fontSize = 32
                project.subtitleTracks[idx].style.textColorHex = "#FFFFFF"
                project.subtitleTracks[idx].style.positionY = 0.86
            }

        case .cinematicVlog:
            project.aspectPreset = .landscape16x9
            project.exportOptions.frameRate = .fps24
            project.colorEffect.isEnabled = true
            project.colorEffect.advanced = AdvancedColorGradingConfig(lutPreset: .pastelVlog)
            for idx in project.clips.indices {
                if idx > 0 { project.clips[idx].transitionIn = VideoClipTransition(type: .crossDissolve, duration: 0.7) }
                if idx % 2 == 0 { project.clips[idx].keyframes = ClipKeyframePreset.slowZoomIn.keyframes }
            }

        case .techReview:
            project.aspectPreset = .landscape16x9
            project.resolutionPreset = .p2160
            project.exportOptions.frameRate = .fps60
            project.colorEffect.isEnabled = true
            project.colorEffect.sharpness = 0.25
            project.colorEffect.advanced = AdvancedColorGradingConfig(lutPreset: .none, toneCurve: ToneCurveConfig(shadows: 0.22, highlights: 0.78))
            project.exportOptions.voiceEnhancement = VoiceEnhancementConfig(enableNoiseReduction: true, enableVoiceRestoration: true, enableDereverb: true, strength: 0.75)

        case .documentaryFilm:
            project.aspectPreset = .landscape16x9
            project.exportOptions.frameRate = .fps24
            project.colorEffect.isEnabled = true
            project.colorEffect.advanced = AdvancedColorGradingConfig(lutPreset: .kodakFilm)
            for idx in project.clips.indices {
                if idx > 0 { project.clips[idx].transitionIn = VideoClipTransition(type: .fadeToBlack, duration: 0.8) }
                project.clips[idx].mask = ClipMaskConfig(shape: .vignette, width: 0.75, height: 0.75)
            }

        case .retroVHS:
            project.aspectPreset = .landscape16x9
            project.colorEffect.isEnabled = true
            project.colorEffect.advanced = AdvancedColorGradingConfig(lutPreset: .tealOrange)
            for idx in project.clips.indices where idx > 0 {
                project.clips[idx].transitionIn = VideoClipTransition(type: idx % 2 == 0 ? .pixelize : .circleOpen, duration: 0.45)
            }
        }
    }
}

// MARK: - 8. 온라인 효과음 · 스톡 영상 라이브러리 모델

public enum StockMediaKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case soundEffect
    case stockVideo

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .soundEffect: "효과음 (SFX)"
        case .stockVideo: "스톡 영상"
        }
    }
}

public struct StockMediaItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: StockMediaKind
    public let title: String
    public let category: String
    public let duration: TimeInterval
    public let provider: String
    public let previewURL: URL?
    public let downloadURL: URL?
    /// 내장 FFmpeg 프로 효과음 신디사이저 레시피(네트워크 없이 즉시 생성 가능).
    public let synthesizedSFXFilter: String?

    public init(
        id: String,
        kind: StockMediaKind,
        title: String,
        category: String,
        duration: TimeInterval,
        provider: String,
        previewURL: URL? = nil,
        downloadURL: URL? = nil,
        synthesizedSFXFilter: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.category = category
        self.duration = duration
        self.provider = provider
        self.previewURL = previewURL
        self.downloadURL = downloadURL
        self.synthesizedSFXFilter = synthesizedSFXFilter
    }
}
