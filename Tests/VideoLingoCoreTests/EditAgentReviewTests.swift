import Foundation
import Testing
@testable import VideoLingoCore

private func talk() -> VideoEditProject {
    var p = VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 120)])
    let lines: [(Double, String)] = [(1, "안녕하세요 오늘은 제주도에 왔습니다"), (12, "이제 버스를 타고 이동합니다"), (25, "주문한 게 나왔어요"), (31, "와 대박 이거 진짜 맛있네요!"), (36, "ㅋㅋㅋ 다 흘렸어"),
                                     (55, "숙소로 걸어가는 중입니다"), (72, "엄마한테 정말 고마워서 눈물이 나요"), (90, "중요한 건 예약을 미리 하는 거예요"), (112, "구독과 좋아요 부탁드려요")]
    p.subtitleTracks = [EditableSubtitleTrack(name: "자막", cues: lines.map { .init(startTime: $0.0, endTime: $0.0 + 3, text: $0.1) })]
    return p
}

@Test func highlightWishesAreUnderstood() {
    let short = HighlightRequest.parse("가장 재밌는 부분으로 15초짜리 쇼츠 만들어줘")
    #expect(short == .init(seconds: 15, vertical: true, mood: .funny))
    #expect(HighlightRequest.parse("감동적인 장면 골라줘") == .init(seconds: nil, vertical: false, mood: .touching))
    #expect(HighlightRequest.parse("핵심만 1분으로 줄여줘")?.mood == .key)
    for text in ["릴스 3개 뽑아줘", "쇼츠용으로 좋은 부분 추천해줘", "웃긴 장면만 남겨줘", "하이라이트로 숏폼 만들어줘", "쇼츠로 쓸만한 부분 추천해줘"] { #expect(HighlightRequest.parse(text) != nil, "\(text)") }
    for text in ["하이라이트 영상 만들어줘", "재밌는 부분은 지워줘", "재밌는 부분 자막 크게", "5초부터 9초까지 남겨줘", "재밌게 꾸며줘", "쇼츠 비율로 바꿔줘", "랜덤으로 쇼츠 만들어줘", "쇼츠 만드는 방법", "흑돼지 얘기 나오는 부분만 남겨줘", "웃긴 장면만 느리게 해줘", "재밌는 부분은 두고 지루한 데만 잘라줘"] {
        #expect(HighlightRequest.parse(text) == nil, "\(text)")
    }
}

@Test func highlightCandidatesFollowTheMoodAndKeepSentencesWhole() throws {
    let p = talk()
    func top(_ mood: HighlightRequest.Mood) -> HighlightCandidate? { HighlightPicker.candidates(p, request: .init(seconds: 15, vertical: false, mood: mood)).first }
    let funny = try #require(top(.funny))
    #expect(funny.start <= 31 && funny.end >= 39 && funny.signs.contains { $0.contains("맛있네요") || $0.contains("흘렸어") })
    #expect(try #require(top(.touching)).lines.contains { $0.contains("눈물") } && #require(top(.key)).lines.contains { $0.contains("예약") })
    let all = HighlightPicker.candidates(p, request: .init(seconds: 15, vertical: false, mood: .funny))
    #expect(all.count >= 2)
    for (i, a) in all.enumerated() {
        #expect(a.duration >= 12 && a.duration <= 18 && a.start >= 0 && a.end <= 120)
        #expect(!p.subtitleTracks[0].cues.contains { ($0.startTime + 0.05 < a.start && a.start < $0.endTime - 0.05) || ($0.startTime + 0.05 < a.end && a.end < $0.endTime - 0.05) })
        #expect(all.dropFirst(i + 1).allSatisfy { min(a.end, $0.end) - max(a.start, $0.start) < 5.2 })
    }
    #expect(!all.prefix(3).contains { $0.lines.contains { $0.contains("구독") } })
    #expect(HighlightPicker.candidates(p, request: .init(seconds: 120, vertical: false, mood: .any)).isEmpty)
    let focused = HighlightPicker.candidates(p, request: .init(seconds: 15, vertical: false, mood: .funny), focus: [.init(track: 1, start: 70, end: 95)])
    #expect(!focused.isEmpty && focused.allSatisfy { $0.end > 70 && $0.start < 95 })
    var silent = p; silent.subtitleTracks = []
    #expect(!HighlightPicker.candidates(silent, request: .init(seconds: 15, vertical: false, mood: .any)).isEmpty)
}

@Test func modelPicksReorderButCannotInventCandidates() {
    let list = HighlightPicker.candidates(talk(), request: .init(seconds: 15, vertical: false, mood: .funny))
    let ranked = HighlightPicker.ranked(list, reply: #"{"picks":[{"n":2,"why":"고마움을 말함"},{"n":2,"why":"중복"},{"n":99,"why":"없음"}]}"#)
    #expect(ranked.count == list.count && ranked[0].start == list[1].start && ranked[0].why == "고마움을 말함" && ranked[1] == list[0])
    #expect(HighlightPicker.ranked(list, reply: "모르겠어요") == list)
    #expect(HighlightPicker.ranked(list, reply: #"{"picks":[{"n":1,"why":"박수 소리가 큼"}]}"#)[0].why == nil)
    #expect(HighlightPicker.choice("2번으로 만들기") == .make(2) && HighlightPicker.choice("첫 번째 걸로 해줘") == nil)
    #expect(HighlightPicker.choice("첫 번째로 해줘") == .make(1) && HighlightPicker.choice("3번 보여줘") == .preview(3) && HighlightPicker.choice("다른 후보 보기") == .more)
    for text in ["2번 클립 지워줘", "10초에 딩동", "두 번째 자막 삭제", "첫 장면 밝게"] { #expect(HighlightPicker.choice(text) == nil, "\(text)") }
}

@Test func reportsJudgeWhetherAnotherTryHelped() {
    func step(_ name: String, _ ok: Bool, _ detail: String? = nil) -> EditAgentExecutionStep { .init(summary: name, succeeded: ok, detail: detail) }
    let first = EditAgentReport(steps: [step("가", true), step("나", false, "그 시각에 자막이 없습니다.")], warnings: [])
    #expect(first.needsAnotherTry && first.block(outcome: "편집 1개").contains("그 시각에 자막이 없습니다"))
    #expect(EditAgentReport(steps: [step("가", true), step("나", true)], warnings: []).improves(on: first))
    #expect(!EditAgentReport(steps: [step("가", true)], warnings: []).improves(on: first))
    #expect(!EditAgentReport(steps: [step("가", true), step("나", true)], warnings: ["겹치는 자막"]).improves(on: first))
    #expect(!EditAgentReport(steps: [step("가", false, "타임라인에 배경음악이 없습니다."), step("나", false, "이미 그렇게 되어 있습니다.")], warnings: []).needsAnotherTry)
    let messy = EditAgentReport(steps: [step("가", true)], warnings: ["겹치는 자막이 1곳 생겼습니다."])
    #expect(EditAgentReport(steps: [step("가", true)], warnings: []).improves(on: messy))
}

@Test func spansSaidWithLengthsAreRead() {
    let kinds = EditAgentIntent.direct("25초에 붐 소리 넣고 25초부터 5초간 어둡게", project: talk(), playhead: 0)?.map(\.kind) ?? []
    #expect(kinds.contains { if case .colorRange(let r) = $0 { return r.start == 25 && r.end == 30 }; return false })
    #expect(kinds.contains { if case .insertSFX("sfx-boom", _, let t) = $0 { return t == 25 }; return false })
}

@Test func eachClauseKeepsItsOwnPlace() {
    let p = talk()
    let fixed = EditAgentIntent.corrected([.init(kind: .setSpeedRange(start: 40, end: 45, rate: 2)), .init(kind: .addSticker(id: "heart", time: 40, duration: 2, position: "center"))], request: "40초부터 5초간 두 배로 빠르게 하고 인사할 때 하트", project: p)
    #expect(fixed.contains { if case .addSticker(_, 1, _, _) = $0.kind { return true }; return false })
    let end = EditAgentIntent.direct("마지막 자막 지우고 끝에 딩동", project: p, playhead: 0)?.map(\.kind) ?? []
    #expect(end.count == 2 && end.contains { if case .insertSFX("sfx-ding", _, let t?) = $0 { return t > 119 }; return false })
    #expect(EditAgentIntent.direct("인사할 때 하트 붙이고 자막은 조금 작게", project: p, playhead: 0)?.contains { if case .addSticker(_, 1, _, _) = $0.kind { return true }; return false } == true)
}

@Test func leftoverMistakesAreCorrected() {
    var p = talk()
    p.subtitleTracks[0].cues[1].text = "먼저 시장에서 흑돼지를 먹어 볼게요"
    func fixed(_ q: String, _ kinds: EditAgentAction.Kind...) -> [EditAgentAction.Kind] {
        EditAgentIntent.enforced(.init(reply: "", actions: kinds.map { .init(kind: $0) }, source: .llmAgent("t")), request: q, project: p, playhead: 0).actions.map(\.kind)
    }
    // 절마다 다른 곳을 가리키면 그 절의 시각으로 봅니다.
    let two = "시장 얘기할 때 우쉬 넣고 55초에 화면 1초 멈춰줘"
    let whoosh = EditAgentAction.Kind.insertSFX(sfxID: "sfx-whoosh", title: "우쉬", time: 12), hold = EditAgentAction.Kind.insertFreezeFrame(duration: 1, time: 55)
    #expect(fixed(two, whoosh, hold) == [whoosh, hold])
    #expect(fixed(two, .insertSFX(sfxID: "sfx-whoosh", title: "우쉬", time: 55), .insertFreezeFrame(duration: 1, time: 12)) == [whoosh])
    let direct = EditAgentIntent.direct(two, project: p, playhead: 0)?.map(\.kind) ?? []
    #expect(direct.contains { if case .insertSFX("sfx-whoosh", _, 12) = $0 { return true }; return false } && direct.contains(hold))
    #expect(fixed("흑돼지 나올 때 불꽃 스티커 붙이고 붐 소리도 넣어줘", .insertSFX(sfxID: "sfx-boom", title: "붐", time: 40)) == [.insertSFX(sfxID: "sfx-boom", title: "붐", time: 12)])
    // 제목은 자막이 아니라 제목으로, 먹는 장면에 넣습니다.
    let title = "먹는 장면에 제목 ‘먹방 시작’ 띄우고 자막은 노랗게"
    for plan in [EditAgentAction.Kind.addSubtitleAt(time: 2, text: "먹방 시작"), .addSubtitleAtPlayhead(text: "먹방 시작")] {
        let made = fixed(title, plan)
        #expect(made.count == 1)
        guard case .graphic(let g)? = made.first else { Issue.record("제목이 아닙니다"); continue }
        #expect(g.kind == .title && g.text == "먹방 시작" && g.time == 12)
    }
    #expect(fixed("15초에 자막으로 ‘제목 없음’ 넣어줘", .addSubtitleAt(time: 15, text: "제목 없음")) == [.addSubtitleAt(time: 15, text: "제목 없음")])
    // 같은 자막을 두 번 넣지 않습니다. 다른 시각이면 그대로 둡니다.
    let lunch = EditAgentAction.Kind.addSubtitleAt(time: 15, text: "점심시간")
    #expect(fixed("15초에 ‘점심시간’이라고 자막 넣어줘", lunch, lunch) == [lunch])
    #expect(fixed("15초에 ‘점심시간’이라고 자막 넣어줘", .editSubtitle(time: 20, text: "점심시간"), .addSubtitleAt(time: 20, text: "점심시간")).count == 1)
    #expect(EditAgentIntent.withoutRepeats([lunch, .addSubtitleAt(time: 40, text: "점심시간")].map { .init(kind: $0) }).count == 2)
    // 한 가지 요청도 가리킨 대사의 시작에 붙입니다.
    func heart(_ t: Double) -> EditAgentAction.Kind { .addSticker(id: "heart", time: t, duration: 2, position: "topRight") }
    #expect(fixed("맛있다고 하는 순간에 하트 스티커 붙여줘", heart(32)) == [heart(31)])
    #expect(fixed("맛있다고 한 다음에 하트 스티커 붙여줘", heart(34)) == [heart(34)])
}

@Test func missedPartsAreFound() {
    func missed(_ q: String, _ kinds: EditAgentAction.Kind...) -> Int { EditAgentIntent.missed(kinds.map { .init(kind: $0) }, request: q).count }
    let small = EditAgentAction.Kind.styleSubtitles(.init(size: 0.75))
    let ding = EditAgentAction.Kind.insertSFX(sfxID: "sfx-ding", title: "딩동", time: 20)
    #expect(missed("인사할 때 하트 붙이고 자막은 조금 작게", small) == 1)
    #expect(missed("맛있네요 할 때 딩동, 바다 얘기 나올 때 우쉬 소리 넣어줘", ding) == 1 && missed("맛있네요 할 때 딩동, 바다 얘기 나올 때 우쉬 소리 넣어줘", ding, ding) == 0)
    #expect(missed("자막 크게 하고 위로 올려줘", small) == 0 && missed("자막은 그대로 두고 색만 밝게", .colorRange(.init(start: 0, end: 5, brightness: 0.1))) == 0)
    #expect(missed("효과음은 넣지 말고 자막만 크게", small) == 0 && missed("5초부터 9초까지 지우고 두 배로 빠르게", .cutRange(start: 5, end: 9)) == 1)
}
