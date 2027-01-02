import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct ClipKeyframeCutTests {
    /// 자동 확대처럼 10초마다 한 번 커졌다 돌아오는 긴 클립입니다.
    static func longClip(_ count: Int = 400) -> VideoClipSegment {
        let duration = Double(count) * 10
        var clip = VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: duration)
        clip.keyframes = (0..<count).flatMap { i -> [ClipTransformKeyframe] in
            let t = Double(i) * 10 + 4
            return [(0.0, 1.0, KeyframeEasing.linear), (0.6, 1.1, .easeInOut), (2.2, 1.1, .linear), (3.0, 1.0, .easeInOut)]
                .map { .init(normalizedTime: (t + $0.0) / duration, scale: $0.1, offsetY: $0.1 > 1 ? -0.03 : 0, easing: $0.2) }
        }
        return clip
    }
    static func scale(_ clip: VideoClipSegment, atSource time: Double) -> Double {
        let p = (time - clip.sourceStart) / clip.trimmedSourceDuration
        return ClipKeyframeEvaluator.evaluate(keyframes: clip.keyframes, at: clip.isReversed ? 1 - p : p).scale
    }
    static func depth(_ text: String) -> Int {
        var now = 0, most = 0
        for c in text { if c == "(" { now += 1; most = max(most, now) } else if c == ")" { now -= 1 } }
        return most
    }

    @Test func highlightKeepsOnlyItsOwnMotion() {
        let clip = Self.longClip()
        // 두 번째 구간은 확대되는 도중(44.3초)에 시작합니다.
        let reel = HighlightReel.project([100..<152, 1044.3..<1101], of: VideoEditProject(clips: [clip]))
        #expect(reel.clips.count == 2)
        for piece in reel.clips {
            #expect(piece.keyframes.count < 45, "\(piece.keyframes.count)")
            for step in 0...1000 {
                let time = piece.sourceStart + piece.trimmedSourceDuration * Double(step) / 1000
                #expect(abs(Self.scale(piece, atSource: time) - Self.scale(clip, atSource: time)) < 0.002, "\(time)")
            }
        }
    }

    @Test func everyCutKeepsThePicture() throws {
        for reversed in [false, true] {
            var clip = Self.longClip(4)
            clip.isReversed = reversed
            let (left, right) = EditTimelineEngine.pieces(of: clip, at: 14.9)
            for (piece, range) in [(left, 0.0...14.9), (right, 14.9...40.0)] {
                for step in 0...500 {
                    let time = range.lowerBound + (range.upperBound - range.lowerBound) * Double(step) / 500
                    #expect(abs(Self.scale(piece, atSource: time) - Self.scale(clip, atSource: time)) < 0.003, "\(reversed) \(time)")
                }
            }
        }
        // 움직임이 없는 부분은 효과 없는 클립이 됩니다.
        let still = EditTimelineEngine.pieces(of: Self.longClip(4), at: 3).0
        #expect(still.keyframes.isEmpty && !still.hasActiveProEffects)
        // 나타나기·사라지기는 처음과 끝에만 남습니다.
        var fade = VideoClipSegment(sourcePath: "/a.mp4", sourceDuration: 10)
        fade.keyframes = ClipKeyframePreset.fadeInOut.keyframes
        let (a, b) = EditTimelineEngine.pieces(of: fade, at: 5)
        #expect(a.keyframes.first?.opacity == 0 && a.keyframes.last?.opacity == 1 && b.keyframes.first?.opacity == 1 && b.keyframes.last?.opacity == 0)
    }

    @Test func manyKeyframesStayShallow() {
        let clip = Self.longClip()
        let filter = ProEditingFFmpegBuilder.keyframeVideoFilters(keyframes: clip.keyframes, clipDuration: clip.effectiveDuration, width: 1280, height: 720, fps: 30).joined(separator: ",")
        #expect(Self.depth(filter) < 40, "\(Self.depth(filter))")
        #expect(filter.utf8.count < 600_000, "\(filter.utf8.count)") // macOS는 명령줄을 1MB까지만 받습니다.
    }

    @Test func errorsStayShort() {
        let long = (0..<97).map { "[Eval] Missing ')' \($0) " + String(repeating: "if(lt(it,1),", count: 5000) }.joined(separator: "\n") + "\nNothing was written"
        let brief = FFmpegErrorText.brief(long)
        #expect(brief.count < 1500 && brief.hasPrefix("[Eval] Missing") && brief.hasSuffix("Nothing was written"))
        #expect(FFmpegErrorText.brief("짧은 오류") == "짧은 오류")
    }
}
