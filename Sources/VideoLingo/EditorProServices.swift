import AppKit
import AVFoundation
import Foundation
import VideoLingoCore
import Vision

// MARK: - 기능 #2: 초고속 오디오 파형(Waveform) 추출기

actor EditorWaveformExtractor {
    static let shared = EditorWaveformExtractor()

    private var cache: [String: [Float]] = [:]

    /// 클립 구간의 오디오를 FFmpeg로 2kHz 모노 PCM16으로 초고속 디코딩해 파형 피크 배열(`[0...1]`)을 반환합니다.
    func extractWaveform(for clip: VideoClipSegment, bucketCount: Int) async -> [Float] {
        let clampedBuckets = min(320, max(24, bucketCount))
        let key = "\(clip.sourcePath)|\(Int((clip.sourceStart * 10).rounded()))|\(Int((clip.sourceEnd * 10).rounded()))|\(clampedBuckets)"
        if let cached = cache[key] { return cached }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg"),
              FileManager.default.fileExists(atPath: clip.sourcePath) else {
            return []
        }
        // 초장시간(30분 초과) 단일 클립은 UI 버벅임·디스크 I/O 폭주를 막기 위해 자동 파형 추출을 생략합니다.
        guard clip.trimmedSourceDuration <= 1800 else { return [] }

        let peaks: [Float] = await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = ffmpeg
            proc.arguments = [
                "-v", "error",
                "-ss", String(format: "%.3f", clip.sourceStart),
                "-t", String(format: "%.3f", clip.trimmedSourceDuration),
                "-i", clip.sourcePath,
                "-vn",
                "-ac", "1",
                "-ar", "500",
                "-f", "s16le",
                "pipe:1"
            ]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0, !data.isEmpty else { return [] }
                return EditTimelineEngine.downsamplePCM16ToWaveform(data, bucketCount: clampedBuckets)
            } catch {
                return []
            }
        }.value

        if !peaks.isEmpty {
            cache[key] = peaks
        }
        return peaks
    }
}

// MARK: - 기능 #1: AI 다국어 더빙 트랙 합성기 (macOS 로컬 음성 합성 + FFmpeg 템포 싱크)

struct SystemDubbingVoice: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let locale: String

    var displayLabel: String { "\(name) (\(locale))" }
}

