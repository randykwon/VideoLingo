@preconcurrency import AVFoundation
import CoreImage
import VideoLingoCore
import Vision

struct GraphicCompositor {
    let request = VNGeneratePersonSegmentationRequest()
    init() {
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }
    func render(_ source: CIImage, at t: Double, layers: [GraphicLayer]) throws -> CIImage {
        var result = source
        let rect = source.extent
        var mask: CIImage?
        var pending = [GraphicLayer]()
        func draw(_ group: [GraphicLayer], over base: CIImage) throws -> CIImage {
            if group.isEmpty { return base }
            guard let cg = GraphicPaint.image(group, size: rect.size, t: t) else { throw CocoaError(.fileWriteUnknown) }
            return CIImage(cgImage: cg).composited(over: base)
        }
        func blend(_ front: CIImage, _ back: CIImage, _ matte: CIImage) -> CIImage {
            front.applyingFilter(
                "CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: back, kCIInputMaskImageKey: matte]
            ).cropped(to: rect)
        }
        for g in layers where g.active(t) && g.opacity > 0 {
            if !g.kind.filter {
                pending.append(g)
                continue
            }
            result = try draw(pending, over: result)
            pending.removeAll(keepingCapacity: true)
            let base = result
            if g.kind.usesPerson && mask == nil {
                try VNImageRequestHandler(ciImage: source).perform([request])
                guard let pb = request.results?.first?.pixelBuffer else { throw CocoaError(.fileReadCorruptFile) }
                let m = CIImage(cvPixelBuffer: pb)
                mask = m.transformed(by: .init(scaleX: rect.width / m.extent.width, y: rect.height / m.extent.height))
                    .applyingGaussianBlur(sigma: 1.5).cropped(to: rect)
            }
            switch g.kind {
            case .lens:
                let p = g.center(t)
                let center = CIVector(x: rect.width * p.x, y: rect.height * (1 - p.y))
                let radius = min(rect.width, rect.height) * 0.132 * g.scale * p.scale
                let lens = base.applyingFilter(
                    "CIBumpDistortion",
                    parameters: [kCIInputCenterKey: center, kCIInputRadiusKey: radius, kCIInputScaleKey: 0.65]
                ).cropped(to: rect)
                result = try draw([g], over: lens)
            case .adjust:
                result = g.adjusting(base)
            case .behind, .blur, .mono, .person:
                guard let mask else { throw CocoaError(.fileReadCorruptFile) }
                switch g.kind {
                case .behind: result = try blend(base, draw([g], over: base), mask)
                case .mono:
                    result = blend(
                        base, base.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0]), mask)
                case .blur:
                    result = blend(base, base.clampedToExtent().applyingGaussianBlur(sigma: max(1, 12 * g.scale)), mask)
                default:
                    result = blend(
                        base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 0.45 * g.scale]), base, mask)
                }
            default: break
            }
            if g.opacity < 1 && g.kind != .behind {
                result = blend(
                    result, base,
                    CIImage(color: CIColor(red: g.opacity, green: g.opacity, blue: g.opacity)).cropped(to: rect))
            }
        }
        return try draw(pending, over: result)
    }
}

extension GraphicLayer {
    /// 조정 레이어의 색. 미리보기와 내보내기가 같은 식을 씁니다. 불투명도는 부르는 쪽에서 섞습니다.
    func adjusting(_ base: CIImage) -> CIImage {
        let rect = base.extent
        var out = base.applyingFilter(
            "CIColorControls",
            parameters: [kCIInputBrightnessKey: brightness, kCIInputSaturationKey: saturation, kCIInputContrastKey: contrast ?? 1])
        if let warmth, abs(warmth) > 0.001 {
            out = out.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 + warmth * 2000, y: 0), "inputTargetNeutral": CIVector(x: 6500, y: 0),
            ])
        }
        if blur > 0 { out = out.clampedToExtent().applyingGaussianBlur(sigma: blur) }
        return out.cropped(to: rect)
    }

    func previewing(_ base: CIImage) -> CIImage {
        let out = adjusting(base)
        guard opacity < 1 else { return out }
        let matte = CIImage(color: CIColor(red: opacity, green: opacity, blue: opacity)).cropped(to: base.extent)
        return out.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: matte]).cropped(to: base.extent)
    }
}

