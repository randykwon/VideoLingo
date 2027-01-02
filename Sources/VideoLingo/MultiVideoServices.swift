import AppKit
import AVFoundation
import CryptoKit
import Foundation
import VideoLingoCore
import Vision

// MARK: - Phase A: 백그라운드 720p 경량 프록시 생성기 (EditorProxyManager)

actor EditorProxyManager {
    static let shared = EditorProxyManager()

    private let cacheDirectory: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appending(path: "VAutoLang/EditorProxies", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private var activeTasks: [String: Task<URL, Error>] = [:]

    /// 원본 영상에 대응하는 캐시된 720p H.264 VideoToolbox 프록시 URL이 이미 있으면 즉시 반환합니다.
    func existingProxyURL(for sourceURL: URL) -> URL? {
        let target = proxyFileURL(for: sourceURL)
        if FileManager.default.fileExists(atPath: target.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: target.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 10_000 {
            return target
        }
        return nil
    }

    /// 4K / hev1 / MKV / 멀티캠 소스용 720p H.264 경량 프록시를 백그라운드에서 생성합니다.
    /// 이미 캐시되어 있으면 즉시 반환하고, 최종 내보내기 시에는 항상 원본 파일로 자동 치환됩니다.
    func generateProxy(
        for sourceURL: URL,
        duration: TimeInterval,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let standardized = sourceURL.standardizedFileURL
        if let existing = existingProxyURL(for: standardized) {
            onProgress?(1.0)
            return existing
        }

        let key = standardized.path
        if let running = activeTasks[key] {
            return try await running.value
        }

        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("프록시 생성에 FFmpeg가 필요합니다 (`brew install ffmpeg`).")
        }

        let destination = proxyFileURL(for: standardized)
        let tempDest = destination.deletingPathExtension().appendingPathExtension("tmp.mp4")

        let task = Task<URL, Error> {
            try? FileManager.default.removeItem(at: tempDest)
            let args: [String] = [
                "-y", "-hide_banner", "-v", "error",
                "-progress", "pipe:1", "-nostats",
                "-i", standardized.path(percentEncoded: false),
                "-map", "0:v:0",
                "-map", "0:a:0?",
                "-vf", "scale='min(1280,iw)':-2",
                "-c:v", "h264_videotoolbox",
                "-b:v", "3200k",
                "-pix_fmt", "yuv420p",
                "-g", "30",
                "-c:a", "aac_at",
                "-b:a", "128k",
                "-movflags", "+faststart",
                tempDest.path(percentEncoded: false)
            ]
            try await Self.runFFmpegWithProgress(
                executable: ffmpeg,
                arguments: args,
                totalDuration: max(1.0, duration),
                onProgress: onProgress
            )
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tempDest, to: destination)
            onProgress?(1.0)
            return destination
        }

        activeTasks[key] = task
        defer { activeTasks[key] = nil }
        return try await task.value
    }

    private func proxyFileURL(for sourceURL: URL) -> URL {
        let path = sourceURL.standardizedFileURL.path
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let fingerprint = "\(path)|\(size)|\(Int(mtime))"
        let digest = SHA256.hash(data: Data(fingerprint.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appending(path: "proxy-\(digest).mp4")
    }

    private final class ProcessHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var proc: Process?
        func set(_ p: Process) { lock.withLock { proc = p } }
        func terminateIfRunning() {
            if let p = lock.withLock({ proc }), p.isRunning { p.terminate() }
        }
    }

    private final class LineBufferBox: @unchecked Sendable {
        private let lock = NSLock()
        private var remainder = ""
        func ingest(_ data: Data) -> [String] {
            guard let chunk = String(data: data, encoding: .utf8), !chunk.isEmpty else { return [] }
            return lock.withLock {
                remainder.append(chunk)
                let parts = remainder.components(separatedBy: .newlines)
                if parts.count > 1 {
                    remainder = parts.last ?? ""
                    return Array(parts.dropLast())
                }
                return []
            }
        }
    }

    private final class ErrorText: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        /// 손상된 영상은 오류를 끝없이 쏟아 낼 수 있어 마지막 부분만 남깁니다.
        func append(_ chunk: Data) { lock.withLock { data = (data + chunk).suffix(16_384) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) } }
    }

    static func runFFmpegWithProgress(
        executable: URL,
        arguments: [String],
        totalDuration: TimeInterval,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        let holder = ProcessHolder()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                holder.set(process)

                let lineBox = LineBufferBox()
                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    for line in lineBox.ingest(data) {
                        if let parsed = VideoFormatProgressParser.parse(lines: line, totalDuration: totalDuration) {
                            onProgress?(min(0.99, max(0, parsed.fraction)))
                        }
                    }
                }

                // 오류를 바로바로 읽지 않으면 파이프가 가득 차 FFmpeg가 영영 멈춥니다.
                let errors = ErrorText()
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty { handle.readabilityHandler = nil } else { errors.append(data) }
                }

                process.terminationHandler = { proc in
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    errors.append(stderrPipe.fileHandleForReading.readDataToEndOfFile())
                    if proc.terminationStatus == 0 {
                        continuation.resume()
                    } else if proc.terminationReason == .uncaughtSignal || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        let msg = FFmpegErrorText.brief(errors.text)
                        continuation.resume(throwing: VideoLingoError.modelUnavailable("프록시 생성 실패: \(msg.isEmpty ? "exit \(proc.terminationStatus)" : msg)"))
                    }
                }

                do {
                    try process.run()
                } catch {
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            holder.terminateIfRunning()
        }
    }
}

