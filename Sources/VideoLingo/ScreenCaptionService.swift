import AVFoundation
import Foundation
import Vision
import VideoLingoCore

/// 사용자에게 그대로 보여 줄 까닭입니다.
struct ScreenTextError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// 타임라인 클립의 화면을 일정한 간격으로 찍어 글자를 읽습니다. 모두 이 Mac 안에서 처리합니다.
enum ScreenCaptionService {
    static func recognitionLanguages(for code: String) -> [String] {
        switch code {
        case "ja": ["ja-JP", "en-US"]
        case "zh": ["zh-Hans", "zh-Hant", "en-US"]
        case "ko": ["ko-KR", "en-US"]
        case "en": ["en-US"]
        default: ["ja-JP", "ko-KR", "zh-Hans", "en-US"]
        }
    }

    /// 화면마다 읽은 글자입니다. 화면을 한 장도 찍지 못하면 오류를 냅니다.
    static func read(
        url: URL, times: [Double], step: Double, language: String, region: CGRect? = nil, onFrame: @escaping @Sendable (Int) -> Void
    ) async throws -> [ScreenCaptions.Frame] {
        let asset = AVURLAsset(url: url), tolerance = min(0.2, step / 4)
        var frames: [ScreenCaptions.Frame] = [], waiting = times[...], done = 0
        try await withThrowingTaskGroup(of: ScreenCaptions.Frame?.self) { group in
            func next() {
                guard let time = waiting.popFirst() else { return }
                group.addTask(priority: .utility) {
                    try Task.checkCancellation()
                    var image = await frame(asset, at: time, tolerance: tolerance, size: region == nil ? 1280 : stillSize)
                    if image == nil { image = await PersonRecognitionService.frame(url: url, at: time, exact: true) }
                    guard let image else { return nil }
                    return .init(time: time, lines: recognize(image, at: time, language: language, region: region))
                }
            }
            for _ in 0..<4 { next() }
            while let frame = try await group.next() {
                if let frame { frames.append(frame) }
                done += 1
                onFrame(done)
                next()
            }
        }
        try Task.checkCancellation()
        guard !frames.isEmpty else {
            throw ScreenTextError("‘\(url.lastPathComponent)’의 화면을 읽을 수 없습니다. 파일이 있는지 확인하세요.")
        }
        return frames.sorted { $0.time < $1.time }
    }

    private static let stillSize = 2560.0

    /// 캡처에 쓸 정확한 한 장입니다. 작은 글자도 읽도록 크게 받습니다.
    static func still(url: URL, at time: Double) async -> CGImage? {
        if let image = await frame(AVURLAsset(url: url), at: time, tolerance: 0, size: stillSize) { return image }
        return await PersonRecognitionService.frame(url: url, at: time, exact: true)
    }

    private static func frame(_ asset: AVURLAsset, at time: Double, tolerance: Double, size: Double) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: size, height: size)
        generator.requestedTimeToleranceBefore = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: tolerance, preferredTimescale: 600)
        return try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    }

    /// `region`을 주면 그 안만 읽습니다. 위치는 늘 화면 전체 기준이고 왼쪽 위가 원점입니다.
    @concurrent static func lines(in image: CGImage, at time: Double, language: String, region: CGRect?) async -> [ScreenTextSample] {
        recognize(image, at: time, language: language, region: region)
    }

    private static func recognize(_ image: CGImage, at time: Double, language: String, region: CGRect?) -> [ScreenTextSample] {
        let area = region?.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        guard !area.isEmpty else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = recognitionLanguages(for: language)
        request.automaticallyDetectsLanguage = language == "auto"
        request.usesLanguageCorrection = true
        request.regionOfInterest = CGRect(x: area.minX, y: 1 - area.maxY, width: area.width, height: area.height)
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return [] }
        return (request.results ?? []).compactMap { box in
            guard let best = box.topCandidates(1).first else { return nil }
            let b = box.boundingBox
            return ScreenTextSample(time: time, text: best.string, confidence: best.confidence,
                                    bounds: CGRect(x: area.minX + b.minX * area.width, y: area.minY + (1 - b.maxY) * area.height,
                                                   width: b.width * area.width, height: b.height * area.height))
        }
    }
}
