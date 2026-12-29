import Testing
@testable import VideoLingoCore

@Suite struct IdleGateTests {
    @Test func waitsFiveMinutesAfterMouseMoves() {
        #expect(!IdleGate.isIdle(sinceMouseMove: 0))
        #expect(!IdleGate.isIdle(sinceMouseMove: 299))
        #expect(IdleGate.isIdle(sinceMouseMove: 300))
    }
}
