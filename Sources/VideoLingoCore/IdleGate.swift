import Foundation

/// 맥을 쓰지 않은 지 충분히 지났는지 정합니다. 입력이 없어도 영상을 보는 중이면 쓰는 것으로 봅니다.
public struct IdleGate: Sendable {
    /// 이만큼 쓰지 않아야 일을 시작합니다.
    public static let defaultWait: TimeInterval = 10 * 60

    public enum Use: Sendable, Equatable { case input, screen }

    public var wait: TimeInterval
    /// 화면을 켜 두는 앱(영상 재생, 화상 회의 등)을 마지막으로 본 때.
    private var screenHeldAt: TimeInterval?

    public init(wait: TimeInterval = defaultWait) { self.wait = wait }

    /// 아직 기다려야 하면 그 까닭, 일해도 되면 nil입니다.
    /// - Parameters:
    ///   - now: 계속 늘어나는 시계(초).
    ///   - sinceInput: 마지막 키보드·마우스 입력에서 지난 시간(초).
    ///   - holdsScreen: 화면이 꺼지지 않게 하는 앱이 있는지.
    public mutating func blocker(now: TimeInterval, sinceInput: TimeInterval, holdsScreen: Bool) -> Use? {
        if holdsScreen { screenHeldAt = now }
        if holdsScreen { return .screen }
        if sinceInput < wait { return .input }
        if let screenHeldAt, now - screenHeldAt < wait { return .screen }
        return nil
    }
}
