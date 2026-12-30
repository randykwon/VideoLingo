import Foundation

/// 끝난 번역을 다듬는 일이 아직 번역할 영상의 속도를 빼앗지 않게 차례를 정합니다.
/// 받아쓰기·번역이 하나라도 돌면 다듬기는 쉬고, 다듬기끼리는 한 번에 하나만 합니다.
public struct RefinementQueue: Sendable {
    /// 한 영상이 끝나고 다음 영상이 시작되기까지의 짧은 틈에 끼어들지 않게 기다리는 시간입니다.
    public static let grace: TimeInterval = 15

    private var working: Set<UUID> = []
    private var refining: [UUID] = []
    private var lastWorkedAt: TimeInterval?

    public init() {}

    public mutating func beginWork(_ id: UUID) { working.insert(id) }

    public mutating func endWork(_ id: UUID, now: TimeInterval) {
        if working.remove(id) != nil { lastWorkedAt = now }
    }

    public mutating func beginRefining(_ id: UUID) {
        if !refining.contains(id) { refining.append(id) }
    }

    public mutating func endRefining(_ id: UUID) { refining.removeAll { $0 == id } }

    public func mayRefine(_ id: UUID, now: TimeInterval) -> Bool {
        guard working.isEmpty, refining.first == id else { return false }
        return lastWorkedAt.map { now - $0 >= Self.grace } ?? true
    }
}
