import Foundation
import Testing
@testable import VideoLingoCore

struct WebVideoRequestTests {
    @Test func readsTheWholeRequest() throws {
        let r = try #require(WebVideoRequest.detect("유튜브 핑계고 채널에서 이서진 나온 영상을 다운로드 받아 영어로 더빙해줘"))
        #expect(r.fetches && r.channel == "핑계고" && r.people == ["이서진"] && r.dubbing == "en" && r.order == .relevance && r.url == nil)
    }

    @Test(arguments: [
        ("침착맨 채널 최신 영상 받아서 일본어로 더빙해줘", "침착맨", [], "ja", WebVideoRequest.Order.latest),
        ("유튜브에서 이서진이 나온 영상 내려받아 영어로 더빙해줘", nil, ["이서진"], "en", .relevance),
        ("유튜브 ‘채널 십오야’ 채널에서 나영석 나오는 영상 가져와서 영어 더빙해줘", "채널 십오야", ["나영석"], "en", .relevance),
        ("유튜브 뜬뜬 채널에서 이서진, 유재석 나온 인기 영상 다운받아 중국어로 더빙", "뜬뜬", ["이서진", "유재석"], "zh-Hans", .popular),
    ] as [(String, String?, [String], String, WebVideoRequest.Order)])
    func readsOtherWordings(text: String, channel: String?, people: [String], language: String, order: WebVideoRequest.Order) throws {
        let r = try #require(WebVideoRequest.detect(text))
        #expect(r.channel == channel && r.people == people && r.dubbing == language && r.order == order, "\(r)")
    }

    @Test func readsLinksAndOpenVideo() throws {
        let link = try #require(WebVideoRequest.detect("https://youtu.be/eELPm0IUNtM 이거 받아서 영어로 더빙해줘"))
        #expect(link.url?.absoluteString == "https://youtu.be/eELPm0IUNtM" && link.dubbing == "en" && link.fetches)
        let glued = try #require(WebVideoRequest.detect("https://www.youtube.com/watch?v=eELPm0IUNtM를 다운로드해줘"))
        #expect(glued.url?.absoluteString == "https://www.youtube.com/watch?v=eELPm0IUNtM" && glued.language == nil)
        let open = try #require(WebVideoRequest.detect("이 영상 영어로 더빙해줘"))
        #expect(!open.fetches && open.dubbing == "en")
        #expect(WebVideoRequest.detect("영어 영상을 한국어로 더빙해줘")?.dubbing == "ko")
        #expect(WebVideoRequest.detect("유튜브 핑계고 채널 최신 영상 받아서 영어 자막 넣어줘")?.subtitles == "en")
    }

    @Test(arguments: ["더빙 지워줘", "영어로 더빙하지 마", "유튜브 영상 다운로드 어떻게 해?", "유튜브 스타일로 편집해줘", "자막을 영어로 번역해줘",
                      "유튜브에 올릴 영상으로 만들어줘", "5초부터 9초까지 잘라줘", "더빙 소리 줄여줘", "이서진 나온 장면만 남겨줘"])
    func leavesOtherRequestsAlone(text: String) { #expect(WebVideoRequest.detect(text) == nil) }

    @Test func modelWordsMustBeSaid() throws {
        let text = "유튜브에서 김연아가 나온 피겨 인터뷰 내려받아 영어로 더빙해줘"
        let r = try #require(WebVideoRequest.detect(text))
        let good = r.merging(#"{"channel":"","people":["김연아"],"topic":"피겨 인터뷰","order":"relevance"}"#, from: text)
        #expect(good.people == ["김연아"] && good.topic == "피겨 인터뷰" && good.channel == nil)
        let invented = r.merging(#"{"channel":"SBS","people":["손연재"],"topic":"영어로 더빙","order":"popular"}"#, from: text)
        #expect(invented.channel == nil && invented.people == ["김연아"] && invented.topic == nil)
        #expect(r.merging("모르겠습니다", from: text) == r)
    }

    @Test func followingWords() {
        #expect(WebVideoRequest.followUp("영어로 더빙하고 자막은 크게 해줘") == "자막은 크게 해줘")
        #expect(WebVideoRequest.followUp("영어로 더빙해서 들려줘") == nil)
        #expect(WebVideoRequest.followUp("다운로드 받아 영어로 더빙해줘") == nil)
    }

    @Test func picksOfficialEpisode() throws {
        let channels = WebVideoFinder.channels(Data(#"{"entries":[{"id":"UCa","title":"뜬뜬 DdeunDdeun","channel_is_verified":true},{"id":"UCb","title":"영화는 핑계고"},null]}"#.utf8))
        let channel = try #require(WebVideoFinder.channel("핑계고", in: channels))
        #expect(channel.id == "UCa")
        var request = WebVideoRequest()
        request.channel = "핑계고"; request.people = ["이서진"]
        let list = ##"{"entries":[{"id":"aaaaaaaaaaa","title":"다과 시간은 핑계고 #차승원","duration":3157,"channel_id":"UCa"},{"id":"bbbbbbbbbbb","title":"포켓형은 핑계고 #이서진","duration":4105,"channel_id":"UCa"},{"id":"ccccccccccc","title":"이서진 핑계고 모음","duration":900,"channel_id":"UCz"},{"id":"ddddddddddd","title":"이서진 예고","duration":30,"channel_id":"UCa"},{"id":"eeeeeeeeeee","title":"이서진 회원 전용","duration":900,"channel_id":"UCa","availability":"subscriber_only"},{"id":"fffffffffff","title":"새해 인사는 핑계고","description":"#이서진","duration":3118,"channel_id":"UCa"}]}"##
        let found = WebVideoFinder.matches(request, channel: channel, in: WebVideoFinder.videos(Data(list.utf8)))
        #expect(found.map(\.id) == ["bbbbbbbbbbb", "fffffffffff"])
    }

    @Test func readsOneVideoPerLineAndSortsByDate() {
        let lines = #"{"id":"aaaaaaaaaaa","title":"가","duration":300,"upload_date":"20250101","language":"ko"}"# + "\n" + #"{"id":"bbbbbbbbbbb","title":"나","duration":300,"upload_date":"20260101"}"#
        var request = WebVideoRequest()
        request.order = .latest
        let found = WebVideoFinder.matches(request, channel: nil, in: WebVideoFinder.videos(Data(lines.utf8)))
        #expect(found.map(\.id) == ["bbbbbbbbbbb", "aaaaaaaaaaa"] && found[1].language == "ko")
    }

    @Test func speakerNamesMustBeSpoken() {
        let lines = [TranscriptSegment(jobID: UUID(), chunkIndex: 0, startTime: 0, endTime: 5, text: "[화자 1] 안녕하세요 이서진입니다.\n[화자 2] 반갑습니다.")]
        #expect(SpeakerLabelRewriter.isGrounded("이서진 씨", basis: "explicit", in: lines))
        #expect(!SpeakerLabelRewriter.isGrounded("홍길동", basis: "explicit", in: lines))
        #expect(!SpeakerLabelRewriter.isGrounded("홍길동", basis: "inferred", in: lines))
        #expect(!SpeakerLabelRewriter.isGrounded("화자 1", basis: "explicit", in: lines))
        #expect(SpeakerLabelRewriter.isGrounded("진행자", basis: "inferred", in: lines))
    }
}
