import CoreGraphics
import Foundation

/// 지금 맥을 쓰고 있는지 마우스 움직임으로 알려 줍니다. 위치는 읽지 않고 마지막으로 움직인 뒤 지난 시간만 봅니다.
enum MacActivity {
    static func secondsSinceMouseMove() -> TimeInterval {
        // 버튼을 누른 채 끌면 mouseMoved 대신 dragged로 들어옵니다. 원격 제어로 움직인 것도 함께 봅니다.
        let moves: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        return [CGEventSourceStateID.hidSystemState, .combinedSessionState]
            .flatMap { state in moves.map { CGEventSource.secondsSinceLastEventType(state, eventType: $0) } }
            .min() ?? 0
    }
}
