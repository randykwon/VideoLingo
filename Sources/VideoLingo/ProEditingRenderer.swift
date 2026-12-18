import AVFoundation
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoLingoCore

/// 1단계 전문 편집 효과(키프레임·마스크·흔들림 보정 확대)를 미리보기 프레임에 그립니다.
/// 내보내기 FFmpeg 필터와 같은 수학(`ProEditingMath`, `ClipMaskConfig.visibility`)을 씁니다.
final class ProEditingRenderer: @unchecked Sendable {
    struct ClipEffects: Sendable {
        let start: Double
        let end: Double
        let keyframes: [ClipTransformKeyframe]
        let padFactor: Double
        let mask: ClipMaskConfig?
        let stabilizationScale: Double?
    }

    private let clips: [ClipEffects]
    private var maskCache: [String: CIImage] = [:]
    private let lock = NSLock()

    init?(project: VideoEditProject) {
        var out: [ClipEffects] = []
        var cursor = 0.0
        for clip in project.clips {
            let duration = clip.effectiveDuration
            let mask = clip.mask?.isActive == true ? clip.mask : nil
            let stab = clip.stabilization?.isActive == true ? clip.stabilization?.strength.previewCropScale : nil
            if !clip.keyframes.isEmpty || mask != nil || stab != nil {
                out.append(ClipEffects(start: cursor, end: cursor + duration, keyframes: clip.keyframes,
                                       padFactor: ProEditingFFmpegBuilder.padFactor(for: clip.keyframes),
                                       mask: mask, stabilizationScale: stab))
            }
            cursor += duration
        }
        guard !out.isEmpty else { return nil }
        clips = out
    }

    /// 원본 크기 프레임에 효과를 적용합니다(크롭·색 보정 전 단계).
    func apply(to image: CIImage, at time: Double) -> CIImage {
        guard let effect = clips.first(where: { time >= $0.start - 1e-4 && time < $0.end - 1e-4 }) else { return image }
        let extent = image.extent
        var out = image
        func aboutCenter(_ t: CGAffineTransform) -> CGAffineTransform {
            CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
                .concatenating(t)
                .concatenating(CGAffineTransform(translationX: extent.midX, y: extent.midY))
        }
        if let s = effect.stabilizationScale {
            out = out.transformed(by: aboutCenter(CGAffineTransform(scaleX: s, y: s))).cropped(to: extent)
        }
        if !effect.keyframes.isEmpty {
            let progress = effect.end > effect.start ? (time - effect.start) / (effect.end - effect.start) : 0
            let value = ClipKeyframeEvaluator.evaluate(keyframes: effect.keyframes, at: progress)
            let f = ProEditingMath.frameTransform(value, width: extent.width, height: extent.height, padFactor: effect.padFactor)
            let black = CIImage(color: .black).cropped(to: extent)
            // Core Image는 y가 위로 증가하고 각도가 반시계 방향입니다.
            let move = CGAffineTransform(scaleX: f.scale, y: f.scale)
                .concatenating(CGAffineTransform(translationX: f.translateX, y: -f.translateY))
                .concatenating(CGAffineTransform(rotationAngle: -f.rotation))
            out = out.transformed(by: aboutCenter(move)).cropped(to: extent).composited(over: black)
            if f.opacity < 0.999 {
                out = out.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: f.opacity, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: f.opacity, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: f.opacity, w: 0),
                ]).cropped(to: extent)
            }
        }
        if let mask = effect.mask, let maskImage = maskImage(mask, size: extent.size) {
            let black = CIImage(color: .black).cropped(to: extent)
            out = out.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: black,
                kCIInputMaskImageKey: maskImage.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY)),
            ]).cropped(to: extent)
        }
        return out
    }

    private func maskImage(_ mask: ClipMaskConfig, size: CGSize) -> CIImage? {
        // 미리보기는 작은 래스터를 부드럽게 키워 씁니다.
        let key = "\(mask.hashValue)-\(Int(size.width))x\(Int(size.height))"
        lock.lock(); defer { lock.unlock() }
        if let cached = maskCache[key] { return cached }
        let w = 320, h = max(2, Int((320 * size.height / max(1, size.width)).rounded()))
        guard let cg = Self.grayImage(mask.alphaRaster(width: w, height: h), width: w, height: h) else { return nil }
        let image = CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: size.width / CGFloat(w), y: size.height / CGFloat(h)))
            .cropped(to: CGRect(origin: .zero, size: size))
        maskCache[key] = image
        return image
    }

    static func grayImage(_ bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// 내보내기용 마스크 PNG(원본 프레임 크기).
    static func writeMaskPNG(_ mask: ClipMaskConfig, width: Int, height: Int, to url: URL) throws {
        guard let cg = grayImage(mask.alphaRaster(width: width, height: height), width: width, height: height),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw VideoLingoError.modelUnavailable("마스크 이미지를 만들지 못했습니다.")
        }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { throw VideoLingoError.modelUnavailable("마스크 이미지를 저장하지 못했습니다.") }
    }

    /// 회전을 반영한 원본 프레임 크기(짝수)와 프레임레이트.
    static func frameInfo(url: URL) async -> (width: Int, height: Int, fps: Double) {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform, fps) = try? await track.load(.naturalSize, .preferredTransform, .nominalFrameRate) else {
            return (1920, 1080, 30)
        }
        let s = size.applying(transform)
        return (max(2, Int(abs(s.width).rounded()) & ~1), max(2, Int(abs(s.height).rounded()) & ~1),
                fps.isFinite && fps >= 5 ? Double(fps) : 30)
    }
}

