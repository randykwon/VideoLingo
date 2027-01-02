import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct HighlightReelTests {
    static let asked = "최근 겸손은 힘들다 뉴스공장 유튜브에서 최근 영상의 하일라이트를 5분짜리로 만들고  영어 더빙 하일라이트도 만들어"

    @Test func readsTheRequest() throws {
        let r = try #require(WebVideoRequest.detect(Self.asked))
        #expect(r.channel == "겸손은 힘들다 뉴스공장" && r.order == .latest && r.highlight == 300 && r.dubbing == "en" && r.fetches && r.exports && r.partLength == nil && r.days == nil, "\(r)")
        #expect(WebVideoRequest.followUp(Self.asked) == nil)
        let same = r.merging(#"{"channel":"뉴스공장","people":["겸손은 힘들다"],"topic":"하일라이트","order":"latest"}"#, from: Self.asked)
        #expect(same == r, "\(same)")
    }

    @Test func readsOtherWordings() throws {
        let plain = try #require(WebVideoRequest.detect("침착맨 유튜브 채널에서 최신 영상 하이라이트 3분으로 만들어줘"))
        #expect(plain.channel == "침착맨" && plain.highlight == 180 && plain.dubbing == nil && plain.fetches)
        let open = try #require(WebVideoRequest.detect("이 영상 하이라이트 90초로 만들고 영어 더빙해줘"))
        #expect(!open.fetches && open.highlight == 90 && open.dubbing == "en")
        // 지금 열린 영상의 하이라이트는 원래 하던 기능이 맡습니다.
        for text in ["하이라이트 만들어줘", "유튜브에 올릴 하이라이트 만들어줘", "유튜브 쇼츠용 하이라이트 30초로 만들어줘"] { #expect(WebVideoRequest.detect(text) == nil, "\(text)") }
        #expect(WebVideoRequest.detect("유튜브 핑계고 채널 최신 영상 받아서 영어로 더빙해줘")?.highlight == nil)
    }

    @Test func readsAutomaticCaptions() {
        let json = #"{"events":[{"tStartMs":0},{"tStartMs":1000,"dDurationMs":4000,"segs":[{"utf8":">> 안녕하세요."},{"utf8":" 오늘","tOffsetMs":900},{"utf8":" 이야기","tOffsetMs":1300}]},{"tStartMs":2900,"aAppend":1,"segs":[{"utf8":"\n"}]},{"tStartMs":3000,"segs":[{"utf8":"합니다."},{"utf8":">> 네.","tOffsetMs":700}]}]}"#
        let lines = HighlightReel.captions(Data(json.utf8))
        #expect(lines.map(\.text) == ["안녕하세요.", "오늘 이야기 합니다.", "네."])
        #expect(lines.map(\.isFresh) == [true, false, true] && lines.map(\.start) == [1, 1.9, 3.7])
        #expect(zip(lines, lines.dropFirst()).allSatisfy { $0.end <= $1.start })
    }

    /// 6초짜리 줄을 세 줄마다 사람이 바뀌게 놓습니다.
    private func talk(_ count: Int, _ text: (Int) -> String = { "\($0)번째 이야기를 아주 자세하게 들려주고 있습니다." }) -> [HighlightReel.Line] {
        (0..<count).map { .init(start: Double($0) * 6, end: Double($0) * 6 + 5.5, text: text($0), isFresh: $0 % 3 == 0) }
    }

    @Test func choosesPiecesAndFillsTheLength() throws {
        let lines = talk(600)
        let pieces = HighlightReel.pieces(lines, want: 60)
        #expect(pieces.count > 30 && pieces.allSatisfy { (30...80).contains(HighlightReel.length($0.lines, of: lines)) && lines[$0.lines.lowerBound].isFresh })
        let long = HighlightReel.pieces(talk(6000), want: 60)
        #expect(long.count <= 80 && long.last!.lines.lowerBound > 5000, "긴 방송도 끝까지 고르게 봄")
        let reel = HighlightReel.fill(Array(pieces.reversed()), of: lines, target: 300)
        let total = reel.reduce(0) { $0 + HighlightReel.length($1.lines, of: lines) }
        #expect((285...315).contains(total) && reel.map(\.lines.lowerBound) == reel.map(\.lines.lowerBound).sorted())
    }

    @Test func skipsAdvertising() {
        let lines = talk(60) { (20..<40).contains($0) ? "지금 주문하시면 특가 할인에 무료 배송까지 해 드립니다." : "정말 중요한 이야기는 이것이고 그 이유는 다음과 같습니다." }
        #expect(HighlightReel.pieces(lines, want: 30).allSatisfy { !$0.lines.overlaps(22..<38) })
    }

    @Test func readsReplies() throws {
        let lines = talk(60), pieces = HighlightReel.pieces(lines, want: 60)
        let picks = try #require(HighlightReel.picked(pieces, reply: #"{"picks":[{"n":2,"why":"외교 이야기"},{"n":2,"why":"또"},{"n":99,"why":"없음"},{"n":1,"why":""}]}"#, count: 3))
        #expect(picks.map(\.lines) == [pieces[1].lines, pieces[0].lines] && picks[0].why == "외교 이야기")
        #expect(HighlightReel.picked(pieces, reply: "모르겠습니다", count: 3) == nil)
        let near = HighlightReel.trimPrompt(pieces[1], of: lines).lines
        #expect(near.lowerBound < pieces[1].lines.lowerBound && near.upperBound > pieces[1].lines.upperBound)
        #expect(HighlightReel.trimmed(pieces[1], reply: #"{"first":3,"last":12}"#, near: near, of: lines).lines == (near.lowerBound + 2)..<(near.lowerBound + 12))
        #expect(HighlightReel.trimmed(pieces[1], reply: #"{"first":1,"last":2}"#, near: near, of: lines) == pieces[1], "너무 짧으면 그대로")
    }

    @Test func joinsOnlyTheChosenRanges() {
        let project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 600)], subtitleTracks: [EditableSubtitleTrack(cues: [.init(startTime: 0, endTime: 5, text: "가")])])
        let reel = HighlightReel.project([10..<40, 300..<330], of: project)
        #expect(reel.clips.count == 2 && abs(reel.totalDuration - 60) < 0.1 && reel.subtitleTracks.isEmpty && Set(reel.clips.map(\.id)).count == 2)
        let lines = talk(10), range = HighlightReel.range(.init(lines: 3..<6), of: lines, duration: 60)
        #expect(range.lowerBound >= lines[2].end && range.upperBound < lines[6].start && range.contains(lines[5].end))
    }

    @Test func cutsWhereTheTalkPauses() {
        // 가운데(1.2초)보다 0.5초 앞에서 0.2초 쉬고, 뒤에는 쉬지 않습니다.
        var levels = [Double](repeating: -14, count: 48)
        for index in 14..<18 { levels[index] = -46 }
        #expect(abs(HighlightReel.snap(levels, isEnd: true) + 0.4) < 0.06 && abs(HighlightReel.snap(levels, isEnd: false) + 0.4) < 0.06)
        #expect(HighlightReel.snap([Double](repeating: -14, count: 48), isEnd: true) == 0)
    }

    @Test func showsOnlyGroundedReasons() {
        let lines = [HighlightReel.Line(start: 0, end: 5, text: "공무원 징계 규칙에 보면 초과 근무 수당 50만 원이 넘으면 파면합니다.")], piece = HighlightReel.Piece(lines: 0..<1)
        #expect(HighlightReel.isGrounded("초과 근무 수당 50만 원 파면 규정", in: piece, of: lines))
        #expect(!HighlightReel.isGrounded("대법관 월급 8억 원이 문제", in: piece, of: lines))
        #expect(!HighlightReel.isGrounded("초과 근무 수당 80만 원 파면", in: piece, of: lines))
    }

    @Test func namesFilesByComposedLetters() {
        let title = "김어준의 겸손은힘들다 뉴스공장 2027년 1월 1일 금요일 하이라이트 5분"
        #expect(DubbingParts.fileName(title.decomposedStringWithCanonicalMapping + " [7FWz3GD7dV4]") == title)
        #expect(!DubbingParts.fileName(String(repeating: "가나다라 ", count: 40)).hasSuffix(" "))
    }

    @Test func readsDubbingLines() {
        let lines = ["그 결과가 전두환.", "네.", "근데 지금 8억이야."]
        let found = DubScript.read(#"{"lines":[{"n":1,"source":"그 결과가","text":"The result was Chun Doo-hwan."},{"n":2,"source":"네.","text":"네, yes"},{"n":3,"source":"근데 지금","text":"But now it's 800 million won."},{"n":9,"text":"no"}]}"#, 0..<3, of: lines, language: "en")
        #expect(found == [0: "The result was Chun Doo-hwan.", 2: "But now it's 800 million won."])
        #expect(DubScript.read(#"{"lines":[{"n":1,"source":"근데 지금","text":"But now it's 800 million won."}]}"#, 0..<3, of: lines, language: "en").isEmpty, "한 줄 밀린 답은 쓰지 않음")
        #expect(DubScript.read("죄송합니다", 0..<3, of: lines, language: "en").isEmpty)
        #expect(DubScript.prompt(lines, 1..<2, language: "영어").user.contains("1. 네."))
        #expect(DubScript.repeated(["What does that mean to us?", "Never.", "What does that mean to us?", "Never."], of: ["가", "나", "다", "라"]) == [0, 2])
    }

    @Test func countsKoreanAmounts() {
        for (ko, en) in [("초과 근무 수당 50만 원", "overtime pay of 500,000 won"), ("8억이야, 8억", "it's 800 million won"), ("1억 5,000만 원", "150 million won"), ("3억 가까이", "nearly three hundred million"),
                         ("12만 명", "120 thousand people"), ("10억", "a billion won"), ("2025년 9월", "last fall")] { #expect(DubScript.keepsAmounts(ko, en), "\(ko)") }
        for (ko, en) in [("초과 근무 수당 50만 원", "more than ten thousand won"), ("8억이야", "it's 80 million won"), ("2억 정도", "that much")] { #expect(!DubScript.keepsAmounts(ko, en), "\(ko)") }
    }

    @Test func programOfTheChannel() {
        let list = #"{"entries":[{"id":"aaaaaaaaaaa","title":"[홍사훈쑈] 금요일"},{"id":"bbbbbbbbbbb","title":"김어준의 겸손은힘들다 뉴스공장 1월 1일"}]}"#
        let found = WebVideoFinder.videos(Data(list.utf8))
        #expect(WebVideoFinder.program("겸손은 힘들다 뉴스공장", in: found).map(\.id) == ["bbbbbbbbbbb"] && WebVideoFinder.program("침착맨", in: found).count == 2)
    }
}
