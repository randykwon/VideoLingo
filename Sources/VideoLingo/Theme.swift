import AppKit
import Observation
import SwiftUI

/// 앱 외형(라이트/다크/시스템)
enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark
    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var displayName: String {
        switch self {
        case .system: String(localized: "시스템")
        case .light: String(localized: "라이트")
        case .dark: String(localized: "다크")
        }
    }
}

/// 앱 강조 색. .system은 사용자의 macOS 강조 색을 그대로 씁니다.
enum AccentTheme: String, CaseIterable, Identifiable, Sendable {
    case system, blue, purple, pink, red, orange, green, teal, graphite
    var id: String { rawValue }

    var color: Color? {
        switch self {
        case .system: nil
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
        case .red: .red
        case .orange: .orange
        case .green: .green
        case .teal: .teal
        case .graphite: .gray
        }
    }

    /// 설정 화면 미리보기용 스와치 색(시스템은 accentColor로 표시)
    var swatch: Color { color ?? .accentColor }

    var displayName: String {
        switch self {
        case .system: String(localized: "시스템 기본")
        case .blue: String(localized: "파랑")
        case .purple: String(localized: "보라")
        case .pink: String(localized: "분홍")
        case .red: String(localized: "빨강")
        case .orange: String(localized: "주황")
        case .green: String(localized: "초록")
        case .teal: String(localized: "청록")
        case .graphite: String(localized: "그래파이트")
        }
    }
}

/// 컨트롤 밀도(여백감)
enum InterfaceDensity: String, CaseIterable, Identifiable, Sendable {
    case comfortable, compact
    var id: String { rawValue }

    var controlSize: ControlSize {
        switch self {
        case .comfortable: .regular
        case .compact: .small
        }
    }

    var displayName: String {
        switch self {
        case .comfortable: String(localized: "보통")
        case .compact: String(localized: "컴팩트")
        }
    }
}

/// 영상 위에 겹쳐 표시하는 음량 바의 위치입니다.
enum VolumeBarPosition: String, CaseIterable, Identifiable, Sendable {
    case bottom, top
    var id: String { rawValue }

    var alignment: Alignment { self == .top ? .top : .bottom }
    var edge: Edge.Set { self == .top ? .top : .bottom }

    var displayName: String {
        switch self {
        case .bottom: String(localized: "아래")
        case .top: String(localized: "위")
        }
    }
}

/// 자막의 빠른 상단/하단 배치 영역입니다. 세부 좌표(X/Y)는 고급 설정에서 조절합니다.
enum SubtitleVerticalZone: String, CaseIterable, Identifiable, Sendable {
    case top
    case bottom

    var id: String { rawValue }

    var displayName: LocalizedStringKey {
        switch self {
        case .top: "상단"
        case .bottom: "하단"
        }
    }

    var symbol: String {
        switch self {
        case .top: "arrow.up.to.line"
        case .bottom: "arrow.down.to.line"
        }
    }
}

/// 앱 전역 UI 스타일(외형·강조색·밀도)을 관리합니다. 설정에서 바꾸면 즉시 반영됩니다.
@MainActor
@Observable
final class ThemeManager {
    static let shared = ThemeManager()

