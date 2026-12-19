import AVFoundation
import CoreGraphics
import Foundation
import VideoLingoCore
import Vision

/// Apple Vision 기반 실시간 동적 리프레임 추적 & 객체 모션 트래킹 서비스입니다.
enum DynamicTrackingService {

    /// 타임라인 클립 전체에서 가장 크고 선명한 주인공 얼굴의 가로/세로 위치를 추적해
    /// 부드러운 동적 리프레임(9:16 / 1:1 자동 추적 크롭) 트랙을 생성합니다.
    static func trackPrimaryPersonForReframe(
        clips: [VideoClipSegment],
        maxSamples: Int = 60,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> DynamicReframeTrack {
        let totalDur = clips.reduce(0.0) { $0 + $1.effectiveDuration }
        guard !clips.isEmpty, totalDur > 0.2 else {
            return DynamicReframeTrack(isEnabled: false, points: [])
        }

        let sampleCount = max(8, min(90, maxSamples))
        let step = totalDur / Double(sampleCount)
        var rawPoints: [DynamicReframePoint] = []
        var generators: [String: AVAssetImageGenerator] = [:]
        var lastFocusX = 0.5
        var lastFocusY = 0.45

        let placements = EditTimelineEngine.clipPlacements(in: clips)
        for idx in 0..<sampleCount {
            try Task.checkCancellation()
            let t = min(totalDur - 0.05, Double(idx) * step + step * 0.5)
            onProgress?(Double(idx) / Double(sampleCount), "움직이는 인물 추적 중… (\(idx + 1)/\(sampleCount))")

            guard let located = EditTimelineEngine.locate(timelineTime: t, placements: placements) else { continue }
            let path = located.placement.clip.sourcePath
            let gen: AVAssetImageGenerator
            if let existing = generators[path] {
                gen = existing
            } else {
                let g = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
                g.appliesPreferredTrackTransform = true
                g.maximumSize = CGSize(width: 640, height: 360)
                g.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
                g.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
                generators[path] = g
                gen = g
            }

            if let cg = try? await copyFrame(generator: gen, at: CMTime(seconds: located.sourceTime, preferredTimescale: 600)) {
                if let face = detectPrimaryFaceCenter(in: cg) {
                    lastFocusX = face.x
                    lastFocusY = face.y
                }
            }
            rawPoints.append(DynamicReframePoint(time: t, focusX: lastFocusX, focusY: lastFocusY))
        }

        let smoothed = DynamicReframeTrack.smoothed(rawPoints, alpha: 0.30)
        onProgress?(1.0, "동적 리프레임 추적 완료 (\(smoothed.count)개 키포인트)")
        return DynamicReframeTrack(isEnabled: true, points: smoothed)
    }

    /// Apple Vision `VNTrackObjectRequest`를 사용해 지정된 초기 영역(정규화 좌상단 원점)의 움직임을 추적합니다.
    static func trackObject(
        sourcePath: String,
        sourceStart: TimeInterval,
        timelineStart: TimeInterval,
        duration: TimeInterval,
        initialCenterX: Double,
        initialCenterY: Double,
        boxSize: Double = 0.18,
        sampleFPS: Double = 6.0,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> [MotionTrackPoint] {
        let safeDur = max(0.3, min(30.0, duration))
        let frameCount = max(4, min(90, Int((safeDur * sampleFPS).rounded())))
        let step = safeDur / Double(frameCount)

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: sourcePath)))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 360)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)

        // Vision 좌표계는 좌하단 원점이므로 Y를 반전
        let w = min(0.6, max(0.08, boxSize))
        let h = w
        let visionBox = CGRect(
            x: min(1 - w, max(0, initialCenterX - w * 0.5)),
            y: min(1 - h, max(0, (1.0 - initialCenterY) - h * 0.5)),
            width: w,
            height: h
        )

        var lastObservation = VNDetectedObjectObservation(boundingBox: visionBox)
        let sequenceHandler = VNSequenceRequestHandler()
        var points: [MotionTrackPoint] = [
            MotionTrackPoint(time: timelineStart, x: initialCenterX, y: initialCenterY, scale: 1.0)
        ]

        for idx in 1..<frameCount {
            try Task.checkCancellation()
            let localOffset = Double(idx) * step
            onProgress?(Double(idx) / Double(frameCount), "객체 모션 트래킹 중… (\(idx + 1)/\(frameCount))")
            let srcTime = sourceStart + localOffset
            guard let cg = try? await copyFrame(generator: generator, at: CMTime(seconds: srcTime, preferredTimescale: 600)) else {
                continue
            }

            let trackReq = VNTrackObjectRequest(detectedObjectObservation: lastObservation)
            trackReq.trackingLevel = .accurate
            do {
                try sequenceHandler.perform([trackReq], on: cg)
                if let result = trackReq.results?.first as? VNDetectedObjectObservation, result.confidence > 0.2 {
                    lastObservation = result
                    let box = result.boundingBox
                    let cx = Double(box.midX)
                    let cy = 1.0 - Double(box.midY)
                    points.append(MotionTrackPoint(time: timelineStart + localOffset, x: cx, y: cy, scale: 1.0))
                } else {
                    let prev = points.last!
                    points.append(MotionTrackPoint(time: timelineStart + localOffset, x: prev.x, y: prev.y, scale: 1.0))
                }
            } catch {
                let prev = points.last!
                points.append(MotionTrackPoint(time: timelineStart + localOffset, x: prev.x, y: prev.y, scale: 1.0))
            }
        }

        onProgress?(1.0, "모션 트래킹 완료 (\(points.count)개 포인트)")
        return points
    }

    private static func detectPrimaryFaceCenter(in cgImage: CGImage) -> (x: Double, y: Double)? {
        let req = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([req])
        guard let faces = req.results, !faces.isEmpty else { return nil }
        // 가장 큰 얼굴(주인공) 선택
        guard let best = faces.max(by: { ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height) }) else {
            return nil
        }
        return (Double(best.boundingBox.midX), 1.0 - Double(best.boundingBox.midY))
    }

    private static func copyFrame(generator: AVAssetImageGenerator, at time: CMTime) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImageAsynchronously(for: time) { cgImage, _, error in
                if let cgImage {
                    continuation.resume(returning: cgImage)
                } else {
                    continuation.resume(throwing: error ?? NSError(domain: "DynamicTrackingService", code: -1))
                }
            }
        }
    }
}
