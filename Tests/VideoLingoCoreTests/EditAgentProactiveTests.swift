import Foundation
import Testing
@testable import VideoLingoCore

private func fixture() -> VideoEditProject {
    let cues = [
        EditableSubtitleCue(startTime: 2.5, endTime: 4.5, text: "오늘은 편집 이야기를 해 볼게요"),
        EditableSubtitleCue(startTime: 4.7, endTime: 5.2, text: "음..."),
        EditableSubtitleCue(startTime: 5.4, endTime: 7.4, text: "첫 번째로 인공지능 편집이"),
        EditableSubtitleCue(startTime: 7.6, endTime: 10.0, text: "첫 번째로 인공지능 편집이 바꾼 것은"),
        EditableSubtitleCue(startTime: 14.0, endTime: 16.0, text: "정말 웃기네요 ㅋㅋㅋ"),
        EditableSubtitleCue(startTime: 16.2, endTime: 19.0, text: "여기까지입니다"),
    ]
    return VideoEditProject(clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 60, sourceStart: 0, sourceEnd: 24)],
                            subtitleTracks: [EditableSubtitleTrack(name: "ko", language: "ko", cues: cues)])
}

@Test func analystFindsHookFillerRetakeGapsAndStaticShot() throws {
    let project = fixture()
    let found = EditAgentAnalyst.scan(project, options: { var o = EditAgentAnalyst.Options(); o.limit = 10; return o }())
    let byCat = Dictionary(grouping: found, by: \.category)

    let hook = try #require(byCat[.hook]?.first)
    #expect(hook.actions.first?.kind == .cutRange(start: 0, end: 2.25))
    #expect(byCat[.filler]?.first?.actions.count == 1)
    let retake = try #require(byCat[.retake]?.first)
    #expect(retake.actions.first?.kind == .cutRange(start: 5.4, end: 7.55))
    let gaps = try #require(byCat[.deadAir]?.first)
    #expect(gaps.actions.count == 2)                      // 10~14초, 19~24초 끝
    #expect(byCat[.staticShot] != nil)                    // 24초 한 클립, 줌 없음
    #expect(byCat[.emphasis]?.first?.actions.first.map { if case .addSticker(let id, _, _, _) = $0.kind { id == "lol" } else { false } } == true)
    #expect(found.first?.severity == .warn)               // 경고가 먼저

    // 지문은 같은 내용이면 같아서 "숨기기"가 유지됩니다.
    #expect(EditAgentAnalyst.scan(project).map(\.id) == EditAgentAnalyst.scan(project).map(\.id))
    #expect(EditAgentAnalyst.report(project).hasPrefix("review_edit:"))
    #expect(EditAgentGrounding.runRead(tool: "review_edit", args: [:], project: project).contains("[retake]"))
}

@Test func applyingAllSuggestionsLeavesACleanerEdit() {
    let project = fixture()
    let found = EditAgentAnalyst.scan(project)
    let ops = found.flatMap(\.actions).compactMap { action -> AIEditOperation? in
        if case .cutRange(let s, let e) = action.kind { return AIEditOperation(kind: .cutRange(start: s, end: e), reason: "") }
        return nil
    }
    let plan = AIEditPlan(summary: "t", operations: ops)
    #expect(AIEditConform(plan, project: project).issue == nil)
    let after = AIEditPlanExecutor.apply(plan, to: project, rippleSubtitles: true).project
    #expect(after.totalDuration < project.totalDuration - 8)
    let again = Set(EditAgentAnalyst.scan(after).map(\.category))
    #expect(!again.contains(.hook) && !again.contains(.filler) && !again.contains(.retake) && !again.contains(.deadAir))
}

