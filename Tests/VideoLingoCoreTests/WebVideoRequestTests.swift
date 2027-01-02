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

    static let cinema = "유튜브에서 매불쇼 시네마 지옥 중 최근 3달간영상중에 가장 힛트수가 높은 영상을 다운로드 받아 5분짜리씩 쪼개서 영어 더빙 테스트를 해서 다운로드 폴더에 결과를 만들어 "

    @Test func readsPeriodViewsPartsAndFolder() throws {
        let r = try #require(WebVideoRequest.detect(Self.cinema))
        #expect(r.topic == "매불쇼 시네마 지옥" && r.channel == nil && r.people.isEmpty)
        #expect(r.days == 92 && r.order == .popular && r.partLength == 300 && r.exports && r.dubbing == "en" && r.fetches)
        #expect(WebVideoRequest.followUp(Self.cinema) == nil && WebVideoRequest.followUp("영어로 더빙해서 다운로드 폴더에 저장해줘") == nil)
        let split = r.merging(#"{"channel":"매불쇼","people":["매불쇼"],"topic":"시네마 지옥","order":"latest"}"#, from: Self.cinema)
        #expect(split.channel == "매불쇼" && split.topic == "시네마 지옥" && split.people.isEmpty && split.order == .popular)
        let only = r.merging(#"{"channel":"매불쇼","people":[],"topic":"","order":"popular"}"#, from: Self.cinema)
        #expect(only.channel == "매불쇼" && only.topic == "시네마 지옥")
    }

    @Test(arguments: [("최근3개월", 92), ("지난일주일", 7), ("최근한달", 31), ("2주이내", 14), ("최근1년", 365), ("최근30일", 30), ("최신영상", nil), ("5분씩", nil)] as [(String, Int?)])
    func readsPeriods(text: String, days: Int?) { #expect(WebVideoRequest.days(text) == days) }

    @Test func openVideoCanBeSplitToo() throws {
        let r = try #require(WebVideoRequest.detect("이 영상 10분씩 나눠서 영어로 더빙해서 다운로드 폴더에 저장해줘"))
        #expect(!r.fetches && r.partLength == 600 && r.exports)
        let plain = try #require(WebVideoRequest.detect("이 영상 영어로 더빙해줘"))
        #expect(!plain.exports && plain.partLength == nil)
    }

    @Test func approximateDatesDoNotWin() throws {
        let r = try #require(WebVideoRequest.detect(Self.cinema))
        let now = try #require(Calendar.current.date(from: .init(year: 2027, month: 1, day: 2)))
        func line(_ id: String, _ date: String, _ views: Int) -> String { #"{"id":"\#(id)","title":"편","duration":5000,"upload_date":"\#(date)","view_count":\#(views)}"# }
        // 목록은 9월 4일에 올린 영상을 10월 2일로 어림합니다.
        let list = [line("aaaaaaaaaaa", "20261002", 942_000), line("bbbbbbbbbbb", "20261219", 853_000), line("ccccccccccc", "20270101", 509_000), line("ddddddddddd", "20250101", 9_000_000)].joined(separator: "\n")
        let near = WebVideoFinder.shortlist(r, in: WebVideoFinder.videos(Data(list.utf8)), now: now)
        #expect(near.map(\.id) == ["aaaaaaaaaaa", "bbbbbbbbbbb", "ccccccccccc"])
        #expect(WebVideoFinder.videos(Data(#"{"id":"aaaaaaaaaaa","title":"편","timestamp":1797638400}"#.utf8)).first?.date?.hasPrefix("202612") == true)
        #expect(r.since(now) == "20261002")
        #expect(WebVideoFinder.playlist("시네마 지옥", in: Data(#"{"entries":[{"id":"PLa","title":"수요난장판"},{"id":"PLb","title":"📽️시네마 지옥🎬"}]}"#.utf8)) == "PLb")
        let channels = [WebChannel(id: "UCa", name: "[팟빵] 최욱의 매불쇼", isVerified: false), WebChannel(id: "UCb", name: "매불쇼 좋았다", isVerified: false)]
        #expect(WebVideoFinder.named("매불쇼", in: channels)?.id == "UCa" && WebVideoFinder.named("고양이", in: channels) == nil)
    }

    @Test func splitsBetweenLines() {
        func cue(_ a: Double, _ b: Double) -> EditableSubtitleCue { .init(startTime: a, endTime: b, text: "말") }
        let cues = [cue(0, 290), cue(291, 304), cue(306, 598), cue(598, 610), cue(612, 655)]
        let parts = DubbingParts.ranges(duration: 660, length: 300, cues: cues)
        #expect(parts.count == 2 && parts[0].upperBound == 305 && parts[0].upperBound == parts[1].lowerBound && parts[1].upperBound == 660)
        #expect(DubbingParts.ranges(duration: 320, length: 300, cues: cues) == [0..<320])
        #expect(DubbingParts.ranges(duration: 1500, length: 300, cues: []).map(\.lowerBound) == [0, 300, 600, 900, 1200])
        #expect(DubbingParts.fileName("가/나: \"다\" [eELPm0IUNtM]") == "가 나 다")
    }

    @Test func excerptKeepsItsOwnLines() throws {
        var project = VideoEditProject(clips: [.init(sourcePath: "/a.mp4", sourceDuration: 100, sourceStart: 0, sourceEnd: 100)])
        project.subtitleTracks = [.init(name: "번역", language: "en", cues: [.init(startTime: 10, endTime: 12, text: "a"), .init(startTime: 45, endTime: 47, text: "b"), .init(startTime: 59, endTime: 62, text: "c")]),
                                  .init(name: "원문", language: "ko", cues: [.init(startTime: 45, endTime: 47, text: "가")])]
        func dub(_ start: Double) -> AudioBGMTrack {
            var track = AudioBGMTrack(sourcePath: "/d.m4a", displayName: "d", sourceDuration: 4, timelineStart: start)
            track.isLooping = false
            track.segment = .init(start: 0, end: 4, rate: 2, originallyMuted: false)
            track.dub = .init(cueID: nil, text: "b", speaker: nil, language: "en", voice: .man)
            return track
        }
        project.audioTracks = [dub(10), dub(39), dub(45), dub(59)]
        let part = DubbingParts.excerpt(40..<60, of: project, language: "en")
        #expect(abs(part.totalDuration - 20) < 0.01 && part.clips.first?.sourceStart == 40)
        #expect(part.subtitleTracks[0].cues.map(\.startTime) == [5] && part.subtitleTracks[0].isVisible && !part.subtitleTracks[1].isVisible)
        #expect(part.audioTracks.map(\.timelineStart) == [5, 19] && part.audioTracks[1].segment?.end == 2)
    }

    @Test func speakerNamesMustBeSpoken() {
        let lines = [TranscriptSegment(jobID: UUID(), chunkIndex: 0, startTime: 0, endTime: 5, text: "[화자 1] 안녕하세요 이서진입니다.\n[화자 2] 반갑습니다.")]
        #expect(SpeakerLabelRewriter.isGrounded("이서진 씨", basis: "explicit", in: lines))
        #expect(!SpeakerLabelRewriter.isGrounded("홍길동", basis: "explicit", in: lines))
        #expect(!SpeakerLabelRewriter.isGrounded("홍길동", basis: "inferred", in: lines))
        #expect(!SpeakerLabelRewriter.isGrounded("화자 1", basis: "explicit", in: lines))
        #expect(SpeakerLabelRewriter.isGrounded("진행자", basis: "inferred", in: lines))
    }

    @Test func brokenDownloads() {
        for name in ["영상 [BiokwVG4ZZc].f616.mp4", "영상 [BiokwVG4ZZc].f140-drc.m4a", "영상.temp.mp4"] {
            #expect(YouTubeDownloadHistoryStore.isFragment(URL(filePath: "/tmp/" + name)))
        }
        for name in ["영상 [BiokwVG4ZZc].mp4", "f616.mp4", "1.5배속.mp4"] {
            #expect(!YouTubeDownloadHistoryStore.isFragment(URL(filePath: "/tmp/" + name)))
        }
        #expect(!StreamingMediaURL.isLasting(StreamingMediaURL.failureMessage("ERROR: unable to download video data: HTTP Error 403: Forbidden")))
        #expect(StreamingMediaURL.isLasting(StreamingMediaURL.failureMessage("ERROR: Private video")))
        #expect(StreamingMediaURL.isLasting(StreamingMediaURL.failureMessage("ERROR: Video unavailable")))
    }

    @Test func finishedPartsHaveNoSpeakerMarks() {
        var project = VideoEditProject(title: "시험")
        project.subtitleTracks = [EditableSubtitleTrack(name: "EN 번역 자막", language: "en", cues: [
            .init(startTime: 0, endTime: 2, text: "[화자 1] Hello", speaker: "[화자 1]"), .init(startTime: 2, endTime: 4, text: "[최욱] Hi [laughs]", speaker: "[최욱]")])]
        let cues = DubbingParts.excerpt(0..<5, of: project, language: "en").subtitleTracks[0].cues
        #expect(cues.map(\.text) == ["Hello", "Hi [laughs]"])
        #expect(DubbingParts.excerpt(0..<5, of: project).subtitleTracks[0].cues[0].text == "[화자 1] Hello")
    }
}
