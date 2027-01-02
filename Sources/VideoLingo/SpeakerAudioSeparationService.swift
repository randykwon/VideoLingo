import AVFoundation
import Foundation
import VideoLingoCore

/// 타임라인 오디오를 디코딩해 화자(인물)별 개별 WAV 스템 파일로 분리 생성하는 서비스입니다.
actor SpeakerAudioSeparationService {
    static let shared = SpeakerAudioSeparationService()

    static let sampleRate: Int = 24_000

    func separate(
        placements: [TimelineClipPlacement],
        people: [RecognizedPerson],
        mode: SpeakerAudioStemMode,
        backgroundAttenuation: Float,
        includeResidual: Bool,
        outputDirectory: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> [SpeakerAudioStemResult] {
        guard !placements.isEmpty else {
            throw VideoLingoError.modelUnavailable("음성을 분리할 타임라인 클립이 없습니다.")
        }
        guard !people.isEmpty else {
            throw VideoLingoError.modelUnavailable("음성을 분리할 화자(인물)를 1명 이상 선택해주세요.")
        }

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        // 1) 타임라인 V1 클립 오디오를 24kHz 모노 16-bit PCM 버퍼로 조합
        var timelinePCM: [Int16] = []
        let totalDuration = placements.last?.timelineEnd ?? 0
        timelinePCM.reserveCapacity(Int(totalDuration * Double(Self.sampleRate)) + 1024)

        for (idx, placement) in placements.enumerated() {
            try Task.checkCancellation()
            let prog = (Double(idx) / Double(max(1, placements.count))) * 0.45
            onProgress(prog, "클립 오디오 읽는 중 (\(idx + 1)/\(placements.count))…")

            let expectedSamples = max(1, Int(placement.clip.effectiveDuration * Double(Self.sampleRate)))
            if placement.clip.isMuted {
                timelinePCM.append(contentsOf: [Int16](repeating: 0, count: expectedSamples))
                continue
            }

            let clipSamples = await decodeClipPCM16Mono(
                url: placement.clip.sourceURL,
                start: placement.clip.sourceStart,
                end: placement.clip.sourceEnd,
                sampleRate: Self.sampleRate
            )

            if clipSamples.isEmpty {
                timelinePCM.append(contentsOf: [Int16](repeating: 0, count: expectedSamples))
            } else if abs(placement.clip.playbackRate - 1.0) < 0.02 {
                // 길이를 expectedSamples에 맞춰 타임라인 드리프트 방지
                if clipSamples.count >= expectedSamples {
                    timelinePCM.append(contentsOf: clipSamples.prefix(expectedSamples))
                } else {
                    timelinePCM.append(contentsOf: clipSamples)
                    timelinePCM.append(contentsOf: [Int16](repeating: 0, count: expectedSamples - clipSamples.count))
                }
            } else {
                // 배속 클립은 선형 리샘플링으로 타임라인 길이에 맞춤
                var resampled = [Int16](repeating: 0, count: expectedSamples)
                let scale = Double(clipSamples.count - 1) / Double(max(1, expectedSamples - 1))
                for i in 0..<expectedSamples {
                    let pos = Double(i) * scale
                    let lo = Int(pos)
                    let hi = min(clipSamples.count - 1, lo + 1)
                    let frac = Float(pos - Double(lo))
                    let val = Float(clipSamples[lo]) * (1 - frac) + Float(clipSamples[hi]) * frac
                    resampled[i] = Int16(max(-32768, min(32767, Int(val.rounded()))))
                }
                timelinePCM.append(contentsOf: resampled)
            }
        }

        guard !timelinePCM.isEmpty else {
            throw VideoLingoError.modelUnavailable("추출할 수 있는 오디오 데이터가 없습니다.")
        }

        let actualDuration = Double(timelinePCM.count) / Double(Self.sampleRate)
        let totalSteps = people.count + (includeResidual ? 1 : 0)
        var results: [SpeakerAudioStemResult] = []
        var allSpeakerIntervals: [SpeakerAudioSeparationEngine.TimeIntervalRange] = []

        // 2) 화자별 타임라인 구간 매핑 및 스템 렌더링
        for (idx, person) in people.enumerated() {
            try Task.checkCancellation()
            let prog = 0.45 + (Double(idx) / Double(max(1, totalSteps))) * 0.52
            onProgress(prog, "'\(person.name)' 음성 트랙 분리 중 (\(idx + 1)/\(people.count))…")

            let intervals = mapAppearancesToTimeline(person.appearances, placements: placements)
            let merged = SpeakerAudioSeparationEngine.mergeIntervals(intervals, mergeGap: 0.15, clampTo: actualDuration)
            allSpeakerIntervals.append(contentsOf: merged)
            let activeDur = merged.reduce(0) { $0 + $1.duration }

            let renderedPCM: [Int16]
            switch mode {
            case .timelineAligned:
                renderedPCM = SpeakerAudioSeparationEngine.renderGatedPCM16Mono(
                    samples: timelinePCM,
                    sampleRate: Self.sampleRate,
                    intervals: merged,
                    fadeSeconds: 0.025,
                    backgroundAttenuation: backgroundAttenuation
                )
            case .speechOnlyConcat:
                renderedPCM = SpeakerAudioSeparationEngine.renderConcatenatedPCM16Mono(
                    samples: timelinePCM,
                    sampleRate: Self.sampleRate,
                    intervals: merged,
                    fadeSeconds: 0.02,
                    gapSeconds: 0.15
                )
            }

            guard !renderedPCM.isEmpty else { continue }
            let wavData = SpeakerAudioSeparationEngine.encodeWAV(samples: renderedPCM, sampleRate: UInt32(Self.sampleRate))
            let safeName = SpeakerAudioSeparationEngine.sanitizeFilename(person.name)
            let suffix = mode == .timelineAligned ? "동기스템" : "발화모음"
            let fileURL = outputDirectory.appendingPathComponent("\(idx + 1)_\(safeName)_\(suffix).wav")
            try wavData.write(to: fileURL, options: .atomic)

            results.append(SpeakerAudioStemResult(
                personID: person.id,
                speakerName: person.name,
                colorHex: person.colorHex,
                fileURL: fileURL,
                duration: Double(renderedPCM.count) / Double(Self.sampleRate),
                activeSpeechDuration: activeDur,
                segmentCount: merged.count,
                mode: mode,
                isResidual: false
            ))
        }

        // 3) 선택적 배경/기타 잔여 트랙 생성
        if includeResidual {
            try Task.checkCancellation()
            onProgress(0.95, "배경음 · 기타 구간 분리 중…")
            let residualIntervals = SpeakerAudioSeparationEngine.complementIntervals(
                excluding: allSpeakerIntervals,
                totalDuration: actualDuration
            )
            let residualActiveDur = residualIntervals.reduce(0) { $0 + $1.duration }
            if residualActiveDur >= 0.2 {
                let renderedPCM: [Int16] = mode == .timelineAligned
                    ? SpeakerAudioSeparationEngine.renderGatedPCM16Mono(
                        samples: timelinePCM,
                        sampleRate: Self.sampleRate,
                        intervals: residualIntervals,
                        fadeSeconds: 0.025,
                        backgroundAttenuation: 0.0
                    )
                    : SpeakerAudioSeparationEngine.renderConcatenatedPCM16Mono(
                        samples: timelinePCM,
                        sampleRate: Self.sampleRate,
                        intervals: residualIntervals,
                        fadeSeconds: 0.02,
                        gapSeconds: 0.15
                    )
                if !renderedPCM.isEmpty {
                    let wavData = SpeakerAudioSeparationEngine.encodeWAV(samples: renderedPCM, sampleRate: UInt32(Self.sampleRate))
                    let fileURL = outputDirectory.appendingPathComponent("99_배경_기타음성.wav")
                    try wavData.write(to: fileURL, options: .atomic)
                    results.append(SpeakerAudioStemResult(
                        personID: nil,
                        speakerName: "배경 · 기타 음성",
                        colorHex: "#94A3B8",
                        fileURL: fileURL,
                        duration: Double(renderedPCM.count) / Double(Self.sampleRate),
                        activeSpeechDuration: residualActiveDur,
                        segmentCount: residualIntervals.count,
                        mode: mode,
                        isResidual: true
                    ))
                }
            }
        }

        guard !results.isEmpty else {
            throw VideoLingoError.modelUnavailable("선택한 화자의 유효한 발화 구간을 찾지 못했습니다.")
        }

        onProgress(1.0, "화자 \(results.count)개 음성 트랙 분리 완료!")
        return results
    }

    // MARK: - Appearance → 타임라인 좌표 매핑

    private func mapAppearancesToTimeline(
        _ appearances: [PersonAppearanceSegment],
        placements: [TimelineClipPlacement]
    ) -> [SpeakerAudioSeparationEngine.TimeIntervalRange] {
        var ranges: [SpeakerAudioSeparationEngine.TimeIntervalRange] = []
        for placement in placements {
            let clip = placement.clip
            let rate = max(0.25, clip.playbackRate)
            for seg in appearances where seg.sourcePath == clip.sourcePath {
                let s = max(clip.sourceStart, seg.startTime)
                let e = min(clip.sourceEnd, seg.endTime)
                guard e - s > 0.04 else { continue }
                let tlStart = placement.timelineStart + (s - clip.sourceStart) / rate
                let tlEnd = placement.timelineStart + (e - clip.sourceStart) / rate
                ranges.append(.init(start: tlStart, end: tlEnd))
            }
        }
        return ranges
    }

    /// 영상의 한 구간을 16kHz 모노로 읽습니다.
    func samples(of url: URL, from start: TimeInterval, to end: TimeInterval) async -> [Int16]? {
        let found = await decodeClipPCM16Mono(url: url, start: start, end: end, sampleRate: 16_000)
        return found.isEmpty ? nil : found
    }

    // MARK: - 24kHz 모노 PCM 디코딩 (AVAssetReader 우선 + FFmpeg 폴백)

    private func decodeClipPCM16Mono(url: URL, start: TimeInterval, end: TimeInterval, sampleRate: Int) async -> [Int16] {
        if let samples = await decodeWithAVAssetReader(url: url, start: start, end: end, sampleRate: sampleRate), !samples.isEmpty {
            return samples
        }
        return await decodeWithFFmpeg(url: url, start: start, end: end, sampleRate: sampleRate) ?? []
    }

    private func decodeWithAVAssetReader(url: URL, start: TimeInterval, end: TimeInterval, sampleRate: Int) async -> [Int16]? {
        let asset = AVURLAsset(url: url)
        guard let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else {
            return nil
        }
        let startCM = CMTime(seconds: max(0, start), preferredTimescale: 600)
        let durCM = CMTime(seconds: max(0.1, end - start), preferredTimescale: 600)
        reader.timeRange = CMTimeRange(start: startCM, duration: durCM)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        var rawData = Data()
        while reader.status == .reading {
            guard let sb = output.copyNextSampleBuffer() else { break }
            if let bb = CMSampleBufferGetDataBuffer(sb) {
                var len = 0
                var ptr: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr) == noErr,
                   let ptr, len > 0 {
                    rawData.append(UnsafeBufferPointer(start: ptr, count: len))
                }
            }
        }
        guard reader.status == .completed, rawData.count >= 2 else { return nil }
        let sampleCount = rawData.count / MemoryLayout<Int16>.size
        return rawData.withUnsafeBytes { buf in
            Array(buf.bindMemory(to: Int16.self).prefix(sampleCount))
        }
    }

    private func decodeWithFFmpeg(url: URL, start: TimeInterval, end: TimeInterval, sampleRate: Int) async -> [Int16]? {
        guard let ffmpegURL = FFmpegToolLocator.executable(named: "ffmpeg") else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vl-sep-\(UUID().uuidString).pcm")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let duration = max(0.1, end - start)
        let args = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-ss", String(format: "%.3f", max(0, start)),
            "-t", String(format: "%.3f", duration),
            "-i", url.path(percentEncoded: false),
            "-vn", "-ac", "1", "-ar", "\(sampleRate)", "-f", "s16le",
            tmp.path(percentEncoded: false)
        ]
        let ok = await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = ffmpegURL
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.terminationHandler = { p in
                continuation.resume(returning: p.terminationStatus == 0)
            }
            do { try proc.run() } catch { continuation.resume(returning: false) }
        }
        guard ok, let data = try? Data(contentsOf: tmp), data.count >= 2 else { return nil }
        let count = data.count / MemoryLayout<Int16>.size
        return data.withUnsafeBytes { buf in
            Array(buf.bindMemory(to: Int16.self).prefix(count))
        }
    }
}
