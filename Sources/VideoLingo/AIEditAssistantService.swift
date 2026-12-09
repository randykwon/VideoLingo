import AVFoundation
import Foundation
import VideoLingoCore
import Vision

// MARK: - 편집용 AI LLM 연결 설정

/// AI 자동 편집에서 사용할 LLM 백엔드 선택 모드입니다.
enum AIEditLLMMode: String, CaseIterable, Identifiable, Sendable {
    /// 앱 번역 설정(외부 LLM 서버 → 자체 llama-server → 로컬 Ollama 순)을 자동으로 공유합니다.
    case inheritApp
    /// 편집 전용 OpenAI 호환 API(OpenAI · Gemini · OpenRouter · Ollama · LM Studio 등)를 직접 지정합니다.
    case customEndpoint

    var id: String { rawValue }

    var title: String {
        switch self {
        case .inheritApp: "앱 LLM 설정 자동 공유"
        case .customEndpoint: "편집 전용 LLM 직접 지정"
        }
    }
}

struct AIEditLLMPreference: Sendable, Equatable {
    var mode: AIEditLLMMode
    var customEndpoint: String
    var customModel: String
    var customAPIKey: String

    static func load() -> AIEditLLMPreference {
        let defaults = UserDefaults.standard
        let mode = AIEditLLMMode(rawValue: defaults.string(forKey: "aiEdit.llmMode") ?? "") ?? .inheritApp
        return AIEditLLMPreference(
            mode: mode,
            customEndpoint: defaults.string(forKey: "aiEdit.customEndpoint") ?? "https://api.openai.com/v1",
            customModel: defaults.string(forKey: "aiEdit.customModel") ?? "gpt-4o-mini",
            customAPIKey: defaults.string(forKey: "aiEdit.customAPIKey") ?? ""
        )
    }

    func save() {
        let defaults = UserDefaults.standard
        defaults.set(mode.rawValue, forKey: "aiEdit.llmMode")
        defaults.set(customEndpoint, forKey: "aiEdit.customEndpoint")
        defaults.set(customModel, forKey: "aiEdit.customModel")
        defaults.set(customAPIKey, forKey: "aiEdit.customAPIKey")
    }
}

// MARK: - 오디오 무음 · 장면 전환 · Apple Vision 얼굴 프레이밍 분석기