// MARK: - Phase A/D: 미디어 빈 메타데이터 · 썸네일 · Apple Vision 태깅 인덱서

enum MediaBinIndexerService {

    /// 영상 또는 이미지 파일의 메타데이터(길이·해상도·코덱)와 기존 프록시·사이드카 자막을 빠르게 스캔해 `MediaBinAsset`을 만듭니다.
    static func inspectAsset(url: URL, preferredRole: MediaBinAssetRole? = nil) async -> MediaBinAsset {
        let standardized = url.standardizedFileURL
        let path = standardized.path(percentEncoded: false)
        let ext = standardized.pathExtension.lowercased()
        let isImage = ["png", "jpg", "jpeg", "webp", "heic", "tiff"].contains(ext)

        if isImage {
            var w = 1920
            var h = 1080
            if let img = NSImage(contentsOf: standardized) {
                w = max(2, Int(img.size.width.rounded()))
                h = max(2, Int(img.size.height.rounded()))
            }
            return MediaBinAsset(
                sourcePath: path,
                role: preferredRole ?? .graphic,
                duration: 5.0,
                width: w,
                height: h,
                codecName: ext.uppercased(),
                isImage: true
            )
        }

        var duration: TimeInterval = 5.0
        var width = 1920
        var height = 1080
        var codecName = ""

        let asset = AVURLAsset(url: standardized)
        if let loadedDur = try? await asset.load(.duration), loadedDur.seconds.isFinite, loadedDur.seconds > 0.2 {
            duration = loadedDur.seconds
        }
        if let vTrack = (try? await asset.loadTracks(withMediaType: .video))?.first {
            if let natSize = try? await vTrack.load(.naturalSize),
               let transform = try? await vTrack.load(.preferredTransform) {
                let t = natSize.applying(transform)
                let tw = Int(abs(t.width).rounded())
                let th = Int(abs(t.height).rounded())
                if tw > 0 && th > 0 {
                    width = tw
                    height = th
                }
            }
        }

        if let inspected = await VideoCompatibilityInspector.shared.inspect(url: standardized) {
            if inspected.info.duration.isFinite && inspected.info.duration > 0.2 {
                duration = inspected.info.duration
            }
            if inspected.info.width > 0 && inspected.info.height > 0 {
                width = inspected.info.width
                height = inspected.info.height
            }
            if !inspected.info.codecName.isEmpty {
                codecName = inspected.info.codecName
                if !inspected.info.codecTagString.isEmpty {
                    codecName += " (\(inspected.info.codecTagString))"
                }
            }
        }

        let existingProxy = await EditorProxyManager.shared.existingProxyURL(for: standardized)?.path(percentEncoded: false)
        let sidecarSummary = readSidecarSubtitleSummary(near: standardized)
        let autoRole: MediaBinAssetRole = preferredRole ?? (sidecarSummary.isEmpty ? .bRoll : .aRoll)

        return MediaBinAsset(
            sourcePath: path,
            role: autoRole,
            duration: duration,
            width: width,
            height: height,
            codecName: codecName,
            isImage: false,
            proxyPath: existingProxy,
            transcriptSummary: sidecarSummary
        )
    }

