import Foundation
import Testing
@testable import VideoLingoCore

private func trip() -> VideoEditProject {
    let cues: [(Double, String)] = [(2, "안녕하세요 오늘은 제주도에 왔습니다"), (10, "먼저 시장에서 흑돼지를 먹어 볼게요"), (20, "와 정말 맛있네요!"),
                                    (30, "다음은 바다로 가 보겠습니다"), (52, "오늘 영상은 여기까지입니다")]
    return VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 60)],
                            subtitleTracks: [.init(cues: cues.map { .init(startTime: $0.0, endTime: $0.0 + 2.5, text: $0.1) })])
}

private func run(_ request: String, _ kinds: EditAgentAction.Kind..., playhead: Double = 0) -> EditAgentResponse {
    EditAgentIntent.enforced(.init(reply: "했어요", actions: kinds.map { .init(kind: $0) }, source: .llmAgent("t")),
                             request: request, project: trip(), playhead: playhead)
}

@Test func intentStopsOppositeCuts() {
    #expect(run("흑돼지 얘기 나오는 부분만 남겨줘", .cutRange(start: 10, end: 12.5)).actions.isEmpty)
    #expect(run("흑돼지만 빼고 다 지워줘", .cutRange(start: 10, end: 12.5)).actions.isEmpty)
    #expect(run("10초부터 20초까지만 남겨줘", .cutRange(start: 10, end: 20)).actions.isEmpty)
    #expect(run("5초부터 9초까지 지워줘", .keepRange(start: 5, end: 9)).actions.isEmpty)
    #expect(run("바다 얘기 시작하는 데서 클립 나눠줘", .cutRange(start: 30, end: 32.5)).actions.isEmpty)
    #expect(run("좀 빠르게 해줘", .cutRange(start: 0, end: 60), .setSpeedRange(start: 0, end: 60, rate: 1.5)).actions.isEmpty)
    // 맞는 계획은 건드리지 않습니다.
    #expect(run("흑돼지 얘기 나오는 부분만 남겨줘", .keepRange(start: 10, end: 12.5)).actions.count == 1)
    #expect(run("흑돼지 부분만 남겨줘", .cutRange(start: 0, end: 10), .cutRange(start: 12.5, end: 60)).actions.count == 2)
    #expect(run("흑돼지 얘기는 지워줘", .cutRange(start: 10, end: 12.5)).actions.count == 1)
    #expect(run("바다 부분은 지우고 흑돼지 부분만 남겨줘", .cutRange(start: 30, end: 32.5)).actions.count == 1)
    #expect(run("30초 뒤는 다 잘라버려", .keepRange(start: 0, end: 30)).actions.count == 1)
    #expect(run("바다 얘기 시작하는 데서 클립 나눠줘", .splitAt(time: 30)).actions.count == 1)
}

@Test func intentStopsUnfoundedPicksAndDuplicates() {
    let cut = RandomTrackCut.read("v1에서 랜덤하게 뽑아 1분 영상 만들어줘")
    guard case .ready(let random)? = cut else { Issue.record("랜덤 풀이 실패"); return }
    #expect(run("가장 재밌는 부분으로 15초짜리 쇼츠 만들어줘", .randomCut(random)).actions.isEmpty)
    #expect(run("랜덤으로 15초짜리 쇼츠 만들어줘", .randomCut(random)).actions.count == 1)
    #expect(run("자막 글씨가 작아 크게 키워줘", .addSubtitleAt(time: 20, text: "와 정말 맛있네요!")).actions.isEmpty)
    #expect(run("20초에 ‘와 정말 맛있네요!’ 자막 넣어줘", .addSubtitleAt(time: 20, text: "와 정말 맛있네요!")).actions.count == 1)
    #expect(run("재밌는 부분으로 15초짜리 쇼츠 만들어줘", .cutRange(start: 20, end: 22.5)).actions.isEmpty)
    #expect(run("재밌는 부분으로 15초짜리 쇼츠 만들어줘", .setSpeedRange(start: 20, end: 22.5, rate: 2)).actions.isEmpty)
    #expect(run("3초짜리 자막 넣어줘", .addSubtitleAt(time: 5, text: "안녕")).actions.count == 1)
    #expect(run("시장 장면은 빼고 바다 장면은 느리게", .setSpeedRange(start: 30, end: 32.5, rate: 0.5)).actions.isEmpty)
    #expect(run("시장 장면은 빼고 바다 장면은 느리게", .cutRange(start: 10, end: 12.5), .setSpeedRange(start: 30, end: 32.5, rate: 0.5)).actions.count == 2)
    #expect(run("자막 글씨가 작아 크게 키워줘", .addSubtitleAtPlayhead(text: "자막 내용")).reply.contains("크기"))
    #expect(run("15초짜리로 만들어줘", .keepRange(start: 10, end: 25)).actions.count == 1)
    #expect(run("소리는 그대로 두고 화면만 1.5배 빠르게", .setSpeedRange(start: 0, end: 60, rate: 1.5)).actions.isEmpty)
}