actor AIDubbingSynthesizer {
    static let shared = AIDubbingSynthesizer()

    /// 현재 Mac에 설치된 macOS 시스템 TTS 음성 목록을 조회합니다.
    func availableVoices() async -> [SystemDubbingVoice] {
        await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            proc.arguments = ["-v", "?"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard let text = String(data: data, encoding: .utf8) else { return [] }
                var voices: [SystemDubbingVoice] = []
                for line in text.split(whereSeparator: \.isNewline) {
                    let s = String(line)
                    // 형식 예: "Yuna                ko_KR    # 안녕하세요..."
                    guard let hashIdx = s.firstIndex(of: "#") else { continue }
                    let left = s[..<hashIdx].trimmingCharacters(in: .whitespaces)
                    let parts = left.split(whereSeparator: \.isWhitespace).map(String.init)
                    guard parts.count >= 2, let locale = parts.last else { continue }
                    let name = parts.dropLast().joined(separator: " ")
                    voices.append(SystemDubbingVoice(name: name, locale: locale))
                }
                return voices
            } catch {
                return []
            }
        }.value
    }

    /// 언어 코드(`ko`, `en`, `ja`, `zh-Hans`, `es`, `fr` 등)에 가장 자연스러운 기본 음성을 선택합니다.
    func recommendedVoice(for languageCode: String, voices: [SystemDubbingVoice]) -> String? {
        let lower = languageCode.lowercased()
        let preferredNames: [String: [String]] = [
            "ko": ["Yuna", "Eddy (Korean (South Korea))"],
            "en": ["Samantha", "Daniel", "Alex", "Karen"],
            "ja": ["Kyoko", "Otoya"],
            "zh-hans": ["Tingting", "Eddy (Chinese (China mainland))"],
            "zh-hant": ["Meijia"],
            "es": ["Paulina", "Monica"],
            "fr": ["Thomas", "Amelie"],
            "de": ["Anna"]
        ]
        if let candidates = preferredNames[lower] {
            for name in candidates {
                if let match = voices.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    return match.name
                }
            }
        }
        let prefix = lower.split(separator: "-").first.map(String.init) ?? lower
        return voices.first(where: { $0.locale.lowercased().hasPrefix(prefix) })?.name
    }

    /// 선택한 자막 트랙의 모든 대사를 로컬 음성으로 합성하고 타임코드에 맞춰 FFmpeg로 템포 싱크한 `AudioDubbingTrack`을 생성합니다.
    func synthesizeDubbingTrack(
        from subtitleTrack: EditableSubtitleTrack,
        outputDirectory: URL,
        voiceName: String?,
        originalDuckingFactor: Double = 0.15,
        muteOriginalDuringDub: Bool = false,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> AudioDubbingTrack {
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("더빙 오디오 합성에 FFmpeg가 필요합니다 (`brew install ffmpeg`).")
        }
        let cues = subtitleTrack.cues.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !cues.isEmpty else {
            throw VideoLingoError.modelUnavailable("더빙할 자막 문장이 없습니다.")
        }

        let voices = await availableVoices()
        let resolvedVoice = (voiceName?.isEmpty == false ? voiceName : nil)
            ?? recommendedVoice(for: subtitleTrack.language, voices: voices)

        let dubDir = outputDirectory.appending(path: "Dubbing-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dubDir, withIntermediateDirectories: true)

        var segments: [DubbingSegment] = []
        let total = Double(cues.count)

        for (idx, cue) in cues.enumerated() {
            try Task.checkCancellation()
            onProgress(Double(idx) / total, "AI 더빙 음성 생성 중 (\(idx + 1)/\(cues.count))…")

            let cleanText = cue.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanText.isEmpty else { continue }

            let aiffURL = dubDir.appending(path: String(format: "raw_%04d.aiff", idx))
            let m4aURL = dubDir.appending(path: String(format: "dub_%04d.m4a", idx))
            defer { try? FileManager.default.removeItem(at: aiffURL) }

            // 1) macOS `say`로 로컬 TTS 음성 생성
            var sayArgs: [String] = []
            if let resolvedVoice {
                sayArgs += ["-v", resolvedVoice]
            }
            sayArgs += ["-o", aiffURL.path(percentEncoded: false), cleanText]
            try await runTool(executable: URL(fileURLWithPath: "/usr/bin/say"), arguments: sayArgs)
            try Task.checkCancellation()

            // 2) 합성된 음성 길이 측정 후 다음 자막과 겹치지 않도록 자동 템포 보정(최대 1.45×)
            let rawAsset = AVURLAsset(url: aiffURL)
            let rawDur = (try? await rawAsset.load(.duration).seconds) ?? cue.duration
            let safeRawDur = max(0.2, rawDur.isFinite ? rawDur : cue.duration)

            let nextStart = (idx + 1 < cues.count) ? cues[idx + 1].startTime : (cue.endTime + 1.5)
            let maxAllowedSlot = max(cue.duration, max(0.3, nextStart - cue.startTime - 0.08))
            let tempoRatio = safeRawDur > maxAllowedSlot ? min(1.45, safeRawDur / maxAllowedSlot) : 1.0

            var ffArgs: [String] = ["-y", "-v", "error", "-i", aiffURL.path(percentEncoded: false)]
            if tempoRatio > 1.03 {
                ffArgs += ["-af", String(format: "atempo=%.4f,loudnorm=I=-16:TP=-1.5:LRA=11", tempoRatio)]
            } else {
                ffArgs += ["-af", "loudnorm=I=-16:TP=-1.5:LRA=11"]
            }
            ffArgs += ["-c:a", "aac_at", "-b:a", "192k", "-ar", "48000", m4aURL.path(percentEncoded: false)]
            try await runTool(executable: ffmpeg, arguments: ffArgs)

            let finalDur = safeRawDur / tempoRatio
            segments.append(DubbingSegment(
                sourceCueID: cue.id,
                audioPath: m4aURL.path(percentEncoded: false),
                timelineStart: cue.startTime,
                duration: finalDur,
                text: cleanText
            ))
        }

        onProgress(1.0, "AI 더빙 트랙 \(segments.count)문장 합성 완료")
        return AudioDubbingTrack(
            name: "\(subtitleTrack.language.uppercased()) AI 더빙 (\(resolvedVoice ?? "시스템"))",
            language: subtitleTrack.language,
            voiceName: resolvedVoice ?? "시스템 기본",
            volume: 1.0,
            originalAudioDuckingFactor: originalDuckingFactor,
            muteOriginalDuringDub: muteOriginalDuringDub,
            isMuted: false,
            segments: segments
        )
    }

    private func runTool(executable: URL, arguments: [String]) async throws {
        try await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = executable
            proc.arguments = arguments
            proc.standardOutput = FileHandle.nullDevice
            let errPipe = Pipe()
            proc.standardError = errPipe
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let detail = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw VideoLingoError.modelUnavailable("\(executable.lastPathComponent) 실패: \(detail)")
            }
        }.value
    }
}