    var appearance: AppearanceMode {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "themeAppearance") }
    }
    var accent: AccentTheme {
        didSet { UserDefaults.standard.set(accent.rawValue, forKey: "themeAccent") }
    }
    var density: InterfaceDensity {
        didSet { UserDefaults.standard.set(density.rawValue, forKey: "themeDensity") }
    }
    /// 왼쪽 사이드바와 하단 결과 패널을 vibrancy 머티리얼로 만들어 뒤 배경이 은은히 비치게 합니다.
    var translucent: Bool {
        didSet { UserDefaults.standard.set(translucent, forKey: "themeTranslucent") }
    }
    /// 영상 위에 표시하는 재생 자막 색상입니다. sRGB 성분으로 저장해 앱 전체 창에 즉시 공유합니다.
    var subtitleColor: Color {
        didSet { Self.saveSubtitleColor(subtitleColor) }
    }

    var subtitleBackgroundColor: Color {
        didSet { Self.saveCaptionColor(subtitleBackgroundColor, key: "subtitleBackground") }
    }
    var subtitleOriginalColor: Color {
        didSet { Self.saveCaptionColor(subtitleOriginalColor, key: "subtitleOriginal") }
    }
    var subtitleBackgroundOpacity: Double {
        didSet { UserDefaults.standard.set(subtitleBackgroundOpacity, forKey: "subtitleBackgroundOpacity") }
    }

    func applySubtitlePreset(_ preset: SubtitleColorPreset) {
        subtitleColor = preset.foreground
        subtitleOriginalColor = preset.secondary
        subtitleBackgroundColor = preset.background
        subtitleBackgroundOpacity = preset.opacity
        subtitleOpacity = 1
    }

    private static func loadCaptionColor(key: String, fallback: Color) -> Color {
        guard let values = UserDefaults.standard.array(forKey: key) as? [Double],
              values.count == 3, values.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return fallback }
        return Color(.sRGB, red: values[0], green: values[1], blue: values[2])
    }

    private static func saveCaptionColor(_ color: Color, key: String) {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
        UserDefaults.standard.set([rgb.redComponent, rgb.greenComponent, rgb.blueComponent], forKey: key)
    }

    /// 영상 위 음량 바의 위치입니다. 기본은 일반적인 플레이어와 같은 아래쪽입니다.
    var volumeBarPosition: VolumeBarPosition {
        didSet { UserDefaults.standard.set(volumeBarPosition.rawValue, forKey: "volumeBarPosition") }
    }

    static let defaultSubtitleFontSize: Double = 20
    static let subtitleFontSizeRange: ClosedRange<Double> = 12...44
    static let defaultSubtitlePositionX: Double = 0.5
    static let defaultSubtitlePositionY: Double = 0.86
    static let defaultSubtitleTopY: Double = 0.14
    static let subtitlePositionRange: ClosedRange<Double> = 0.06...0.94
    static let subtitleMaxWidthRange: ClosedRange<Double> = 0.45...0.98
    static let subtitleStackSpacingRange: ClosedRange<Double> = 0...20

    /// 영상 위 자막의 불투명도입니다. 반투명하게 두면 자막이 화면을 덜 가립니다.
    var subtitleOpacity: Double {
        didSet { UserDefaults.standard.set(subtitleOpacity, forKey: "subtitleOpacity") }
    }

    /// 영상 위 자막의 가로 중심 위치 (0.06 왼쪽 ~ 0.94 오른쪽, 기본 0.50 중앙).
    var subtitlePositionX: Double {
        didSet {
            let clamped = min(Self.subtitlePositionRange.upperBound, max(Self.subtitlePositionRange.lowerBound, subtitlePositionX))
            if abs(subtitlePositionX - clamped) > 0.0001 {
                subtitlePositionX = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "subtitlePositionX")
        }
    }

    /// 영상 위 자막의 세로 중심 위치 (0.06 상단 ~ 0.94 하단, 기본 0.86 하단).
    var subtitlePositionY: Double {
        didSet {
            let clamped = min(Self.subtitlePositionRange.upperBound, max(Self.subtitlePositionRange.lowerBound, subtitlePositionY))
            if abs(subtitlePositionY - clamped) > 0.0001 {
                subtitlePositionY = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "subtitlePositionY")
        }
    }

    /// 자막이 차지할 수 있는 최대 가로 폭 비율 (0.45 ~ 0.98, 기본 0.92).
    var subtitleMaxWidthRatio: Double {
        didSet {
            let clamped = min(Self.subtitleMaxWidthRange.upperBound, max(Self.subtitleMaxWidthRange.lowerBound, subtitleMaxWidthRatio))
            if abs(subtitleMaxWidthRatio - clamped) > 0.0001 {
                subtitleMaxWidthRatio = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "subtitleMaxWidthRatio")
        }
    }

    /// 이중 자막(번역 + 원문) 사이의 세로 간격(pt, 기본 6).
    var subtitleStackSpacing: Double {
        didSet {
            let clamped = min(Self.subtitleStackSpacingRange.upperBound, max(Self.subtitleStackSpacingRange.lowerBound, subtitleStackSpacing))
            if abs(subtitleStackSpacing - clamped) > 0.0001 {
                subtitleStackSpacing = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "subtitleStackSpacing")
        }
    }

    /// 빠른 상단/하단 전환용 속성입니다. 전환 시 가장자리 여백(예: 86% ↔ 14%)을 대칭으로 유지합니다.
    var subtitleVerticalZone: SubtitleVerticalZone {
        get { subtitlePositionY < 0.5 ? .top : .bottom }
        set {
            switch newValue {
            case .top:
                guard subtitlePositionY >= 0.5 else { return }
                let mirrored = 1.0 - subtitlePositionY
                subtitlePositionY = min(0.38, max(Self.subtitlePositionRange.lowerBound, mirrored))
            case .bottom:
                guard subtitlePositionY < 0.5 else { return }
                let mirrored = 1.0 - subtitlePositionY
                subtitlePositionY = min(Self.subtitlePositionRange.upperBound, max(0.62, mirrored))
            }
        }
    }

    func resetSubtitlePosition() {
        subtitlePositionX = Self.defaultSubtitlePositionX
        subtitlePositionY = Self.defaultSubtitlePositionY
        subtitleMaxWidthRatio = 0.92
        subtitleStackSpacing = 6
    }

    /// 영상 위 자막의 글자 크기(pt)입니다. 단일 보기와 멀티 뷰 자막에 즉시 반영됩니다.
    var subtitleFontSize: Double {
        didSet {
            let clamped = min(Self.subtitleFontSizeRange.upperBound, max(Self.subtitleFontSizeRange.lowerBound, subtitleFontSize))
            if subtitleFontSize != clamped {
                subtitleFontSize = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "subtitleFontSize")
        }
    }

    var subtitleFontScale: Double {
        subtitleFontSize / Self.defaultSubtitleFontSize
    }

    func adjustSubtitleFontSize(by delta: Double) {
        subtitleFontSize = min(
            Self.subtitleFontSizeRange.upperBound,
            max(Self.subtitleFontSizeRange.lowerBound, (subtitleFontSize + delta).rounded())
        )
    }

    func resetSubtitleStyle() {
        applySubtitlePreset(.standard)
        subtitleFontSize = Self.defaultSubtitleFontSize
    }

    /// 반투명 상태인지 여부와 한 번에 전환하는 헬퍼입니다.
    var subtitleTranslucent: Bool { subtitleOpacity < 0.99 }

    func toggleSubtitleTranslucency() {
        subtitleOpacity = subtitleTranslucent ? 1 : 0.6
    }

    private init() {
        appearance = AppearanceMode(rawValue: UserDefaults.standard.string(forKey: "themeAppearance") ?? "") ?? .system
        accent = AccentTheme(rawValue: UserDefaults.standard.string(forKey: "themeAccent") ?? "") ?? .system
        density = InterfaceDensity(rawValue: UserDefaults.standard.string(forKey: "themeDensity") ?? "") ?? .comfortable
        translucent = UserDefaults.standard.bool(forKey: "themeTranslucent")
        subtitleColor = Self.loadSubtitleColor()
        subtitleBackgroundColor = Self.loadCaptionColor(key: "subtitleBackground", fallback: .black)
        subtitleOriginalColor = Self.loadCaptionColor(key: "subtitleOriginal", fallback: .white)
        subtitleBackgroundOpacity = (UserDefaults.standard.object(forKey: "subtitleBackgroundOpacity") as? Double)
            .map { $0.isFinite ? min(1, max(0, $0)) : 0.42 } ?? 0.42
        subtitleOpacity = (UserDefaults.standard.object(forKey: "subtitleOpacity") as? Double)
            .map { min(1, max(0.35, $0)) } ?? 1
        subtitleFontSize = (UserDefaults.standard.object(forKey: "subtitleFontSize") as? Double)
            .map { $0.isFinite ? min(Self.subtitleFontSizeRange.upperBound, max(Self.subtitleFontSizeRange.lowerBound, $0)) : Self.defaultSubtitleFontSize }
            ?? Self.defaultSubtitleFontSize
        subtitlePositionX = (UserDefaults.standard.object(forKey: "subtitlePositionX") as? Double)
            .map { $0.isFinite ? min(Self.subtitlePositionRange.upperBound, max(Self.subtitlePositionRange.lowerBound, $0)) : Self.defaultSubtitlePositionX }
            ?? Self.defaultSubtitlePositionX
        subtitlePositionY = (UserDefaults.standard.object(forKey: "subtitlePositionY") as? Double)
            .map { $0.isFinite ? min(Self.subtitlePositionRange.upperBound, max(Self.subtitlePositionRange.lowerBound, $0)) : Self.defaultSubtitlePositionY }
            ?? Self.defaultSubtitlePositionY
        subtitleMaxWidthRatio = (UserDefaults.standard.object(forKey: "subtitleMaxWidthRatio") as? Double)
            .map { $0.isFinite ? min(Self.subtitleMaxWidthRange.upperBound, max(Self.subtitleMaxWidthRange.lowerBound, $0)) : 0.92 }
            ?? 0.92
        subtitleStackSpacing = (UserDefaults.standard.object(forKey: "subtitleStackSpacing") as? Double)
            .map { $0.isFinite ? min(Self.subtitleStackSpacingRange.upperBound, max(Self.subtitleStackSpacingRange.lowerBound, $0)) : 6 }
            ?? 6
        volumeBarPosition = VolumeBarPosition(
            rawValue: UserDefaults.standard.string(forKey: "volumeBarPosition") ?? ""
        ) ?? .bottom
    }

    var colorScheme: ColorScheme? { appearance.colorScheme }
    var accentColor: Color? { accent.color }
    var controlSize: ControlSize { density.controlSize }

    func apply(_ preset: ThemePreset) {
        appearance = preset.appearance
        accent = preset.accent
        density = preset.density
        translucent = preset.translucent
    }

    func resetSubtitleColor() {
        subtitleColor = .white
    }

    private static func loadSubtitleColor() -> Color {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "subtitleColorRed") != nil else { return .white }
        return Color(
            red: defaults.double(forKey: "subtitleColorRed"),
            green: defaults.double(forKey: "subtitleColorGreen"),
            blue: defaults.double(forKey: "subtitleColorBlue"),
            opacity: defaults.object(forKey: "subtitleColorAlpha") == nil ? 1 : defaults.double(forKey: "subtitleColorAlpha")
        )
    }

    private static func saveSubtitleColor(_ color: Color) {
        guard let converted = NSColor(color).usingColorSpace(.sRGB) else { return }
        let defaults = UserDefaults.standard
        defaults.set(converted.redComponent, forKey: "subtitleColorRed")
        defaults.set(converted.greenComponent, forKey: "subtitleColorGreen")
        defaults.set(converted.blueComponent, forKey: "subtitleColorBlue")
        defaults.set(converted.alphaComponent, forKey: "subtitleColorAlpha")
    }
}

