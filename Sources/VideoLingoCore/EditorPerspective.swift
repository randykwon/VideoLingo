import Foundation

/// 편집 모드의 숙련도 퍼스펙티브. 같은 기능을 쓰되, 역할에 맞춰 보이는 메뉴와 도구의 양을 바꿉니다.
/// 작업 데스크(기본 편집·멀티캠·색상 보정 등 "무엇을 하는가")와는 별개의 "얼마나 깊이 다루는가" 축입니다.
public enum EditorPerspective: String, CaseIterable, Identifiable, Comparable, Sendable {
    case simple
    case standard
    case pro

    /// 모든 창이 공유하는 저장 키(UserDefaults / @AppStorage).
    public static let storageKey = "editor.perspective"
    /// 처음 쓰는 사람에게 맞는 기본값: 핵심 편집은 다 보이고, 방송·정밀 도구는 숨깁니다.
    public static let defaultValue: EditorPerspective = .standard

    public var id: Self { self }

    public var title: String {
        switch self {
        case .simple: "심플"
        case .standard: "중간"
        case .pro: "전문가"
        }
    }

    public var symbol: String {
        switch self {
        case .simple: "leaf"
        case .standard: "square.grid.2x2"
        case .pro: "slider.horizontal.3"
        }
    }

    /// 전환할 때 상태 표시줄에 보여 줄 한 줄 설명.
    public var summary: String {
        switch self {
        case .simple: "자르기 · 자막 · BGM · 내보내기만 보여 줍니다"
        case .standard: "멀티 보기 · 전환 · 색감 · 미디어 빈까지 보여 줍니다"
        case .pro: "정밀 편집 · 멀티캠 · 방송 납품 · 고급 스튜디오까지 모두 보여 줍니다"
        }
    }

    /// 메뉴 단축키 숫자(⌃⌘1·2·3).
    public var shortcutDigit: Character {
        switch self {
        case .simple: "1"
        case .standard: "2"
        case .pro: "3"
        }
    }

    private var rank: Int {
        switch self {
        case .simple: 0
        case .standard: 1
        case .pro: 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }

    /// 이 퍼스펙티브에서 `minimum` 이상을 요구하는 기능이 보이는지.
    public func shows(_ minimum: EditorPerspective) -> Bool { self >= minimum }

    /// 저장된 값을 읽습니다. 알 수 없는 값이면 기본값.
    public init(storedValue: String?) {
        self = storedValue.flatMap(EditorPerspective.init(rawValue:)) ?? Self.defaultValue
    }
}
