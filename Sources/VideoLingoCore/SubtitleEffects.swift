import Foundation

// MARK: - 자막 애니메이션 · 비주얼 효과 · 원클릭 프리셋

/// 자막의 등장·진행·퇴장 애니메이션 효과입니다.
public enum SubtitleAnimationEffect: String, Codable, Sendable, CaseIterable, Identifiable {
    case none
    case fade
    case pop
    case slideUp
    case slideDown
    case typewriter
    case karaokeWord

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: "없음"
        case .fade: "페이드 인·아웃"
        case .pop: "팝 바운스 (숏폼)"
        case .slideUp: "아래에서 슬라이드"
        case .slideDown: "위에서 슬라이드"
        case .typewriter: "타자기 타이핑"
        case .karaokeWord: "노래방 단어 강조"
        }
    }

    public var symbol: String {
        switch self {
        case .none: "minus"
        case .fade: "circle.lefthalf.filled"
        case .pop: "sparkles"
        case .slideUp: "arrow.up.circle"
        case .slideDown: "arrow.down.circle"
        case .typewriter: "keyboard"
        case .karaokeWord: "music.mic"
        }
    }
}

/// 자막의 외형·장식 비주얼 스타일 효과입니다.
public enum SubtitleVisualEffect: String, Codable, Sendable, CaseIterable, Identifiable {
    case classic
    case youtubeOutline
    case neonGlow
    case glassPill
    case broadcastBar
    case highlighterBox
    case cinemaLetterbox

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .classic: "기본 박스"
        case .youtubeOutline: "유튜브 굵은 외곽선"
        case .neonGlow: "네온 글로우"
        case .glassPill: "글래스 캡슐"
        case .broadcastBar: "방송·뉴스 하단바"
        case .highlighterBox: "형광펜 마커"
        case .cinemaLetterbox: "영화 시네마"
        }
    }

    public var symbol: String {
        switch self {
        case .classic: "rectangle.fill"
        case .youtubeOutline: "textformat.abc"
        case .neonGlow: "sun.max.fill"
        case .glassPill: "capsule.fill"
        case .broadcastBar: "menubar.rectangle"
        case .highlighterBox: "highlighter"
        case .cinemaLetterbox: "film"
        }
    }
}

