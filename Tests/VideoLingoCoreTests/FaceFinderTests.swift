import Foundation
import Testing
@testable import VideoLingoCore

private func face(_ time: Double, _ embedding: [Float], x: Double = 0.5) -> FaceSample {
    FaceSample(sourcePath: "/a.mp4", sourceDuration: 60, timestamp: time, faceCenterX: x, embedding: embedding)
}

/// 코사인 거리가 d인 단위 벡터.
private func away(_ d: Float) -> [Float] { [1 - d, (1 - (1 - d) * (1 - d)).squareRoot()] }

@Test func faceFinderJoinsNearbyHitsAndSkipsOtherPeople() {
    let samples = [face(1, away(0.05)), face(2, away(0.02)), face(3, away(0.1)), face(10, away(0.9)), face(20, away(0.1)),
                   face(59.9, away(0))]
    let found = FaceFinder.segments(samples: samples, references: [[1, 0]], threshold: 0.2, step: 1, duration: 60)
    #expect(found.map(\.start) == [0.5, 19.5, 59.4])
    #expect(found.map(\.end) == [3.5, 20.5, 60])
    #expect(found.first?.best == 2)
    #expect(FaceFinder.segments(samples: samples, references: [], threshold: 0.2, step: 1, duration: 60).isEmpty)
}

@Test func faceFinderAcceptsATurnedFaceOnlyNextToTheSameSpot() {
    func ends(_ x: Double, _ time: Double) -> [Double] {
        FaceFinder.segments(samples: [face(1, away(0.1)), face(time, away(0.22), x: x)], references: [[1, 0]],
                            threshold: 0.2, step: 1, duration: 60).map(\.end)
    }
    #expect(ends(0.52, 2) == [2.5])
    #expect(ends(0.9, 2) == [1.5])
    #expect(ends(0.52, 9) == [1.5])
}

@Test func faceFinderUsesEveryReferenceAngle() {
    let found = FaceFinder.segments(samples: [face(1, [0, 1])], references: [[1, 0], [0, 1]], threshold: 0.2, step: 1, duration: 60)
    #expect(found.count == 1)
}

@Test func faceFinderListsEachVideoOnceAndMapsToClips() {
    var fast = VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 60, sourceStart: 10, sourceEnd: 20)
    fast.playbackRate = 2
    var project = VideoEditProject(clips: [
        VideoClipSegment(sourcePath: "/b.mp4", sourceDuration: 30, sourceStart: 0, sourceEnd: 4),
        fast,
        VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 60, sourceStart: 40, sourceEnd: 45)
    ])
    project.overlayClips = [VideoOverlayClip(sourcePath: "/a.mp4", sourceDuration: 60, sourceStart: 12, sourceEnd: 16, timelineStart: 1)]
    project.mediaBin = [
        MediaBinAsset(sourcePath: "/a.mp4", displayName: "a", duration: 60),
        MediaBinAsset(sourcePath: "/c.mp4", displayName: "c", duration: 5),
        MediaBinAsset(sourcePath: "/p.png", displayName: "p", duration: 5, isImage: true)
    ]
    #expect(FaceFinder.sources(in: project, includeMediaBin: false).map(\.path) == ["/b.mp4", "/a.mp4"])
    #expect(FaceFinder.sources(in: project, includeMediaBin: true).map(\.path) == ["/b.mp4", "/a.mp4", "/c.mp4"])

    let segment = FaceFinder.Segment(start: 12, end: 14, best: 13, distance: 0)
    let placed = FaceFinder.placements(of: [segment], path: "/a.mp4", in: project)
    #expect(placed == [
        .init(track: 2, clip: 1, start: 1, end: 3, best: 2),
        .init(track: 1, clip: 2, start: 5, end: 6, best: 5.5)
    ])
    #expect(FaceFinder.clipSummary(placed) == "V1 클립 2 · V2 클립 1")
    #expect(FaceFinder.placements(of: [segment], path: "/c.mp4", in: project).isEmpty)
}