/// 외형·강조색·밀도·반투명을 한 번에 적용하는 명명된 프리셋.
enum ThemePreset: String, CaseIterable, Identifiable, Sendable {
    case standard, minimal, vivid, darkFocus, glass
    var id: String { rawValue }

    var appearance: AppearanceMode {
        switch self {
        case .standard, .vivid, .glass: .system
        case .minimal: .light
        case .darkFocus: .dark
        }
    }
    var accent: AccentTheme {
        switch self {
        case .standard, .glass: .system
        case .minimal: .graphite
        case .vivid: .purple
        case .darkFocus: .blue
        }
    }
    var density: InterfaceDensity {
        self == .minimal ? .compact : .comfortable
    }
    var translucent: Bool { self == .glass }

    var displayName: String {
        switch self {
        case .standard: String(localized: "기본")
        case .minimal: String(localized: "미니멀")
        case .vivid: String(localized: "선명")
        case .darkFocus: String(localized: "다크 포커스")
        case .glass: String(localized: "글래스")
        }
    }

    var symbol: String {
        switch self {
        case .standard: "circle.lefthalf.filled"
        case .minimal: "square"
        case .vivid: "paintpalette"
        case .darkFocus: "moon.stars"
        case .glass: "square.on.square.dashed"
        }
    }
}

