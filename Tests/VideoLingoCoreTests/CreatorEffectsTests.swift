import Foundation
import Testing
@testable import VideoLingoCore

private func creatorProject() -> VideoEditProject {
    var cues = [
        EditableSubtitleCue(startTime: 1, endTime: 3, text: "오늘은 그냥 평범한 얘기"),
        EditableSubtitleCue(startTime: 5, endTime: 7, text: "와 이거 진짜 대박이에요!!"),
        EditableSubtitleCue(startTime: 7.5, endTime: 8.5, text: "정말 최고!"),          // 대박 지점과 3초 이내 → 하나만
        EditableSubtitleCue(startTime: 14, endTime: 16, text: "ㅋㅋㅋ 말도 안 돼"),
        EditableSubtitleCue(startTime: 21, endTime: 23, text: "네 맞아요"),
    ]
    cues[3].speaker = "A"
    cues[4].speaker = "B"
    let clips = [
        VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 60, sourceStart: 0, sourceEnd: 20),
        VideoClipSegment(sourcePath: "/tmp/b.mp4", sourceDuration: 60, sourceStart: 0, sourceEnd: 10),
    ]
    return VideoEditProject(clips: clips, subtitleTracks: [EditableSubtitleTrack(name: "ko", language: "ko", cues: cues)])
}

@Test func autoZoomFindsEmphasisAndRespectsGapAndClips() {
    let project = creatorProject()
    let moments = AutoZoomPlanner.moments(in: project)
    #expect(!moments.contains { $0.text.contains("평범") })
    #expect(moments.contains { $0.kind == .laugh })
    #expect(moments.contains { $0.kind == .speakerChange && abs($0.time - 21) < 0.01 })

    let result = AutoZoomPlanner.plan(project: project, options: .init(style: .punch, minimumGap: 3))
    #expect(result.zoomIns.count == 2)               // 대박(5.x) + 웃음(14.x); "정말 최고"는 간격 때문에 빠짐
    #expect(result.zoomOuts.isEmpty)                 // 21초 화자 전환은 둘째 클립 시작(20초)에서 0.6초 넘게 떨어져 줌아웃 안 함
    let first = result.project.clips[0].keyframes
    #expect(!first.isEmpty)
    #expect(first.first?.normalizedTime == 0 && first.first?.scale == 1)
    #expect(first.contains { abs($0.scale - 1.18) < 1e-9 })
    #expect(first.map(\.normalizedTime) == first.map(\.normalizedTime).sorted())
    #expect(first.allSatisfy { $0.normalizedTime >= 0 && $0.normalizedTime <= 1 })
    // 줌 정점 시각이 강조 지점(5초 + 0.4초)과 맞습니다.
    let peak = first.first { abs($0.scale - 1.18) < 1e-9 }!
    #expect(abs(peak.normalizedTime * 20 - 5.4) < 0.01)

    // 이미 키프레임이 있는 클립은 덮어쓰지 않습니다.
    let again = AutoZoomPlanner.plan(project: result.project, options: .init())
    #expect(again.skippedClips >= 1)
    #expect(again.project.clips[0].keyframes == first)
}

@Test func autoZoomSpeakerChangeAtCutZoomsOut() {
    var project = creatorProject()
    project.subtitleTracks[0].cues[4].startTime = 20.2
    let result = AutoZoomPlanner.plan(project: project, options: .init(style: .smooth))
    #expect(result.zoomOuts.count == 1)
    let second = result.project.clips[1].keyframes
    #expect(second.first?.scale == 1.15)
    #expect(second.contains { $0.scale == 1.0 && $0.normalizedTime > 0 })
}

@Test func stickerAnimationsStayInFrameAndEnd() {
    for animation in StickerLibrary.Animation.allCases {
        let pts = StickerLibrary.points(animation, start: 4, duration: 2, x: 0.78, y: 0.3)
        #expect(pts.first!.time == 4)
        #expect(abs(pts.last!.time - 6) < 1e-6)
        #expect(pts.map(\.time) == pts.map(\.time).sorted())
        #expect(pts.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) && $0.scale >= 0.2 })
        #expect(pts.last!.scale < 0.5)                          // 끝에서 작아지며 사라짐
    }
    let pop = StickerLibrary.points(.pop, start: 0, duration: 2, x: 0.5, y: 0.5)
    #expect(pop.contains { $0.scale > 1.2 })                    // 튀어나올 때 1.25배까지
    let slide = StickerLibrary.points(.slideIn, start: 0, duration: 2, x: 0.5, y: 0.5)
    #expect(slide.first!.x == 1 && abs(slide[slide.count / 2].x - 0.5) < 1e-6)

    let att = StickerLibrary.attachment(StickerLibrary.catalog.first { $0.id == "kk" }!, start: 3, duration: 1.5)
    #expect(att.kind == .text && att.text == "ㅋㅋㅋㅋ")
    #expect(att.position(at: 3.8) != nil && att.position(at: 5) == nil)
    #expect(Set(StickerLibrary.catalog.map(\.id)).count == StickerLibrary.catalog.count)
}
