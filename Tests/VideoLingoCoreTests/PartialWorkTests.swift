import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct PartialWorkTests {
    @Test func countsOnlyTheChunksItNeeds() {
        func chunks(_ until: TimeInterval?) -> Int { PartialWork.chunks(until: until, chunkDuration: 60, total: 10) }
        #expect(chunks(nil) == 10 && chunks(.infinity) == 10 && chunks(9_999) == 10)
        #expect(chunks(180) == 3 && chunks(180.02) == 3 && chunks(181) == 4)
        #expect(chunks(0) == 1 && chunks(-5) == 1)
    }

    @Test func findsWhereTranscriptionStopped() {
        let job = UUID()
        func end(_ indices: [Int], silent: Bool = false) -> TimeInterval? {
            PartialWork.transcribedEnd(indices.map {
                TranscriptSegment(jobID: job, chunkIndex: $0, startTime: Double($0) * 60, endTime: Double($0) * 60 + 5, text: silent ? "" : "말",
                                  qualityNotes: silent ? [TranscriptCoverage.verifiedSilenceNote, TranscriptCoverage.promptFreeVerificationNote] : [])
            }, chunkDuration: 60, duration: 290)
        }
        #expect(end([0, 1]) == 120 && end([1, 0], silent: true) == 120)
        // 중간이 비었으면 그 앞까지입니다.
        #expect(end([0, 2, 3]) == 60)
        #expect(end([]) == nil && end([1]) == nil && end([0, 1, 2, 3, 4]) == nil)
    }

    @Test func showsProgressOfThePartOnly() {
        #expect(abs(PartialWork.share(0.1, total: 20, goal: 4) - 0.5) < 1e-9)
        #expect(PartialWork.share(0.5, total: 20, goal: 4) == 1 && PartialWork.share(0, total: 20, goal: 0) == 1)
    }

    @Test func requestCarriesTheEndAndOldOnesStillDecode() throws {
        var request = StartJobRequest(jobID: UUID(), mediaURL: URL(filePath: "/tmp/a.mp4"), securityScopedBookmark: nil, options: ProcessingOptions(),
                                      databaseURL: URL(filePath: "/tmp/a.db"), workspaceURL: URL(filePath: "/tmp/a"))
        #expect(try WireCodec.decode(StartJobRequest.self, from: WireCodec.encode(request)).untilTime == nil)
        request.untilTime = 180
        #expect(try WireCodec.decode(StartJobRequest.self, from: WireCodec.encode(request)).untilTime == 180)
    }
}