/// NSVisualEffectView를 SwiftUI 배경으로 사용해 뒤 배경이 비치는 vibrancy를 줍니다.
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blending: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blending
        view.state = .active
    }
}

/// Fixed caption colors keep their contrast independent of the app's light/dark appearance.
enum SubtitleColorPreset: String, CaseIterable, Identifiable {
    case standard, yellow, light, cinema
    var id: Self { self }
    var title: String {
        switch self {
        case .standard: String(localized: "흰 글자 · 검정 배경")
        case .yellow: String(localized: "노란 글자 · 검정 배경")
        case .light: String(localized: "검정 글자 · 흰 배경")
        case .cinema: String(localized: "흰 글자 · 배경 없음")
        }
    }
    var foreground: Color {
        switch self {
        case .standard, .cinema: Color(.sRGB, white: 1, opacity: 1)
        case .yellow: Color(.sRGB, red: 1, green: 0.9, blue: 0.2)
        case .light: Color(.sRGB, white: 0, opacity: 1)
        }
    }
    var secondary: Color {
        self == .light ? Color(.sRGB, white: 0.15, opacity: 1) : Color(.sRGB, white: 1, opacity: 1)
    }
    var background: Color {
        Color(.sRGB, white: self == .light ? 1 : 0, opacity: 1)
    }
    var opacity: Double {
        switch self {
        case .standard: 0.42
        case .yellow: 0.65
        case .light: 0.85
        case .cinema: 0
        }
    }
}