actor VideoEditSignalAnalyzer {
    static let shared = VideoEditSignalAnalyzer()

    private var memoryCache: [String: VideoEditSignalProfile] = [:]

    /// 원본 영상의 무음 구간(FFmpeg `silencedetect`)과 선택적 얼굴 프레이밍 중심점을 분석하고 캐시합니다.
    func analyze(
        url: URL,
        duration: TimeInterval,
        noiseDB: Double = -35,
        minSilenceDuration: TimeInterval = 0.5,
        includeFaceFraming: Bool = false,
        forceRefresh: Bool = false,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> VideoEditSignalProfile {
        let standardized = url.standardizedFileURL
        let cacheKey = "\(standardized.path)|\(Int(noiseDB.rounded()))|\(Int((minSilenceDuration * 10).rounded()))"

        if !forceRefresh, var cached = memoryCache[cacheKey] {
            if includeFaceFraming && cached.detectedFaceFocusX == nil {
                onStatus?("Apple Vision으로 화자 얼굴 중심을 분석하는 중…")
                cached.detectedFaceFocusX = await detectFaceFocusX(url: standardized, range: 0...max(1, duration))
                memoryCache[cacheKey] = cached
            }
            return cached
        }

        // 1) FFmpeg silencedetect (오디오 전용 스트림으로 초고속 스캔)
        onStatus?("FFmpeg로 오디오 무음 구간을 분석하는 중…")
        let silences = try await detectSilences(
            url: standardized,
            duration: duration,
            noiseDB: noiseDB,
            minDuration: minSilenceDuration
        )
        try Task.checkCancellation()

        // 2) 선택적 Apple Vision 얼굴 프레이밍 분석
        var faceFocusX: Double? = nil
        if includeFaceFraming {
            onStatus?("Apple Vision으로 화자 얼굴 중심을 분석하는 중…")
            faceFocusX = await detectFaceFocusX(url: standardized, range: 0...max(1, duration))
        }

        let profile = VideoEditSignalProfile(
            sourcePath: standardized.path(percentEncoded: false),
            duration: duration,
            silences: silences,
            sceneCuts: [],
            detectedFaceFocusX: faceFocusX,
            analyzedAt: .now
        )
        memoryCache[cacheKey] = profile
        return profile
    }

    /// 지정된 구간(예: 숏폼 하이라이트 구간)에서 Apple Vision 얼굴 감지로 최적의 가로 크롭 중심(0.0~1.0)을 계산합니다.
    func detectFaceFocusX(url: URL, range: ClosedRange<TimeInterval>) async -> Double? {
        let span = max(0.5, range.upperBound - range.lowerBound)
        let sampleCount = 6
        let sampleTimes: [TimeInterval] = (0..<sampleCount).map { idx in
            let fraction = (Double(idx) + 0.5) / Double(sampleCount)
            return range.lowerBound + span * fraction
        }

        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.4, preferredTimescale: 600)

        var centers: [Double] = []
        for t in sampleTimes {
            if Task.isCancelled { return nil }
            let cmTime = CMTime(seconds: t, preferredTimescale: 600)
            guard let cgImage = try? await generator.image(at: cmTime).image else { continue }
            if let faceX = detectPrimaryFaceCenterX(in: cgImage) {
                centers.append(faceX)
            }
        }

        guard !centers.isEmpty else { return nil }
        let sorted = centers.sorted()
        let median = sorted[sorted.count / 2]
        return min(0.85, max(0.15, median))
    }

    private func detectPrimaryFaceCenterX(in cgImage: CGImage) -> Double? {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            guard let observations = request.results, !observations.isEmpty else { return nil }
            // 가장 크고 선명한 대표 얼굴(화자)을 선택합니다.
            let largest = observations.max {
                ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
            }
            guard let box = largest?.boundingBox else { return nil }
            return Double(box.midX)
        } catch {
            return nil
        }
    }

    private func detectSilences(
        url: URL,
        duration: TimeInterval,
        noiseDB: Double,
        minDuration: TimeInterval
    ) async throws -> [DetectedSilenceRange] {
        guard let ffmpegURL = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("무음 분석에 FFmpeg가 필요합니다 (`brew install ffmpeg`).")
        }

        let args = [
            "-hide_banner",
            "-nostats",
            "-i", url.path(percentEncoded: false),
            "-vn",
            "-af", String(format: "silencedetect=noise=%.0fdB:d=%.2f", noiseDB, max(0.2, minDuration)),
            "-f", "null",
            "-"
        ]
        let stderr = try await runProcessCaptureStderr(executable: ffmpegURL, arguments: args)
        return VideoEditSignalParser.parseSilences(from: stderr, totalDuration: duration)
    }

    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var proc: Process?

        func set(_ process: Process) {
            lock.withLock { proc = process }
        }

        func terminateIfRunning() {
            let p = lock.withLock { proc }
            if let p, p.isRunning { p.terminate() }
        }
    }

    private final class DataBufferBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.withLock { data.append(chunk) }
        }

        func snapshot(appending remaining: Data) -> Data {
            lock.withLock {
                if !remaining.isEmpty { data.append(remaining) }
                return data
            }
        }
    }

    private func runProcessCaptureStderr(executable: URL, arguments: [String]) async throws -> String {
        let holder = ProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let stderrPipe = Pipe()
                process.standardOutput = FileHandle.nullDevice
                process.standardError = stderrPipe
                holder.set(process)

                let buffer = DataBufferBox()
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    buffer.append(handle.availableData)
                }

                process.terminationHandler = { proc in
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    let remaining = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    let fullData = buffer.snapshot(appending: remaining)
                    let text = String(data: fullData, encoding: .utf8) ?? ""
                    if proc.terminationReason == .uncaughtSignal || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(returning: text)
                    }
                }

                do {
                    try process.run()
                } catch {
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            holder.terminateIfRunning()
        }
    }
}

// MARK: - LLM 자동 편집 플래너 서비스

struct ResolvedAIEditLLM: Sendable {
    let configuration: ExternalLLMClient.Configuration
    let displayLabel: String
}

