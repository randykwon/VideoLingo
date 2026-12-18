import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
import VideoLingoCore

/// 원본 영상을 샷 카드로 색인합니다. 화면 설명은 비전 LLM(이미지를 읽는 모델)에 맡기고,
/// 그런 모델이 없거나 실패하면 Apple Vision 분류·얼굴 수·밝기로 채웁니다.
enum FootageIndexService {
    /// 비전 LLM에 한 번에 보내는 샷 수입니다(이미지 4장).
    static let batchSize = 4

    static func visionClient(for llm: ResolvedAIEditLLM?, modelOverride: String) -> (client: ExternalLLMClient, label: String)? {
        guard let llm else { return nil }
        let name = modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        var config = llm.configuration
        if !name.isEmpty, let custom = ExternalLLMClient.Configuration(endpoint: llm.configuration.endpoint.absoluteString,
                                                                       model: name, apiKey: llm.configuration.apiKey) {
            config = custom
        }
        return (ExternalLLMClient(configuration: config, timeout: 240, maxAttempts: 1), name.isEmpty ? llm.displayLabel : name)
    }

    static func build(
        project: VideoEditProject,
        vision: (client: ExternalLLMClient, label: String)?,
        status: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> FootageIndex {
        let cuesBySource = FootageIndexer.sourceCues(for: project)
        var seen = Set<String>()
        let sources = project.clips.filter { seen.insert($0.sourcePath).inserted }
        var cards: [ShotCard] = []
        var durations: [String: TimeInterval] = [:]
        for source in sources {
            durations[source.sourcePath] = source.sourceDuration
            cards += FootageIndexer.cards(sourcePath: source.sourcePath, duration: source.sourceDuration,
                                          cues: cuesBySource[source.sourcePath] ?? [], firstID: cards.count + 1)
        }

        var visionLabel = "Apple Vision"
        var visionError: String?
        var useVision = vision != nil
        for batchStart in stride(from: 0, to: cards.count, by: batchSize) {
            try Task.checkCancellation()
            let batch = Array(cards[batchStart..<min(cards.count, batchStart + batchSize)])
            await status("샷 색인 \(min(cards.count, batchStart + batch.count))/\(cards.count) · 화면 보는 중…")
            var sheets: [Data] = []
            for (offset, card) in batch.enumerated() {
                let url = URL(fileURLWithPath: card.sourcePath)
                var frames: [CGImage] = []
                for time in FootageIndexer.sampleTimes(for: card) {
                    if let frame = await VideoEditSignalAnalyzer.extractFrame(url: url, maxDimension: 384, at: time) { frames.append(frame) }
                }
                // 비전 LLM이 없어도 쓸 수 있게 Apple Vision 값부터 채웁니다.
                if let middle = frames.count > 1 ? frames[frames.count / 2] : frames.first {
                    let local = localDescription(middle)
                    let i = batchStart + offset
                    cards[i].visual = local.visual
                    cards[i].tags = local.tags
                    cards[i].people = local.people
                    cards[i].shot = local.shot
                    cards[i].quality = local.quality
                }
                sheets.append(contactSheet(frames) ?? Data())
            }
            guard useVision, let vision, sheets.contains(where: { !$0.isEmpty }) else { continue }
            await status("샷 색인 \(min(cards.count, batchStart + batch.count))/\(cards.count) · \(vision.label)가 화면 설명 중…")
            let prompt = FootageIndexer.visionPrompt(cards: batch)
            do {
                let raw = try await vision.client.completeWithImages(instructions: prompt.system, prompt: prompt.user,
                                                                     jpegImages: sheets, maximumTokens: 1400,
                                                                     schema: FootageIndexer.visionSchema)
                let described = FootageIndexer.parseVision(raw, count: batch.count)
                if described.isEmpty && batchStart == 0 {
                    throw VideoLingoError.modelUnavailable("화면 설명을 읽지 못했습니다")
                }
                for (n, shot) in described {
                    let i = batchStart + n - 1
                    cards[i].visual = shot.visual
                    if !shot.shot.isEmpty { cards[i].shot = shot.shot }
                    cards[i].people = shot.people
                    cards[i].quality = shot.quality
                    cards[i].tags = shot.tags
                }
                visionLabel = vision.label + " (비전 LLM)"
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 이미지를 못 읽는 모델이면 이후로는 Apple Vision만 씁니다.
                useVision = false
                visionError = error.localizedDescription
            }
        }
        if let visionError, !visionLabel.contains("비전 LLM") {
            visionLabel = "Apple Vision (비전 LLM 사용 못 함: \(visionError.prefix(80)))"
        }
        return FootageIndex(cards: cards, visionLabel: visionLabel, sourceDurations: durations)
    }

    /// B-Roll 자료 하나를 비전 LLM으로 설명합니다.
    static func describeAsset(_ asset: MediaBinAsset, client: ExternalLLMClient) async -> String? {
        let url = asset.sourceURL
        var frames: [CGImage] = []
        let times = asset.isImage ? [0.0] : [0.2, 0.5, 0.8].map { asset.inPoint + (asset.outPoint - asset.inPoint) * $0 }
        for time in times {
            if let frame = await VideoEditSignalAnalyzer.extractFrame(url: url, maxDimension: 384, at: time) { frames.append(frame) }
        }
        guard let sheet = contactSheet(frames) else { return nil }
        let card = ShotCard(id: 1, sourcePath: asset.sourcePath, start: 0, end: asset.duration)
        let prompt = FootageIndexer.visionPrompt(cards: [card])
        guard let raw = try? await client.completeWithImages(instructions: prompt.system, prompt: prompt.user, jpegImages: [sheet],
                                                             maximumTokens: 600, schema: FootageIndexer.visionSchema),
              let shot = FootageIndexer.parseVision(raw, count: 1)[1] else { return nil }
        return ([shot.visual] + shot.tags).joined(separator: " · ")
    }

    // MARK: 로컬 분석

    static func localDescription(_ image: CGImage) -> (visual: String, tags: [String], people: Int, shot: String, quality: String) {
        let classified = VideoEditSignalAnalyzer.shared.classifySceneFrame(image)
        let faces = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([faces])
        let found = faces.results ?? []
        let largest = found.map { Double($0.boundingBox.width * $0.boundingBox.height) }.max() ?? 0
        let shot = found.isEmpty ? "" : MulticamFraming.classify(largestFaceArea: largest, faceCount: found.count).rawValue
        let luma = averageLuma(image)
        let quality = luma < 0.04 ? "black" : (luma < 0.12 ? "dark" : "ok")
        return (classified.description, Array(classified.tags.prefix(6)), found.count, shot, quality)
    }

    static func averageLuma(_ image: CGImage) -> Double {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return 0.5 }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
    }

    /// 프레임들을 가로로 이어 붙인 JPEG(높이 216px)입니다.
    static func contactSheet(_ frames: [CGImage]) -> Data? {
        guard !frames.isEmpty else { return nil }
        let height = 216.0
        let widths = frames.map { Double($0.width) / Double(max(1, $0.height)) * height }
        let total = widths.reduce(0, +) + Double(frames.count - 1) * 4
        guard let context = CGContext(data: nil, width: Int(total), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: total, height: height))
        var x = 0.0
        for (frame, width) in zip(frames, widths) {
            context.draw(frame, in: CGRect(x: x, y: 0, width: width, height: height))
            x += width + 4
        }
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
