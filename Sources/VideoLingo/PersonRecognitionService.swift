import AppKit
import AVFoundation
import Foundation
import VideoLingoCore
import Vision

/// Apple Vision (`VNDetectFaceCaptureQualityRequest` + `VNGenerateImageFeaturePrintRequest`)을 사용해
/// 영상에서 인물 얼굴을 감지·임베딩 추출·썸네일 크롭하는 백그라운드 스캐너입니다.
actor PersonRecognitionService {
    static let shared = PersonRecognitionService()

    struct ScanSource: Sendable {
        let path: String
        let duration: TimeInterval
    }

    /// 지정된 영상 목록에서 얼굴 샘플을 추출합니다.
    /// 긴 영상은 자동으로 샘플링 간격을 조절해 최대 200프레임 이내로 빠르게 분석합니다.
    func scanFaces(
        sources: [ScanSource],
        maxFramesPerSource: Int = 180,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> [FaceSample] {
        guard !sources.isEmpty else { return [] }

        var allSamples: [FaceSample] = []
        let totalSources = sources.count

        for (sourceIdx, source) in sources.enumerated() {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: source.path)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }

            let asset = AVURLAsset(url: url)
            let loadedDuration: TimeInterval
            if source.duration > 0.2 {
                loadedDuration = source.duration
            } else if let cmDur = try? await asset.load(.duration), cmDur.seconds.isFinite, cmDur.seconds > 0.1 {
                loadedDuration = cmDur.seconds
            } else {
                continue
            }

            let timestamps = Self.sampleTimestamps(for: loadedDuration, maxFrames: maxFramesPerSource)
            guard !timestamps.isEmpty else { continue }

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 960, height: 540)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.35, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.35, preferredTimescale: 600)

            let fileName = url.lastPathComponent
            let baseProgress = Double(sourceIdx) / Double(totalSources)
            let spanProgress = 1.0 / Double(totalSources)

            for (frameIdx, ts) in timestamps.enumerated() {
                try Task.checkCancellation()
                let frameFraction = Double(frameIdx + 1) / Double(timestamps.count)
                let overall = baseProgress + frameFraction * spanProgress
                onProgress?(
                    overall,
                    totalSources > 1
                        ? "[\(sourceIdx + 1)/\(totalSources)] \(fileName) · \(frameIdx + 1)/\(timestamps.count) 프레임 분석 중…"
                        : "얼굴 인식 중… (\(frameIdx + 1)/\(timestamps.count) 프레임)"
                )

                let cmTime = CMTime(seconds: ts, preferredTimescale: 600)
                guard let cgImage = try? await Self.copyFrame(generator: generator, at: cmTime) else {
                    continue
                }

                let detected = Self.extractFaces(
                    from: cgImage,
                    sourcePath: source.path,
                    sourceDuration: loadedDuration,
                    timestamp: ts
                )
                allSamples.append(contentsOf: detected)
            }
        }

        onProgress?(1.0, "얼굴 분석 완료 (\(allSamples.count)개 얼굴 샘플)")
        return allSamples
    }

    private static func sampleTimestamps(for duration: TimeInterval, maxFrames: Int) -> [TimeInterval] {
        guard duration > 0.2 else { return [] }
        let cap = max(12, maxFrames)
        let preferredStep: TimeInterval
        if duration <= 90 {
            preferredStep = 1.0
        } else if duration <= 360 {
            preferredStep = 1.5
        } else {
            preferredStep = max(2.0, duration / Double(cap))
        }
        let step = max(preferredStep, duration / Double(cap))
        var times: [TimeInterval] = []
        var t: TimeInterval = min(0.25, duration * 0.1)
        while t < duration - 0.1 && times.count < cap {
            times.append(t)
            t += step
        }
        if times.isEmpty {
            times.append(duration * 0.5)
        }
        return times
    }

    private static func copyFrame(generator: AVAssetImageGenerator, at time: CMTime) async throws -> CGImage? {
        try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImageAsynchronously(for: time) { image, _, error in
                if let image {
                    continuation.resume(returning: image)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// 단일 프레임에서 모든 얼굴을 감지하고 크롭된 얼굴 영역의 FeaturePrint 임베딩과 JPEG 썸네일을 생성합니다.
    private static func extractFaces(
        from cgImage: CGImage,
        sourcePath: String,
        sourceDuration: TimeInterval,
        timestamp: TimeInterval
    ) -> [FaceSample] {
        let qualityReq = VNDetectFaceCaptureQualityRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([qualityReq])
        } catch {
            return []
        }

        guard let faces = qualityReq.results, !faces.isEmpty else { return [] }
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        guard imgW > 16, imgH > 16 else { return [] }

        var samples: [FaceSample] = []
        for face in faces {
            let box = face.boundingBox
            let area = Double(box.width * box.height)
            // 배경의 극소형 노이즈 얼굴 제외
            guard area >= 0.0025 else { continue }

            // Vision 좌하단 정규화 좌표 → CGImage 좌상단 픽셀 좌표 (22% 여백 추가)
            let marginW = box.width * 0.22
            let marginH = box.height * 0.22
            let normX = max(0, box.minX - marginW)
            let normYTop = max(0, (1.0 - box.maxY) - marginH)
            let normW = min(1.0 - normX, box.width + marginW * 2)
            let normH = min(1.0 - normYTop, box.height + marginH * 2)

            let cropRect = CGRect(
                x: (normX * imgW).rounded(.down),
                y: (normYTop * imgH).rounded(.down),
                width: max(24, (normW * imgW).rounded(.up)),
                height: max(24, (normH * imgH).rounded(.up))
            ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))

            guard cropRect.width >= 20, cropRect.height >= 20,
                  let faceCG = cgImage.cropping(to: cropRect)
            else { continue }

            guard let embedding = computeFeaturePrint(for: faceCG) else { continue }
            let quality = Double(face.faceCaptureQuality ?? 0.5)
            let thumbData = encodeThumbnailJPEG(faceCG, maxDimension: 320)

            samples.append(FaceSample(
                sourcePath: sourcePath,
                sourceDuration: sourceDuration,
                timestamp: timestamp,
                faceCenterX: Double(box.midX),
                faceArea: area,
                captureQuality: quality,
                embedding: embedding,
                thumbnailJPEGData: thumbData
            ))
        }
        return samples
    }

    private static func computeFeaturePrint(for faceImage: CGImage) -> [Float]? {
        let req = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: faceImage, options: [:])
        do {
            try handler.perform([req])
            guard let observation = req.results?.first as? VNFeaturePrintObservation else {
                return nil
            }
            let count = observation.elementCount
            guard count > 0 else { return nil }
            let rawData = observation.data
            if observation.elementType == .float, rawData.count >= count * MemoryLayout<Float>.size {
                return rawData.withUnsafeBytes { buffer in
                    let floats = buffer.bindMemory(to: Float.self)
                    return Array(floats.prefix(count))
                }
            } else if observation.elementType == .double, rawData.count >= count * MemoryLayout<Double>.size {
                return rawData.withUnsafeBytes { buffer in
                    let doubles = buffer.bindMemory(to: Double.self)
                    return doubles.prefix(count).map { Float($0) }
                }
            }
            return nil
        } catch {
            return nil
        }
    }

    private static func encodeThumbnailJPEG(_ cgImage: CGImage, maxDimension: CGFloat) -> Data? {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, maxDimension / max(w, h))
        let targetSize = NSSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
        let nsImage = NSImage(cgImage: cgImage, size: targetSize)
        guard let tiff = nsImage.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff)
        else { return nil }
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.82])
    }
}
