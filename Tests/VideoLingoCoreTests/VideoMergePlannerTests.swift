import Foundation
import Testing
@testable import VideoLingoCore

private let landscape = MergeSourceInfo(path: "/v/a_1080p30.mp4", width: 1920, height: 1080, fps: 30, duration: 4)
private let small = MergeSourceInfo(path: "/v/b_720p60.mp4", width: 1280, height: 720, fps: 60, duration: 3)
private let portrait = MergeSourceInfo(path: "/v/c_portrait.mp4", width: 1080, height: 1920, fps: 30, duration: 3)
private let phone = MergeSourceInfo(path: "/v/d_phone.mp4", width: 1080, height: 1920, rotation: 90, fps: 30,
                                    hasAudio: false, duration: 3)

@Test func uniformSourcesNeedNoFitting() {
    #expect(VideoMergePlanner.isUniform([landscape, landscape]))
    #expect(!VideoMergePlanner.isUniform([landscape, small]))
    #expect(!VideoMergePlanner.isUniform([portrait, phone]))  // 같은 크기라도 회전이 다르면 섞인 것
    #expect(VideoMergePlanner.isUniform([landscape, MergeSourceInfo(path: "/v/x.mp4", width: 1920, height: 1080, fps: 60, duration: 1)]))
    #expect(!VideoMergePlanner.isUniform([landscape, MergeSourceInfo(path: "/v/x.mp4", width: 1920, height: 1080, fps: 60, duration: 1)],
                                         compareFrameRate: true))
}

@Test func canvasFollowsFirstShapeOrChosenRatioAtBestResolution() {
    let original = VideoMergePlanner.canvas(for: [small, landscape, portrait], aspect: .original)
    #expect(original.width == 1920 && original.height == 1080)  // 작은 첫 영상이 화질 기준이 되지 않음
    let vertical = VideoMergePlanner.canvas(for: [landscape, portrait], aspect: .shortForm9x16)
    #expect(vertical.width == 1080 && vertical.height == 1920)
    let square = VideoMergePlanner.canvas(for: [small], aspect: .square1x1)
    #expect(square.width == 720 && square.height == 720)
    #expect(VideoMergePlanner.recommendedAspect(for: [landscape, landscape]) == .original)
    #expect(VideoMergePlanner.recommendedAspect(for: [landscape, portrait, phone]) == .shortForm9x16)
}

@Test func placementFitsOrFillsAndCenters() {
    let fit = VideoMergePlanner.placement(sourceWidth: 1080, sourceHeight: 1920, canvasWidth: 1920, canvasHeight: 1080, fit: .fit)
    #expect(abs(fit.height - 1080) < 0.01 && abs(fit.width - 607.5) < 0.01)
    #expect(abs(fit.x - (1920 - 607.5) / 2) < 0.01 && fit.y == 0)
    let fill = VideoMergePlanner.placement(sourceWidth: 1080, sourceHeight: 1920, canvasWidth: 1920, canvasHeight: 1080, fit: .fill)
    #expect(abs(fill.width - 1920) < 0.01 && fill.height > 1080 && fill.y < 0)
}

@Test func reviewExplainsWhatWillHappen() {
    let notes = VideoMergePlanner.review([landscape, phone, small, portrait], aspect: .original, fit: .blurFill)
    let text = notes.map(\.text).joined(separator: "\n")
    #expect(text.contains("흐린 배경"))
    #expect(text.contains("회전"))
    #expect(text.contains("프레임레이트"))
    #expect(text.contains("소리가 없는"))
    #expect(notes.first?.level == .warn)  // 경고가 먼저
    #expect(VideoMergePlanner.review([landscape, landscape], aspect: .original, fit: .fit).contains { $0.text.contains("같은 파일") })
    #expect(VideoMergePlanner.review([landscape, MergeSourceInfo(path: "/v/z.mp4", width: 1920, height: 1080, duration: 2)],
                                     aspect: .original, fit: .fit).isEmpty)
}

@Test func orderingByNameAndCaptureTime() {
    let early = MergeSourceInfo(path: "/v/clip10.mp4", width: 1920, height: 1080, duration: 1, creationDate: Date(timeIntervalSince1970: 100))
    let late = MergeSourceInfo(path: "/v/clip2.mp4", width: 1920, height: 1080, duration: 1, creationDate: Date(timeIntervalSince1970: 200))
    let undated = MergeSourceInfo(path: "/v/clip1.mp4", width: 1920, height: 1080, duration: 1)
    #expect(VideoMergePlanner.ordered([early, late, undated], by: .name).map(\.displayName) == ["clip1.mp4", "clip2.mp4", "clip10.mp4"])
    #expect(VideoMergePlanner.ordered([undated, late, early], by: .creationDate).map(\.displayName) == ["clip10.mp4", "clip2.mp4", "clip1.mp4"])
}

@Test func projectRemembersFitChoice() throws {
    var project = VideoEditProject()
    #expect(project.mixedSourceFit == .blurFill)
    project.mixedSourceFit = .fit
    let decoded = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(project))
    #expect(decoded.mixedSourceFit == .fit)
    let legacy = try JSONDecoder().decode(VideoEditProject.self, from: Data(#"{"title":"old"}"#.utf8))
    #expect(legacy.mixedSourceFit == .blurFill)
}

@Test func ffmpegFilterProducesCanvasSizedFrames() {
    let blur = VideoMergePlanner.ffmpegNormalizeFilter(width: 1920, height: 1080, fps: 30, fit: .blurFill)
    #expect(blur.contains("boxblur") && blur.contains("overlay=(W-w)/2:(H-h)/2") && blur.hasSuffix("format=yuv420p"))
    #expect(VideoMergePlanner.ffmpegNormalizeFilter(width: 1080, height: 1920, fps: 29.97, fit: .fit).contains("pad=1080:1920"))
}