@Test func verifierFlagsMidSentenceCutsAndBadResults() {
    let project = fixture()
    let mid = EditAgentVerifier.preflight([EditAgentAction(kind: .cutRange(start: 3.5, end: 5.3))], project: project)
    #expect(mid.count == 1 && mid[0].contains("3.5초"))
    #expect(EditAgentVerifier.preflight([EditAgentAction(kind: .cutRange(start: 10.3, end: 13.7))], project: project).isEmpty)

    var shrunk = project
    shrunk.clips[0].sourceEnd = 1
    let notes = EditAgentVerifier.check(before: project, after: shrunk,
                                        actions: [EditAgentAction(kind: .cutRange(start: 1, end: 24))],
                                        steps: [EditAgentExecutionStep(summary: "구간 삭제", succeeded: true)])
    #expect(notes.contains { $0.contains("거의 다 잘렸습니다") })
    #expect(notes.contains { $0.contains("끝 뒤로 밀려난 자막") })
    #expect(EditAgentVerifier.check(before: project, after: project, actions: [], steps: []).isEmpty)
    #expect(EditAgentAnalyst.scan(VideoEditProject(clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 9, sourceStart: 0, sourceEnd: 9)]))
        .first?.id == "structure|nosub")
}

@Test func nearbyCutsMergeSoNoFlickerPiecesRemain() {
    let ops: [(op: AIEditOperation, summary: String)] = [
        (AIEditOperation(kind: .cutRange(start: 1.55, end: 2.15), reason: ""), "b"),
        (AIEditOperation(kind: .cutRange(start: 0, end: 1.35), reason: ""), "a"),
        (AIEditOperation(kind: .setSpeed(start: 5, end: 6, rate: 2), reason: ""), "s"),
        (AIEditOperation(kind: .cutRange(start: 2.3, end: 3.95), reason: ""), "c"),
        (AIEditOperation(kind: .cutRange(start: 8, end: 9), reason: ""), "d"),
    ]
    let merged = EditAgentVerifier.mergeNearbyCuts(ops)
    #expect(merged.count == 3)
    #expect(merged[0].op.kind == .cutRange(start: 0, end: 3.95) && merged[0].summary == "a · b · c")
    #expect(merged[1].op.kind == .cutRange(start: 8, end: 9))
}

/// 실제 프로젝트에서 나온 실패: '자막 없음' 한 줄 때문에 169초 영상이 제안 두 번으로 2.9초가 됐습니다.
@Test func analystNeverCutsAwayUntranscribedVideo() {
    func cuts(_ p: VideoEditProject) -> Int {
        EditAgentAnalyst.scan(p).flatMap(\.actions).filter { if case .cutRange = $0.kind { return true }; return false }.count
    }
    func project(_ text: String, _ paths: [String]) -> VideoEditProject {
        VideoEditProject(clips: paths.map { VideoClipSegment(sourcePath: $0, sourceDuration: 60, sourceStart: 0, sourceEnd: 60) },
                         subtitleTracks: [EditableSubtitleTrack(name: "ko", cues: [EditableSubtitleCue(startTime: 107, endTime: 109, text: text)])])
    }
    #expect(cuts(project("자막 없음", ["/a", "/b", "/c"])) == 0)
    #expect(EditAgentAnalyst.scan(project("새 자막을 입력하세요", ["/a", "/b", "/c"])).first?.id == "structure|nosub")
    #expect(cuts(project("진짜 말입니다", ["/a", "/a", "/a"])) == 0)
    // 받아쓴 원본의 빈 곳은 제안하고, 자막이 없는 다른 원본은 건드리지 않습니다.
    var mixed = project("진짜 말입니다", ["/a", "/b"])
    mixed.subtitleTracks[0].cues = stride(from: 0.0, to: 56, by: 4).filter { $0 != 20 && $0 != 24 }
        .map { EditableSubtitleCue(startTime: $0, endTime: $0 + 3.5, text: "대사 번호 \(Int($0) * 7919)") }
    mixed.clips[1].sourceEnd = 40
    #expect(cuts(mixed) == 1)
}

@Test func verifierReportsShortRandomCut() {
    let after = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/a", sourceDuration: 9, sourceStart: 0, sourceEnd: 9)])
    let action = EditAgentAction(kind: .randomCut(RandomTrackCut(duration: 180)))
    #expect(EditAgentVerifier.check(before: after, after: after, actions: [action], steps: []).contains { $0.contains("짧은") })
}
