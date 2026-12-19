import Foundation
import Testing
@testable import VideoLingoCore

private func clip(_ path: String, _ start: Double, _ end: Double, duration: Double = 40) -> VideoClipSegment {
    VideoClipSegment(sourcePath: path, sourceDuration: duration, sourceStart: start, sourceEnd: end)
}

@Test func usedRangesMergeAndIncludeOverlays() {
    var project = VideoEditProject(clips: [clip("/c/cam2.mp4", 10, 14), clip("/c/cam1.mp4", 0, 5), clip("/c/cam2.mp4", 13.9, 18)])
    project.overlayClips = [VideoOverlayClip(sourcePath: "/c/cam2.mp4", displayName: "cam2", isImage: false, sourceDuration: 40,
                                             sourceStart: 30, sourceEnd: 32, timelineStart: 1, layout: .fullCutaway)]
    let used = MultiViewPicking.usedRanges(source: "/c/cam2.mp4", in: project)
    #expect(used.count == 2)
    #expect(used[0].lowerBound == 10 && used[0].upperBound == 18)
    #expect(used[1].lowerBound == 30)
    #expect(MultiViewPicking.usedRanges(source: "/c/cam3.mp4", in: project).isEmpty)
}

@Test func syncedTimesFollowSourceUnderPlayheadNotTimeline() {
    // 타임라인: cam1 0~5초, 그 뒤 cam2 20~30초. 플레이헤드 7초 = cam2 원본 22초.
    let clips = [clip("/c/cam1.mp4", 0, 5), clip("/c/cam2.mp4", 20, 30)]
    let paths = ["/c/cam1.mp4", "/c/cam2.mp4", "/c/cam3.mp4"]
    let plain = MultiViewPicking.syncedSourceTimes(at: 7, clips: clips, sources: paths)
    #expect(abs((plain["/c/cam1.mp4"] ?? 0) - 22) < 1e-6)
    #expect(abs((plain["/c/cam3.mp4"] ?? 0) - 22) < 1e-6)
    // cam3가 2초 늦게 녹화 시작(+2) → 같은 순간은 cam3 원본 20초.
    let synced = MultiViewPicking.syncedSourceTimes(at: 7, clips: clips, sources: paths, offsets: ["/c/cam3.mp4": 2])
    #expect(abs((synced["/c/cam3.mp4"] ?? 0) - 20) < 1e-6)
    #expect(abs((synced["/c/cam2.mp4"] ?? 0) - 22) < 1e-6)
    // 플레이헤드가 클립 밖이면 타임라인 시각.
    #expect(abs((MultiViewPicking.syncedSourceTimes(at: 99, clips: clips, sources: paths)["/c/cam1.mp4"] ?? 0) - 99) < 1e-6)
}

@Test func gridPicksColumnsThatFitWithoutScrolling() {
    // 넓고 낮은 공간에 3개 → 한 줄 3열.
    #expect(MultiViewPicking.gridColumns(count: 3, width: 1200, height: 300) == 3)
    // 정사각에 가까운 공간에 4개 → 2×2.
    #expect(MultiViewPicking.gridColumns(count: 4, width: 900, height: 700) == 2)
    // 아주 좁으면 최소 폭을 지키느라 1열.
    #expect(MultiViewPicking.gridColumns(count: 3, width: 300, height: 900) == 1)
    #expect(MultiViewPicking.gridColumns(count: 1, width: 800, height: 600) == 1)
}

@Test func detectsUntouchedOriginalClip() {
    let original = clip("/c/cam1.mp4", 0, 40)
    let picked = clip("/c/cam2.mp4", 10, 14)
    let project = VideoEditProject(clips: [original, picked])
    #expect(MultiViewPicking.untouchedOriginalClipIDs(in: project) == [original.id])
    #expect(MultiViewPicking.untouchedOriginalClipIDs(in: VideoEditProject(clips: [picked])).isEmpty)
}
