import Foundation
import Testing
@testable import VideoLingoCore

private func projectWithLines() -> VideoEditProject {
    let cues = [
        EditableSubtitleCue(startTime: 10, endTime: 14, text: "인공지능 소개를 하겠습니다"),
        EditableSubtitleCue(startTime: 20, endTime: 23, text: "질문을 받겠습니다"),
    ]
    return VideoEditProject(clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 60, sourceStart: 0, sourceEnd: 60)],
                            subtitleTracks: [EditableSubtitleTrack(name: "ko", language: "ko", cues: cues)])
}

@Test func editAgentAskUserBecomesQuestionWithoutEdits() {
    let raw = #"{"reply":"어디를 자를까요?","actions":[{"tool":"ask_user","args":{"question":"어느 부분?","options":"12초 소개 | 48초 질문|12초 소개"}},{"tool":"cut_range","args":{"start":1,"end":2}}]}"#
    let r = EditAgentPromptBuilder.parseLLMResponse(raw, engineLabel: "t", duration: 60, playhead: 0)
    #expect(r?.actions.isEmpty == true)
    #expect(r?.question?.options == ["12초 소개", "48초 질문"])
}

@Test func editAgentRepairReportsBadCallsOnly() {
    let raw = #"{"reply":"","actions":[{"tool":"cut_range","args":{"start":1}},{"tool":"zoom_magic","args":{}},{"tool":"play","args":{}},{"tool":"search_transcript","args":{"query":"a"}}]}"#
    let notes = EditAgentRepair.problems(in: raw, duration: 60, playhead: 0, allowReads: false)
    #expect(notes.count == 3)
    #expect(notes.contains { $0.contains("cut_range") && $0.contains("end") })
    #expect(EditAgentRepair.problems(in: "그냥 글", duration: 60, playhead: 0, allowReads: true).count == 1)
    #expect(EditAgentRepair.problems(in: #"{"reply":"ok","actions":[{"tool":"cut_range","args":{"start":1,"end":2}}]}"#, duration: 60, playhead: 0, allowReads: false).isEmpty)
}

@Test func editAgentSnapsCutsToSentenceBoundaries() {
    let p = projectWithLines()
    let actions = [EditAgentAction(kind: .cutRange(start: 10.6, end: 22.4)), EditAgentAction(kind: .cutRange(start: 11.9, end: 12.1))]
    let out = EditAgentRepair.snapToSpeech(actions, project: p)
    #expect(out.actions[0].kind == .cutRange(start: 10, end: 23))
    // 문장 한가운데라 1.2초 안에 경계가 없으면 그대로 둡니다.
    #expect(out.actions[1].kind == .cutRange(start: 11.9, end: 12.1))
    #expect(out.notes.count == 1)
}

@Test func editAgentExampleBankLearnsAndRecalls() throws {
    var bank: [EditAgentExample] = []
    bank = EditAgentExampleBank.adding(.init(request: "인트로 너무 길어 줄여줘", actionsJSON: #"[{"tool":"cut_range"}]"#), to: bank)
    bank = EditAgentExampleBank.adding(.init(request: "색감 따뜻하게", actionsJSON: #"[{"tool":"adjust_color"}]"#), to: bank)
    bank = EditAgentExampleBank.adding(.init(request: "인트로 너무 길어 줄여줘!", actionsJSON: #"[{"tool":"keep_range"}]"#), to: bank)
    #expect(bank.count == 2)
    let hits = EditAgentExampleBank.relevant(to: "인트로 좀 줄여", in: bank)
    #expect(hits.first?.actionsJSON.contains("keep_range") == true)
    #expect(EditAgentExampleBank.relevant(to: "자막 크게", in: bank).isEmpty)
    #expect(EditAgentExampleBank.removing(request: "인트로 너무 길어 줄여줘", from: bank).count == 1)

    let raw = #"{"reply":"x","actions":[{"tool":"search_transcript","args":{"query":"a"}},{"tool":"cut_range","args":{"start":0,"end":3}}]}"#
    let json = try #require(EditAgentExampleBank.actionsJSON(fromRaw: raw))
    #expect(json.contains("cut_range") && !json.contains("search_transcript"))
}

@Test func editAgentRepairCatchesNoOpSpeedForCutRequest() {
    let raw = #"{"reply":"세리나가 말하는 부분을 자르겠습니다","actions":[{"tool":"set_speed_range","args":{"start":2,"end":3.6,"rate":1}}]}"#
    let notes = EditAgentRepair.problems(in: raw, duration: 60, playhead: 0, allowReads: false, request: "세리나가 말하는 부분 잘라줘")
    #expect(notes.count == 2)
    let ok = #"{"reply":"","actions":[{"tool":"cut_range","args":{"start":2,"end":3.6}}]}"#
    #expect(EditAgentRepair.problems(in: ok, duration: 60, playhead: 0, allowReads: false, request: "세리나 부분 잘라줘").isEmpty)
}