/// 원클릭으로 적용할 수 있는 자막 스타일·효과 통합 프리셋입니다.
public enum SubtitleStylePreset: String, CaseIterable, Identifiable, Sendable {
    case cleanDefault
    case youtubeVariety
    case shortsKaraoke
    case cyberNeon
    case broadcastNews
    case highlighterPop
    case typewriterNote
    case cinemaMinimal

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .cleanDefault: "기본 깔끔"
        case .youtubeVariety: "유튜브 예능"
        case .shortsKaraoke: "숏폼 노래방"
        case .cyberNeon: "사이버 네온"
        case .broadcastNews: "방송·뉴스 바"
        case .highlighterPop: "형광펜 강조"
        case .typewriterNote: "타자기 자막"
        case .cinemaMinimal: "영화 시네마"
        }
    }

    public var subtitle: String {
        switch self {
        case .cleanDefault: "반투명 박스 · 정돈된 기본형"
        case .youtubeVariety: "굵은 외곽선 · 팝 바운스"
        case .shortsKaraoke: "단어별 노란색 실시간 강조"
        case .cyberNeon: "시안 네온 발광 · 페이드"
        case .broadcastNews: "강조 세로바 · 슬라이드 업"
        case .highlighterPop: "노란 형광펜 · 굵은 흑색 글자"
        case .typewriterNote: "한 글자씩 타이핑 연출"
        case .cinemaMinimal: "넓은 자간 · 부드러운 페이드"
        }
    }

    public var style: SubtitleRenderStyle {
        switch self {
        case .cleanDefault:
            return SubtitleRenderStyle()
        case .youtubeVariety:
            return SubtitleRenderStyle(
                fontName: "Apple SD Gothic Neo",
                fontSize: 30,
                isBold: true,
                isItalic: false,
                textColorHex: "#FFF566",
                outlineColorHex: "#111111",
                outlineWidth: 3.5,
                backgroundColorHex: "#000000",
                backgroundOpacity: 0.0,
                positionY: 0.85,
                animation: .pop,
                animationDuration: 0.22,
                visualEffect: .youtubeOutline,
                accentColorHex: "#FF5E57",
                shadowIntensity: 0.9,
                letterSpacing: 0.3,
                cornerRadius: 8
            )
        case .shortsKaraoke:
            return SubtitleRenderStyle(
                fontName: "Apple SD Gothic Neo",
                fontSize: 32,
                isBold: true,
                isItalic: false,
                textColorHex: "#FFFFFF",
                outlineColorHex: "#000000",
                outlineWidth: 3.2,
                backgroundColorHex: "#000000",
                backgroundOpacity: 0.35,
                positionY: 0.78,
                animation: .karaokeWord,
                animationDuration: 0.18,
                visualEffect: .youtubeOutline,
                accentColorHex: "#FFD60A",
                shadowIntensity: 0.85,
                letterSpacing: 0.2,
                cornerRadius: 12
            )
        case .cyberNeon:
            return SubtitleRenderStyle(
                fontName: "Apple SD Gothic Neo",
                fontSize: 28,
                isBold: true,
                isItalic: false,
                textColorHex: "#E8FFFF",
                outlineColorHex: "#00E5FF",
                outlineWidth: 1.5,
                backgroundColorHex: "#08121E",
                backgroundOpacity: 0.25,
                positionY: 0.86,
                animation: .fade,
                animationDuration: 0.28,
                visualEffect: .neonGlow,
                accentColorHex: "#00E5FF",
                shadowIntensity: 1.0,
                letterSpacing: 1.0,
                cornerRadius: 14
            )
        case .broadcastNews:
            return SubtitleRenderStyle(
                fontName: "Apple SD Gothic Neo",
                fontSize: 25,
                isBold: true,
                isItalic: false,
                textColorHex: "#FFFFFF",
                outlineColorHex: "#000000",
                outlineWidth: 0.8,
                backgroundColorHex: "#141A26",
                backgroundOpacity: 0.86,
                positionY: 0.88,
                animation: .slideUp,
                animationDuration: 0.24,
                visualEffect: .broadcastBar,
                accentColorHex: "#FF3B30",
                shadowIntensity: 0.5,
                letterSpacing: 0.4,
                cornerRadius: 4
            )
        case .highlighterPop:
            return SubtitleRenderStyle(
                fontName: "Apple SD Gothic Neo",
                fontSize: 27,
                isBold: true,
                isItalic: false,
                textColorHex: "#111111",
                outlineColorHex: "#FFFFFF",
                outlineWidth: 0.0,
                backgroundColorHex: "#FFE600",
                backgroundOpacity: 0.94,
                positionY: 0.86,
                animation: .pop,
                animationDuration: 0.20,
                visualEffect: .highlighterBox,
                accentColorHex: "#FF3B30",
                shadowIntensity: 0.35,
                letterSpacing: 0.2,
                cornerRadius: 6
            )
        case .typewriterNote:
            return SubtitleRenderStyle(
                fontName: "Menlo",
                fontSize: 22,
                isBold: true,
                isItalic: false,
                textColorHex: "#F5F7FA",
                outlineColorHex: "#000000",
                outlineWidth: 1.0,
                backgroundColorHex: "#10141C",
                backgroundOpacity: 0.72,
                positionY: 0.88,
                animation: .typewriter,
                animationDuration: 0.25,
                visualEffect: .glassPill,
                accentColorHex: "#30D158",
                shadowIntensity: 0.4,
                letterSpacing: 0.5,
                cornerRadius: 16
            )
        case .cinemaMinimal:
            return SubtitleRenderStyle(
                fontName: "Apple SD Gothic Neo",
                fontSize: 23,
                isBold: false,
                isItalic: false,
                textColorHex: "#F4F1EA",
                outlineColorHex: "#000000",
                outlineWidth: 1.2,
                backgroundColorHex: "#000000",
                backgroundOpacity: 0.0,
                positionY: 0.90,
                animation: .fade,
                animationDuration: 0.38,
                visualEffect: .cinemaLetterbox,
                accentColorHex: "#F4D06F",
                shadowIntensity: 0.75,
                letterSpacing: 2.2,
                cornerRadius: 0
            )
        }
    }
}

/// 특정 재생 시각 `time`에서 자막 큐에 적용될 결정적(Deterministic) 애니메이션 상태입니다.
/// 실시간 프리뷰(`EditorSubtitlePreviewOverlay`)와 번인 내보내기(`SubtitleBurnInCompositor`)가
/// 완전히 동일한 수식으로 프레임을 렌더링하도록 공용으로 사용합니다.
public struct SubtitleFrameState: Sendable, Equatable {
    public let opacity: Double
    public let scale: Double
    /// 세로 이동 오프셋(화면 높이 비율, 양수=아래쪽, 음수=위쪽).
    public let offsetYFraction: Double
    /// 표시할 텍스트(타자기 효과 시 앞부분만 점진 노출).
    public let displayText: String
    /// 노래방 단어 강조 시 현재 강조할 단어 인덱스(0-based, 없으면 nil).
    public let activeWordIndex: Int?
    /// 공백 기준 분리된 단어 목록(노래방 효과용).
    public let words: [String]