actor AIEditPlannerService {
    static let shared = AIEditPlannerService()

    /// 현재 설정에 따라 편집에 사용할 LLM 클라이언트를 자동으로 결정합니다.
    @MainActor
    static func resolveLLM(
        preference: AIEditLLMPreference,
        appModel: AppModel
    ) async throws -> ResolvedAIEditLLM {
        // 1) 편집 전용 LLM 직접 지정
        if preference.mode == .customEndpoint {
            guard let config = ExternalLLMClient.Configuration(
                endpoint: preference.customEndpoint,
                model: preference.customModel,
                apiKey: preference.customAPIKey
            ) else {
                throw VideoLingoError.modelUnavailable("편집 전용 LLM 설정에서 API 주소와 모델 이름을 모두 입력해주세요.")
            }
            return ResolvedAIEditLLM(configuration: config, displayLabel: preference.customModel)
        }

        // 2) 앱 외부 LLM 서버 설정이 있으면 우선 사용 (Ollama / LM Studio / OpenAI 호환)
        let appEndpoint = appModel.externalServerEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let appServerModel = appModel.externalServerModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !appEndpoint.isEmpty && !appServerModel.isEmpty {
            let keychainKey = APIKeyStore.read(.externalOpenAI)
            let effectiveKey = keychainKey.isEmpty ? appModel.externalServerAPIKey : keychainKey
            if let config = ExternalLLMClient.Configuration(
                endpoint: appEndpoint,
                model: appServerModel,
                apiKey: effectiveKey
            ) {
                return ResolvedAIEditLLM(configuration: config, displayLabel: appServerModel)
            }
        }

        // 3) 앱 내장 Managed llama-server에 설치된 모델이 있으면 자동 기동 후 사용
        let manager = ManagedRuntimeManager.shared
        if let selected = manager.selected(.translation), manager.store.installed(selected) {
            try await manager.ensureReady(.translation)
            let auth = manager.authorization(for: .translation)
            let endpoint = ManagedRuntimeRole.translation.baseURL.appending(path: "v1").absoluteString
            if let config = ExternalLLMClient.Configuration(
                endpoint: endpoint,
                model: selected.name,
                apiKey: auth
            ) {
                return ResolvedAIEditLLM(configuration: config, displayLabel: "\(selected.name) (로컬)")
            }
        }

        // 4) 로컬 Ollama 자동 탐색 (http://127.0.0.1:11434)
        if let models = try? await ExternalLLMClient.fetchAvailableModels(endpoint: "http://127.0.0.1:11434", apiKey: nil),
           let firstModel = models.first,
           let config = ExternalLLMClient.Configuration(endpoint: "http://127.0.0.1:11434", model: firstModel, apiKey: nil) {
            return ResolvedAIEditLLM(configuration: config, displayLabel: "\(firstModel) (Ollama)")
        }

        throw VideoLingoError.modelUnavailable(
            "AI 편집에 사용할 LLM이 아직 연결되지 않았습니다. 상단 설정(⚙)에서 OpenAI·Ollama·LM Studio 주소를 입력하거나, 자체 모델 관리에서 GGUF 모델을 설치해주세요. (참고: '무음·공백 자동 컷'은 LLM 없이 즉시 실행할 수 있습니다.)"
        )
    }

    /// LLM에 타임라인·대본·오디오 분석 정보를 전달해 구조화된 `AIEditPlan`을 생성합니다.
    func generatePlan(
        project: VideoEditProject,
        signals: VideoEditSignalProfile?,
        recipe: AIEditRecipe?,
        userInstruction: String,
        targetDurationSeconds: TimeInterval?,
        llm: ResolvedAIEditLLM
    ) async throws -> AIEditPlan {
        let promptPair = AIEditPromptBuilder.buildPrompt(
            project: project,
            signals: signals,
            recipe: recipe,
            userInstruction: userInstruction,
            targetDurationSeconds: targetDurationSeconds
        )
        let client = ExternalLLMClient(configuration: llm.configuration, timeout: 180, maxAttempts: 2)
        let rawResponse = try await client.complete(
            instructions: promptPair.system,
            prompt: promptPair.user,
            maximumTokens: 4096
        )

        do {
            return try AIEditPlanParser.parse(
                rawOutput: rawResponse,
                project: project,
                detectedFaceFocusX: signals?.detectedFaceFocusX,
                engineLabel: llm.displayLabel
            )
        } catch {
            // 1회 JSON 복구 재요청
            let repairPrompt = """
            Your previous response could not be parsed as valid JSON.
            Return ONLY the corrected raw JSON object matching the exact schema, with no markdown fences and no extra text.
            Previous output:
            \(rawResponse.prefix(3500))
            """
            let repairedResponse = try await client.complete(
                instructions: promptPair.system,
                prompt: repairPrompt,
                maximumTokens: 4096
            )
            return try AIEditPlanParser.parse(
                rawOutput: repairedResponse,
                project: project,
                detectedFaceFocusX: signals?.detectedFaceFocusX,
                engineLabel: llm.displayLabel
            )
        }
    }
}
