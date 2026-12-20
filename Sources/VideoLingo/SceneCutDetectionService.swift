import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import VideoLingoCore

/// 영상 화면의 프레임 변화를 분석해 장면 전환 컷 지점을 자동 탐지하는 서비스입니다.
/// FFmpeg 고속 `select=gt(scene,T)`를 우선 사용하고, 미설치 환경에서는 AVFoundation 히스토그램 분석으로 자동 폴백합니다.
actor SceneCutDetectionService {
    static let shared = SceneCutDetectionService()

    struct DetectionResult: Sendable {
        let cuts: [AutoDetectedSceneCut]
        let thumbnailJPEGByCutID: [UUID: Data]
        let engineLabel: String
    }

    func detectCuts(
        placements: [TimelineClipPlacement],
        sensitivity: SceneCutDetectionSensitivity,
        minCutGap: TimeInterval,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> DetectionResult {
        guard !placements.isEmpty else {
            throw VideoLingoError.modelUnavailable("화면을 분석할 타임라인 클립이 없습니다.")
        }

        let ffmpegURL = FFmpegToolLocator.executable(named: "ffmpeg")
        let engineLabel = ffmpegURL != nil ? "FFmpeg 고속 화면 분석" : "AVFoundation 프레임 히스토그램"

        var allCuts: [AutoDetectedSceneCut] = []

        for (idx, placement) in placements.enumerated() {
            try Task.checkCancellation()
            let prog = (Double(idx) / Double(max(1, placements.count))) * 0.72
            onProgress(prog, "클립 \(idx + 1)/\(placements.count) 화면 전환 분석 중 (\(engineLabel))…")

            let clip = placement.clip
            guard clip.trimmedSourceDuration >= max(1.0, minCutGap + 0.5) else { continue }

            let clipCuts: [AutoDetectedSceneCut]
            if let ffmpegURL {
                let raw = try await runFFmpegSceneFilter(
                    ffmpegURL: ffmpegURL,
                    sourceURL: clip.sourceURL,
                    start: clip.sourceStart,
                    duration: clip.trimmedSourceDuration,
                    threshold: sensitivity.ffmpegSceneThreshold
                )
                clipCuts = SceneCutDetectionEngine.parseFFmpegSceneMetadata(
                    output: raw,
                    sourcePath: clip.sourcePath,
                    clipSourceStart: clip.sourceStart,
                    clipSourceEnd: clip.sourceEnd,
                    clipTimelineStart: placement.timelineStart,
                    playbackRate: clip.playbackRate,
                    minCutGap: minCutGap
                )
            } else {
                clipCuts = await detectWithAVFoundationHistograms(
                    placement: placement,
                    threshold: sensitivity.histogramThreshold,
                    minCutGap: minCutGap
                )
            }
            allCuts.append(contentsOf: clipCuts)
        }

        allCuts.sort { $0.timelineTime < $1.timelineTime }

        // 탐지된 컷 지점의 대표 썸네일 추출 (최대 60개, 미리보기 검증용)
        var thumbs: [UUID: Data] = [:]
        let thumbTargets = Array(allCuts.prefix(60))
        if !thumbTargets.isEmpty {
            onProgress(0.76, "감지된 컷 \(allCuts.count)개 썸네일 생성 중…")
            let byPath = Dictionary(grouping: thumbTargets, by: \.sourcePath)
            var done = 0
            for (path, group) in byPath {
                try Task.checkCancellation()
                let asset = AVURLAsset(url: URL(fileURLWithPath: path))
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 240, height: 135)
                gen.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
                gen.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
                for cut in group {
                    try Task.checkCancellation()
                    let cm = CMTime(seconds: cut.sourceTime, preferredTimescale: 600)
                    if let cg = try? await gen.image(at: cm).image,
                       let jpeg = Self.encodeJPEG(cg) {
                        thumbs[cut.id] = jpeg
                    }
                    done += 1
                    onProgress(0.76 + (Double(done) / Double(max(1, thumbTargets.count))) * 0.22, "컷 썸네일 생성 중 (\(done)/\(thumbTargets.count))…")
                }
            }
        }

        onProgress(1.0, "자동 컷 \(allCuts.count)개 감지 완료!")
        return DetectionResult(cuts: allCuts, thumbnailJPEGByCutID: thumbs, engineLabel: engineLabel)
    }

    // MARK: - FFmpeg 고속 Scene 필터

    private func runFFmpegSceneFilter(
        ffmpegURL: URL,
        sourceURL: URL,
        start: TimeInterval,
        duration: TimeInterval,
        threshold: Double
    ) async throws -> String {
        let vf = String(format: "scale=320:-2,select='gt(scene,%.3f)',metadata=print:file=-", threshold)
        let args = [
            "-hide_banner", "-loglevel", "error",
            "-ss", String(format: "%.3f", max(0, start)),
            "-t", String(format: "%.3f", max(0.5, duration)),
            "-i", sourceURL.path(percentEncoded: false),
            "-an", "-sn", "-dn",
            "-vf", vf,
            "-f", "null", "-"
        ]

        // A pipe drained after termination can fill up and prevent FFmpeg from exiting.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = ffmpegURL
        process.arguments = ["-nostdin", "-threads", "2", "-filter_threads", "2"] + args
        process.qualityOfService = .utility
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        let status = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    process.waitUntilExit()
                    continuation.resume(returning: process.terminationStatus)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        guard status == 0 else {
            throw VideoLingoError.modelUnavailable("자동 컷 분석에 실패했습니다. 영상 파일을 확인하세요. (FFmpeg \(status))")
        }
        return try String(contentsOf: file, encoding: .utf8)
    }

    // MARK: - AVFoundation 프레임 히스토그램 폴백

    private func detectWithAVFoundationHistograms(
        placement: TimelineClipPlacement,
        threshold: Double,
        minCutGap: TimeInterval
    ) async -> [AutoDetectedSceneCut] {
        let clip = placement.clip
        let asset = AVURLAsset(url: clip.sourceURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 120, height: 68)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)

        let step: TimeInterval = clip.trimmedSourceDuration > 300 ? 1.0 : 0.5
        var timestamps: [TimeInterval] = []
        var histograms: [[Float]] = []

        var t = clip.sourceStart + 0.3
        while t < clip.sourceEnd - 0.3 {
            if Task.isCancelled { break }
            if let cg = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image,
               let hist = Self.computeRGBHistogram(cg) {
                timestamps.append(t)
                histograms.append(hist)
            }
            t += step
        }

        return SceneCutDetectionEngine.detectCutsFromHistograms(
            timestamps: timestamps,
            histograms: histograms,
            sourcePath: clip.sourcePath,
            clipSourceStart: clip.sourceStart,
            clipTimelineStart: placement.timelineStart,
            playbackRate: clip.playbackRate,
            threshold: threshold,
            minCutGap: minCutGap
        )
    }

    private static func computeRGBHistogram(_ cgImage: CGImage) -> [Float]? {
        let w = 48
        let h = 27
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let bins = 16
        var hist = [Float](repeating: 0, count: bins * 3)
        let count = w * h
        for i in 0..<count {
            let b = i * 4
            let rBin = min(bins - 1, Int(pixels[b]) * bins / 256)
            let gBin = min(bins - 1, Int(pixels[b + 1]) * bins / 256)
            let bBin = min(bins - 1, Int(pixels[b + 2]) * bins / 256)
            hist[rBin] += 1
            hist[bins + gBin] += 1
            hist[bins * 2 + bBin] += 1
        }
        let norm = Float(max(1, count * 3))
        for i in hist.indices { hist[i] /= norm }
        return hist
    }

    private static func encodeJPEG(_ cgImage: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72])
    }
}