    /// 미디어 빈 카드용 경량 썸네일을 생성합니다.
    nonisolated static func generateThumbnail(for asset: MediaBinAsset) async -> NSImage? {
        let targetURL = asset.proxyURL ?? asset.sourceURL
        if asset.isImage {
            return NSImage(contentsOf: asset.sourceURL)
        }
        let avAsset = AVURLAsset(url: targetURL)
        let generator = AVAssetImageGenerator(asset: avAsset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 136)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1.0, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)
        let sampleTime = CMTime(seconds: min(max(0.2, asset.duration * 0.15), max(0.2, asset.duration - 0.1)), preferredTimescale: 600)
        if let cg = try? await generator.image(at: sampleTime).image {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return nil
    }

    /// Phase D: Apple Vision으로 미디어 빈 에셋의 대표 프레임(최대 3장)을 분석해
    /// 시맨틱 장면 태그(`visualTags`)와 A-Roll/B-Roll 자동 분류를 수행합니다.
    nonisolated static func indexAssetWithVision(_ asset: MediaBinAsset) async -> (tags: [String], suggestedRole: MediaBinAssetRole, faceProminence: Double, samples: [ScreenTextSample]) {
        if asset.isImage {
            guard let nsImg = NSImage(contentsOf: asset.sourceURL),
                  let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return ([], .graphic, 0, [])
            }
            let (tags, faceArea) = classifyCGImage(cg)
            return (tags, .graphic, faceArea, FootageIndexService.recognizeText(cg, at: 0))
        }

        let targetURL = asset.proxyURL ?? asset.sourceURL
        let avAsset = AVURLAsset(url: targetURL)
        let generator = AVAssetImageGenerator(asset: avAsset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 360)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1.0, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)

        let fractions: [Double] = [0.15, 0.5, 0.82]
        var tagScores: [String: Float] = [:]
        var faceAreaTotal: Double = 0
        var sampledFrames = 0
        var samples: [ScreenTextSample] = []

        for frac in fractions {
            let t = CMTime(seconds: max(0.1, asset.duration * frac), preferredTimescale: 600)
            guard !Task.isCancelled else { break }
            guard let frame = try? await generator.image(at: t) else { continue }
            let cg = frame.image
            samples += FootageIndexService.recognizeText(cg, at: frame.actualTime.seconds)
            sampledFrames += 1
            let (tags, faceArea) = classifyCGImage(cg)
            faceAreaTotal += faceArea
            for (rank, tag) in tags.enumerated() {
                tagScores[tag, default: 0] += Float(max(1, 6 - rank))
            }
        }

        let topTags = tagScores
            .sorted { $0.value > $1.value }
            .prefix(6)
            .map(\.key)
        let avgFaceArea = sampledFrames > 0 ? faceAreaTotal / Double(sampledFrames) : 0

        // 화면에서 뚜렷한 인물 얼굴이 꾸준히 잡히거나 자막 대본이 있으면 A-Roll, 아니면 B-Roll로 추천
        let suggestedRole: MediaBinAssetRole
        if asset.role == .multicam {
            suggestedRole = .multicam
        } else if !asset.transcriptSummary.isEmpty || avgFaceArea >= 0.035 {
            suggestedRole = .aRoll
        } else {
            suggestedRole = .bRoll
        }
        return (topTags, suggestedRole, avgFaceArea, samples)
    }

    private nonisolated static func classifyCGImage(_ cgImage: CGImage) -> (tags: [String], faceArea: Double) {
        let classifyReq = VNClassifyImageRequest()
        let faceReq = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([classifyReq, faceReq])
        } catch {
            return ([], 0)
        }

        let tags = (classifyReq.results ?? [])
            .filter { $0.confidence >= 0.25 }
            .prefix(5)
            .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }

        let faceArea = (faceReq.results ?? [])
            .map { Double($0.boundingBox.width * $0.boundingBox.height) }
            .max() ?? 0

        return (Array(tags), faceArea)
    }

    /// 원본 영상 옆에 동일 이름의 `.srt` 또는 `.vtt` 파일이 있으면 대본 요약 텍스트를 자동 추출합니다.
    private static func readSidecarSubtitleSummary(near videoURL: URL) -> String {
        let base = videoURL.deletingPathExtension()
        let candidates = [
            base.appendingPathExtension("ko.srt"),
            base.appendingPathExtension("srt"),
            base.appendingPathExtension("vtt")
        ]
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            if let text = try? String(contentsOf: candidate, encoding: .utf8) {
                let cues = SubtitleParser.parse(text)
                if !cues.isEmpty {
                    let joined = cues.prefix(24).map(\.text).joined(separator: " ")
                    return String(joined.prefix(400))
                }
            }
        }
        return ""
    }
}

