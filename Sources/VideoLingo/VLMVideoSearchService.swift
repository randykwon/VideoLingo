import AppKit
import AVFoundation
import Foundation
import VideoLingoCore

/// 오픈웨이트 VLM(Qwen3-VL · Qwen2.5-VL · InternVL · Gemma3 등)을 호출해
/// 1) 애매한 인물 쌍의 동일인 2차 검증,
/// 2) 자연어 기반 영상 장면·인물 검색
/// 을 수행하는 멀티모달 서비스입니다.
enum VLMVideoSearchService {

    struct SearchSource: Sendable {
        let path: String
        let duration: TimeInterval
    }

    struct SearchOutput: Sendable {
        let matches: [VLMVideoSearchMatch]
        let thumbnailsJPEG: [UUID: Data]
    }

    // MARK: - 2A) 경계선 인물 쌍 VLM 동일인 검증

    static func verifyBorderlinePeople(
        candidates: [VLMFaceVerificationCandidate],
        personThumbnailsJPEG: [UUID: Data],
        configuration: ExternalLLMClient.Configuration,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> [VLMFaceVerificationResult] {
        guard !candidates.isEmpty else { return [] }
        let client = ExternalLLMClient(configuration: configuration, timeout: 90, maxAttempts: 2)
        var results: [VLMFaceVerificationResult] = []
        let total = candidates.count

        for (idx, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            onProgress?(
                Double(idx) / Double(total),
                "VLM 검증 중 (\(idx + 1)/\(total)): \(candidate.personAName) ↔ \(candidate.personBName)"
            )
            guard let imgA = personThumbnailsJPEG[candidate.personAID],
                  let imgB = personThumbnailsJPEG[candidate.personBID]
            else { continue }

            let prompt = VLMVideoSearchEngine.buildFaceVerificationPrompt(candidate: candidate)
            let raw = try await client.completeWithImages(
                instructions: "당신은 영상 속 동일인물 여부를 판별하는 컴퓨터 비전 전문가입니다. 반드시 요청된 JSON만 출력하세요.",
                prompt: prompt,
                jpegImages: [imgA, imgB],
                maximumTokens: 600
            )
            let parsed = VLMVideoSearchEngine.parseFaceVerificationResponse(raw, candidate: candidate)
            results.append(parsed)
        }
        onProgress?(1.0, "VLM 인물 검증 완료 (\(results.count)쌍)")
        return results
    }

    // MARK: - 2B) 자연어 영상 장면 · 인물 검색

    static func searchVideo(
        sources: [SearchSource],
        query: String,
        maxFramesPerSource: Int = 24,
        batchSize: Int = 4,
        configuration: ExternalLLMClient.Configuration,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> SearchOutput {
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sources.isEmpty, !cleanQuery.isEmpty else {
            return SearchOutput(matches: [], thumbnailsJPEG: [:])
        }

        let client = ExternalLLMClient(configuration: configuration, timeout: 120, maxAttempts: 2)
        var rawMatches: [VLMVideoSearchMatch] = []
        var frameJPEGsByKey: [String: Data] = [:]

        for (sIdx, source) in sources.enumerated() {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: source.path)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }

            let asset = AVURLAsset(url: url)
            let dur: TimeInterval
            if source.duration > 0.2 {
                dur = source.duration
            } else if let cm = try? await asset.load(.duration), cm.seconds.isFinite, cm.seconds > 0.2 {
                dur = cm.seconds
            } else {
                continue
            }

            let count = max(6, min(60, maxFramesPerSource))
            let timestamps: [TimeInterval] = (0..<count).map { idx in
                let frac = (Double(idx) + 0.5) / Double(count)
                return min(max(0.2, dur * frac), max(0.2, dur - 0.2))
            }

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 512, height: 512)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.4, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.4, preferredTimescale: 600)

