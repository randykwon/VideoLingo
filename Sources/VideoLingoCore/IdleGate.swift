import Foundation

/// 맥을 쓰지 않은 지 충분히 지났는지 정합니다. 마우스 움직임만 봅니다. 키보드 입력이나 영상 재생은 보지 않습니다.
public enum IdleGate {
    /// 마우스가 이만큼 움직이지 않아야 일을 시작합니다.
    public static let wait: TimeInterval = 5 * 60

    public static func isIdle(sinceMouseMove: TimeInterval) -> Bool { sinceMouseMove >= wait }
}