    public init(
        opacity: Double,
        scale: Double,
        offsetYFraction: Double,
        displayText: String,
        activeWordIndex: Int?,
        words: [String]
    ) {
        self.opacity = opacity
        self.scale = scale
        self.offsetYFraction = offsetYFraction
        self.displayText = displayText
        self.activeWordIndex = activeWordIndex
        self.words = words
    }
}

public enum SubtitleEffectEvaluator {

    /// 주어진 재생 시각 `time`에서 자막 큐의 투명도·크기·이동·타자기/노래방 상태를 계산합니다.
    public static func evaluate(
        cue: EditableSubtitleCue,
        style: SubtitleRenderStyle,
        at time: TimeInterval
    ) -> SubtitleFrameState {
        let fullText = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = fullText.split(whereSeparator: \.isWhitespace).map(String.init)
        let dur = max(0.1, cue.duration)
        let elapsed = max(0, min(dur, time - cue.startTime))
        let remaining = max(0, dur - elapsed)
        let animDur = min(dur * 0.45, max(0.06, style.animationDuration))

        let inT = min(1.0, elapsed / animDur)
        let outT = min(1.0, remaining / max(0.06, animDur * 0.75))
        // 부드러운 ease-out cubic
        let easeOutIn = 1.0 - pow(1.0 - inT, 3)

        switch style.animation {
        case .none:
            return SubtitleFrameState(
                opacity: 1.0,
                scale: 1.0,
                offsetYFraction: 0,
                displayText: fullText,
                activeWordIndex: nil,
                words: words
            )

        case .fade:
            return SubtitleFrameState(
                opacity: min(inT, outT),
                scale: 1.0,
                offsetYFraction: 0,
                displayText: fullText,
                activeWordIndex: nil,
                words: words
            )

        case .pop:
            // 탄성 오버슈트 곡선 (0.68 -> 1.09 -> 1.0)
            let popScale: Double
            if inT < 0.65 {
                let p = inT / 0.65
                popScale = 0.68 + (1.09 - 0.68) * (1.0 - pow(1.0 - p, 2))
            } else if inT < 1.0 {
                let p = (inT - 0.65) / 0.35
                popScale = 1.09 - 0.09 * p
            } else {
                popScale = 1.0
            }
            return SubtitleFrameState(
                opacity: min(1.0, inT * 2.2) * min(1.0, outT * 1.4),
                scale: popScale,
                offsetYFraction: 0,
                displayText: fullText,
                activeWordIndex: nil,
                words: words
            )

        case .slideUp:
            let yShift = (1.0 - easeOutIn) * 0.045
            return SubtitleFrameState(
                opacity: min(easeOutIn, outT),
                scale: 1.0,
                offsetYFraction: yShift,
                displayText: fullText,
                activeWordIndex: nil,
                words: words
            )

        case .slideDown:
            let yShift = -(1.0 - easeOutIn) * 0.045
            return SubtitleFrameState(
                opacity: min(easeOutIn, outT),
                scale: 1.0,
                offsetYFraction: yShift,
                displayText: fullText,
                activeWordIndex: nil,
                words: words
            )

        case .typewriter:
            // 전체 큐 시간의 앞 78% 동안 글자를 점진적으로 타이핑 노출
            let chars = Array(fullText)
            let revealSpan = max(0.15, dur * 0.78)
            let progress = min(1.0, elapsed / revealSpan)
            let count = chars.isEmpty ? 0 : max(1, Int(ceil(Double(chars.count) * progress)))
            let shown = String(chars.prefix(count))
            return SubtitleFrameState(
                opacity: min(1.0, outT * 1.5),
                scale: 1.0,
                offsetYFraction: 0,
                displayText: shown,
                activeWordIndex: nil,
                words: words
            )

        case .karaokeWord:
            let activeIdx: Int?
            if words.isEmpty {
                activeIdx = nil
            } else {
                let progress = min(0.999, elapsed / dur)
                activeIdx = cue.wordIndex(progress, count: words.count) ?? min(words.count - 1, max(0, Int(floor(progress * Double(words.count)))))
            }
            let popIn = inT < 1.0 ? (0.92 + 0.08 * easeOutIn) : 1.0
            return SubtitleFrameState(
                opacity: min(1.0, inT * 2.5) * min(1.0, outT * 1.6),
                scale: popIn,
                offsetYFraction: 0,
                displayText: fullText,
                activeWordIndex: activeIdx,
                words: words
            )
        }
    }
}