extension StabilizationStrength {
    /// 내보내기 deshake 뒤 테두리를 가리는 확대와 같은 배율(미리보기는 확대만 보여 줍니다).
    var previewCropScale: Double {
        switch self {
        case .subtle: 1.04
        case .medium: 1.08
        case .strong: 1.14
        }
    }
}

/// 역재생 클립의 미리보기용 역방향 영상 캐시(원본 구간만, 720p). 내보내기는 원본에서 FFmpeg reverse로 따로 만듭니다.
enum ReversedPreviewCache {
    /// 메모리에 모든 프레임을 올리는 reverse 필터 특성상 너무 긴 구간은 미리보기를 만들지 않습니다.
    static let maximumSeconds: TimeInterval = 180
    @MainActor private static var inFlight = Set<String>()

    static func url(for clip: VideoClipSegment) -> URL {
        let key = "\(clip.sourcePath)|\(clip.sourceStart)|\(clip.sourceEnd)|\(clip.sourceDuration)"
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "VideoLingo/ReversedPreview", directoryHint: .isDirectory)
        return dir.appending(path: digest + ".mp4")
    }

    static func existing(for clip: VideoClipSegment) -> URL? {
        let url = url(for: clip)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 아직 없는 역재생 미리보기를 만듭니다(같은 구간을 두 번 만들지 않음). 하나라도 새로 만들면 `onReady`를 부릅니다.
    @MainActor
    static func prepareMissing(for clips: [VideoClipSegment], onReady: @escaping @MainActor (VideoClipSegment, Error?) -> Void) {
        for clip in clips where clip.isReversed && clip.freezeFrame == nil {
            let url = url(for: clip)
            guard !FileManager.default.fileExists(atPath: url.path), !inFlight.contains(url.path),
                  clip.trimmedSourceDuration <= maximumSeconds else { continue }
            inFlight.insert(url.path)
            Task {
                var failure: Error?
                do { try await render(clip: clip, to: url) } catch { failure = error }
                inFlight.remove(url.path)
                onReady(clip, failure)
            }
        }
    }

    static func render(clip: VideoClipSegment, to url: URL) async throws {
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("FFmpeg를 찾지 못했습니다.")
        }
        guard clip.trimmedSourceDuration <= maximumSeconds else {
            throw VideoLingoError.modelUnavailable("\(Int(maximumSeconds))초보다 긴 구간은 미리보기 역재생을 만들지 않습니다.")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.deletingPathExtension().appendingPathExtension("part.mp4")
        let args = [
            "-y", "-v", "error",
            "-ss", String(format: "%.6f", clip.sourceStart),
            "-t", String(format: "%.6f", clip.trimmedSourceDuration),
            "-i", clip.sourcePath,
            "-vf", "reverse,scale=-2:'min(720,ih)'",
            "-af", "areverse",
            "-c:v", "h264_videotoolbox", "-b:v", "6M",
            "-c:a", "aac", "-b:a", "192k",
            "-movflags", "+faststart", temp.path,
        ]
        try await Task.detached {
            let process = Process()
            process.executableURL = ffmpeg
            process.arguments = args
            let errPipe = Pipe()
            process.standardError = errPipe
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: temp)
                let message = String(decoding: errData.suffix(300), as: UTF8.self)
                throw VideoLingoError.modelUnavailable("역재생 미리보기 생성 실패: " + message)
            }
        }.value
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: temp, to: url)
    }
}
