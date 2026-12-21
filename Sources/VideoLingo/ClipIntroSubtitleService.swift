import AVFoundation
import CoreGraphics
import Foundation
import VideoLingoCore
import Vision

/// 타임라인의 각 클립 화면을 Apple Vision으로 분석하고, LLM으로 테마별 클립 소개 자막을 생성하는 서비스입니다.
actor ClipIntroSubtitleService {
    static let shared = ClipIntroSubtitleService()

    struct GenerationOutcome: Sendable {
        let track: EditableSubtitleTrack
        let usedLLM: Bool
        let engineLabel: String
        let fallbackReason: String?
    }

    /// 타임라인 클립들의 화면을 분석하고 선택한 테마에 맞는 클립 소개 자막 트랙을 생성합니다.
    func generate(
        project: VideoEditProject,
        theme: ClipIntroSubtitleTheme,
        displayDuration: TimeInterval,
        positionZone: ClipIntroPositionZone,
        customInstruction: String,
        language: String,
        llm: ResolvedAIEditLLM?,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> GenerationOutcome {
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        guard !placements.isEmpty else {
            throw VideoLingoError.modelUnavailable("소개 자막을 생성할 타임라인 클립이 없습니다.")
        }

        // 기존 대화 자막 트랙(소개 자막 트랙 제외)에서 각 클립 구간의 대사 미리보기를 추출합니다.
        let dialogueTrack = project.subtitleTracks.first {
            !$0.name.hasPrefix(ClipIntroSubtitleEngine.trackNamePrefix) && !$0.cues.isEmpty
        }

        let current = await FootageIndexService.isCurrent(project)
        let shots = current ? project.footageIndex?.timelineCards(for: project) ?? [] : []
        var contexts: [ClipVisualContext] = []
        contexts.reserveCapacity(placements.count)

        for placement in placements {
            try Task.checkCancellation()
            let idx = placement.clipIndex
            onProgress("클립 화면 분석 중 (\(idx + 1)/\(placements.count))…")

            let clip = placement.clip
            let sampleTime = clip.sourceStart + min(clip.trimmedSourceDuration * 0.35, max(0.2, clip.trimmedSourceDuration - 0.1))
            var seen = Set<String>()
            let indexed = shots.lazy.filter { $0.start < placement.timelineEnd && $0.end > placement.timelineStart }
                .flatMap { $0.card.screenSamples ?? [] }.map(\.text).filter { seen.insert($0).inserted }.prefix(5)
            let words = Array(indexed)
            let analysis = await analyzeClipFrame(url: clip.sourceURL, at: sampleTime, needsOCR: words.isEmpty)

            let dialogueSnippet: String = {
                guard let track = dialogueTrack else { return "" }
                let overlapping = track.cues.filter {
                    $0.endTime > placement.timelineStart && $0.startTime < placement.timelineEnd
                }
                let joined = overlapping.prefix(2).map(\.text).joined(separator: " ")
                return String(joined.prefix(90))
            }()

            contexts.append(ClipVisualContext(
                clipIndex: idx,
                clipID: clip.id,
                displayName: clip.displayName,
                timelineStart: placement.timelineStart,
                timelineEnd: placement.timelineEnd,
                visualTags: analysis.tags,
                recognizedScreenText: words.isEmpty ? analysis.screenText : words,
                faceCount: analysis.faceCount,
                brightnessLabel: analysis.brightnessLabel,
                dialoguePreview: dialogueSnippet
            ))
        }

        // LLM 연결이 있으면 테마별 AI 카피 생성, 실패 시 화면 분석 기반 폴백으로 안전하게 대체합니다.
        if let llm {
            onProgress("AI(\(llm.displayLabel))가 '\(theme.title)' 테마 소개 자막 작성 중…")
            let promptPair = ClipIntroSubtitleEngine.buildPrompt(
                contexts: contexts,
                theme: theme,
                customInstruction: customInstruction,
                language: language
            )
            do {
                let effectiveUser = try await llm.fittedPrompt(system: promptPair.system, user: promptPair.user)
                let client = ExternalLLMClient(configuration: llm.configuration, timeout: 120, maxAttempts: 2)
                let raw = try await client.complete(
                    instructions: promptPair.system,
                    prompt: effectiveUser,
                    maximumTokens: min(llm.maxOutputTokens, 1536)
                )
                let parsed: [ClipIntroSubtitleResult]
                do {
                    parsed = try ClipIntroSubtitleEngine.parse(rawOutput: raw, expectedCount: contexts.count)
                } catch {
                    let repairPrompt = """
                    Your previous output was not valid JSON. Return ONLY valid raw JSON matching:
                    {"intros":[{"clipIndex":0,"text":"...","keywords":["..."]}]}
                    Previous output:
                    \(raw.prefix(2000))
                    """
                    let repaired = try await client.complete(
                        instructions: promptPair.system,
                        prompt: try await llm.fittedPrompt(system: promptPair.system, user: repairPrompt),
                        maximumTokens: min(llm.maxOutputTokens, 1536)
                    )
                    parsed = try ClipIntroSubtitleEngine.parse(rawOutput: repaired, expectedCount: contexts.count)
                }

                let track = ClipIntroSubtitleEngine.buildSubtitleTrack(
                    contexts: contexts,
                    results: parsed,
                    theme: theme,
                    displayDuration: displayDuration,
                    positionZone: positionZone,
                    language: language
                )
                return GenerationOutcome(
                    track: track,
                    usedLLM: true,
                    engineLabel: llm.displayLabel,
                    fallbackReason: nil
                )
            } catch {
                let fallback = ClipIntroSubtitleEngine.fallbackIntros(contexts: contexts, theme: theme)
                let track = ClipIntroSubtitleEngine.buildSubtitleTrack(
                    contexts: contexts,
                    results: fallback,
                    theme: theme,
                    displayDuration: displayDuration,
                    positionZone: positionZone,
                    language: language
                )
                return GenerationOutcome(
                    track: track,
                    usedLLM: false,
                    engineLabel: "화면 비전 폴백",
                    fallbackReason: error.localizedDescription
                )
            }
        } else {
            let fallback = ClipIntroSubtitleEngine.fallbackIntros(contexts: contexts, theme: theme)
            let track = ClipIntroSubtitleEngine.buildSubtitleTrack(
                contexts: contexts,
                results: fallback,
                theme: theme,
                displayDuration: displayDuration,
                positionZone: positionZone,
                language: language
            )
            return GenerationOutcome(
                track: track,
                usedLLM: false,
                engineLabel: "화면 비전 분석",
                fallbackReason: "연결된 LLM이 없어 Apple Vision 화면 분석 기반 기본 소개 자막을 생성했습니다."
            )
        }
    }

    // MARK: - Apple Vision 프레임 분석 (장면 분류 · 얼굴 수 · 화면 텍스트 · 밝기)

    private struct FrameAnalysis {
        var tags: [String] = []
        var screenText: [String] = []
        var faceCount: Int = 0
        var brightnessLabel: String = ""
    }

    private func analyzeClipFrame(url: URL, at seconds: TimeInterval, needsOCR: Bool) async -> FrameAnalysis {
        guard let cgImage = await extractFrame(url: url, at: seconds) else {
            return FrameAnalysis()
        }

        var result = FrameAnalysis()
        result.brightnessLabel = estimateBrightnessLabel(in: cgImage)

        let classifyReq = VNClassifyImageRequest()
        let faceReq = VNDetectFaceRectanglesRequest()
        let textReq = VNRecognizeTextRequest()
        textReq.recognitionLevel = .fast
        textReq.usesLanguageCorrection = false
        textReq.recognitionLanguages = ["ko-KR", "en-US"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform(needsOCR ? [classifyReq, faceReq, textReq] : [classifyReq, faceReq])
        } catch {
            return result
        }

        if let classifications = classifyReq.results {
            var koTags: [String] = []
            for obs in classifications where obs.confidence >= 0.22 {
                if let ko = Self.koreanSceneLabel(for: obs.identifier), !koTags.contains(ko) {
                    koTags.append(ko)
                    if koTags.count >= 5 { break }
                }
            }
            result.tags = koTags
        }

        result.faceCount = faceReq.results?.count ?? 0

        if needsOCR, let textObs = textReq.results {
            var snippets: [String] = []
            for obs in textObs.prefix(5) {
                if let candidate = obs.topCandidates(1).first, candidate.confidence >= 0.45 {
                    let s = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if s.count >= 2 && s.count <= 32 {
                        snippets.append(s)
                    }
                }
            }
            result.screenText = snippets
        }

        return result
    }

    private func extractFrame(url: URL, at seconds: TimeInterval) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 360)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.4, preferredTimescale: 600)
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        return try? await generator.image(at: target).image
    }

    private func estimateBrightnessLabel(in cgImage: CGImage) -> String {
        let width = 32
        let height = 18
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return "" }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var sum: Double = 0
        let count = width * height
        for i in 0..<count {
            let base = i * 4
            let r = Double(pixels[base]) / 255.0
            let g = Double(pixels[base + 1]) / 255.0
            let b = Double(pixels[base + 2]) / 255.0
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        let avg = sum / Double(max(1, count))
        if avg >= 0.62 { return "밝고 화사한 화면" }
        if avg <= 0.28 { return "어둡고 차분한 화면" }
        return "자연스러운 톤의 화면"
    }

    private static func koreanSceneLabel(for identifier: String) -> String? {
        let lower = identifier.lowercased()
        let table: [(String, String)] = [
            ("outdoor", "야외"), ("indoor", "실내"), ("cafe", "카페"), ("coffee", "커피"),
            ("food", "음식"), ("meal", "식사"), ("restaurant", "식당"), ("kitchen", "주방"),
            ("beach", "해변"), ("ocean", "바다"), ("sea", "바다"), ("mountain", "산"),
            ("forest", "숲"), ("nature", "자연"), ("sky", "하늘"), ("sunset", "노을"),
            ("night", "야경"), ("city", "도시"), ("street", "거리"), ("architecture", "건축물"),
            ("car", "자동차"), ("vehicle", "차량"), ("train", "기차"), ("airplane", "비행기"),
            ("computer", "컴퓨터"), ("laptop", "노트북"), ("screen", "화면"), ("monitor", "모니터"),
            ("office", "사무실"), ("desk", "책상"), ("stage", "무대"), ("concert", "공연"),
            ("sport", "스포츠"), ("fitness", "운동"), ("cat", "고양이"), ("dog", "강아지"),
            ("animal", "동물"), ("flower", "꽃"), ("garden", "정원"), ("crowd", "사람들"),
            ("portrait", "인물 클로즈업"), ("text", "문서/화면")
        ]
        for (key, ko) in table where lower.contains(key) {
            return ko
        }
        return nil
    }
}