// MARK: - Phase C: 멀티캠 오디오 파형 자동 동기화 & AI SmartSwitch 분석기

enum MulticamSyncService {

    /// 각 카메라 앵글의 오디오 엔벨로프를 FFmpeg로 고속 추출해
    /// 1) 50Hz 교차 상관으로 `audioOffsetSeconds`를 자동 정렬하고
    /// 2) 4Hz 오디오 에너지 엔벨로프와 얼굴 가중치를 채워 AI SmartSwitch 준비를 마칩니다.
    static func syncAndAnalyze(
        angles: [MulticamAngle],
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> (angles: [MulticamAngle], syncSummary: String) {
        guard angles.count >= 2 else {
            return (angles, "멀티캠 동기화에는 최소 2개 이상의 앵글이 필요합니다.")
        }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("멀티캠 오디오 동기화에 FFmpeg가 필요합니다 (`brew install ffmpeg`).")
        }

        var updated = angles
        var syncEnvelopes: [[Float]] = Array(repeating: [], count: angles.count)

        for idx in angles.indices {
            try Task.checkCancellation()
            let angle = angles[idx]
            onProgress?(Double(idx) / Double(angles.count + 1), "\(angle.label) 오디오 파형 분석 중…")

            // 1) 앞 120초 구간 50Hz RMS 엔벨로프 (정밀 오프셋 동기화용)
            let syncEnv = (try? await extractRMSEnvelope(
                ffmpeg: ffmpeg,
                url: angle.sourceURL,
                maxSeconds: min(120, angle.duration),
                envelopeHz: 50
            )) ?? []
            syncEnvelopes[idx] = syncEnv

            // 2) 전체 구간 4Hz RMS 엔벨로프 (AI SmartSwitch 발화 감지용, 최대 30분)
            let smartEnv = (try? await extractRMSEnvelope(
                ffmpeg: ffmpeg,
                url: angle.sourceURL,
                maxSeconds: min(1800, angle.duration),
                envelopeHz: 4
            )) ?? []
            updated[idx].energyEnvelope = smartEnv
        }

        onProgress?(0.85, "카메라 간 오디오 교차 상관(Cross-Correlation) 정렬 중…")
        let refEnv = syncEnvelopes[0]
        updated[0].audioOffsetSeconds = 0
        if !updated.contains(where: { $0.isAudioMaster }) {
            updated[0].isAudioMaster = true
        }

        var offsetDescriptions: [String] = []
        for idx in 1..<updated.count {
            let (offset, conf) = MultiVideoEngine.computeAudioOffset(
                referenceEnvelope: refEnv,
                targetEnvelope: syncEnvelopes[idx],
                sampleRate: 50.0,
                maxLagSeconds: 30.0
            )
            // 신뢰도가 일정 수준 이상일 때만 자동 오프셋 적용
            if conf >= 0.25 {
                updated[idx].audioOffsetSeconds = offset
                offsetDescriptions.append("\(updated[idx].label): \(String(format: "%+.2fs", offset)) (신뢰도 \(Int((conf * 100).rounded()))%)")
            } else {
                updated[idx].audioOffsetSeconds = 0
                offsetDescriptions.append("\(updated[idx].label): ±0.00s (유사 오디오 미검출)")
            }
        }

        // 모든 오프셋이 음수가 되지 않도록 가장 빠른 앵글을 0.0초 기준으로 정규화
        let minOffset = updated.map(\.audioOffsetSeconds).min() ?? 0
        if minOffset < 0 {
            for idx in updated.indices {
                updated[idx].audioOffsetSeconds -= minOffset
            }
        }

        onProgress?(1.0, "멀티캠 오디오 동기화 완료")
        let summary = offsetDescriptions.isEmpty
            ? "멀티캠 동기화가 완료되었습니다."
            : "동기화 완료 · " + offsetDescriptions.joined(separator: " / ")
        return (updated, summary)
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.withLock { data.append(chunk) }
        }
        func finish(appending rest: Data) -> Data {
            lock.withLock {
                if !rest.isEmpty { data.append(rest) }
                return data
            }
        }
    }

    static func extractRMSEnvelope(
        ffmpeg: URL,
        url: URL,
        maxSeconds: TimeInterval,
        envelopeHz: Int
    ) async throws -> [Float] {
        let pcmSampleRate = 4000
        let samplesPerBucket = max(1, pcmSampleRate / max(1, envelopeHz))
        let args: [String] = [
            "-hide_banner", "-v", "error",
            "-t", String(format: "%.2f", max(1.0, maxSeconds)),
            "-i", url.path(percentEncoded: false),
            "-vn",
            "-ac", "1",
            "-ar", "\(pcmSampleRate)",
            "-f", "s16le",
            "pipe:1"
        ]

        let pcmData: Data = try await withCheckedThrowingContinuation { continuation in
            let proc = Process()
            proc.executableURL = ffmpeg
            proc.arguments = args
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice

            let box = DataBox()
            outPipe.fileHandleForReading.readabilityHandler = { handle in
                box.append(handle.availableData)
            }
            proc.terminationHandler = { _ in
                outPipe.fileHandleForReading.readabilityHandler = nil
                let tail = outPipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: box.finish(appending: tail))
            }
            do {
                try proc.run()
            } catch {
                outPipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(throwing: error)
            }
        }

        let sampleCount = pcmData.count / 2
        guard sampleCount >= samplesPerBucket else { return [] }
        let bucketCount = sampleCount / samplesPerBucket
        var envelope = [Float](repeating: 0, count: bucketCount)

        pcmData.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for b in 0..<bucketCount {
                let start = b * samplesPerBucket
                let end = min(sampleCount, start + samplesPerBucket)
                var sumSq: Double = 0
                for i in start..<end {
                    let v = Double(ptr[i]) / 32768.0
                    sumSq += v * v
                }
                envelope[b] = Float(sqrt(sumSq / Double(max(1, end - start))))
            }
        }
        return envelope
    }
}

