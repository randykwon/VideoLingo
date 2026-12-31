import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct SpokenLinesTests {
    private func words(_ items: (String, Double, Double)...) -> [SpokenWord] { items.map { SpokenWord($0.0, $0.1, $0.2) } }

    @Test func splitsWhereTheSpeakerPaused() {
        let lines = SpokenLines.lines("おはよう。今日は いい天気ですね。", from: 0, to: 30,
                                      words: words(("おは", 4, 4.3), ("よう。", 4.3, 4.8), ("今日", 20, 20.3), ("は", 20.3, 20.4), ("いい", 20.5, 20.8), ("天気ですね。", 20.8, 21.6)))
        #expect(lines.map(\.text) == ["おはよう。", "今日は いい天気ですね。"])
        #expect(lines.map(\.startTime) == [4, 20] && lines.map(\.endTime) == [4.8, 21.6])
        #expect(lines.map { $0.words?.count } == [2, 4])
    }

    @Test func dividesLongTalkAtSentencesWithoutLosingText() {
        let text = "One two three. Four five six. Seven eight nine. Ten eleven twelve."
        let tokens = text.split(separator: " ").enumerated().map { SpokenWord(" \($1)", Double($0), Double($0) + 0.9) }
        let lines = SpokenLines.lines(text, from: 0, to: 12, words: tokens)
        #expect(lines.count == 2 && lines.map(\.text).joined(separator: " ") == text)
        #expect(lines.allSatisfy { $0.text.hasSuffix(".") && $0.endTime - $0.startTime <= SpokenLines.longest })
        // 쉬지도 않고 문장부호도 없으면 아무 데나 자르지 않습니다.
        let run = (0..<12).map { SpokenWord("말\($0)", Double($0), Double($0) + 1) }
        #expect(SpokenLines.lines(run.map(\.text).joined(separator: " "), from: 0, to: 12, words: run).count == 1)
    }

    @Test func trimsWordsStretchedOverSilence() {
        let first = SpokenLines.lines("네 맞아요", from: 0, to: 15, words: words(("네", 0, 13.8), ("맞아요", 13.8, 14.4)))
        #expect(first.count == 1 && abs(first[0].startTime - 12.6) < 0.01 && first[0].endTime == 14.4)
        let last = SpokenLines.lines("네 맞아요", from: 0, to: 30, words: words(("네", 1, 1.3), ("맞아요", 1.3, 29)))
        #expect(last.count == 1 && last[0].startTime == 1 && last[0].endTime < 3)
    }

    @Test func keepsTheLineWhenWordsCannotBeTrusted() {
        func same(_ tokens: [SpokenWord]) -> Bool {
            SpokenLines.lines(" 좋은 아침이에요 여러분 ", from: 2, to: 9, words: tokens) == [TranscriptCue(startTime: 2, endTime: 9, text: "좋은 아침이에요 여러분")]
        }
        #expect(same([]))
        #expect(same(words(("좋은", 2, 3))))
        #expect(same(words(("전혀", 2, 3), ("다른", 3, 4), ("글입니다", 4, 5))))
        #expect(same(words(("좋은", 8, 8.5), ("아침이에요", 3, 4), ("여러분", 5, 6))))
        #expect(SpokenLines.lines("  ", from: 0, to: 1, words: []).isEmpty)
    }
}
