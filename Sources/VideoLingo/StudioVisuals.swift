@preconcurrency import AVFoundation
import CoreImage
import VideoLingoCore
import VideoToolbox
import Vision

struct StudioVisuals: Sendable {
    enum Mode: String, CaseIterable {
        case remove = "AI 인물 배경 제거"
        case green = "그린 스크린"
        case blue = "블루 스크린"
        case light = "AI 인물 조명"
        case slow = "AI 슬로모션 ½×"
    }
    var mode = Mode.remove
    var background: URL?
    var blur = false
    var threshold = 0.16
    var softness = 0.12
    var exposure = 0.45
    var smoothing = 0.03

    private func chromaCube() -> Data {
        var values = [Float]()
        for b in 0..<32 {
            for g in 0..<32 {
                for r in 0..<32 {
                    let dominance = mode == .green ? g - max(r, b) : b - max(r, g)
                    let alpha = Float(1 - min(1, max(0, (Double(dominance) / 31 - threshold) / softness)))
                    values += [Float(r) / 31 * alpha, Float(g) / 31 * alpha, Float(b) / 31 * alpha, alpha]
                }
            }
        }
        return values.withUnsafeBytes { Data($0) }
    }

    private func composite(
        _ input: CIImage, background: CIImage?, cube: Data?,
        segmentation: VNGeneratePersonSegmentationRequest
    ) throws -> CIImage {
        let rect = input.extent
        let back: CIImage
        if blur {
            back = input.clampedToExtent().applyingGaussianBlur(sigma: 22).cropped(to: rect)
        } else if let background {
            let s = max(rect.width / background.extent.width, rect.height / background.extent.height)
            let scaled = background.transformed(by: .init(scaleX: s, y: s))
            back = scaled.transformed(
                by: .init(
                    translationX: rect.midX - scaled.extent.midX,
                    y: rect.midY - scaled.extent.midY)
            ).cropped(to: rect)
        } else {
            back = CIImage(color: .black).cropped(to: rect)
        }
        if let cube {
            return input.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": 32, "inputCubeData": cube])
                .composited(over: back)
        }
        try VNImageRequestHandler(ciImage: input).perform([segmentation])
        guard let buffer = segmentation.results?.first?.pixelBuffer else { throw CocoaError(.fileReadCorruptFile) }
        let mask = CIImage(cvPixelBuffer: buffer)
        let matte = mask.transformed(
            by: .init(scaleX: rect.width / mask.extent.width, y: rect.height / mask.extent.height)
        )
        .applyingGaussianBlur(sigma: 1.5).cropped(to: rect)
        let subject =
            mode == .light
            ? input.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": smoothing])
                .applyingFilter("CIExposureAdjust", parameters: ["inputEV": exposure]) : input
        return subject.applyingFilter(
            "CIBlendWithMask",
            parameters: [
                kCIInputBackgroundImageKey: mode == .light ? input : back, kCIInputMaskImageKey: matte,
            ])
    }