// MARK: - Phase D: LLM 멀티클립 스토리 자동 조립 & AI B-Roll 매칭 서비스

enum MultiClipAIAssemblerService {

    static func assemble(
        assets: [MediaBinAsset],
        userPrompt: String,
        targetSeconds: TimeInterval,
        llm: ResolvedAIEditLLM?
    ) async throws -> MultiClipAssemblyPlan {
        guard !assets.isEmpty else {
            throw VideoLingoError.invalidPayload
        }

        // LLM 연결이 없으면 즉시 휴리스틱 멀티클립 러프컷 폴백
        guard let llm else {
            return MultiVideoEngine.buildHeuristicMultiClipPlan(assets: assets, targetSeconds: targetSeconds)
        }

        let promptPair = MultiVideoEngine.buildLLMMultiClipPrompt(
            assets: assets,
            userPrompt: userPrompt,
            targetSeconds: targetSeconds
        )
        let effectiveUser = try await llm.fittedPrompt(system: promptPair.system, user: promptPair.user)
        let client = ExternalLLMClient(configuration: llm.configuration, timeout: 180, maxAttempts: 2)
        let raw = try await client.complete(
            instructions: promptPair.system,
            prompt: effectiveUser,
            maximumTokens: llm.maxOutputTokens
        )

        do {
            return try MultiVideoEngine.parseMultiClipAssemblyPlan(rawText: raw, assets: assets)
        } catch {
            // 1회 JSON 복구 시도 후 실패하면 안전한 휴리스틱 플랜 반환
            let repair = """
            Fix the JSON so it strictly matches the required schema and uses only valid assetId UUIDs. Output raw JSON only.
            Previous output:
            \(raw.prefix(llm.isManagedLocalServer ? 2200 : 3000))
            """
            if let repaired = try? await client.complete(
                instructions: promptPair.system,
                prompt: try await llm.fittedPrompt(system: promptPair.system, user: repair),
                maximumTokens: llm.maxOutputTokens
            ), let parsed = try? MultiVideoEngine.parseMultiClipAssemblyPlan(rawText: repaired, assets: assets) {
                return parsed
            }
            return MultiVideoEngine.buildHeuristicMultiClipPlan(assets: assets, targetSeconds: targetSeconds)
        }
    }
}

// MARK: - 편집 문법 감독용 카메라 화면 크기 분석