@Test func intentChecksPlaceOfPlayheadTools() {
    let p = trip()
    #expect(EditAgentIntent.place("영상 끝을 3초 동안 멈춘 화면으로 끝내줘", project: p) == 59.95)
    #expect(EditAgentIntent.place("제주도 소개하는 부분에 제목으로 ‘제주 여행’ 크게 띄워줘", project: p) == 2)
    #expect(EditAgentIntent.place("맛있다고 하는 순간에 우쉬 효과음 넣어줘", project: p) == 20)
    #expect(EditAgentIntent.place("여기에 우쉬 효과음 넣어줘", project: p) == nil && EditAgentIntent.place("흑백으로 해줘", project: p) == nil)
    #expect(EditAgentIntent.placing([.init(kind: .insertFreezeFrame(duration: 3))], at: 15)?.first?.summary.hasPrefix("15.0초에") == true)
    #expect(EditAgentIntent.placing([.init(kind: .splitAt(time: 3))], at: 15) == nil)
    // 절마다 시각이 다르면 제 절의 시각에 넣습니다.
    #expect(run("10초에 자막 ‘가’ 넣고 20초에 딩동 넣어줘", .insertSFX(sfxID: "sfx-ding", title: "딩동")).actions.map(\.kind) == [.insertSFX(sfxID: "sfx-ding", title: "딩동", time: 20)])
    #expect(run("여기서 3초 멈춰줘", .insertFreezeFrame(duration: 3)).actions.count == 1)
    let mixed = run("15초에 ‘점심시간’이라고 자막 넣고 딩동 소리도 같이 넣어줘", .editSubtitle(time: 15, text: "점심시간"), .insertSFX(sfxID: "sfx-ding", title: "딩동"))
    #expect(mixed.actions.map(\.kind) == [.addSubtitleAt(time: 15, text: "점심시간"), .insertSFX(sfxID: "sfx-ding", title: "딩동", time: 15)])
}

@Test func intentFixesResetAndDropsForbidden() {
    #expect(run("따뜻하고 밝게 해줘", .adjustColor(brightnessDelta: 0.1, contrastDelta: nil, saturationDelta: nil, warmthDelta: 0.2, reset: true)).actions.map(\.kind)
        == [.adjustColor(brightnessDelta: 0.1, contrastDelta: nil, saturationDelta: nil, warmthDelta: 0.2, reset: false)])
    #expect(run("따뜻하고 밝게 해줘", .adjustColor(brightnessDelta: 0.1, contrastDelta: nil, saturationDelta: nil, warmthDelta: -0.2, reset: false)).actions.map(\.kind)
        == [.adjustColor(brightnessDelta: 0.1, contrastDelta: nil, saturationDelta: nil, warmthDelta: 0.28, reset: false)])
    #expect(run("선명하게 해줘", .adjustColor(brightnessDelta: nil, contrastDelta: nil, saturationDelta: nil, warmthDelta: nil, reset: true)).actions.isEmpty)
    #expect(run("색 보정 초기화해줘", .adjustColor(brightnessDelta: nil, contrastDelta: nil, saturationDelta: nil, warmthDelta: nil, reset: true)).actions.count == 1)
    let left = run("효과음은 넣지 말고 전환 효과만 넣어줘", .insertSFX(sfxID: "sfx-pop", title: "팝"), .applyTransitionToAllClips(type: .crossDissolve, duration: 0.4))
    #expect(left.actions.map(\.kind) == [.applyTransitionToAllClips(type: .crossDissolve, duration: 0.4)])
}

