import AVFoundation
import CoreImage
import Foundation
import ImageIO
import VideoLingoCore

/// 합칠 영상의 화면 정보(보이는 크기·회전·fps·소리)를 읽습니다.
enum MergeSourceProbe {
    static func rotation(of t: CGAffineTransform) -> Int {
        let degrees = Int((atan2(t.b, t.a) * 180 / .pi).rounded())
        return ((degrees % 360) + 360) % 360
    }

    /// 트랙의 preferredTransform을 CoreImage 방향으로 바꿉니다(뒤집힌 영상은 드물어 회전만 다룹니다).
    static func orientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
        switch rotation(of: t) {
        case 90: .right
        case 180: .down
        case 270: .left
        default: .up
        }
    }

    static func info(url: URL) async -> MergeSourceInfo? {
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let audio = (try? await asset.loadTracks(withMediaType: .audio).isEmpty == false) ?? false
        let created = (try? await asset.load(.creationDate))?.dateValue
            ?? (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate)
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            let size = (try? await track.load(.naturalSize)) ?? .zero
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let fps = Double((try? await track.load(.nominalFrameRate)) ?? 30)
            let oriented = size.applying(transform)
            let w = Int(abs(oriented.width).rounded()), h = Int(abs(oriented.height).rounded())
            if w > 0, h > 0 {
                return MergeSourceInfo(path: url.path(percentEncoded: false), width: w, height: h,
                                       rotation: rotation(of: transform), fps: fps.isFinite && fps > 1 ? fps : 30,
                                       hasAudio: audio, duration: duration.isFinite ? duration : 0, creationDate: created)
            }
        }
        // AVFoundation이 못 여는 코덱(MKV·VP9 등)은 FFmpeg 검사 결과를 씁니다.
        guard let probed = await VideoCompatibilityInspector.shared.inspect(url: url)?.info, probed.width > 0 else { return nil }
        return MergeSourceInfo(path: url.path(percentEncoded: false), width: probed.width, height: probed.height,
                               fps: 30, hasAudio: probed.hasAudio, duration: probed.duration, creationDate: created)
    }

    /// 타임라인 클립들의 원본 정보(원본별 한 번만 읽음).
    static func infos(for clips: [VideoClipSegment]) async -> [MergeSourceInfo] {
        var cache: [String: MergeSourceInfo] = [:]
        var result: [MergeSourceInfo] = []
        for clip in clips {
            if cache[clip.sourcePath] == nil, let info = await info(url: clip.sourceURL) { cache[clip.sourcePath] = info }
            if var info = cache[clip.sourcePath] {
                info.duration = clip.effectiveDuration
                result.append(info)
            }
        }
        return result
    }
}

/// 한 비디오 트랙에 크기·회전이 다른 영상이 섞였을 때, 프레임마다 그 구간 원본의 방향을 세우고
/// 캔버스에 맞춰(흐린 배경·여백·꽉 채우기) 그립니다. 미리보기와 AVFoundation 내보내기가 함께 씁니다.
struct MixedFrameNormalizer: @unchecked Sendable {
    struct Segment {
        let start: Double
        let end: Double
        let orientation: CGImagePropertyOrientation
    }

    let segments: [Segment]
    let canvas: CGSize
    let fit: MixedSourceFit

    func segment(at time: Double) -> Segment? {
        segments.first { time >= $0.start - 1e-4 && time < $0.end - 1e-4 } ?? segments.last
    }

    func apply(to source: CIImage, at time: Double) -> CIImage {
        let orientation = segment(at: time)?.orientation ?? .up
        var image = source.oriented(orientation)
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let w = image.extent.width, h = image.extent.height
        guard w > 1, h > 1 else { return source }
        let bounds = CGRect(origin: .zero, size: canvas)
        let place = VideoMergePlanner.placement(sourceWidth: w, sourceHeight: h,
                                                canvasWidth: canvas.width, canvasHeight: canvas.height, fit: fit)
        // CoreImage 좌표는 아래가 원점이지만 가운데 정렬이라 y도 그대로 씁니다.
        let scale = place.width / w
        let placed = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: place.x, y: place.y)))
        let background: CIImage
        switch fit {
        case .fill:
            return placed.cropped(to: bounds)
        case .fit:
            background = CIImage(color: .black).cropped(to: bounds)
        case .blurFill:
            let cover = VideoMergePlanner.placement(sourceWidth: w, sourceHeight: h,
                                                    canvasWidth: canvas.width, canvasHeight: canvas.height, fit: .fill)
            let coverScale = cover.width / w
            let radius = max(12, min(canvas.width, canvas.height) / 30)
            background = image
                .transformed(by: CGAffineTransform(scaleX: coverScale, y: coverScale)
                    .concatenating(CGAffineTransform(translationX: cover.x, y: cover.y)))
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.08, kCIInputSaturationKey: 0.9])
                .cropped(to: bounds)
        }
        return placed.cropped(to: bounds).composited(over: background)
    }
}