enum MulticamFramingAnalyzer {
    /// 앵글마다 프레임 몇 장에서 얼굴 크기와 수를 재서 넓은 샷·미디엄·클로즈업을 추정합니다.
    nonisolated static func analyze(_ angles: [MulticamAngle]) async -> [MulticamFraming] {
        var result: [MulticamFraming] = []
        for angle in angles {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: angle.sourceURL))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 360)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
            var areas: [Double] = []
            var counts: [Int] = []
            for fraction in [0.1, 0.3, 0.5, 0.7, 0.9] {
                if Task.isCancelled { return result + Array(repeating: .medium, count: angles.count - result.count) }
                let time = CMTime(seconds: max(0.1, angle.duration * fraction), preferredTimescale: 600)
                guard let image = try? await generator.image(at: time).image else { continue }
                let request = VNDetectFaceRectanglesRequest()
                try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                let faces = request.results ?? []
                areas.append(faces.map { Double($0.boundingBox.width * $0.boundingBox.height) }.max() ?? 0)
                counts.append(faces.count)
            }
            guard !areas.isEmpty else { result.append(.medium); continue }
            let area = areas.sorted()[areas.count / 2]
            let count = counts.sorted()[counts.count / 2]
            result.append(MulticamFraming.classify(largestFaceArea: area, faceCount: count))
        }
        return result
    }
}

// MARK: - 리액션 분할용 얼굴 움직임 분석

enum MulticamReactionAnalyzer {
    /// 앵글마다 1초 간격으로 얼굴 주변(얼굴이 없으면 화면 전체)의 프레임 차이를 잽니다.
    /// 웃음·끄덕임처럼 듣는 사람이 크게 움직이는 순간을 찾는 데 씁니다. 30분이 넘으면 간격을 넓히고 1초 단위로 채웁니다.
    nonisolated static func analyze(
        _ angles: [MulticamAngle],
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> [[Float]] {
        var result: [[Float]] = []
        for (index, angle) in angles.enumerated() {
            let seconds = max(1, Int(angle.duration.rounded(.down)))
            let stride = max(1, Int((Double(seconds) / 1800).rounded(.up)))
            let times = Swift.stride(from: 0, to: seconds, by: stride).map {
                CMTime(seconds: Double($0) + 0.5, preferredTimescale: 600)
            }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: angle.sourceURL))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 180)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)

            var samples = Array(repeating: Float(0), count: times.count)
            var previous: [UInt8]?
            var done = 0
            for await item in generator.images(for: times) {
                if Task.isCancelled { break }
                done += 1
                let slot = Int((item.requestedTime.seconds - 0.5) / Double(stride))
                guard let image = try? item.image, samples.indices.contains(slot) else { previous = nil; continue }
                let crop = faceCrop(image)
                let pixels = grayscale(image, crop: crop.rect, side: 32)
                if let previous, previous.count == pixels.count {
                    let diff = zip(previous, pixels).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                    samples[slot] = Float(diff) / Float(pixels.count * 255) * (crop.isFace ? 1 : 0.5)
                }
                previous = pixels
                if done % 30 == 0 {
                    onProgress?((Double(index) + Double(done) / Double(times.count)) / Double(angles.count))
                }
            }
            result.append((0..<seconds).map { samples[min(samples.count - 1, $0 / stride)] })
        }
        return result
    }

    /// 가장 큰 얼굴을 1.6배 넓힌 영역(정규화 좌표, 위가 0)입니다. 얼굴이 없으면 전체 화면입니다.
    private nonisolated static func faceCrop(_ image: CGImage) -> (rect: CGRect, isFace: Bool) {
        let request = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        guard let face = request.results?.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) else {
            return (CGRect(x: 0, y: 0, width: 1, height: 1), false)
        }
        let box = face.boundingBox
        let grown = CGRect(x: box.midX - box.width * 0.8, y: 1 - box.midY - box.height * 0.8, width: box.width * 1.6, height: box.height * 1.6)
        return (grown.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)), true)
    }

    private nonisolated static func grayscale(_ image: CGImage, crop: CGRect, side: Int) -> [UInt8] {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let rect = CGRect(x: crop.minX * w, y: crop.minY * h, width: max(2, crop.width * w), height: max(2, crop.height * h)).integral
        guard let cropped = image.cropping(to: rect) else { return [] }
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : []
    }
}