@Test func mixedRequestsGoToTheModel() {
    func parse(_ q: String) -> EditAgentResponse? { EditAgentLocalParser.parse(q, duration: 60, playhead: 0) }
    for q in ["시장 장면은 빼고 바다 장면은 느리게 보여줘", "효과음은 넣지 말고 전환 효과만 넣어줘", "제주도 소개하는 부분에 제목으로 ‘제주 여행’ 크게 띄워줘",
              "마지막 인사 자막을 ‘다음에 또 만나요’로 바꿔줘", "맛있다고 할 때 우쉬 효과음 넣어줘"] { #expect(parse(q) == nil, "\(q)") }
    // 하지 말라는 말만 있거나, 구간에 걸 수 없는 작업은 지금처럼 바꾸지 않습니다.
    for q in ["효과음 넣지 마", "9:16으로 바꾸지 말고 그대로 둬", "앞부분 10초만 색을 흑백으로 해줘", "처음 5초만 밝게 해줘"] { #expect(parse(q)?.actions.isEmpty == true, "\(q)") }
    for q in ["현재 자막을 오늘의 이야기로 바꿔 줘", "여기에 우쉬 효과음 넣어 줘", "흑백으로 해줘", "말소리가 울려서 잘 안 들려 좀 또렷하게 해줘", "3초 프리즈 프레임 넣어 줘"] { #expect(parse(q)?.actions.count == 1, "\(q)") }
    let lut = EditAgentAction(kind: .applyLUTPreset(.monoNoir)), ratio = EditAgentAction(kind: .setAspectRatio(.shortForm9x16))
    #expect(EditAgentLocalParser.violatesScope([lut], request: "앞부분 10초만 흑백으로 해줘"))
    #expect(!EditAgentLocalParser.violatesScope([ratio], request: "5초부터 9초까지 지우고 세로로 바꿔줘"))
}

@Test func relevanceSeesNamedEffects() {
    #expect(EditAgentRelevance.unrequested(tools: ["insert_freeze_frame"], request: "효과음은 넣지 말고 전환 효과만 넣어줘") == ["insert_freeze_frame"])
    #expect(EditAgentRelevance.unrequested(tools: ["edit_subtitle", "add_sticker"], request: "맛있다고 하는 순간에 하트 스티커 붙여줘") == ["edit_subtitle"])
    #expect(EditAgentRelevance.unrequested(tools: ["insert_freeze_frame", "auto_zoom"], request: "알아서 멋지게 꾸며줘 부탁해").isEmpty)
}

@Test func wordReplacementKeepsTheSentence() {
    #expect(EditAgentIntent.wordReplacement("흑돼지를 흑우로 바꿔줘", project: trip())?.map(\.kind) == [.editSubtitle(time: 10, text: "먼저 시장에서 흑우를 먹어 볼게요")])
    #expect(EditAgentIntent.wordReplacement("9:16을 16:9로 바꿔줘", project: trip()) == nil)
    #expect(EditAgentIntent.wordReplacement("자막을 안녕으로 바꿔줘", project: trip()) == nil)
}

@Test func repliesStateOnlyFacts() {
    #expect(EditAgentIntent.withoutClaims("흑돼지 부분만 남겼어요. 대사에 흑돼지가 나오는 곳입니다.") == "대사에 흑돼지가 나오는 곳입니다.")
    #expect(EditAgentIntent.claimsWork("배경음악 볼륨을 반으로 줄였어요"))
    #expect(EditAgentIntent.claimsWork("자막 색을 조정하겠습니다") && !EditAgentIntent.claimsWork("시각을 알려 주시면 도와드리겠습니다"))
    #expect(!EditAgentIntent.claimsWork("맞는 구간을 찾지 못했습니다"))
    let before = trip()
    #expect(EditAgentIntent.outcome(before: before, after: before, succeeded: 1).contains("바뀐 내용이 없습니다"))
    let plan = EditAgentIntent.planSummary([.init(kind: .cutRange(start: 10, end: 12.5))], project: before)
    #expect(plan.contains("60.0초 → 57.5초") && plan.contains("흑돼지"))
    #expect(EditAgentIntent.pointsAtNothing("그거 좀 더 세게 해줘") && !EditAgentIntent.pointsAtNothing("그거 자막 색 바꿔줘"))
}

@Test func intentRespectsSpokenRangeAndDirection() {
    #expect(run("처음 2초는 말이 없으니까 날려줘", .cutRange(start: 2, end: 4)).actions.isEmpty)
    #expect(run("처음 2초는 말이 없으니까 날려줘", .cutRange(start: 0, end: 2)).actions.count == 1)
    #expect(run("30초 뒤는 다 잘라버려", .cutRange(start: 30, end: 60)).actions.count == 1)
    #expect(run("흑돼지 얘기 뒤는 잘라줘", .cutRange(start: 12.5, end: 60)).actions.count == 1)
    #expect(run("구독 부분 잘라줘", .cutRange(start: 52000, end: 60)).actions.isEmpty)
    #expect(run("마지막 자막 지워줘", .cutRange(start: 52, end: 54.5)).actions.isEmpty)
    #expect(run("흑돼지 먹는 부분을 슬로모션으로", .setSpeedRange(start: 10, end: 12.5, rate: 2)).actions.isEmpty)
    #expect(run("흑돼지 먹는 부분을 슬로모션으로", .setSpeedRange(start: 20, end: 22.5, rate: 0.5)).actions.isEmpty)
    #expect(run("흑돼지 먹는 부분을 슬로모션으로", .setSpeedRange(start: 10, end: 12.5, rate: 0.5)).actions.count == 1)
    #expect(run("마지막 5초만 거꾸로 틀어줘", .toggleReverseSelectedClip(enable: true)).actions.isEmpty)
    #expect(run("이 클립 거꾸로 틀어줘", .toggleReverseSelectedClip(enable: true)).actions.count == 1)
    #expect(run("시원한 색감으로 바꿔줘", .applyLUTPreset(.kodakFilm)).actions.isEmpty)
    #expect(run("자막만 노란색으로 해줘", .addSubtitleAtPlayhead(text: "노랑")).actions.map(\.kind) == [.styleSubtitles(.init(color: .yellow))])
    #expect(EditAgentIntent.isMixed("음성은 건드리지 말고 색만 밝게") && !EditAgentIntent.isMixed("9:16으로 바꾸지 말고 그대로"))
    #expect(run("바다 장면부터 시작하게 앞부분 다 잘라줘", .cutRange(start: 30, end: 60)).actions.isEmpty)
    #expect(run("바다 장면부터 시작하게 앞부분 다 잘라줘", .cutRange(start: 0, end: 30)).actions.count == 1)
    #expect(run("40초부터 끝까지 없애줘", .cutRange(start: 40, end: 60)).actions.count == 1)
    #expect(run("첫 자막을 ‘시작’으로 바꿔줘", .editSubtitle(time: 0, text: "시작")).actions.map(\.kind) == [.editSubtitle(time: 2, text: "시작")])
    func parse(_ q: String) -> [EditAgentAction.Kind]? { EditAgentLocalParser.parse(q, duration: 60, playhead: 0, placed: true)?.actions.map(\.kind) }
    #expect(parse("정사각형으로 만들고 흑백 필터 씌워줘") == [.setAspectRatio(.square1x1), .applyLUTPreset(.monoNoir)])
    #expect(parse("구독 얘기 나올 때 하트 스티커랑 딩동 소리 넣어줘") == nil)
    let plan = EditAgentIntent.planSummary([.init(kind: .keepRange(start: 10, end: 12.5)), .init(kind: .keepRange(start: 30, end: 32.5))], project: trip())
    #expect(plan.contains("대사 3줄"))
}

private func direct(_ q: String, playhead: Double = 0) -> [EditAgentAction.Kind]? { EditAgentIntent.direct(q, project: trip(), playhead: playhead)?.map(\.kind) }

@Test func plainStyleSoundAndRangeRequestsSolveWithoutTheModel() {
    #expect(direct("자막 글씨가 너무 작아 크게 키워줘") == [.styleSubtitles(.init(size: 1.35))])
    #expect(direct("자막이 너무 커") == [.styleSubtitles(.init(size: 0.75))])
    #expect(direct("자막 위로 올려줘") == [.styleSubtitles(.init(position: .top))])
    #expect(direct("자막을 노랗고 크게 해줘") == [.styleSubtitles(.init(size: 1.35, color: .yellow))])
    #expect(direct("자막 배경 없애줘") == [.styleSubtitles(.init(background: false))])
    #expect(direct("자막 숨겨줘") == [.styleSubtitles(.init(visible: false))])
    #expect(direct("배경음악 볼륨을 반으로 줄여줘") == [.setVolume(.init(.music, .scale(0.5)))])
    #expect(direct("배경음악은 30%로 하고 효과음은 꺼줘") == [.setVolume(.init(.music, .set(0.3))), .setVolume(.init(.effects, .mute(true)))])
    #expect(direct("앞부분 10초만 색을 흑백으로 해줘") == [.colorRange(.init(start: 0, end: 10, saturation: -1))])
    #expect(direct("흑돼지 나오는 부분만 밝게 해줘") == [.colorRange(.init(start: 10, end: 12.5, brightness: 0.1))])
    #expect(direct("자막 다 지워줘") == [.removeSubtitles(start: nil, end: nil)])
    #expect(direct("마지막 자막 지워줘") == [.removeSubtitles(start: 52, end: nil)])
    #expect(direct("흑돼지 나오는 자막 삭제해줘") == [.removeSubtitles(start: 10, end: nil)])
    #expect(direct("10초부터 25초까지 자막 지워줘") == [.removeSubtitles(start: 10, end: 25)])
    #expect(direct("이 자막 지워줘", playhead: 21) == [.removeSubtitles(start: 20, end: nil)])
    // 다른 뜻이 섞이거나 한 줄만 가리키면 풀지 않습니다.
    for q in ["첫 자막만 크게 해줘", "10초부터 20초까지 소리 줄여줘", "자막 나오는 부분 지워줘", "자막은 지우지 말고 음악만 줄여줘", "자막 빼고 다 지워줘", "자막 크게 하는 방법",
              "배경음악 넣어줘", "잡음 줄여줘", "음악 때문에 목소리가 안 들려", "자막을 ‘작게’로 바꿔줘", "영어 자막 지워줘", "화면 밝게 해줘", "흑돼지 부분 잘라줘", "자막 짧게 줄여줘", "제목 크게 넣어줘"] {
        #expect(direct(q) == nil, "\(q)")
    }
}

@Test func styleSoundAndRangeApply() {
    var p = trip()
    p.subtitleTracks[0].cues[0].ink = .red
    p.subtitleTracks.append(.init(name: "원문", style: .secondaryOriginal, cues: p.subtitleTracks[0].cues))
    #expect(EditSubtitleStyle(size: 1.35, position: .top, color: .yellow).apply(to: &p).detail.contains("크기 24 → 32"))
    #expect(p.subtitleTracks[0].cues[0].ink == nil && p.subtitleTracks[0].style.textColorHex == GraphicInk.yellow.hex)
    #expect(p.subtitleTracks[1].style.positionY - p.subtitleTracks[0].style.positionY > 0.04)
    #expect(p.removeSubtitles(in: 20...20) == 2 && p.removeSubtitles(in: 10...35) == 4)
    #expect(p.subtitleTracks.map(\.cues.count) == [2, 2])
    var q = trip()
    #expect(!EditSoundCommand(.music, .scale(0.5)).apply(to: &q).done)
    #expect(!EditSoundCommand(.original, .scale(1.5)).apply(to: &q).done)
    q.bgmTrack = AudioBGMTrack(sourcePath: "/m", displayName: "음악", sourceDuration: 60, timelineStart: 0, volume: 0.4)
    q.audioTracks = [AudioBGMTrack(sourcePath: "/s", displayName: "🔊 딩동", sourceDuration: 1, timelineStart: 3, volume: 0.9)]
    #expect(EditSoundCommand(.music, .scale(0.5)).apply(to: &q).detail == "40% → 20%")
    #expect(q.bgmTrack?.volume == 0.2 && q.audioTracks[0].volume == 0.9 && q.clips[0].volume == 1)
    #expect(EditSoundCommand(.original, .mute(true)).apply(to: &q).done && q.clips[0].isMuted && q.bgmTrack?.isMuted == false)
    #expect(EditColorRange(start: 0, end: 10, saturation: -1).apply(to: &q).done && EditColorRange(start: 0, end: 10, brightness: 0.1).apply(to: &q).done)
    #expect(q.colorLayers.count == 1 && q.colorLayers[0].saturation == 0 && q.colorLayers[0].brightness == 0.1)
    // 이전 프로젝트의 조정 레이어도 그대로 읽힙니다.
    let old = #"{"id":"\#(UUID().uuidString)","kind":"조정 레이어","text":"a","ink":"노랑","start":1,"duration":2,"x":0.5,"y":0.5,"scale":1,"angle":0,"opacity":1,"brightness":0.1,"saturation":1,"blur":0,"hidden":false,"locked":false,"path":[],"tracking":[],"beats":[]}"#
    #expect((try? JSONDecoder().decode(GraphicLayer.self, from: Data(old.utf8)))?.contrast == nil)
    #expect((try? JSONDecoder().decode(GraphicLayer.self, from: Data(old.utf8)))?.end == 3)
    var r = trip()
    r.shiftOverlays(after: 11, by: 3)
    #expect(r.subtitleTracks[0].cues.map(\.startTime) == [2, 10, 23, 33, 55] && r.subtitleTracks[0].cues[1].endTime == 15.5)
}

@Test func newToolsFollowTheRequest() {
    func only(_ q: String, _ kinds: EditAgentAction.Kind...) -> [EditAgentAction.Kind] {
        EditAgentIntent.enforced(.init(reply: "", actions: kinds.map { .init(kind: $0) }, source: .llmAgent("t")), request: q, project: trip(), playhead: 0).actions.map(\.kind)
    }
    #expect(only("바다 나올 때만 흑백으로 하고 자막 크게", .applyLUTPreset(.monoNoir)) == [.colorRange(.init(start: 30, end: 32.5, saturation: -1))])
    #expect(only("20초부터 30초까지 밝게 부탁드려요", .colorRange(.init(start: 0, end: 60, brightness: 0.1))).isEmpty)
    #expect(only("자막 크기만 키워 주면 좋겠어", .styleSubtitles(.init(size: 1.5, color: .red))) == [.styleSubtitles(.init(size: 1.5))])
    #expect(only("첫 자막만 크게 해줘", .styleSubtitles(.init(size: 1.5))).isEmpty)
    #expect(only("흑돼지 자막은 지워줘", .removeSubtitles(start: nil, end: nil)).isEmpty)
    #expect(only("흑돼지 자막은 지워줘", .removeSubtitles(start: 10, end: nil)).count == 1)
    #expect(only("흑돼지 자막은 지워줘", .cutRange(start: 10, end: 12.5)).isEmpty)
    #expect(only("화면 밝게 해줘", .removeSubtitles(start: 10, end: nil)).isEmpty)
    #expect(only("배경음악 없애고 흑돼지 부분은 잘라줘", .setVolume(.init(.music, .mute(true))), .cutRange(start: 10, end: 12.5)).count == 2)
    #expect(only("10초부터 20초까지 소리 줄여줘", .setVolume(.init(.all, .scale(0.5)))).isEmpty)
    #expect(only("음악 소리가 너무 커서 좀 줄여줘", .setVolume(.init(.music, .scale(1.5)))).isEmpty)
    #expect(only("10초에 딩동 넣고 20초에 우쉬 넣어줘", .insertSFX(sfxID: "sfx-ding", title: "딩동", time: 10), .insertSFX(sfxID: "sfx-whoosh", title: "우쉬", time: 20)).count == 2)
    // 말한 시각이 하나뿐이면 틀린 시각을 빼지 않고 바로잡습니다.
    #expect(only("10초에 딩동 넣어줘", .insertSFX(sfxID: "sfx-ding", title: "딩동", time: 40)) == [.insertSFX(sfxID: "sfx-ding", title: "딩동", time: 10)])
    let two = EditAgentLocalParser.parse("10초에 딩동 효과음 넣고 20초에 우쉬 효과음 넣어줘", duration: 60, playhead: 0)?.actions.map(\.kind)
    #expect(two == [.insertSFX(sfxID: "sfx-ding", title: "맑은 딩동 (Ding)", time: 10), .insertSFX(sfxID: "sfx-whoosh", title: "시네마 우쉬 (Whoosh)", time: 20)])
}

@Test func toolListNarrowsToTheRequest() throws {
    func names(_ q: String) -> Set<String>? { EditAgentCatalog.relevantNames(for: q, wiki: EditFeatureWiki.search(q)) }
    let sound = try #require(names("배경음악 소리 좀 줄여줘"))
    #expect(sound.contains("set_volume") && sound.contains("ask_user") && !sound.contains("add_sticker") && !sound.contains("set_aspect_ratio"))
    #expect(names("알아서 예쁘게 꾸며줘") == nil && names("그거 좀 더 세게") == nil && names("부탁해") == nil)
    let schema = EditAgentCatalog.responseSchema(allowReads: false, only: sound).schemaJSON
    #expect(schema.contains("set_volume") && !schema.contains("add_sticker") && !schema.contains("search_transcript"))
    // 채점용 요청마다 필요한 도구가 빠지지 않습니다.
    for (q, tool) in [("흑돼지 얘기 나오는 부분만 남겨줘", "keep_range"), ("바다 얘기 시작하는 데서 클립 나눠줘", "split_at"), ("영상 끝을 3초 동안 멈춘 화면으로 끝내줘", "insert_freeze_frame"),
                      ("제주도 소개하는 부분에 제목으로 크게 띄워줘", "graphic"), ("조용한 부분은 다 잘라줘", "remove_silences"), ("소리에 잡음이 많아 깨끗하게 해줘", "configure_voice"),
                      ("구독 부탁하는 자막 지워줘", "delete_subtitle"), ("흑돼지 먹는 부분을 슬로모션으로", "set_speed_range"), ("앞부분 10초만 흑백으로", "adjust_color")] {
        #expect(names(q)?.contains(tool) != false, "\(q)")
    }
}

@Test func clausesKeepQuotedSpeechTogether() {
    #expect(EditAgentIntent.clauses("바다로 간다고 할 때 화면을 어둡게 하고 자막 크게").count == 2)
    #expect(direct("바다로 간다고 할 때 화면을 좀 어둡게 해줘") == [.colorRange(.init(start: 30, end: 32.5, brightness: -0.1))])
    #expect(direct("맛있네요 할 때 딩동, 바다 얘기 나올 때 우쉬 소리 넣어줘")
        == [.insertSFX(sfxID: "sfx-ding", title: "맑은 딩동 (Ding)", time: 20), .insertSFX(sfxID: "sfx-whoosh", title: "시네마 우쉬 (Whoosh)", time: 30)])
    #expect(direct("원본 소리는 아예 끄고 배경음악만 들리게 해줘") == [.setVolume(.init(.original, .mute(true)))])
    #expect(run("원본 소리는 끄고 배경음악만 들리게 해줘", .setVolume(.init(.music, .mute(true)))).actions.isEmpty)
    #expect(run("소리는 그대로 두고 화면만 1.5배 빠르게", .applySpeedCurvePreset(.montage)).actions.isEmpty)
}

@Test func oneLineAndOneRangeStayInTheirPlace() {
    #expect(direct("인사말 자막만 빨간색으로") == nil && direct("바람 부는 자막 크게 해줘") == nil)
    #expect(direct("좀 답답하니까 자막 크게 해줘") == [.styleSubtitles(.init(size: 1.35))] && direct("화면에 나오는 자막 크게 해줘") == [.styleSubtitles(.init(size: 1.35))])
    #expect(direct("자막이 너무 아래에 있어") == [.styleSubtitles(.init(position: .higher))])
    #expect(direct("전체 소리를 70%로 맞춰줘") == [.setVolume(.init(.all, .set(0.7)))])
    #expect(run("인사말 자막만 빨간색으로", .styleSubtitles(.init(color: .red))).actions.isEmpty)
    let dark = EditAgentAction.Kind.adjustColor(brightnessDelta: -0.1, contrastDelta: nil, saturationDelta: nil, warmthDelta: nil, reset: false)
    #expect(run("마지막 8초는 점점 말고 그냥 어둡게", dark).actions.map(\.kind) == [.colorRange(.init(start: 52, end: 60, brightness: -0.1))])
    #expect(run("바다 부분 따뜻한 색으로 바꾸고 느리게", .applyLUTPreset(.kodakFilm), .setSpeedRange(start: 30, end: 32.5, rate: 0.5)).actions.first?.kind == .colorRange(.init(start: 30, end: 32.5, warmth: 0.35)))
    #expect(run("바다 부분에 시네마 필터 씌워줘", .applyLUTPreset(.tealOrange)).actions.isEmpty)
    #expect(run("5초부터 9초까지 지우고 시네마 색감 넣어줘", .cutRange(start: 5, end: 9), .applyLUTPreset(.tealOrange)).actions.count == 2)
    #expect(run("흑돼지 자막을 삼겹살로 고치고 노랗게", .addSubtitleAtPlayhead(text: "삼겹살"), .styleSubtitles(.init(color: .yellow))).actions.isEmpty)
    #expect(run("음악은 끄지 말고 조금만 줄여줘", .setVolume(.init(.music, .scale(0.75)))).actions.count == 1)
    #expect(run("음악은 끄지 말고 조금만 줄여줘", .setVolume(.init(.music, .mute(true)))).actions.isEmpty)
}

@Test func secondHeldOutMistakesStayFixed() {
    #expect(direct("맛있네요 자막만 핑크색으로 바꿔줘") == nil)
    #expect(run("맛있네요 자막만 핑크색으로 바꿔줘", .styleSubtitles(.init(color: .pink))).actions.isEmpty)
    #expect(direct("자막을 중간쯤으로 올려줘") == [.styleSubtitles(.init(position: .middle))])
    #expect(direct("앞에 5초는 따뜻하게 뒤에 5초는 차갑게") == [.colorRange(.init(start: 0, end: 5, warmth: 0.35)), .colorRange(.init(start: 55, end: 60, warmth: -0.35))])
    #expect(EditAgentLocalParser.parse("바람 불 때 우쉬 소리 넣고 화면도 어둡게", duration: 60, playhead: 0) == nil)
    #expect(EditAgentIntent.pointsElsewhere("음악 때문에 안 들려") == false)
    #expect(run("35초에 1초만 화면 멈추고 셔터 소리도", .insertFreezeFrame(duration: 0.5, time: 35)).actions.map(\.kind) == [.insertFreezeFrame(duration: 1, time: 35)])
    #expect(run("자막이 잘 안 보여", .styleSubtitles(.init(size: 1.35)), .styleSubtitles(.init(size: 1.35))).actions.count == 1)
    #expect(run("시장 얘기할 때 화면 확대해줘", .autoZoom(style: "smooth")).actions.isEmpty)
    #expect(run("대사 강조 지점에 자동 줌 넣어줘", .autoZoom(style: "smooth")).actions.count == 1)
    #expect(run("음악은 절대 건드리지 말고 자막만 크게", .setVolume(.init(.music, .scale(0.5)))).actions.isEmpty)
}

@Test func thirdHeldOutMistakesStayFixed() {
    #expect(direct("흑돼지 장면 대비 좀 올려줘") == [.colorRange(.init(start: 10, end: 12.5, contrast: 0.15))])
    #expect(direct("노래 소리가 말소리를 덮어") == [.setVolume(.init(.music, .scale(0.6)))])
    #expect(direct("목소리를 음악보다 크게 해줘") == [.setVolume(.init(.original, .scale(1.5)))])
    #expect(direct("바다 나올 때부터 끝까지 시원한 색감으로") == [.colorRange(.init(start: 30, end: 60, warmth: -0.35))])
    #expect(direct("두 번째 자막 삭제해줘") == [.removeSubtitles(start: 10, end: nil)] && direct("끝에 자막 하나만 지워줘") == [.removeSubtitles(start: 52, end: nil)])
    let two = "두 번째랑 세 번째 자막 지워줘"
    #expect(direct(two) == [.removeSubtitles(start: 10, end: nil), .removeSubtitles(start: 20, end: nil)] && run(two, .removeSubtitles(start: 10, end: 12.5)).actions.isEmpty)
    #expect(run(two, .removeSubtitles(start: 10, end: nil), .removeSubtitles(start: 20, end: nil)).actions.count == 2)
    #expect(run(two, .removeSubtitles(start: 10, end: 22)).actions.count == 1)
    #expect(run("자막이랑 음악 둘 다 없애줘", .removeSubtitles(start: nil, end: nil), .setVolume(.init(.music, .mute(true)))).actions.count == 2)
    #expect(run("앞에 5초는 따뜻하게 뒤에 5초는 차갑게", .colorRange(.init(start: 0, end: 5, warmth: 0.35)), .colorRange(.init(start: 55, end: 60, warmth: -0.35))).actions.count == 2)
    #expect(EditAgentIntent.place("맛있네요 자막만 핑크색으로 바꿔줘", project: trip()) == 20)
}

@Test func fourthHeldOutMistakesStayFixed() {
    #expect(direct("영상 소리 끄고 음악만 틀어줘") == [.setVolume(.init(.original, .mute(true)))])
    #expect(run("영상 소리 끄고 음악만 틀어줘", .setVolume(.init(.music, .mute(true)))).actions.isEmpty)
    #expect(direct("오프닝 5초는 밝게") == [.colorRange(.init(start: 0, end: 5, brightness: 0.1))])
    #expect(direct("40초부터 45초까지 색 빼줘") == [.colorRange(.init(start: 40, end: 45, saturation: -1))])
    #expect(direct("15초에 우쉬, 15초부터 20초까지 흑백")?.count == 2)
    #expect(run("20초에 화면 3초 멈추고 자막은 노란색", .editSubtitle(time: 20, text: "노란색")).actions.map(\.kind) == [.styleSubtitles(.init(color: .yellow))])
    var pink = GraphicCommand(.caption); pink.ink = .pink
    if case .graphic(let moved)? = EditAgentIntent.placing([.init(kind: .graphic(pink))], at: 20)?.first?.kind { #expect(moved.time == 20) } else { Issue.record("시각을 옮기지 않음") }
}

@Test func fifthHeldOutMistakesStayFixed() {
    #expect(direct("흑돼지 나오는 데만 채도 높여줘") == [.colorRange(.init(start: 10, end: 12.5, saturation: 0.3))])
    #expect(direct("엔딩 10초 어둡고 차갑게") == [.colorRange(.init(start: 50, end: 60, brightness: -0.1, warmth: -0.35))])
    #expect(direct("자막 더 크게 할 수 있어?") == [.styleSubtitles(.init(size: 1.35))])
    #expect(direct("말소리는 키우고 음악은 반으로") == [.setVolume(.init(.original, .scale(1.5))), .setVolume(.init(.music, .scale(0.5)))])
    #expect(run("말소리는 키우고 음악은 반으로", .setVolume(.init(.music, .scale(0.5)))).actions.count == 1)
    #expect(direct("구독 자막은 삭제하고 바다 자막은 파란색으로")?.contains { if case .styleSubtitles = $0 { true } else { false } } != true)
    #expect(run("자막 전부 없애고 새로 ‘끝’이라고 58초에 넣어줘", .addSubtitleAtPlayhead(text: "전부 없애고 새로 ‘끝’이라고 58초")).actions.isEmpty)
    #expect(direct("자막 바탕 투명하게") == [.styleSubtitles(.init(background: false))])
}

@Test func contradictoryCutsStop() {
    let q = "흑돼지 장면은 빼고 바다 장면은 느리게 보여줘"
    #expect(run(q, .cutRange(start: 10, end: 12.5), .cutRange(start: 30, end: 32.5), .keepRange(start: 30, end: 32.5)).actions.isEmpty)
    #expect(run(q, .cutRange(start: 10, end: 12.5), .cutRange(start: 30, end: 32.5)).actions.isEmpty)
    #expect(run(q, .cutRange(start: 10, end: 12.5), .setSpeedRange(start: 30, end: 32.5, rate: 0.5)).actions.count == 2)
}

@Test func cutsFollowTheNamedLine() {
    let q = "흑돼지 부분 자르고 자막은 작게", small = EditAgentAction.Kind.styleSubtitles(.init(size: 0.75))
    #expect(run(q, .cutRange(start: 20, end: 22.5), small).actions.isEmpty)
    #expect(run(q, .cutRange(start: 10, end: 12.5), small).actions.count == 2)
    #expect(run("흑돼지 얘기 뒤로 지워줘", .cutRange(start: 12.5, end: 60)).actions.count == 1)
    #expect(run("흑돼지 장면은 빼고 바다 장면은 느리게", .cutRange(start: 10, end: 12.5), .keepRange(start: 30, end: 32.5)).actions.isEmpty)
    #expect(run("흑돼지 얘기 나오는 부분만 남기고 다 지워줘", .keepRange(start: 10, end: 12.5)).actions.count == 1)
    #expect(EditAgentIntent.place("첫 자막 빨간색으로", project: trip()) == 2 && EditAgentIntent.place("마지막 자막 노란색으로", project: trip()) == 52)
    #expect(direct("전체적으로 어둡게 하고 음악은 줄여")?.contains(.setVolume(.init(.music, .scale(0.6)))) == true)
}
