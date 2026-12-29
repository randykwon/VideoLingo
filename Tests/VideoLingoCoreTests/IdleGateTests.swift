import Testing
@testable import VideoLingoCore

@Suite struct IdleGateTests {
    @Test func waitsTenMinutesAfterInput() {
        var gate = IdleGate()
        #expect(gate.blocker(now: 0, sinceInput: 599, holdsScreen: false) == .input)
        #expect(gate.blocker(now: 1, sinceInput: 600, holdsScreen: false) == nil)
        #expect(gate.blocker(now: 2, sinceInput: 0, holdsScreen: false) == .input)
    }

    @Test func watchingVideoCountsAsUse() {
        var gate = IdleGate()
        #expect(gate.blocker(now: 0, sinceInput: 5000, holdsScreen: true) == .screen)
        // 영상이 끝난 때부터 다시 10분을 셉니다.
        #expect(gate.blocker(now: 599, sinceInput: 5599, holdsScreen: false) == .screen)
        #expect(gate.blocker(now: 600, sinceInput: 5600, holdsScreen: false) == nil)
        #expect(gate.blocker(now: 601, sinceInput: 5601, holdsScreen: true) == .screen)
    }
}
