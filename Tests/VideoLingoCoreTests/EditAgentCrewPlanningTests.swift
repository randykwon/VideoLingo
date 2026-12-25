import Foundation
import Testing
@testable import VideoLingoCore

private let trip = VideoEditProject(
    clips: [VideoClipSegment(sourcePath: "/tmp/trip.mp4", sourceDuration: 60, sourceStart: 0, sourceEnd: 60)],
    subtitleTracks: [EditableSubtitleTrack(name: "ko", language: "ko", cues: [
        EditableSubtitleCue(startTime: 10, endTime: 12.5, text: "먼저 시장에서 국수를 먹어 볼게요"),
        EditableSubtitleCue(startTime: 30, endTime: 32.5, text: "다음은 등대로 가 보겠습니다"),
    ])],
    bgmTrack: AudioBGMTrack(sourcePath: "/tmp/m.mp3", displayName: "음악", sourceDuration: 60, timelineStart: 0, volume: 0.4))

private func plan(_ text: String) -> EditRequestPlan { .read(text, project: trip, people: []) }
private func compound(_ text: String) -> Bool { EditAgentCrew.isCompound(text, plan: plan(text)) }
private func jobs(_ text: String) -> [EditAgentCrew.Job] { EditAgentCrew.jobs(EditAgentCrew.tickets(for: plan(text)), project: trip, playhead: 0) ?? [] }
private func job(_ text: String, _ role: EditAgentRole) throws -> EditAgentCrew.Job { try #require(jobs(text).first { $0.role == role }) }
private func answer(_ actions: String) -> String { #"{"reply":"","actions":[\#(actions)]}"# }

@Test func crewTakesOnlyMixedRequests() {
    #expect(compound("앞 3초 자르고 자막은 초록색으로 하고 음악은 줄여줘"))
    // 한 분야, 질문, 앞 대화를 가리키는 말, 새 영상 만들기는 지금 구조가 맡습니다.
    for text in ["자막 크게 하고 노란색으로 해줘", "앞 3초 잘라줘", "음악 볼륨이랑 자막 색은 어떻게 바꿔?", "아까처럼 자막 키우고 음악 줄여줘",
                 "V1, V2에서 랜덤으로 1분 영상 만들고 음악 줄여줘", "알아서 자막이랑 음악 예쁘게 해줘"] {
        #expect(!compound(text), "\(text)")
    }
}

@Test func crewCallsEachAgentOnce() {
    let made = jobs("앞 3초 자르고 자막은 초록색으로 하고 음악은 반으로 줄이고 자막은 크게 해줘")
    #expect(made.map(\.role) == [.cut, .caption, .sound])
    #expect(made[1].parts.count == 2)
}

@Test func crewFinishesClausesSoRulesCanReadThem() {
    #expect(EditAgentCrew.finished("음악은 반으로 줄이") == "음악은 반으로 줄여줘")
    #expect(EditAgentCrew.finished("앞 3초 잘라내") == "앞 3초 잘라내줘")
    #expect(EditAgentCrew.finished("음악은 줄여줘") == "음악은 줄여줘")
}

@Test func crewCarriesTheSpotToTheNextAgent() throws {
    // 소리에는 곳이 없으므로 앞에서 말한 20초를 이어받습니다.
    let made = jobs("20초에 ‘점심’ 자막 넣고 비프 소리도 넣고 화면은 세로로 해줘")
    #expect(made.first { $0.role == .sound }?.parts.first?.time == 20)
    #expect(made.first { $0.role == .look }?.parts.first?.time == nil)
    #expect(try job("국수 먹는다고 할 때 하트 스티커 붙이고 음악은 줄여줘", .look).parts[0].time == 10)
}

@Test func crewUsesTheValueTheAppReadWhenTheAgentAgreesOnTheTool() throws {
    let mine = try job("앞 3초 자르고 음악은 반으로 줄여줘", .sound)
    #expect(mine.parts[0].hint.count == 1)
    let good = EditAgentCrew.review(answer(#"{"tool":"set_volume","args":{"target":"배경음악","percent":70}}"#), job: mine, project: trip, playhead: 0)
    #expect(good.problems.isEmpty && good.proposal.actions.map(\.kind) == mine.parts[0].hint.map(\.kind))
    let other = EditAgentCrew.review(answer(#"{"tool":"fade_audio","args":{"target":"배경음악","out":3}}"#), job: mine, project: trip, playhead: 0)
    #expect(!other.problems.isEmpty)
}

@Test func crewRejectsWorkOutsideTheAgentsJob() throws {
    let mine = try job("앞 3초 자르고 음악은 반으로 줄여줘", .sound)
    let raw = answer(#"{"tool":"set_volume","args":{"target":"배경음악","percent":50}},{"tool":"cut_range","args":{"start":0,"end":3}}"#)
    #expect(EditAgentCrew.review(raw, job: mine, project: trip, playhead: 0).problems.contains { $0.contains("맡은 일이 아닙니다") })
    #expect(!EditAgentCrew.review(answer(""), job: mine, project: trip, playhead: 0).problems.isEmpty)
}

@Test func crewShowsAgentsOnlyTheirTools() {
    let sound = EditAgentCrew.instructions(for: .sound)
    #expect(sound.contains("set_volume") && sound.contains("ask_user") && !sound.contains("cut_range") && !sound.contains("style_subtitle"))
}

@Test func crewStopsWhenEvidenceIsMissing() {
    // 화면 글자를 분석한 적이 없으면 짐작하지 않습니다.
    #expect(EditAgentCrew.blocker(in: plan("화면에 ‘할인’이 보이는 장면만 남기고 음악은 줄여줘"))?.contains("화면 글자 분석") == true)
    #expect(EditAgentCrew.blocker(in: plan("앞 3초 자르고 음악은 줄여줘")) == nil)
}

@Test func crewReadsTheLeadsAssignment() {
    var open = [EditAgentTicket(id: 1, role: nil, text: "정리"), EditAgentTicket(id: 2, role: .sound, text: "음악")]
    #expect(EditAgentCrew.assign(#"{"roles":["cut"]}"#, to: &open) == nil && open.map(\.role) == [.cut, .sound])
    var wrong = [EditAgentTicket(id: 1, role: nil, text: "사람 지우기")]
    #expect(EditAgentCrew.assign(#"{"roles":["none"]}"#, to: &wrong)?.contains("도구가 없습니다") == true)
    #expect(EditAgentCrew.assign(#"{"roles":[]}"#, to: &wrong) != nil && wrong[0].role == nil)
}

@Test func crewDoesNotMixUpClips() {
    func clip(_ text: String, _ kinds: [EditAgentAction.Kind]) -> (index: Int?, problem: String?) { EditAgentCrew.clip(in: jobs(text), actions: kinds.map { .init(kind: $0) }, count: 3) }
    #expect(clip("두 번째 클립 흔들림 잡고 음악은 줄여줘", [.setStabilizationSelectedClip(enabled: true, strength: .medium)]).index == 1)
    let two = clip("첫 번째 클립 흔들림 잡고 두 번째 클립은 거꾸로 재생해줘", [.setStabilizationSelectedClip(enabled: true, strength: .medium), .toggleReverseSelectedClip(enable: true)])
    #expect(two.index == nil && two.problem != nil)
}

@Test func crewReportsWhatItCannotDoWithoutApplyingHalf() {
    let made = jobs("앞 3초 자르고 음악은 반으로 줄여줘")
    var merged = EditAgentCrew.Merged()
    merged.failed = [made[1].id: "편집안이 비어 있습니다."]
    let said = EditAgentCrew.shortfall(merged, jobs: made)
    #expect(said.contains("아무것도 바꾸지 않았습니다") && said.contains("✗ 소리") && said.contains("○ 컷·구성"))
}

@Test func toolSchemaKeepsTheToolNameBeforeItsArguments() throws {
    let schema = EditAgentCatalog.responseSchema(allowReads: false)
    #expect(schema.ordered)
    let body: [String: Any] = ["messages": [["role": "user", "content": "“따옴표”와 \"schema\""]],
                               "response_format": ["type": "json_schema", "json_schema": ["name": schema.name, "schema": [String: Any]()]]]
    let data = try ExternalLLMClient.encoded(body, orderedSchema: schema.schemaJSON)
    #expect(try JSONSerialization.jsonObject(with: data) is [String: Any])
    #expect(String(decoding: data, as: UTF8.self).contains(#""properties":{"tool":{"const":"add_sticker"},"args":"#))
}

@Test func crewDropsDecorationNobodyAskedForAndDoesNotMistakeNoiseForCuts() throws {
    let look = try job("20초에 하트 스티커 붙이고 음악은 줄여줘", .look)
    let raw = answer(#"{"tool":"add_sticker","args":{"sticker":"heart","time":20}},{"tool":"apply_lut","args":{"preset":"none"}}"#)
    let kept = EditAgentCrew.review(raw, job: look, project: trip, playhead: 0)
    #expect(kept.problems.isEmpty && kept.proposal.actions.count == 1)
    let noise = try job("화면은 세로로 하고 잡음도 없애줘", .sound)
    #expect(EditAgentCrew.review(answer(#"{"tool":"configure_voice","args":{"noiseReduction":true}}"#), job: noise, project: trip, playhead: 0).problems.isEmpty)
}

@Test func clausesSplitBeforeSpeechWordsAndKeepSayingTogether() {
    #expect(EditAgentIntent.clauseCount("화면은 가로로 바꾸고 말소리 키워줘") == 2)
    #expect(EditAgentIntent.clauseCount("맛있다고 말할 때 스티커 붙여줘") == 1)
}

@Test func leavingSomethingAloneIsNotAMissingTask() {
    let text = "속도는 그대로 두고 20초에 하트 스티커 붙이고 음악은 줄여줘"
    let plan = EditRequestPlan.read(text, project: trip, people: [])
    let actions: [EditAgentAction] = [.init(kind: .addSticker(id: "heart", time: 20, duration: 2, position: "center")), .init(kind: .setVolume(.init(.music, .scale(0.5))))]
    #expect(plan.problems(actions).isEmpty)
}

@Test func cutsThatJoinThemselvesAndLaterStartsAreNotSplit() {
    var greeted = trip
    greeted.subtitleTracks[0].cues.insert(.init(startTime: 2, endTime: 4, text: "안녕하세요"), at: 0)
    for text in ["15초부터 25초까지 들어내고 앞뒤를 이어줘", "인사하는 데는 빼고 시장 얘기부터 시작하게 해줘"] {
        let plan = EditRequestPlan.read(text, project: greeted, people: [])
        #expect(!EditAgentCrew.isCompound(text, plan: plan, project: greeted), "\(text)")
    }
}

@Test func endingOnAStillFrameHoldsTheLastFrame() {
    let made = EditAgentIntent.corrected([.init(kind: .insertFreezeFrame(duration: 3, time: 57))], request: "영상 끝을 3초 동안 멈춘 화면으로 끝내줘", project: trip)
    guard case .insertFreezeFrame(3, let time?) = made.first?.kind else { Issue.record("멈춤이 없습니다"); return }
    #expect(time > trip.totalDuration - 0.1)
    let spoken = EditAgentIntent.corrected([.init(kind: .insertFreezeFrame(duration: 2, time: 20))], request: "20초에 화면 2초 멈춰줘", project: trip)
    #expect(spoken.first?.kind == .insertFreezeFrame(duration: 2, time: 20))
}

@Test func questionsAboutWhatTheAppAlreadyReadAreAskedAgain() throws {
    let raw = answer(#"{"tool":"ask_user","args":{"question":"얼마나 줄일까요?","options":["조금","많이"]}}"#)
    let known = try job("20초에 하트 스티커 붙이고 음악은 반으로 줄여줘", .sound)
    let asked = EditAgentCrew.review(raw, job: known, project: trip, playhead: 0)
    #expect(asked.proposal.question != nil && !asked.problems.isEmpty)
}

@Test func thatSceneFollowsThePlaceThePreviousAgentUsed() throws {
    let text = "빨간 우산이 보이는 장면에 ‘도착’ 자막 넣고 그 장면만 밝게 해줘"
    var jobs = try #require(EditAgentCrew.jobs(EditAgentCrew.tickets(for: .read(text, project: trip, people: [])), project: trip, playhead: 0))
    try #require(jobs.count == 2 && jobs[1].parts[0].time == nil)
    EditAgentCrew.inherit(from: jobs[0], actions: [.init(kind: .addSubtitleAt(time: 30, text: "도착"))], to: &jobs, project: trip, playhead: 0)
    #expect(jobs[1].parts[0].time == 30 && jobs[1].parts[0].ticket.ranges.first?.lowerBound == 30)
}

@Test func askingWhetherSomethingWasDoneIsNotAClaim() {
    #expect(!EditAgentIntent.claimsWork("사용자가 직접 추가했는지 확인이 필요합니다."))
    #expect(EditAgentIntent.claimsWork("스티커를 추가했습니다."))
    #expect(EditAgentIntent.repeatsPrevious("시장 장면도 똑같이 해줘") && !EditAgentIntent.repeatsPrevious("시장 장면도 밝게 해줘"))
}

@Test func alreadyBoldSubtitlesAreSatisfied() {
    var project = trip
    for i in project.subtitleTracks.indices { project.subtitleTracks[i].style.isBold = true }
    let made = EditSubtitleStyle.parse("자막 굵게 해줘")?.apply(to: &project)
    #expect(made?.done == false && made?.satisfied == true)
}

@Test func cuttingBothEndsReadsBothPlacesOrNeither() {
    let both = EditAgentIntent.direct("앞 2초랑 끝 4초 잘라줘", project: trip, playhead: 0)
    #expect(both?.map(\.kind) == [.cutRange(start: 0, end: 2), .cutRange(start: 56, end: 60)])
    #expect(EditAgentIntent.direct("앞 2초랑 30초부터 35초까지 잘라줘", project: trip, playhead: 0) == nil)
    #expect(EditAgentIntent.direct("앞 2초 잘라줘", project: trip, playhead: 0)?.map(\.kind) == [.cutRange(start: 0, end: 2)])
}

@Test func spokenCutsAndSpeedGoToTheCutAgent() {
    #expect(jobs("뒤에 6초 날리고 자막은 노란색으로 해줘").map(\.role) == [.cut, .caption])
    #expect(jobs("시장 장면은 천천히 보여주고 자막은 작게 해줘").map(\.role) == [.cut, .caption])
    #expect(jobs("음악은 천천히 작아지게 하고 자막은 작게 해줘").map(\.role) == [.sound, .caption])
    #expect(EditAgentRelevance.unrequested(tools: ["cut_range"], request: "뒤에 6초 날리고 자막은 노란색으로 해줘").isEmpty)
}

@Test func insertedSoundIsNotAVolumeChange() throws {
    let sound = try job("30초에 딩동 소리만 넣고 화면은 밝게 해줘", .sound)
    let raw = answer(#"{"tool":"insert_sfx","args":{"sfxID":"sfx-ding","time":30}},{"tool":"set_volume","args":{"target":"전체","percent":80}}"#)
    let made = EditAgentCrew.review(raw, job: sound, project: trip, playhead: 0)
    #expect(made.problems.isEmpty && made.proposal.actions.count == 1)
}
