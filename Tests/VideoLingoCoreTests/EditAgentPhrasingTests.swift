import Foundation
import Testing
@testable import VideoLingoCore

private func trip(clips: Bool = false) -> VideoEditProject {
    var p = VideoEditProject()
    p.clips = [VideoClipSegment(sourcePath: "/x.mp4", displayName: "x", sourceDuration: 60, sourceStart: 0, sourceEnd: 60)]
    p.subtitleTracks = [EditableSubtitleTrack(name: "자막")]
    for (time, text) in [(2.0, "안녕하세요 오늘은 제주도에 왔습니다"), (10, "먼저 시장에서 흑돼지를 먹어 볼게요"), (20, "와 정말 맛있네요!"), (30, "다음은 바다로 가 보겠습니다"), (42, "바람이 너무 많이 불어요")] {
        p = EditTimelineEngine.addCue(in: p, trackID: p.subtitleTracks[0].id, startTime: time, text: text).project
    }
    p.bgmTrack = AudioBGMTrack(sourcePath: "/m.mp3", displayName: "음악", sourceDuration: 60, timelineStart: 0, volume: 0.4)
    if clips { p = [10.0, 30].reduce(p) { EditTimelineEngine.splitClip(in: $0, at: $1).project } }
    return p
}
private func solve(_ text: String, clips: Bool = false) -> [EditAgentAction.Kind]? {
    EditAgentIntent.direct(text, project: trip(clips: clips), playhead: 0)?.map(\.kind)
}