            var extracted: [(ts: TimeInterval, jpeg: Data)] = []
            for (fIdx, ts) in timestamps.enumerated() {
                try Task.checkCancellation()
                let extractFrac = (Double(sIdx) + (Double(fIdx + 1) / Double(timestamps.count)) * 0.25) / Double(sources.count)
                onProgress?(extractFrac, "프레임 추출 중… (\(fIdx + 1)/\(timestamps.count))")
                if let cg = try? await copyFrame(generator: generator, at: CMTime(seconds: ts, preferredTimescale: 600)),
                   let jpeg = jpegData(from: cg, quality: 0.72) {
                    extracted.append((ts, jpeg))
                    frameJPEGsByKey[frameKey(path: source.path, ts: ts)] = jpeg
                }
            }

            let step = max(1, min(6, batchSize))
            let totalBatches = max(1, (extracted.count + step - 1) / step)
            var cursor = 0
            var batchNum = 0
            while cursor < extracted.count {
                try Task.checkCancellation()
                let end = min(extracted.count, cursor + step)
                let slice = Array(extracted[cursor..<end])
                batchNum += 1
                let progress = (Double(sIdx) + 0.25 + (Double(batchNum) / Double(totalBatches)) * 0.75) / Double(sources.count)
                onProgress?(progress, "VLM 장면 분석 중… (배치 \(batchNum)/\(totalBatches))")

                let prompt = VLMVideoSearchEngine.buildVideoSearchPrompt(
                    query: cleanQuery,
                    frameTimestamps: slice.map(\.ts)
                )
                let raw = try await client.completeWithImages(
                    instructions: "당신은 영상 프레임을 분석해 사용자가 찾는 장면·인물을 정확히 찾아내는 멀티모달 검색 엔진입니다. 반드시 JSON만 반환하세요.",
                    prompt: prompt,
                    jpegImages: slice.map(\.jpeg),
                    maximumTokens: 900
                )
                let halfPad = max(2.0, (dur / Double(count)) * 0.55)
                let batchMatches = VLMVideoSearchEngine.parseVideoSearchBatchResponse(
                    raw,
                    frameTimestamps: slice.map(\.ts),
                    sourcePath: source.path,
                    sourceDuration: dur,
                    clipHalfPadding: halfPad
                )
                rawMatches.append(contentsOf: batchMatches)
                cursor = end
            }
        }

        let merged = VLMVideoSearchEngine.mergeAdjacentMatches(rawMatches, gapThreshold: 3.5)
        var thumbs: [UUID: Data] = [:]
        for match in merged {
            if let jpeg = frameJPEGsByKey[frameKey(path: match.sourcePath, ts: match.timestamp)] {
                thumbs[match.id] = jpeg
            }
        }
        onProgress?(1.0, "검색 완료 · \(merged.count)개 장면 발견")
        return SearchOutput(matches: merged, thumbnailsJPEG: thumbs)
    }

    // MARK: - 이미지 헬퍼

    static func jpegData(from nsImage: NSImage, maxDimension: CGFloat = 384, quality: CGFloat = 0.8) -> Data? {
        guard let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return jpegData(from: cg, maxDimension: maxDimension, quality: quality)
    }

    static func jpegData(from cgImage: CGImage, maxDimension: CGFloat = 512, quality: CGFloat = 0.75) -> Data? {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        let scale = min(1.0, maxDimension / max(1, max(w, h)))
        let targetW = max(1, Int((w * scale).rounded()))
        let targetH = max(1, Int((h * scale).rounded()))

        let rep: NSBitmapImageRep
        if scale < 0.99,
           let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ) {
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            if let resized = ctx.makeImage() {
                rep = NSBitmapImageRep(cgImage: resized)
            } else {
                rep = NSBitmapImageRep(cgImage: cgImage)
            }
        } else {
            rep = NSBitmapImageRep(cgImage: cgImage)
        }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
    }

    private static func copyFrame(generator: AVAssetImageGenerator, at time: CMTime) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            generator.generateCGImageAsynchronously(for: time) { cgImage, _, error in
                if let cgImage {
                    continuation.resume(returning: cgImage)
                } else {
                    continuation.resume(throwing: error ?? NSError(domain: "VLMVideoSearchService", code: -1))
                }
            }
        }
    }

    private static func frameKey(path: String, ts: TimeInterval) -> String {
        "\(path)|\(Int((ts * 10).rounded()))"
    }
}
