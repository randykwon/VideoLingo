import CoreGraphics
import Testing
@testable import VideoLingoCore

@Suite struct ScreenCaptionsTests {
    private func line(_ text: String, x: Double = 0.3, y: Double = 0.4, width: Double = 0.3, height: Double = 0.06, confidence: Float = 0.9) -> ScreenTextSample {
        ScreenTextSample(time: 0, text: text, confidence: confidence, bounds: CGRect(x: x, y: y, width: width, height: height))
    }
    private func frames(_ texts: [String?], step: Double = 0.5) -> [ScreenCaptions.Frame] {
        texts.enumerated().map { i, text in .init(time: step / 2 + Double(i) * step, lines: text.map { [line($0)] } ?? []) }
    }

    @Test func 같은_글자는_한_자막으로_묶고_바뀌면_나눕니다() {
        let result = ScreenCaptions.captions(from: frames([nil, "本日休業", "本日休業", "本日体業", "本日休業", "出口はこちら", "出口はこちら", nil]), step: 0.5, within: 0...4)
        #expect(result == [.init(start: 0.5, end: 2.5, text: "本日休業"), .init(start: 2.5, end: 3.5, text: "出口はこちら")])
    }

    @Test func 한_장_놓치거나_잘못_읽어도_끊지_않습니다() {
        let missed = ScreenCaptions.captions(from: frames(["OPEN DAILY", "OPEN DAILY", nil, "OPEN DAILY", "OPEN DAILY"]), step: 0.5, within: 0...2.5)
        #expect(missed == [.init(start: 0, end: 2.5, text: "OPEN DAILY")])
        let noisy = ScreenCaptions.captions(from: frames(["OPEN DAILY", "OPEN DAILY", "zqxv", "OPEN DAILY", "OPEN DAILY"]), step: 0.5, within: 0...2.5)
        #expect(noisy == [.init(start: 0, end: 2.5, text: "OPEN DAILY")])
    }

    @Test func 서로_다른_자막은_겹치지_않습니다() {
        let result = ScreenCaptions.captions(from: frames(["AAAA BBBB", "CCCC DDDD", "EEEE FFFF"], step: 1), step: 1, within: 0...3)
        #expect(result.count == 3)
        #expect(zip(result, result.dropFirst()).allSatisfy { $0.end <= $1.start })
    }

    @Test func 두_줄로_쓴_문장은_잇고_떨어진_글자는_나눕니다() {
        let sign = [line("本日は", y: 0.40), line("休業します", y: 0.47), line("EXIT", x: 0.8, y: 0.1, width: 0.1)]
        #expect(ScreenCaptions.joined(sign) == "EXIT / 本日は休業します")
        #expect(ScreenCaptions.joined([line("KEEP", y: 0.40), line("OUT", y: 0.47)]) == "KEEP OUT")
        #expect(ScreenCaptions.display("출구 / 오늘은 쉽니다") == "출구\n오늘은 쉽니다")
    }

    @Test func 읽을_필요_없는_줄을_뺍니다() {
        let lines = [line("12:45"), line("안녕하세요"), line("흐림", confidence: 0.2), line("tiny text", height: 0.01), line("営業中")]
        #expect(ScreenCaptions.readable(lines, targetLanguage: "ko").map(\.text) == ["営業中"])
        #expect(ScreenCaptions.readable([line("안녕하세요")], targetLanguage: "ja").count == 1)
    }

    @Test func 계속_떠_있는_로고만_뺍니다() {
        let logo = line("MY CHANNEL", x: 0.85, y: 0.05, width: 0.1)
        let long = (0..<50).map { ScreenCaptions.Frame(time: Double($0), lines: $0 < 10 ? [logo, line("出口")] : [logo]) }
        let kept = ScreenCaptions.withoutLogos(long, step: 0.5)
        #expect(kept.count == 50)
        #expect(kept.flatMap(\.lines).map(\.text) == Array(repeating: "出口", count: 10))
        #expect(ScreenCaptions.withoutLogos(Array(long.prefix(20)), step: 0.5).first?.lines.count == 2)
    }

    @Test func 배속과_앞자르기를_타임라인에_맞춥니다() {
        let clip = VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 20, sourceStart: 4, sourceEnd: 12, playbackRate: 2)
        let placement = TimelineClipPlacement(clipIndex: 1, clip: clip, timelineStart: 10, timelineEnd: 14)
        let cues = ScreenCaptions.cues([.init(start: 6, end: 8, text: "出口"), .init(start: 0, end: 3, text: "밖")], in: placement)
        #expect(cues.map(\.startTime) == [11])
        #expect(cues.map(\.endTime) == [12])
        #expect(ScreenCaptions.times(for: clip, step: 2) == [5, 7, 9, 11])
    }

    @Test func 떨어진_글자는_덩어리마다_자리와_문구를_줍니다() {
        let blocks = ScreenCaptions.blocks([line("本日は", y: 0.40), line("休業します", y: 0.47), line("EXIT", x: 0.8, y: 0.1, width: 0.1)])
        #expect(blocks.map(\.text) == ["EXIT", "本日は休業します"])
        #expect(abs(blocks[1].bounds.minY - 0.40) < 0.001 && abs(blocks[1].bounds.maxY - 0.53) < 0.001)
        #expect(ScreenCaptions.joined(["1/2 가격", "두\n줄"]) == "1／2 가격 / 두 줄")
    }

    @Test func 캡처한_글자가_보이는_동안만_구간으로_잡습니다() {
        let shown = frames([nil, "OPEN DAILY", "OPEN DAILY", nil, "OPEN DAILY", nil, nil, "OPEN DAILY"])
        let range = ScreenCaptions.visibleRange(of: [line("OPEN DAILY")], around: 1.25, frames: shown, step: 0.5, within: 0...4)
        #expect(range == 0.5...2.5)
        // 둘레에서 하나도 읽지 못해도 캡처한 순간부터 1초는 보여 줍니다.
        #expect(ScreenCaptions.visibleRange(of: [line("없는 글자")], around: 1, frames: shown, step: 0.5, within: 0...4) == 1...2)
        #expect(ScreenCaptions.visibleRange(of: [line("없는 글자")], around: 4, frames: [], step: 0.5, within: 0...4) == 4...4)
    }

    @Test func 타임라인_위치의_원본_시각을_찾습니다() {
        var clip = VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 20, sourceStart: 4, sourceEnd: 12)
        clip.playbackRate = 2
        #expect(abs(ScreenCaptions.sourceTime(at: 1, in: clip) - 6) < 0.001)
        clip.isReversed = true
        #expect(abs(ScreenCaptions.sourceTime(at: 1, in: clip) - 10) < 0.001)
    }
}
