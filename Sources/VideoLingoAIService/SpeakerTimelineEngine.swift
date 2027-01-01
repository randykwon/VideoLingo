import AVFoundation
import Foundation
import SpeakerKit
import VideoLingoCore

/// 영상 전체의 소리를 한 번에 듣고 누가 언제 말했는지 찾습니다.
/// 받아쓰기는 60초씩 나눠 하지만 화자는 전체를 함께 봐야 처음부터 끝까지 같은 번호가 됩니다.
actor SpeakerTimelineEngine {
    static let shared = SpeakerTimelineEngine()

    /// 소리를 통째로 메모리에 올리므로(2시간에 약 1.8GB) 아주 긴 영상은 다루지 않습니다.
    static let maximumDuration: TimeInterval = 4 * 60 * 60
    private static let sampleRate = 16_000

    private var kit: SpeakerKit?
    private var last: Task<Void, Never>?

    func releaseIdleModels() { kit = nil }

    /// 여러 영상이 함께 시작해도 한 번에 하나씩만 분석합니다. SpeakerKit은 분석 중간 상태를 하나만 갖습니다.
    func timeline(
        mediaURL: URL, duration: TimeInterval, speakerCount: Int?, workspace: URL, modelsURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> SpeakerTimeline {
        guard duration <= Self.maximumDuration else {
            throw VideoLingoError.modelUnavailable("4시간이 넘는 영상은 화자를 나눌 수 없습니다.")
        }
        let previous = last
        let work = Task {
            await previous?.value
            try Task.checkCancellation()
            return try await self.analyze(mediaURL: mediaURL, duration: duration, speakerCount: speakerCount,
                                          workspace: workspace, modelsURL: modelsURL, onProgress: onProgress)
        }
        last = Task { _ = try? await work.value }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private func analyze(
        mediaURL: URL, duration: TimeInterval, speakerCount: Int?, workspace: URL, modelsURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> SpeakerTimeline {
        let samples = try await Self.samples(mediaURL: mediaURL, duration: duration, workspace: workspace)
        try Task.checkCancellation()
        guard samples.contains(where: { abs($0) > 0.003 }) else { return SpeakerTimeline(turns: []) }
        let kit: SpeakerKit
        if let loaded = self.kit { kit = loaded } else {
            kit = try await SpeakerKit(PyannoteConfig(downloadBase: modelsURL.path, download: true, load: true, verbose: false))
            self.kit = kit
        }
        let result = try await kit.diarize(
            audioArray: samples,
            options: PyannoteDiarizationOptions(numberOfSpeakers: speakerCount),
            progressCallback: { onProgress($0.fractionCompleted) }
        )
        try Task.checkCancellation()
        var timeline = SpeakerTimeline(turns: result.segments.compactMap { segment in
            segment.speaker.speakerId.map { SpeakerTurn(speaker: $0, start: Double(segment.startTime), end: Double(segment.endTime)) }
        })
        // 소리를 들고 있는 김에 번역할 때 알려 줄 목소리 높이도 잽니다.
        timeline.measureTones(samples, sampleRate: Double(Self.sampleRate))
        return timeline
    }

    /// 16kHz 모노 소리입니다. 소리 트랙이 늦게 시작하거나 중간이 비어도 영상 시각과 어긋나지 않게 채웁니다.
    static func samples(mediaURL: URL, duration: TimeInterval, workspace: URL) async throws -> [Float] {
        do {
            return try await read(mediaURL, duration: duration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // macOS가 못 읽는 소리나 깨진 조각은 ffmpeg로 꺼냅니다.
            let audio = workspace.appending(path: "speakers-\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: audio) }
            try await AudioRescue.extract(from: mediaURL, start: 0, duration: duration, to: audio)
            return try await read(audio, duration: duration)
        }
    }

    private static func read(_ url: URL, duration: TimeInterval) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw VideoLingoError.mediaHasNoAudio }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? VideoLingoError.mediaHasNoAudio }
        let limit = Int(duration * Double(sampleRate)) + sampleRate
        var samples: [Float] = []
        samples.reserveCapacity(limit)
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            if time.isFinite {
                let gap = min(limit, Int(time * Double(sampleRate))) - samples.count
                // 변환 오차만큼의 작은 차이는 무시합니다.
                if gap > sampleRate / 20 { samples.append(contentsOf: repeatElement(0, count: gap)) }
            }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            let start = samples.count
            samples.append(contentsOf: repeatElement(0, count: count))
            let status = samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                           destination: $0.baseAddress! + start * MemoryLayout<Float>.size)
            }
            guard status == kCMBlockBufferNoErr else { throw VideoLingoError.mediaHasNoAudio }
        }
        guard reader.status == .completed, !samples.isEmpty else { throw reader.error ?? VideoLingoError.mediaHasNoAudio }
        return samples
    }
}
