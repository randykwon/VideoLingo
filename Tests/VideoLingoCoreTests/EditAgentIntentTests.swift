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
    #expect(run("10초에 자막 ‘가’ 넣고 20초에 딩동 넣어줘", .insertSFX(sfxID: "sfx-ding", title: "딩동")).actions.isEmpty)
    #expect(run("여기서 3초 멈춰줘", .insertFreezeFrame(duration: 3)).actions.count == 1)
    let mixed = run("15초에 ‘점심시간’이라고 자막 넣고 딩동 소리도 같이 넣어줘", .editSubtitle(time: 15, text: "점심시간"), .insertSFX(sfxID: "sfx-ding", title: "딩동"))
    #expect(mixed.actions.map(\.kind) == [.addSubtitleAt(time: 15, text: "점심시간"), .insertSFX(sfxID: "sfx-ding", title: "딩동")])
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
    #expect(run("자막만 노란색으로 해줘", .addSubtitleAtPlayhead(text: "노랑")).actions.isEmpty)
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