extension VideoEditExporter {
    func compositeGraphics(
        _ project: VideoEditProject, _ base: URL, _ dest: URL, _ scale: Double,
        _ progress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("그래픽 출력에는 FFmpeg가 필요합니다.")
        }
        let asset = AVURLAsset(url: base)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let duration = try await asset.load(.duration).seconds
        let temp = base.deletingLastPathComponent().appendingPathComponent("paint.mov")
        let compositor = GraphicCompositor()
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        // AV transforms use top-left coordinates, CI images use bottom-left.
        let bounds = CGRect(origin: .zero, size: size).applying(transform)
        let uprightTransform = CGAffineTransform(scaleX: 1, y: -1)
            .concatenating(.init(translationX: 0, y: size.height))
            .concatenating(transform)
            .concatenating(.init(translationX: -bounds.minX, y: -bounds.maxY))
            .concatenating(.init(scaleX: 1, y: -1))
        let w = Int(size.width)
        let h = Int(size.height)
        let reader = try AVAssetReader(asset: asset)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Int],
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: attrs)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: temp, fileType: .mov)
        let video = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: project.exportOptions.codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
                AVVideoWidthKey: w, AVVideoHeightKey: h,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: max(3_000_000, w * h * 10)],
            ])
        video.mediaTimeScale = 60000
        video.transform = transform
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: attrs)
        writer.add(video)
        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? CocoaError(.fileWriteUnknown)
        }
        writer.startSession(atSourceTime: .zero)
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        let context = DeskGPU.context([
            .cacheIntermediates: false,
            .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        ])
        var first: CMTime?
        var last = CMTime.invalid
        var frames = 0
        func append(_ buffer: CVPixelBuffer, _ time: CMTime) throws {
            while !video.isReadyForMoreMediaData {
                try checkNotCancelled()
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                Thread.sleep(forTimeInterval: 0.002)
            }
            guard adapter.append(buffer, withPresentationTime: time) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        while let sample = output.copyNextSampleBuffer() {
            try checkNotCancelled()
            let stamp = sample.presentationTimeStamp
            first = first ?? stamp
            let time = CMTimeConvertScale(stamp - (first ?? stamp), timescale: 60000, method: .default)
            if last.isValid && time <= last { continue }
            guard let src = sample.imageBuffer, let pool = adapter.pixelBufferPool else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let rendered = try autoreleasepool {
                var target: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target) == 0, let target else {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                let upright = CIImage(cvPixelBuffer: src).transformed(by: uprightTransform)
                let frame = try compositor.render(upright, at: time.seconds, layers: project.graphicLayers)
                context.render(frame.transformed(by: uprightTransform.inverted()), to: target)
                return target
            }
            try append(rendered, time)
            last = time
            frames += 1
            if frames % 8 == 0 { progress(scale * (0.45 + 0.48 * time.seconds / duration), "그래픽 합성 중") }
        }
        guard reader.status == .completed, frames > 0 else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 60000))
        video.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        try checkNotCancelled()
        let codec: [String] =
            switch project.exportOptions.codec {
            case .av1: ["-c:v", "libsvtav1", "-preset", "8", "-crf", "28", "-pix_fmt", "yuv420p"]
            case .vp9: ["-c:v", "libvpx-vp9", "-row-mt", "1", "-crf", "30", "-b:v", "0", "-pix_fmt", "yuv420p"]
            case .hevc: ["-c:v", "copy", "-tag:v", "hvc1"]
            case .h264: ["-c:v", "copy"]
            }
        try await runFFmpeg(
            executable: ffmpeg,
            arguments: [
                "-y", "-v", "error", "-i", temp.path, "-i", base.path, "-map", "0:v:0", "-map", "1:a?", "-c:a", "copy",
            ] + codec + ["-movflags", "+faststart", dest.path])
        progress(scale, "그래픽 합성 완료")
    }
}
