import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// 지금 맥을 쓰고 있는지 알려 줍니다. 무엇을 누르는지는 읽지 않고 마지막 입력에서 지난 시간만 봅니다.
enum MacActivity {
    static func secondsSinceInput() -> TimeInterval {
        // 모든 입력을 뜻하는 값(kCGAnyInputEventType). 원격 제어로 들어온 입력도 함께 봅니다.
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return min(CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: any),
                   CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any))
    }

    /// 영상 재생이나 화상 회의처럼 화면이 꺼지지 않게 하는 앱이 있는지.
    static func holdsScreen() -> Bool {
        var status: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess,
              let levels = status?.takeRetainedValue() as? [String: Int] else { return false }
        return [kIOPMAssertPreventUserIdleDisplaySleep, kIOPMAssertionTypeNoDisplaySleep].contains { (levels[$0 as String] ?? 0) > 0 }
    }
}