@Test func numberedClipsAreEditedWithoutAModel() {
    #expect(solve("두 번째 클립 지워줘", clips: true) == [.cutRange(start: 10, end: 30)])
    #expect(solve("1번 클립이랑 마지막 클립 삭제해줘", clips: true) == [.cutRange(start: 0, end: 10), .cutRange(start: 30, end: 60)])
    #expect(solve("세 번째 클립만 두 배 빠르게 해줘", clips: true) == [.setSpeedRange(start: 30, end: 60, rate: 2)])
    #expect(solve("첫 클립 두 배 느리게 해줘", clips: true) == [.setSpeedRange(start: 0, end: 10, rate: 0.5)])
    #expect(solve("두 번째 클립이랑 세 번째 클립 순서 바꿔줘", clips: true) == [.moveClip(from: 2, to: 3, swap: true)])
    #expect(solve("첫 클립을 맨 뒤로 보내줘", clips: true) == [.moveClip(from: 1, to: 3, swap: false)])
    #expect(solve("일곱 번째 클립 지워줘", clips: true) == nil)
    // 클립 앞부분만 지우라는 말을 클립 전체로 넓히지 않습니다.
    #expect(solve("두 번째 클립 앞부분 지워줘", clips: true) == nil)
    if case .colorRange(let r)? = solve("두 번째 클립만 좀 밝게 해줘", clips: true)?.first { #expect(r.start == 10 && r.end == 30 && (r.brightness ?? 0) > 0) } else { Issue.record("색") }
}

@Test func clipsMoveWithTheirSubtitles() throws {
    let p = trip(clips: true)
    let made = try #require(p.rearranged(from: 3, to: 1, swap: false))
    #expect(made.clips.map(\.sourceStart) == [30, 0, 10])
    #expect(made.subtitleTracks[0].cues.map(\.startTime) == [0, 12, 32, 40, 50])
    #expect(made.subtitleTracks[0].cues[0].text.contains("바다"))
    let swapped = try #require(p.rearranged(from: 1, to: 3, swap: true))
    #expect(swapped.clips.map(\.sourceStart) == [30, 10, 0])
    #expect(p.rearranged(from: 1, to: 9, swap: true) == nil)
}

@Test func subtitlePhrases() {
    #expect(solve("두 번째 자막이랑 네 번째 자막 지워줘") == [.removeSubtitles(start: 10, end: nil), .removeSubtitles(start: 30, end: nil)])
    #expect(solve("첫 자막을 ‘안녕하세요, 제주도입니다’로 바꿔줘") == [.editSubtitle(time: 2, text: "안녕하세요, 제주도입니다")])
    #expect(solve("마지막 자막에 ‘조심하세요’를 덧붙여줘") == [.editSubtitle(time: 42, text: "바람이 너무 많이 불어요 조심하세요")])
    #expect(solve("맛있다는 자막을 3초 더 오래 보이게 해줘") == [.timeSubtitle(time: 20, shift: 0, extend: 3)])
    #expect(solve("자막을 전부 0.5초 늦춰줘") == [.timeSubtitle(time: nil, shift: 0.5, extend: 0)])
    #expect(solve("마지막 자막 지워줘") == [.removeSubtitles(start: 42, end: nil)])
    var p = trip()
    #expect(p.retimeSubtitles(at: 20, shift: 0, extend: 3) == 1 && p.subtitleTracks[0].cues[2].endTime == 25.5)
    // 다음 자막과 겹치지 않습니다.
    #expect(p.retimeSubtitles(at: 20, shift: 0, extend: 30) == 1 && p.subtitleTracks[0].cues[2].endTime == 30)
    #expect(p.retimeSubtitles(at: nil, shift: -5, extend: 0) == 5 && p.subtitleTracks[0].cues[0].startTime == 0)
}

@Test func spokenSpansAndFades() {
    #expect(solve("시장 얘기부터 바다 얘기 나오기 전까지만 남겨줘") == [.keepRange(start: 10, end: 30)])
    #expect(solve("시장부터 바다까지 잘라줘") == [.cutRange(start: 10, end: 32.5)])
    #expect(solve("가운데 20초부터 40초까지 들어내고 앞뒤를 이어줘") == [.cutRange(start: 20, end: 40)])
    #expect(solve("음악이 마지막에 서서히 작아지게 해줘") == [.setVolume(.init(.music, .fade(in: nil, out: 3)))])
    #expect(solve("배경음악 5초 페이드인 해줘") == [.setVolume(.init(.music, .fade(in: 5, out: nil)))])
    #expect(solve("배경음악을 반으로 줄여줘") == [.setVolume(.init(.music, .scale(0.5)))])
    var p = trip()
    #expect(EditSoundCommand(.music, .fade(in: nil, out: 3)).apply(to: &p).done && p.bgmTrack?.fadeOutDuration == 3 && p.bgmTrack?.volume == 0.4 && p.clips[0].fadeOutDuration == 0)
}

@Test func wholeSubtitleRewriteIsRecognizedAndSafe() {
    for text in ["자막을 전부 반말로 바꿔줘", "모든 자막을 영어로 번역해서 바꿔줘", "자막 맞춤법 고쳐줘"] { #expect(EditAgentIntent.rewriteInstruction(text) != nil, "\(text)") }
    for text in ["바람 분다는 자막 영어로 바꿔줘", "첫 자막을 반말로 바꿔줘", "자막 크게 해줘", "자막 번역 방법 알려줘", "자막은 번역하지 말고 크게 해줘", "5초 자막 영어로 번역해줘"] { #expect(EditAgentIntent.rewriteInstruction(text) == nil, "\(text)") }
    var p = trip()
    let source = SubtitleRewrite.source(p)
    let got = SubtitleRewrite.read(#"{"lines":[{"n":1,"text":"Hello"},{"n":2,"text":" "},{"n":9,"text":"x"},{"n":3,"text":"Yum"}]}"#, for: source[1..<4])
    #expect(got == [.init(id: source[1].id, text: "Hello"), .init(id: source[3].id, text: "Yum")])
    #expect(SubtitleRewrite.apply(got, to: &p) == 2 && p.subtitleTracks[0].cues.count == 5 && p.subtitleTracks[0].cues[0].text == source[0].text)
}

@Test func plainRulesNoLongerMisread() {
    #expect(!EditAgentLocalParser.scoped("클립 사이에 디졸브 넣어줘") && EditAgentLocalParser.scoped("두 번째 클립만 흑백으로"))
    #expect(EditFeatureWiki.isHelpQuestion("세로로 바꾸려면 어떻게 말하면 돼?"))
    let both = EditAgentLocalParser.parse("쇼츠용 세로 화면에 60프레임으로 설정해줘", duration: 60, playhead: 0)?.actions.map(\.kind)
    #expect(both == [.setAspectRatio(.shortForm9x16), .setExportPreset(resolution: nil, frameRate: .fps60)])
    #expect(HighlightRequest.parse("이 영상을 30초로 줄여줘")?.seconds == 30 && HighlightRequest.parse("첫 장면을 3초로 줄여줘") == nil)
    var g = GraphicCommand(.add, kind: .title)
    g.text = "LIVE"
    let placed = EditAgentIntent.corrected([.init(kind: .graphic(g))], request: "오른쪽 위에 ‘LIVE’ 글자를 처음부터 끝까지 띄워줘", project: trip())
    if case .graphic(let c)? = placed.first?.kind { #expect(c.time == 0 && c.duration == 60 && (c.x ?? 0) > 0.7 && (c.y ?? 1) < 0.3) } else { Issue.record("그래픽") }
}

@Test func followUpsUseWhatWasJustDone() {
    let p = trip()
    func next(_ text: String, _ last: EditAgentAction.Kind...) -> EditAgentFollowUp? {
        let made = EditAgentFollowUp.read(text, last: last.map { .init(kind: $0) }, project: p)
        return made
    }
    func kinds(_ f: EditAgentFollowUp?) -> [EditAgentAction.Kind] { switch f { case .also(let a), .instead(let a): a.map(\.kind); default: [] } }
    let heart = EditAgentAction.Kind.addSticker(id: "heart", time: 20, duration: 2, position: "topRight")
    for text in ["그거 지워줘", "방금 한 거 취소해줘", "아니 그냥 원래대로 해줘", "그거 빼줘"] { #expect(next(text, heart) == .undoLast, "\(text)") }
    #expect(kinds(next("하트 말고 불꽃으로 바꿔줘", heart)) == [.addSticker(id: "fire", time: 20, duration: 2, position: "topRight")])
    #expect(kinds(next("시장 장면도 똑같이 해줘", .colorRange(.init(start: 30, end: 32.5, brightness: -0.1)))) == [.colorRange(.init(start: 10, end: 12.5, brightness: -0.1))])
    if case .styleSubtitles(let s)? = kinds(next("조금만 더 크게", .styleSubtitles(.init(size: 1.35)))).first { #expect((s.size ?? 0) > 1) } else { Issue.record("크게") }
    if case .styleSubtitles(let s)? = kinds(next("아니 파란색으로 해줘", .styleSubtitles(.init(color: .yellow)))).first { #expect(s.color == .blue) } else { Issue.record("색") }
    // 다른 이야기는 건드리지 않습니다.
    for text in ["자막 지워줘", "그거 말고 음악 줄여줘", "바다 장면 지워줘", "그거 뭐야?"] { #expect(next(text, heart) == nil, "\(text)") }
    #expect(next("그거 지워줘") == nil)
}

@Test func stickersCanBeRemoved() {
    var p = trip()
    let heart = StickerLibrary.catalog.first { $0.id == "heart" }!, fire = StickerLibrary.catalog.first { $0.id == "fire" }!
    p.trackedAttachments = [StickerLibrary.attachment(heart, start: 20, duration: 2), StickerLibrary.attachment(fire, start: 40, duration: 2)]
    p.audioTracks = [AudioBGMTrack(sourcePath: "/d.wav", displayName: "하트 효과음", sourceDuration: 1, timelineStart: 20), AudioBGMTrack(sourcePath: "/b.wav", displayName: "내 음악", sourceDuration: 1, timelineStart: 20)]
    #expect(solve("하트 스티커 지워줘") == [.removeStickers(id: "heart", time: nil)] && solve("스티커 다 지워줘") == [.removeStickers(id: nil, time: nil)])
    #expect(p.removeStickers(id: "heart", time: nil) == 1 && p.trackedAttachments.count == 1 && p.audioTracks.map(\.displayName) == ["내 음악"])
    #expect(p.removeStickers(id: nil, time: 5) == 0 && p.removeStickers(id: nil, time: nil) == 1)
}

@Test func unseenPhraseMistakesStayFixed() {
    for text in ["맨 뒤 15초 없애줘", "맨 뒤에서 15초 잘라줘", "뒤에 15초 짤라"] { #expect(solve(text) == [.cutRange(start: 45, end: 60)], "\(text)") }
    #expect(solve("인사하는 데는 빼고 시장 얘기부터 시작하게 해줘") == [.cutRange(start: 0, end: 10)] && solve("바다 얘기는 빼고 시장 얘기부터 시작하게 해줘") == nil)
    #expect(solve("바람 부는 장면은 절반 속도로 보여줘") == [.setSpeedRange(start: 42, end: 44.5, rate: 0.5)])
    #expect(solve("맛있다고 할 때 좋아요 스티커 붙여줘") == [.addSticker(id: "like", time: 20, duration: 2, position: "topRight")])
    #expect(solve("노래 꺼") == [.setVolume(.init(.music, .mute(true)))])
    if case .adjustColor(nil, let c?, let s?, nil, false)? = solve("대비를 좀 높이고 채도는 낮춰줘")?.first { #expect(c > 0 && s < 0) } else { Issue.record("대비·채도") }
    #expect(solve("대비를 높이고 자막은 노란색으로 해줘").map { $0.contains { if case .adjustColor = $0 { true } else { false } } } != true)
}

@Test func morePlainPhrases() {
    #expect(solve("바다로 가는 장면만 슬로모션으로") == [.setSpeedRange(start: 30, end: 32.5, rate: 0.5)])
    #expect(solve("전체적으로 조금만 느리게 해줘") == [.setSpeedRange(start: 0, end: 60, rate: 0.8)])
    #expect(solve("3초에서 2초 동안 멈춰줘") == [.insertFreezeFrame(duration: 2, time: 3)] && solve("2초 동안 멈춰줘") == nil)
    #expect(solve("20초에 불꽃 스티커랑 붐 효과음 같이 넣어줘") == [.addSticker(id: "fire", time: 20, duration: 2, position: "topRight"), .insertSFX(sfxID: "sfx-boom", title: "임팩트 붐 (Cinema Boom)", time: 20)])
    #expect(SubtitleRewrite.ignores("전부 반말로 바꿔줘", "바람이 불어요!") && !SubtitleRewrite.ignores("전부 반말로 바꿔줘", "바람이 불어!") && SubtitleRewrite.ignores("영어로 번역해줘", "Hello 바다") && !SubtitleRewrite.ignores("맞춤법 고쳐줘", "불어요"))
    #expect(solve("맛있다고 하는 순간에 하트 스티커 붙여줘") == [.addSticker(id: "heart", time: 20, duration: 2, position: "topRight")])
    #expect(EditAgentIntent.problems([.init(kind: .removeStickers(id: "heart", time: 20))], request: "맛있다고 할 때 놀란 스티커 붙여줘", project: trip(), playhead: 0).contains { $0.message.contains("스티커") })
    #expect(solve("소리는 그대로 두고 화면만 1.5배 빠르게") == nil)
    #expect(solve("브금 쫌 줄여바") == [.setVolume(.init(.music, .scale(0.6)))])
    if case .graphic(let g)? = solve("오른쪽 위에 ‘LIVE’ 글자를 처음부터 끝까지 띄워줘")?.first { #expect(g.kind == .title && g.text == "LIVE" && g.time == 0 && g.duration == 60) } else { Issue.record("LIVE") }
    if case .graphic(let g)? = solve("바다 나올 때 배경을 흐리게 해줘")?.first { #expect(g.kind == .blur && g.time == 30 && g.duration == 2.5) } else { Issue.record("흐림") }
    let music = EditAgentAction(kind: .setVolume(.init(.music, .scale(0.5))))
    #expect(EditAgentIntent.corrected([music], request: "음악은 건드리지 말고 원본 소리만 반으로 줄여줘", project: trip()).map(\.kind) == [.setVolume(.init(.original, .scale(0.5)))])
    #expect(EditAgentIntent.smallTalk("고마워 ㅋㅋ") != nil && EditAgentIntent.smallTalk("ㅋㅋㅋ") != nil && EditAgentIntent.smallTalk("고마워 자막 지워줘") == nil && EditAgentIntent.smallTalk("최고의 장면 찾아줘") == nil)
    #expect(EditAgentIntent.whereAnswer("바다 얘기는 몇 초에 나와?", project: trip())?.contains("30") == true && EditAgentIntent.whereAnswer("바다 나오는 데 잘라줘", project: trip()) == nil)
}