// MARK: - 기능 #3: Apple Vision 기반 AI 자동 프라이버시 블러/모자이크 추적기

actor VisionPrivacyTracker {
    static let shared = VisionPrivacyTracker()

    /// 타임라인 전체를 스캔해 얼굴(행인/배경) 또는 화면 속 개인정보 텍스트의 시간별 정규화 좌표(`TimedPrivacyBox`)를 추적합니다.
    func trackPrivacyRegions(
        project: VideoEditProject,
        blurFaces: Bool,
        blurScreenText: Bool,
        excludePrimarySpeaker: Bool,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async -> [TimedPrivacyBox] {
        guard blurFaces || blurScreenText else { return [] }
        let total = project.totalDuration
        guard total > 0.2 else { return [] }

        // 긴 영상에서도 빠르게 동작하도록 적응형 샘플링(최대 60프레임, 최소 0.5초 간격)
        let sampleCount = min(60, max(8, Int((total / 0.8).rounded(.up))))
        let step = total / Double(sampleCount)

        var boxes: [TimedPrivacyBox] = []
        for idx in 0..<sampleCount {
            if Task.isCancelled { break }
            let tStart = Double(idx) * step
            let tMid = min(total, tStart + step * 0.5)
            let tEnd = min(total, tStart + step)

            onProgress(Double(idx) / Double(sampleCount), "Vision 프라이버시 영역 추적 중 (\(idx + 1)/\(sampleCount))…")

            guard let located = EditTimelineEngine.locate(timelineTime: tMid, in: project.clips) else { continue }
            guard let cgImage = await Self.extractFrame(url: located.placement.clip.sourceURL, at: located.sourceTime) else {
                continue
            }

            let detected = Self.detectBoxes(
                in: cgImage,
                blurFaces: blurFaces,
                blurScreenText: blurScreenText,
                excludePrimarySpeaker: excludePrimarySpeaker
            )
            for item in detected {
                boxes.append(TimedPrivacyBox(
                    startTime: tStart,
                    endTime: tEnd,
                    rect: item.rect,
                    kind: item.kind,
                    label: item.label
                ))
            }
        }

        onProgress(1.0, "프라이버시 영역 \(boxes.count)개 추적 완료")
        return boxes
    }

    private nonisolated static func detectBoxes(
        in cgImage: CGImage,
        blurFaces: Bool,
        blurScreenText: Bool,
        excludePrimarySpeaker: Bool
    ) -> [(rect: NormalizedPrivacyRect, kind: TimedPrivacyBox.Kind, label: String)] {
        var requests: [VNRequest] = []
        let faceReq = VNDetectFaceRectanglesRequest()
        let textReq = VNRecognizeTextRequest()
        textReq.recognitionLevel = .fast
        textReq.usesLanguageCorrection = false

        if blurFaces { requests.append(faceReq) }
        if blurScreenText { requests.append(textReq) }
        guard !requests.isEmpty else { return [] }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform(requests)

        var results: [(NormalizedPrivacyRect, TimedPrivacyBox.Kind, String)] = []

        if blurFaces, let faces = faceReq.results, !faces.isEmpty {
            // 대표 화자(가장 크고 중앙에 가까운 얼굴 1명)는 excludePrimarySpeaker 옵션 시 선명하게 유지합니다.
            var targetFaces = faces
            if excludePrimarySpeaker && faces.count >= 1 {
                if let primary = faces.max(by: { lhs, rhs in
                    let areaL = lhs.boundingBox.width * lhs.boundingBox.height
                    let areaR = rhs.boundingBox.width * rhs.boundingBox.height
                    let centerBiasL = 1.0 - abs(lhs.boundingBox.midX - 0.5)
                    let centerBiasR = 1.0 - abs(rhs.boundingBox.midX - 0.5)
                    return (areaL * centerBiasL) < (areaR * centerBiasR)
                }) {
                    targetFaces = faces.filter { $0 !== primary }
                }
            }

            for face in targetFaces {
                let bb = face.boundingBox
                // 얼굴 주변으로 14% 여유 패딩 추가, Vision 좌하단 -> 좌상단 좌표 변환
                let padW = bb.width * 0.14
                let padH = bb.height * 0.18
                let topLeftY = 1.0 - (bb.origin.y + bb.height)
                let rect = NormalizedPrivacyRect(
                    x: Double(bb.origin.x - padW),
                    y: Double(topLeftY - padH),
                    width: Double(bb.width + padW * 2),
                    height: Double(bb.height + padH * 2)
                )
                results.append((rect, .face, "얼굴"))
            }
        }

        if blurScreenText, let texts = textReq.results {
            for obs in texts {
                guard let candidate = obs.topCandidates(1).first else { continue }
                let str = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isLikelySensitiveText(str) else { continue }
                let bb = obs.boundingBox
                let topLeftY = 1.0 - (bb.origin.y + bb.height)
                let rect = NormalizedPrivacyRect(
                    x: Double(bb.origin.x - 0.008),
                    y: Double(topLeftY - 0.008),
                    width: Double(bb.width + 0.016),
                    height: Double(bb.height + 0.016)
                )
                results.append((rect, .text, "개인정보 텍스트"))
            }
        }

        return results
    }

    /// 전화번호·이메일·계좌/카드번호·차량번호·@아이디 등 민감 개인정보 패턴을 판별합니다.
    static func isLikelySensitiveText(_ text: String) -> Bool {
        guard text.count >= 4 else { return false }
        let patterns = [
            #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,   // 이메일
            #"\d{2,4}[-.\s]?\d{3,4}[-.\s]?\d{4}"#,                 // 전화번호 · 계좌번호
            #"\d{4}[-\s]?\d{4}[-\s]?\d{4}[-\s]?\d{4}"#,            // 카드번호
            #"@[A-Za-z0-9_]{3,}"#,                                  // SNS 핸들/아이디
            #"\d{2,3}[가-힣]\s?\d{4}"#                              // 한국 차량번호판
        ]
        for pattern in patterns {
            if text.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    private nonisolated static func extractFrame(url: URL, at seconds: TimeInterval) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.35, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.35, preferredTimescale: 600)
        let cmTime = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        if let cg = try? await generator.image(at: cmTime).image {
            return cg
        }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else { return nil }
        let proc = Process()
        proc.executableURL = ffmpeg
        proc.arguments = [
            "-v", "error",
            "-ss", String(format: "%.3f", max(0, seconds)),
            "-i", url.path(percentEncoded: false),
            "-frames:v", "1",
            "-vf", "scale='min(640,iw)':-2",
            "-f", "image2pipe",
            "-vcodec", "png",
            "-"
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, !data.isEmpty,
                  let nsImg = NSImage(data: data),
                  let cg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                return nil
            }
            return cg
        } catch {
            return nil
        }
    }
}