    @concurrent func render(_ clip: VideoClipSegment, progress: @Sendable (Double) async -> Void) async throws
        -> VideoClipSegment
    {
        guard clip.detachedAudioID == nil, clip.speedCurve?.isActive != true, clip.freezeFrame == nil,
            mode != .slow || clip.playbackRate >= 0.5
        else {
            throw VideoLingoError.modelUnavailable("연결 음성·속도 곡선·정지 화면을 해제하고 0.5배속 이상인 클립을 선택하세요.")
        }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else { throw CocoaError(.fileNoSuchFile) }
        let asset = AVURLAsset(url: clip.sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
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
        let dir = MediaSidecarStore.directoryURL(for: clip.sourceURL).appending(path: "Studio")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appending(path: UUID().uuidString + ".mov")
        let url = dir.appending(path: UUID().uuidString + ".mp4")
        var saved = false
        defer {
            try? FileManager.default.removeItem(at: temp)
            if !saved { try? FileManager.default.removeItem(at: url) }
        }
        let processor = VTFrameProcessor()
        if mode == .slow {
            guard VTLowLatencyFrameInterpolationConfiguration.isSupported,
                let config = VTLowLatencyFrameInterpolationConfiguration(
                    frameWidth: w, frameHeight: h, numberOfInterpolatedFrames: 1)
            else { throw VideoLingoError.modelUnavailable("이 Mac 또는 원본 해상도에서 AI 보간을 사용할 수 없습니다.") }
            try processor.startSession(configuration: config)
        }
        defer { if mode == .slow { processor.endSession() } }
        let reader = try AVAssetReader(asset: asset)
        let duration = clip.sourceEnd - clip.sourceStart
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: clip.sourceStart, preferredTimescale: 60000),
            duration: CMTime(seconds: duration, preferredTimescale: 60000))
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
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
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
        let context = CIContext(options: [
            .cacheIntermediates: false,
            .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        ])
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let cube = mode == .green || mode == .blue ? chromaCube() : nil
        let image = background.flatMap { CIImage(contentsOf: $0, options: [.applyOrientationProperty: true]) }
        if background != nil && image == nil { throw CocoaError(.fileReadCorruptFile) }
        var previous: VTFrameProcessorFrame?
        var first: CMTime?
        var last = CMTime.invalid
        var frames = 0
        func append(_ buffer: CVPixelBuffer, _ time: CMTime) throws {
            while !video.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                Thread.sleep(forTimeInterval: 0.002)
            }
            guard adapter.append(buffer, withPresentationTime: time) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let stamp = sample.presentationTimeStamp
            first = first ?? stamp
            let time = CMTimeConvertScale(stamp - (first ?? stamp), timescale: 60000, method: .default)
            if last.isValid && time <= last { continue }
            guard let src = sample.imageBuffer, let pool = adapter.pixelBufferPool else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var target: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target) == 0, let target else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            if mode == .slow {
                guard let current = VTFrameProcessorFrame(buffer: src, presentationTimeStamp: time) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if let previous {
                    let mid = last + CMTimeMultiplyByFloat64(time - last, multiplier: 0.5)
                    guard let dst = VTFrameProcessorFrame(buffer: target, presentationTimeStamp: mid),
                        let params = VTLowLatencyFrameInterpolationParameters(
                            sourceFrame: current, previousFrame: previous,
                            interpolationPhase: [0.5], destinationFrames: [dst])
                    else { throw CocoaError(.fileReadCorruptFile) }
                    var produced = false
                    for try await _ in processor.process(parameters: params) { produced = true }
                    guard produced else { throw CocoaError(.fileReadCorruptFile) }
                    try append(target, mid)
                }
                try append(src, time)
                previous = current
            } else {
                try autoreleasepool {
                    let original = CIImage(cvPixelBuffer: src)
                    let upright = original.transformed(by: uprightTransform)
                    let result = try composite(upright, background: image, cube: cube, segmentation: request)
                    context.render(result.transformed(by: uprightTransform.inverted()), to: target)
                }
                try append(target, time)
            }
            last = time
            frames += 1
            if frames % 6 == 0 { await progress(min(0.98, time.seconds / duration)) }
        }
        guard reader.status == .completed, frames >= (mode == .slow ? 2 : 1) else {
            throw reader.error ?? CocoaError(.fileReadCorruptFile)
        }
        // The last source frame has no neighbour. Hold it for the final half interval.
        if let previous {
            let tail = last.seconds + (duration - last.seconds) / 2
            if tail > last.seconds && tail < duration {
                try append(previous.buffer, CMTime(seconds: tail, preferredTimescale: 60000))
            }
        }
        writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 60000))
        video.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        let exporter = VideoEditExporter()
        try await withTaskCancellationHandler {
            try await exporter.runFFmpeg(
                executable: ffmpeg,
                arguments: [
                    "-v", "error", "-i", temp.path, "-ss", String(clip.sourceStart),
                    "-t", String(duration), "-i", clip.sourcePath, "-map", "0:v", "-map", "1:a:0?", "-c:v", "copy",
                    "-c:a", "aac", "-b:a", "256k", url.path,
                ])
        } onCancel: {
            Task { await exporter.cancel() }
        }
        try Task.checkCancellation()
        var next = clip
        next.sourcePath = url.path
        next.displayName = clip.displayName + " · " + mode.rawValue
        next.sourceStart = 0
        next.sourceDuration = duration
        next.sourceEnd = duration
        if mode == .slow { next.playbackRate *= 0.5 }
        saved = true
        return next
    }
}
