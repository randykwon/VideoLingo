import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct RefinementQueueTests {
    @Test func translationGoesFirst() {
        var queue = RefinementQueue()
        let done = UUID(), next = UUID()
        queue.beginWork(done)
        queue.endWork(done, now: 100)
        queue.beginRefining(done)
        #expect(!queue.mayRefine(done, now: 114)) // 다음 영상이 시작할 틈
        #expect(queue.mayRefine(done, now: 115))
        queue.beginWork(next)
        #expect(!queue.mayRefine(done, now: 500))
        queue.endWork(next, now: 600)
        #expect(queue.mayRefine(done, now: 615))
    }

    @Test func refinesOneVideoAtATime() {
        var queue = RefinementQueue()
        let a = UUID(), b = UUID()
        queue.beginRefining(a)
        queue.beginRefining(b)
        #expect(queue.mayRefine(a, now: 0) && !queue.mayRefine(b, now: 0))
        queue.endRefining(a)
        #expect(queue.mayRefine(b, now: 0))
    }
}
