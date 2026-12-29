import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct DubbingPlanTests {
    private let job = UUID()

    private func segment(_ cues: [(Double, Double, String)], from start: Double = 0, to end: Double = 60) -> TranscriptSegment {
        TranscriptSegment(jobID: job, chunkIndex: Int(start / 60), startTime: start, endTime: end, text: cues.map(\.2).joined(separator: "\n"),
                          cues: cues.map { TranscriptCue(startTime: $0.0, endTime: $0.1, text: $0.2) })
    }

    private func translated(_ values: [(TranscriptSegment, String)]) -> [UUID: TranslationSegment] {
        Dictionary(uniqueKeysWithValues: values.map { ($0.0.id, TranslationSegment(transcriptID: $0.0.id, jobID: job, targetLanguage: "ko", text: $0.1)) })
    }

    @Test func eachLineKeepsItsOwnTime() {
        let one = segment([(1, 2, "[화자 1] Hi"), (5, 7, "[화자 2] [laughs] Hello")])
        let two = segment([(61, 62, "Bye")], from: 60, to: 120)
        let lines = DubbingPlan.lines(transcript: [two, one], translations: translated([(one, "[화자 1] 안녕\n[화자 2] [웃음] 반가워요"), (two, "잘 가")]))
        #expect(lines == [
            .init(start: 1, end: 2, text: "안녕", speaker: "화자 1"), .init(start: 5, end: 7, text: "반가워요", speaker: "화자 2"), .init(start: 61, end: 62, text: "잘 가")
        ])
    }

    @Test func soundsAndUntranslatedLinesAreNotRead() {
        let source = segment([(0, 1, "[laughs]"), (2, 3, "♪"), (4, 5, "OK")]), missing = segment([(61, 62, "Hi")], from: 60, to: 120)
        let lines = DubbingPlan.lines(transcript: [source, missing], translations: translated([(source, "[웃음]\n♪ ... ♪\n좋아 (한숨) 그래")]))
        #expect(lines.map(\.text) == ["좋아 그래"])
        #expect(lines.first?.start == 4)
    }

    @Test func differentLineCountsShareTheSpokenTime() {
        let source = segment([(10, 12, "a"), (12, 14, "b"), (14, 20, "c")])
        let lines = DubbingPlan.lines(transcript: [source], translations: translated([(source, "가나\n다라마바사아자차")]))
        #expect(lines.map(\.start) == [10, 12])
        #expect(lines.last?.end == 20)
    }

    @Test func fittingLinesAreNotSpedUp() {
        let lines = [DubbingLine(start: 1, end: 2, text: "a"), DubbingLine(start: 5, end: 6, text: "b")]
        // 자막보다 길어도 다음 줄까지 비어 있으면 원래 빠르기로 읽습니다.
        let placed = DubbingPlan.place(lines, durations: [3, 1], total: 60)
        #expect(placed.map(\.start) == [1, 5])
        #expect(placed.map(\.speed) == [1, 1])
    }

    @Test func longLinesSpeedUpThenRecoverWithoutOverlap() {
        let lines = [0, 2, 4, 30].map { DubbingLine(start: $0, end: $0 + 2, text: "a") }
        let placed = DubbingPlan.place(lines, durations: [2.4, 6, 3, 2], total: 60)
        #expect(abs(placed[0].speed - 1.2) < 0.001)
        #expect(placed[1].speed == DubbingPlan.maximumSpeed)
        #expect(placed[2].speed == DubbingPlan.catchUpSpeed || placed[2].speed == 1)
        for (left, right) in zip(placed, placed.dropFirst()) { #expect(left.end <= right.start + 0.0001) }
        #expect(placed[3].start == 30 && placed[3].speed == 1)
    }

    @Test func missingAudioIsSkippedAndNothingPassesTheEnd() {
        let lines = [DubbingLine(start: 1, end: 2, text: "a"), DubbingLine(start: 8, end: 9, text: "b"), DubbingLine(start: 11, end: 12, text: "c")]
        let placed = DubbingPlan.place(lines, durations: [nil, 5, 1], total: 10)
        #expect(placed.map(\.line) == [1])
        #expect(placed[0].end <= 10)
        #expect(DubbingPlan.place([], durations: [], total: 10).isEmpty)
    }
}
