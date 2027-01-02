import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import VideoLingoCore

/// 편집 프로젝트의 클립 배열로 실시간 프리뷰와 내보내기에 공용으로 사용하는
/// `AVMutableComposition` + `AVAudioMix`를 생성합니다.
enum VideoEditCompositionBuilder {
    struct BuiltComposition {
        let composition: AVMutableComposition
        let audioMix: AVAudioMix?
        let sourceSize: CGSize
        let outputRenderSize: CGSize
        let cropGeometry: VideoCropGeometry
        let nominalFrameRate: Float
        /// 크기·회전이 다른 영상이 섞였을 때만 있습니다(프레임마다 방향을 세우고 캔버스에 맞춤).
        var normalizer: MixedFrameNormalizer? = nil
        var directPreviewAsset: AVURLAsset? = nil
    }

    static func insertAudio(
        _ tracks: [AudioBGMTrack], into composition: AVMutableComposition,
        duration totalDurationSec: Double, subtitles: [EditableSubtitleTrack], bus: ChannelBus? = nil,
        quiet: [Range<Double>] = [], quietLevel: Double = 1
    ) async throws -> [AVMutableAudioMixInputParameters] {
        var allInputParameters: [AVMutableAudioMixInputParameters] = []
        for bgm in tracks where bgm.dub == nil && !bgm.isMuted && bgm.volume > 0.001 && bgm.timelineStart < totalDurationSec {
            try Task.checkCancellation()
            guard let compBGMTrack = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { throw VideoLingoError.invalidPayload }
            let bgmAsset = AVURLAsset(url: bgm.sourceURL)
            if let srcBGM = (try? await bgmAsset.loadTracks(withMediaType: .audio))?.first {
                let bgmAssetDuration = (try? await bgmAsset.load(.duration).seconds) ?? bgm.sourceDuration
                let available = bgmAssetDuration.isFinite ? bgmAssetDuration : bgm.sourceDuration
                let sourceEnd = min(bgm.sourceEnd, available)
                let pieceDuration = (sourceEnd - bgm.sourceStart) / bgm.playbackRate
                guard pieceDuration > 0 else { throw VideoLingoError.mediaHasNoAudio }
                var bgmCursor = min(bgm.timelineStart, totalDurationSec)
                var insertedBGM = false

                while bgmCursor < totalDurationSec - 0.001 {
                    let remaining = totalDurationSec - bgmCursor
                    let pieceLen = min(pieceDuration, remaining)
                    guard pieceLen >= 0.001 else { break }
                    let pieceRange = CMTimeRange(
                        start: CMTime(seconds: bgm.sourceStart, preferredTimescale: 48_000),
                        duration: CMTime(seconds: pieceLen * bgm.playbackRate, preferredTimescale: 48_000)
                    )
                    let atTime = CMTime(seconds: bgmCursor, preferredTimescale: 48_000)
                    try Task.checkCancellation()
                    try compBGMTrack.insertTimeRange(pieceRange, of: srcBGM, at: atTime)
                    if bgm.playbackRate != 1 {
                        compBGMTrack.scaleTimeRange(
                            CMTimeRange(start: atTime, duration: pieceRange.duration),
                            toDuration: CMTime(seconds: pieceLen, preferredTimescale: 48_000)
                        )
                    }
                    insertedBGM = true
                    bgmCursor += pieceLen
                    if !bgm.isLooping { break }
                }

                if insertedBGM {
                    let bgmEnd = min(totalDurationSec, bgmCursor)
                    let bgmStart = min(bgm.timelineStart, bgmEnd)
                    let bgmSpan = bgmEnd - bgmStart
                    let baseVol = Float(min(1.0, max(0.0, bgm.volume)))
                    let bgmParams = AVMutableAudioMixInputParameters(track: compBGMTrack)
                    try ChannelProcessing.install(bgm, on: bgmParams, bus: bus)
                    if bgm.playbackRate != 1 { bgmParams.audioTimePitchAlgorithm = .timeDomain }

                    let fadeIn = min(bgm.fadeInDuration, bgmSpan * (bgm.segment == nil ? 0.4 : 0.45))
                    let fadeOut = min(bgm.fadeOutDuration, bgmSpan * (bgm.segment == nil ? 0.4 : 0.45))

                    // 영상에서 분리한 원본 음성도 더빙이 나오는 동안 줄입니다.
                    if bgm.segment?.detachedID != nil, !quiet.isEmpty {
                        let original = OriginalVolume(params: bgmParams)
                        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 48_000) }
                        if fadeIn > 0.05 { original.setVolumeRamp(fromStartVolume: 0, toEndVolume: baseVol, timeRange: CMTimeRange(start: time(bgmStart), end: time(bgmStart + fadeIn))) }
                        original.setVolumeRamp(fromStartVolume: baseVol, toEndVolume: baseVol,
                                               timeRange: CMTimeRange(start: time(bgmStart + (fadeIn > 0.05 ? fadeIn : 0)), end: time(bgmEnd - (fadeOut > 0.05 ? fadeOut : 0))))
                        if fadeOut > 0.05 { original.setVolumeRamp(fromStartVolume: baseVol, toEndVolume: 0, timeRange: CMTimeRange(start: time(bgmEnd - fadeOut), end: time(bgmEnd))) }
                        original.commit(quiet: quiet, level: quietLevel)
                        allInputParameters.append(bgmParams)
                        continue
                    }

                    if fadeIn > 0.05 {
                        bgmParams.setVolumeRamp(
                            fromStartVolume: 0,
                            toEndVolume: baseVol,
                            timeRange: CMTimeRange(
                                start: CMTime(seconds: bgmStart, preferredTimescale: 600),
                                duration: CMTime(seconds: fadeIn, preferredTimescale: 600)
                            )
                        )
                    } else {
                        bgmParams.setVolume(baseVol, at: CMTime(seconds: bgmStart, preferredTimescale: 600))
                    }

                    // 자막(대사) 구간에서 BGM 음량을 부드럽게 낮추는 자동 덕킹
                    if bgm.duckDuringSubtitles {
                        let duckedVol = baseVol * Float(bgm.duckingFactor)
                        let duckIntervals = EditTimelineEngine.bgmDuckingIntervals(
                            tracks: subtitles,
                            totalDuration: bgmEnd
                        )
                        let fadeInEnd = bgmStart + fadeIn
                        let fadeOutStart = bgmEnd - fadeOut
                        for interval in duckIntervals {
                            let dStart = max(fadeInEnd, interval.lowerBound)
                            let dEnd = min(fadeOutStart, interval.upperBound)
                            guard dEnd - dStart >= 0.25 else { continue }
                            let ramp = min(0.2, (dEnd - dStart) * 0.25)
                            bgmParams.setVolumeRamp(
                                fromStartVolume: baseVol,
                                toEndVolume: duckedVol,
                                timeRange: CMTimeRange(
                                    start: CMTime(seconds: dStart, preferredTimescale: 600),
                                    duration: CMTime(seconds: ramp, preferredTimescale: 600)
                                )
                            )
                            bgmParams.setVolumeRamp(
                                fromStartVolume: duckedVol,
                                toEndVolume: baseVol,
                                timeRange: CMTimeRange(
                                    start: CMTime(seconds: dEnd - ramp, preferredTimescale: 600),
                                    duration: CMTime(seconds: ramp, preferredTimescale: 600)
                                )
                            )
                        }
                    }

                    if fadeOut > 0.05 {
                        let outStart = max(bgmStart, bgmEnd - fadeOut)
                        bgmParams.setVolumeRamp(
                            fromStartVolume: baseVol,
                            toEndVolume: 0,
                            timeRange: CMTimeRange(
                                start: CMTime(seconds: outStart, preferredTimescale: 600),
                                duration: CMTime(seconds: bgmEnd - outStart, preferredTimescale: 600)
                            )
                        )
                    }

                    allInputParameters.append(bgmParams)
                } else {
                    composition.removeTrack(compBGMTrack)
                }
            } else {
                throw VideoLingoError.modelUnavailable("오디오를 읽을 수 없습니다: \(bgm.displayName)")
            }
        }

        allInputParameters += try await insertDubbing(tracks, into: composition, duration: totalDurationSec, bus: bus)
        return allInputParameters
    }

    /// 더빙은 수백 줄이라 클립마다 트랙을 만들지 않고, 타임라인의 한 트랙을 합성 트랙 하나에 모읍니다.
    private static func insertDubbing(
        _ tracks: [AudioBGMTrack], into composition: AVMutableComposition, duration total: Double, bus: ChannelBus?
    ) async throws -> [AVMutableAudioMixInputParameters] {
        struct Row: Hashable { let lane: UUID; let eq: AudioChannelEQConfig? }
        let heard = tracks.filter { $0.dub != nil && !$0.isMuted && $0.volume > 0.001 && $0.timelineStart < total && $0.effectiveDuration > 0 }
        var result: [AVMutableAudioMixInputParameters] = []
        for (_, clips) in Dictionary(grouping: heard, by: { Row(lane: $0.lane, eq: $0.channelEQ) }) {
            guard let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw VideoLingoError.invalidPayload }
            let params = AVMutableAudioMixInputParameters(track: target)
            params.audioTimePitchAlgorithm = .timeDomain
            try ChannelProcessing.install(clips[0], on: params, bus: bus)
            func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 48_000) }
            var end = 0.0
            for clip in clips.sorted(by: { $0.timelineStart < $1.timelineStart }) {
                try Task.checkCancellation()
                let asset = AVURLAsset(url: clip.sourceURL)
                guard let source = try? await asset.loadTracks(withMediaType: .audio).first, let length = try? await asset.load(.duration).seconds
                else { throw VideoLingoError.modelUnavailable("더빙 음성을 읽을 수 없습니다: \(clip.displayName)") }
                let start = max(end, clip.timelineStart)
                let span = min((min(clip.sourceEnd, length) - clip.sourceStart) / clip.playbackRate, total - start)
                guard span > 0.01 else { continue }
                let range = CMTimeRange(start: time(clip.sourceStart), duration: time(span * clip.playbackRate))
                try target.insertTimeRange(range, of: source, at: time(start))
                if clip.playbackRate != 1 { target.scaleTimeRange(CMTimeRange(start: time(start), duration: range.duration), toDuration: time(span)) }
                end = start + span
                let volume = Float(min(1, max(0, clip.volume))), fadeIn = min(clip.fadeInDuration, span * 0.45), fadeOut = min(clip.fadeOutDuration, span * 0.45)
                if fadeIn > 0.01 { params.setVolumeRamp(fromStartVolume: 0, toEndVolume: volume, timeRange: CMTimeRange(start: time(start), end: time(start + fadeIn))) }
                params.setVolumeRamp(fromStartVolume: volume, toEndVolume: volume, timeRange: CMTimeRange(start: time(start + fadeIn), end: time(end - fadeOut)))
                if fadeOut > 0.01 { params.setVolumeRamp(fromStartVolume: volume, toEndVolume: 0, timeRange: CMTimeRange(start: time(end - fadeOut), end: time(end))) }
            }
            if end > 0 { result.append(params) } else { composition.removeTrack(target) }
        }
        return result
    }

    /// 원본 소리의 음량을 모아 두었다가 더빙이 나오는 동안만 줄여서 적습니다.
    private final class OriginalVolume {
        let params: AVMutableAudioMixInputParameters
        private var ramps: [(from: Float, to: Float, range: CMTimeRange)] = []
        init(params: AVMutableAudioMixInputParameters) { self.params = params }
        convenience init(track: AVAssetTrack) { self.init(params: AVMutableAudioMixInputParameters(track: track)) }

        func setVolumeRamp(fromStartVolume from: Float, toEndVolume to: Float, timeRange: CMTimeRange) { ramps.append((from, to, timeRange)) }

        func commit(quiet: [Range<Double>], level: Double) {
            for ramp in ramps {
                let start = ramp.range.start.seconds, end = ramp.range.end.seconds
                guard !quiet.isEmpty, end > start else {
                    params.setVolumeRamp(fromStartVolume: ramp.from, toEndVolume: ramp.to, timeRange: ramp.range)
                    continue
                }
                func volume(_ time: Double) -> Float {
                    let base = ramp.from + (ramp.to - ramp.from) * Float((time - start) / (end - start))
                    return base * Float(EditorDubbing.gain(at: time, quiet: quiet, level: level))
                }
                let turns = EditorDubbing.turns(quiet, from: start, to: end)
                for (a, b) in zip(turns, turns.dropFirst()) {
                    let from = CMTime(seconds: a, preferredTimescale: 48_000), to = CMTime(seconds: b, preferredTimescale: 48_000)
                    guard to > from else { continue }
                    params.setVolumeRamp(fromStartVolume: volume(a), toEndVolume: volume(b), timeRange: CMTimeRange(start: from, end: to))
                }
            }
        }
    }

    /// 클립마다 실제로 쓸 J컷(앞당김)·L컷(늘림) 길이. 원본 여유와 이웃 클립 길이(40%)를 넘지 않게 줄입니다.
    static func audioSplits(for clips: [VideoClipSegment]) -> [(lead: Double, tail: Double)] {
        clips.enumerated().map { i, clip in
            let lead = i == 0 ? 0 : min(clip.audioLeadIn, ClipAudioTransition.capacity(clips[i-1], clip).lead)
            let tail = i+1 == clips.count ? 0 : min(clip.audioTailOut, ClipAudioTransition.capacity(clip, clips[i+1]).tail)
            return (max(0, lead), max(0, tail))
        }
    }

    static func build(project: VideoEditProject, useProxies: Bool = false, bus: ChannelBus? = nil) async throws -> BuiltComposition {
        // 단순 분할은 한 번에 읽어 경계마다 디코딩·오디오 패딩을 반복하지 않습니다.
        let clips = EditTimelineEngine.joining(project.clips, scope: .continuous)
        let proxyMap: [String: String] = (useProxies && project.useProxiesForPreview)
            ? Dictionary(
                project.mediaBin.compactMap { asset in
                    guard let p = asset.proxyPath, FileManager.default.fileExists(atPath: p) else { return nil }
                    return (asset.sourcePath, p)
                },
                uniquingKeysWith: { first, _ in first }
            )
            : [:]
        let composition = AVMutableComposition()
        guard let compVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw VideoLingoError.invalidPayload
        }
        let compAudioTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        )

        var cursor = CMTime.zero
        var sourceSize = CGSize(width: 1920, height: 1080)
        var capturedVideoProps = false
        var nominalFPS: Float = 30
        // 여러 영상 합치기: 클립마다 보이는 크기·회전과 타임라인 구간을 모아 섞였는지 판단합니다.
        var geometryByURL: [URL: (info: MergeSourceInfo, orientation: CGImagePropertyOrientation)] = [:]
        var frameSegments: [(start: Double, end: Double, url: URL)] = []
        var hasAnyAudio = false
        var audioParams = compAudioTrack.map { OriginalVolume(track: $0) }
        // 방송 마감(J/L컷·크로스페이드): 소리가 겹치도록 클립을 A/B 두 오디오 트랙에 번갈아 놓습니다.
        let splits = Self.audioSplits(for: clips)
        let usesABAudio = splits.contains { $0.lead > 0 || $0.tail > 0 }
        let compAudioTrackB = usesABAudio
            ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            : nil
        let audioParamsB = compAudioTrackB.map { OriginalVolume(track: $0) }
        var usedB = false

        // 교차 편집에서 같은 원본을 반복해서 열지 않도록 에셋과 트랙을 함께 보관합니다.
        var sourceTracks = [URL: (AVURLAsset, AVAssetTrack, AVAssetTrack?)]()
        for (clipIndex, clip) in clips.enumerated() {
            try Task.checkCancellation()
            // 역재생: 미리 만든 역방향 영상(원본 구간만 담김)을 0초부터 씁니다.
            let reversedURL = clip.isReversed && clip.freezeFrame == nil ? ReversedPreviewCache.existing(for: clip) : nil
            // 느린 저장장치 원본은 SSD 읽기 캐시 사본이 있으면 그걸 읽습니다(같은 바이트).
            let effectiveURL = reversedURL ?? proxyMap[clip.sourcePath].map { URL(fileURLWithPath: $0) }
                ?? MediaReadCache.resolvedURL(for: clip.sourceURL)
            if sourceTracks[effectiveURL] == nil {
                let asset = AVURLAsset(url: effectiveURL)
                guard let video = try await asset.loadTracks(withMediaType: .video).first else {
                    throw VideoLingoError.modelUnavailable("영상 트랙을 읽을 수 없습니다. " + clip.displayName)
                }
                sourceTracks[effectiveURL] = (asset, video, try? await asset.loadTracks(withMediaType: .audio).first)
            }
            guard let (_, srcVideo, srcAudio) = sourceTracks[effectiveURL] else { throw VideoLingoError.invalidPayload }

            let start = CMTime(seconds: reversedURL == nil ? clip.sourceStart : 0, preferredTimescale: 600)
            // 각 구간의 길이를 별도로 반올림하면 긴 합본에서 누적 오차가 생깁니다.
            let rawLength = reversedURL == nil
                ? CMTimeSubtract(CMTime(seconds: clip.sourceEnd, preferredTimescale: 600), start)
                : CMTime(seconds: clip.trimmedSourceDuration, preferredTimescale: 600)
            let timeRange = CMTimeRange(start: start, duration: rawLength)

            // 프리즈 프레임: 한 프레임을 길게 늘립니다(소리 없음). 속도 곡선: 구간별로 늘이고 줄입니다.
            let freeze = clip.freezeFrame
            let curveSegments = freeze == nil && clip.speedCurve?.isActive == true
                ? clip.speedCurve!.segments(for: clip.trimmedSourceDuration) : []
            if let freeze {
                let frame = CMTime(value: 1, timescale: CMTimeScale(max(10, Int(nominalFPS.rounded()))))
                let at = min(max(0, freeze.sourceTime), max(0, clip.sourceDuration - 0.1))
                try compVideoTrack.insertTimeRange(CMTimeRange(start: CMTime(seconds: at, preferredTimescale: 600), duration: frame),
                                                   of: srcVideo, at: cursor)
                compVideoTrack.scaleTimeRange(CMTimeRange(start: cursor, duration: frame),
                                              toDuration: CMTime(seconds: freeze.duration, preferredTimescale: 600))
            } else {
                try compVideoTrack.insertTimeRange(timeRange, of: srcVideo, at: cursor)
            }
            if geometryByURL[effectiveURL] == nil {
                let natSize = (try? await srcVideo.load(.naturalSize)) ?? CGSize(width: 1920, height: 1080)
                let transform = (try? await srcVideo.load(.preferredTransform)) ?? .identity
                let oriented = natSize.applying(transform)
                let fps = (try? await srcVideo.load(.nominalFrameRate)) ?? 30
                geometryByURL[effectiveURL] = (
                    MergeSourceInfo(path: effectiveURL.path, width: Int(abs(oriented.width).rounded()),
                                    height: Int(abs(oriented.height).rounded()),
                                    rotation: MergeSourceProbe.rotation(of: transform), fps: Double(fps), duration: 0),
                    MergeSourceProbe.orientation(for: transform)
                )
            }
            if !capturedVideoProps {
                let natSize = (try? await srcVideo.load(.naturalSize)) ?? CGSize(width: 1920, height: 1080)
                let transform = (try? await srcVideo.load(.preferredTransform)) ?? .identity
                let transformed = natSize.applying(transform)
                let w = max(2, Int(abs(transformed.width).rounded()) & ~1)
                let h = max(2, Int(abs(transformed.height).rounded()) & ~1)
                sourceSize = CGSize(width: w, height: h)
                compVideoTrack.preferredTransform = transform
                let fps = (try? await srcVideo.load(.nominalFrameRate)) ?? 30
                if fps.isFinite, fps >= 10, fps <= 120 {
                    nominalFPS = fps
                }
                capturedVideoProps = true
            }

            let split = reversedURL == nil ? splits[clipIndex] : (lead: 0.0, tail: 0.0)
            let onB = usesABAudio && clipIndex % 2 == 1 && compAudioTrackB != nil
            let clipAudioTrack = onB ? compAudioTrackB : compAudioTrack
            let clipParams = onB ? audioParamsB : audioParams
            if let clipAudioTrack, let srcAudio, clip.detachedAudioID == nil, freeze == nil {
                if split.lead > 0 || split.tail > 0, curveSegments.isEmpty {
                    let lead = CMTime(seconds: split.lead, preferredTimescale: 600)
                    let extended = CMTimeRange(
                        start: CMTimeSubtract(start, lead),
                        duration: CMTime(seconds: clip.trimmedSourceDuration + split.lead + split.tail, preferredTimescale: 600)
                    )
                    try? clipAudioTrack.insertTimeRange(extended, of: srcAudio, at: CMTimeSubtract(cursor, lead))
                } else {
                    try? clipAudioTrack.insertTimeRange(timeRange, of: srcAudio, at: cursor)
                }
                hasAnyAudio = true
                if onB { usedB = true }
            }

            let usesRetime = freeze != nil || !curveSegments.isEmpty
            let targetDuration = abs(clip.playbackRate - 1.0) > 0.005 || usesRetime
                ? CMTime(seconds: clip.effectiveDuration, preferredTimescale: 600) : rawLength
            let insertedRange = CMTimeRange(start: cursor, duration: rawLength)
            if !curveSegments.isEmpty {
                // 앞 구간을 늘이면 뒤 구간 위치가 밀리므로 바뀐 위치를 따라가며 늘입니다.
                var position = cursor
                for segment in curveSegments {
                    let raw = CMTime(seconds: segment.end - segment.start, preferredTimescale: 600)
                    let scaled = CMTime(seconds: (segment.end - segment.start) / segment.rate, preferredTimescale: 600)
                    let range = CMTimeRange(start: position, duration: raw)
                    compVideoTrack.scaleTimeRange(range, toDuration: scaled)
                    if srcAudio != nil, clip.detachedAudioID == nil, let clipAudioTrack {
                        clipAudioTrack.scaleTimeRange(range, toDuration: scaled)
                    }
                    position = CMTimeAdd(position, scaled)
                }
            } else if freeze == nil, abs(clip.playbackRate - 1.0) > 0.005 {
                compVideoTrack.scaleTimeRange(insertedRange, toDuration: targetDuration)
                if srcAudio != nil, clip.detachedAudioID == nil, let clipAudioTrack {
                    clipAudioTrack.scaleTimeRange(insertedRange, toDuration: targetDuration)
                }
            }

            if let params = clipParams {
                let effectiveVol: Float = clip.isMuted ? 0 : Float(min(1.0, max(0.0, clip.volume)))
                let segStart = cursor
                let segEnd = CMTimeAdd(cursor, targetDuration)
                let fadeIn = clip.effectiveFadeIn
                let fadeOut = clip.effectiveFadeOut
                // 컷 앞뒤로 겹친 구간에서 들어오는 소리는 올리고 나가는 소리는 내립니다.
                let inXfade = clipIndex > 0 ? splits[clipIndex].lead + splits[clipIndex - 1].tail : 0
                let outXfade = clipIndex + 1 < clips.count ? splits[clipIndex].tail + splits[clipIndex + 1].lead : 0

                // AVFoundation은 지정 지점 사이의 음량을 보간합니다. 평탄한 구간도 명시해
                // 다음 클립의 페이드 인이 앞 클립의 음량을 바꾸지 않도록 합니다.
                func ticks(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }
                var steadyStart = segStart
                var steadyEnd = segEnd
                if inXfade > 0.001 {
                    let start = CMTimeSubtract(segStart, ticks(split.lead))
                    steadyStart = CMTimeAdd(segStart, ticks(splits[clipIndex-1].tail))
                    params.setVolumeRamp(fromStartVolume: 0, toEndVolume: effectiveVol,
                                         timeRange: CMTimeRange(start: start, end: steadyStart))
                } else if fadeIn > 0.001 {
                    steadyStart = CMTimeAdd(segStart, ticks(fadeIn))
                    params.setVolumeRamp(fromStartVolume: effectiveVol * Float(clip.incomingGain), toEndVolume: effectiveVol,
                                         timeRange: CMTimeRange(start: segStart, end: steadyStart))
                }
                if outXfade > 0.001 {
                    steadyEnd = CMTimeSubtract(segEnd, ticks(splits[clipIndex+1].lead))
                } else if fadeOut > 0.001 {
                    steadyEnd = CMTimeSubtract(segEnd, ticks(fadeOut))
                }
                if steadyStart < steadyEnd {
                    params.setVolumeRamp(fromStartVolume: effectiveVol, toEndVolume: effectiveVol,
                                         timeRange: CMTimeRange(start: steadyStart, end: steadyEnd))
                }
                if outXfade > 0.001 {
                    params.setVolumeRamp(fromStartVolume: effectiveVol, toEndVolume: 0,
                                         timeRange: CMTimeRange(start: steadyEnd, end: CMTimeAdd(segEnd, ticks(split.tail))))
                } else if fadeOut > 0.001 {
                    params.setVolumeRamp(fromStartVolume: effectiveVol, toEndVolume: effectiveVol * Float(clip.outgoingGain),
                                         timeRange: CMTimeRange(start: steadyEnd, end: segEnd))
                }
            }

            frameSegments.append((cursor.seconds, CMTimeAdd(cursor, targetDuration).seconds, effectiveURL))
            cursor = CMTimeAdd(cursor, targetDuration)
        }

        // 크기나 회전이 다른 영상이 섞이면 트랙 하나의 변환으로는 맞출 수 없습니다.
        // 트랙 변환을 풀고 프레임마다 그 구간 원본의 방향을 세워 공통 캔버스에 맞춥니다.
        var normalizer: MixedFrameNormalizer?
        let usedSources = frameSegments.compactMap { geometryByURL[$0.url]?.info }
        if !VideoMergePlanner.isUniform(usedSources) {
            let canvas = VideoMergePlanner.canvas(for: usedSources, aspect: project.aspectPreset)
            sourceSize = CGSize(width: canvas.width, height: canvas.height)
            compVideoTrack.preferredTransform = .identity
            normalizer = MixedFrameNormalizer(
                segments: frameSegments.map {
                    .init(start: $0.start, end: $0.end, orientation: geometryByURL[$0.url]?.orientation ?? .up)
                },
                canvas: sourceSize,
                fit: project.mixedSourceFit
            )
        }

        if !hasAnyAudio, let compAudioTrack {
            composition.removeTrack(compAudioTrack)
            audioParams = nil
        }
        if let compAudioTrackB, !usedB {
            composition.removeTrack(compAudioTrackB)
        }

        var allInputParameters: [AVMutableAudioMixInputParameters] = []
        let quiet = EditorDubbing.quietRanges(in: project), quietLevel = (project.dubbing ?? DubbingSettings()).originalVolume
        audioParams?.commit(quiet: quiet, level: quietLevel)
        audioParamsB?.commit(quiet: quiet, level: quietLevel)
        if let params = audioParams?.params, hasAnyAudio {
            allInputParameters.append(params)
        }
        if let audioParamsB, usedB {
            allInputParameters.append(audioParamsB.params)
        }

        // BGM 오디오 트랙 삽입 + 루프 + 페이드 + 자막 구간 자동 덕킹
        let totalDurationSec = cursor.seconds.isFinite ? max(0, cursor.seconds) : project.totalDuration
        let mixed = try await insertAudio(project.mixTracks, into: composition, duration: totalDurationSec,
                                          subtitles: project.subtitleTracks, bus: bus, quiet: quiet, quietLevel: quietLevel)
        allInputParameters.append(contentsOf: mixed)

        // 기능 #1: AI 다국어 더빙 오디오 트랙 삽입 + 원본 대사 자동 덕킹/음소거
        if let dub = project.dubbingTrack,
           !dub.isMuted,
           dub.volume > 0.001,
           !dub.segments.isEmpty,
           totalDurationSec > 0.1,
           let compDubTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
           ) {
            var insertedDub = false
            for seg in dub.segments where FileManager.default.fileExists(atPath: seg.audioPath) {
                guard seg.timelineStart < totalDurationSec else { continue }
                let segAsset = AVURLAsset(url: seg.audioURL)
                guard let srcDubAudio = (try? await segAsset.loadTracks(withMediaType: .audio))?.first else { continue }
                let assetDur = (try? await segAsset.load(.duration).seconds) ?? seg.duration
                let safeLen = min(max(0.1, assetDur.isFinite ? assetDur : seg.duration), totalDurationSec - seg.timelineStart)
                guard safeLen >= 0.08 else { continue }
                let range = CMTimeRange(start: .zero, duration: CMTime(seconds: safeLen, preferredTimescale: 600))
                let atTime = CMTime(seconds: seg.timelineStart, preferredTimescale: 600)
                if (try? compDubTrack.insertTimeRange(range, of: srcDubAudio, at: atTime)) != nil {
                    insertedDub = true
                    if let origParams = audioParams?.params, hasAnyAudio {
                        let duckTarget: Float = dub.muteOriginalDuringDub ? 0.0 : Float(min(1.0, max(0.0, dub.originalAudioDuckingFactor)))
                        let dStart = max(0, seg.timelineStart - 0.05)
                        let dEnd = min(totalDurationSec, seg.timelineStart + safeLen + 0.08)
                        if dEnd > dStart + 0.08 {
                            origParams.setVolume(duckTarget, at: CMTime(seconds: dStart, preferredTimescale: 600))
                            origParams.setVolume(1.0, at: CMTime(seconds: dEnd, preferredTimescale: 600))
                        }
                    }
                }
            }
            if insertedDub {
                let dubParams = AVMutableAudioMixInputParameters(track: compDubTrack)
                dubParams.setVolume(Float(min(1.5, max(0, dub.volume))), at: .zero)
                allInputParameters.append(dubParams)
            } else {
                composition.removeTrack(compDubTrack)
            }
        }

        // Preview plays overlay audio through its synchronized secondary players.
        if !useProxies {
            for layer in project.overlayClips where !layer.isImage && !layer.isMuted && layer.volume > 0 {
                let length = min(layer.duration, totalDurationSec - layer.timelineStart)
                guard length > 0 else { continue }
                let asset = AVURLAsset(url: MediaReadCache.resolvedURL(for: layer.sourceURL))
                guard let source = try await asset.loadTracks(withMediaType: .audio).first,
                      let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { continue }
                let range = CMTimeRange(start: CMTime(seconds: layer.sourceStart, preferredTimescale: 600),
                                        duration: CMTime(seconds: length, preferredTimescale: 600))
                try target.insertTimeRange(range, of: source, at: CMTime(seconds: layer.timelineStart, preferredTimescale: 600))
                let params = AVMutableAudioMixInputParameters(track: target)
                // B-Roll 현장음이 툭 튀지 않게 앞뒤로 0.25초 페이드합니다.
                let vol = Float(layer.volume)
                let fade = min(0.25, length * 0.3)
                let begin = CMTime(seconds: layer.timelineStart, preferredTimescale: 600)
                let finish = CMTime(seconds: layer.timelineStart + length, preferredTimescale: 600)
                let fadeTime = CMTime(seconds: fade, preferredTimescale: 600)
                if fade > 0.04 {
                    params.setVolume(0, at: .zero)
                    params.setVolumeRamp(fromStartVolume: 0, toEndVolume: vol, timeRange: CMTimeRange(start: begin, duration: fadeTime))
                    params.setVolumeRamp(fromStartVolume: vol, toEndVolume: 0, timeRange: CMTimeRange(start: CMTimeSubtract(finish, fadeTime), duration: fadeTime))
                } else {
                    params.setVolume(vol, at: .zero)
                }
                allInputParameters.append(params)
            }
        }

        var audioMix: AVAudioMix?
        if !allInputParameters.isEmpty {
            let mix = AVMutableAudioMix()
            mix.inputParameters = allInputParameters
            audioMix = mix
        }

        let crop = EditTimelineEngine.cropGeometry(
            sourceWidth: Double(sourceSize.width),
            sourceHeight: Double(sourceSize.height),
            aspectPreset: project.aspectPreset,
            focusX: project.cropFocusX,
            resolutionPreset: project.resolutionPreset
        )
        let outputRenderSize = CGSize(width: crop.outputWidth, height: crop.outputHeight)

        // A full, unmodified take can use AVPlayer's file playback path. Keep the resolved
        // asset so the read cache and the user's proxy selection still apply.
        var direct: AVURLAsset?
        if useProxies, clips.count == 1, let clip = clips.first,
           clip.sourceStart == 0, clip.sourceEnd == clip.sourceDuration,
           clip.playbackRate == 1, !clip.isReversed, clip.freezeFrame == nil,
           clip.speedCurve?.isActive != true, !clip.isMuted, clip.volume == 1,
           !clip.hasAudioEnvelope, clip.detachedAudioID == nil,
           project.mixTracks.isEmpty, project.dubbingTrack == nil,
           let asset = sourceTracks.values.first?.0,
           let length = try? await asset.load(.duration),
           abs(length.seconds - totalDurationSec) < 0.002,
           let tracks = try? await asset.load(.tracks),
           tracks.filter({ $0.mediaType == .video }).count == 1,
           tracks.filter({ $0.mediaType == .audio }).count <= 1,
           tracks.allSatisfy({ $0.mediaType == .video || $0.mediaType == .audio }) {
            direct = asset
        }
        return BuiltComposition(
            composition: composition,
            audioMix: audioMix,
            sourceSize: sourceSize,
            outputRenderSize: outputRenderSize,
            cropGeometry: crop,
            nominalFrameRate: nominalFPS,
            normalizer: normalizer,
            directPreviewAsset: direct
        )
    }

    /// 크롭(9:16 숏폼 등)·해상도·색감 효과·자막 번인을 통합 적용하는 공용 AVVideoComposition을 생성합니다.
    static func makeVideoComposition(
        for built: BuiltComposition,
        project: VideoEditProject,
        burnInSubtitles: Bool,
        previewHeight: Int? = nil
    ) -> AVVideoComposition? {
        let hasVisibleCues = burnInSubtitles && project.subtitleTracks.contains { $0.isVisible && !$0.cues.isEmpty }
        let needsColor = project.colorEffect.isEnabled && !project.colorEffect.isIdentity
        let dynamicReframe = project.dynamicReframe
        let needsDynamicReframe = (dynamicReframe?.isActive == true) && project.aspectPreset != .original
        let needsCropOrScale = project.aspectPreset != .original || project.resolutionPreset != .original
        let needsPrivacyBlur = project.privacyBlur.isEnabled && !project.privacyBlur.boxes.isEmpty
        // 점프컷 확대(펀치인) 구간: 타임라인 시작·끝·배율.
        var punchIns: [(start: Double, end: Double, scale: Double)] = []
        var clipCursor = 0.0
        for clip in project.clips {
            if let scale = clip.punchInScale, scale > 1.001 {
                punchIns.append((clipCursor, clipCursor + clip.effectiveDuration, scale))
            }
            clipCursor += clip.effectiveDuration
        }
        let needsPunchIn = !punchIns.isEmpty
        // 1단계 전문 편집(키프레임·마스크·흔들림 보정 확대)을 미리보기에도 그립니다.
        let proRenderer = ProEditingRenderer(project: project)
        // 구간별 색(조정 레이어). 내보낼 때는 이 레이어를 비우고 불러 따로 합성하므로 두 번 걸리지 않습니다.
        let colorLayers = project.colorLayers
        let normalizer = built.normalizer
        guard normalizer != nil || hasVisibleCues || needsColor || !colorLayers.isEmpty || needsCropOrScale || needsDynamicReframe || needsPrivacyBlur || needsPunchIn || proRenderer != nil else { return nil }

        let sourceSize = built.sourceSize
        let crop = built.cropGeometry
        let outputSize = built.outputRenderSize
        // Reduce only the preview render target. Preserve the canvas coordinates of effects.
        let renderScale = previewHeight.map { $0 > 0 ? min(1, CGFloat($0) / max(1, min(outputSize.width, outputSize.height))) : 1 } ?? 1
        let renderSize = renderScale < 1
            ? CGSize(width: max(2, (outputSize.width * renderScale / 2).rounded() * 2),
                     height: max(2, (outputSize.height * renderScale / 2).rounded() * 2))
            : outputSize
        let aspectRatio = project.aspectPreset.targetAspectRatio
        let color = project.colorEffect
        let parsedCubeLUT = (needsColor ? color.advanced?.customCubeLUTPath : nil)
            .flatMap { AdvancedColorGradingPreview.loadCubeLUT(at: $0) }
        let privacyBlur = project.privacyBlur
        let compositor = hasVisibleCues
            ? SubtitleBurnInCompositor(tracks: project.subtitleTracks, renderSize: outputSize)
            : nil
        let ciContext = DeskGPU.composition

        let videoComp = AVMutableVideoComposition(asset: built.composition, applyingCIFiltersWithHandler: { request in
            var image = request.sourceImage

            if let normalizer {
                image = normalizer.apply(to: image, at: request.compositionTime.seconds)
            }

            if let proRenderer {
                image = proRenderer.apply(to: image, at: request.compositionTime.seconds)
            }

            if needsPunchIn {
                let t = request.compositionTime.seconds
                if let punch = punchIns.first(where: { t >= $0.start - 1e-4 && t < $0.end - 1e-4 }) {
                    let extent = image.extent
                    let s = CGFloat(punch.scale)
                    image = image
                        .transformed(by: CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
                            .concatenating(CGAffineTransform(scaleX: s, y: s))
                            .concatenating(CGAffineTransform(translationX: extent.midX, y: extent.midY)))
                        .cropped(to: extent)
                }
            }

            if needsCropOrScale {
                let srcExtent = image.extent
                let srcW = max(1, srcExtent.width)
                let srcH = max(1, srcExtent.height)
                let scaleXToSrc = srcW / max(1, sourceSize.width)
                let scaleYToSrc = srcH / max(1, sourceSize.height)
                let cropRect: CGRect
                if needsDynamicReframe, let dr = dynamicReframe, let targetRatio = aspectRatio {
                    let ratio = CGFloat(targetRatio)
                    let cropW = (srcW / srcH > ratio) ? (srcH * ratio) : srcW
                    let cropH = (srcW / srcH > ratio) ? srcH : (srcW / ratio)
                    let focusX = CGFloat(dr.focusX(at: request.compositionTime.seconds))
                    let cx = srcExtent.minX + (srcW - cropW) * focusX
                    let cy = srcExtent.minY + (srcH - cropH) * 0.5
                    cropRect = CGRect(x: cx, y: cy, width: cropW, height: cropH)
                } else {
                    cropRect = CGRect(
                        x: srcExtent.minX + CGFloat(crop.cropX) * scaleXToSrc,
                        y: srcExtent.minY + CGFloat(crop.cropY) * scaleYToSrc,
                        width: CGFloat(crop.cropWidth) * scaleXToSrc,
                        height: CGFloat(crop.cropHeight) * scaleYToSrc
                    )
                }
                image = image
                    .cropped(to: cropRect)
                    .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
                let sx = outputSize.width / max(1, cropRect.width)
                let sy = outputSize.height / max(1, cropRect.height)
                if abs(sx - 1.0) > 0.002 || abs(sy - 1.0) > 0.002 {
                    image = image.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                }
            }

            if needsColor {
                let extent = image.extent
                var graded = image.clampedToExtent().applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: color.brightness,
                    kCIInputContrastKey: color.contrast,
                    kCIInputSaturationKey: color.saturation
                ])
                if abs(color.warmth) > 0.001 {
                    graded = graded.applyingFilter("CITemperatureAndTint", parameters: [
                        "inputNeutral": CIVector(x: 6500 + color.warmth * 2000, y: 0),
                        "inputTargetNeutral": CIVector(x: 6500, y: 0)
                    ])
                }
                if color.sharpness > 0.001 {
                    graded = graded.applyingFilter("CISharpenLuminance", parameters: [
                        kCIInputSharpnessKey: color.sharpness
                    ])
                }
                if let adv = color.advanced, !adv.isIdentity {
                    graded = AdvancedColorGradingPreview.apply(adv, cubeLUT: parsedCubeLUT, to: graded)
                }
                image = graded.cropped(to: extent)
            }

            // 기능 #3: Apple Vision 프라이버시 블러 / 모자이크 프레임 합성
            if needsPrivacyBlur {
                let activeBoxes = EditTimelineEngine.activePrivacyBoxes(in: privacyBlur, at: request.compositionTime.seconds)
                if !activeBoxes.isEmpty {
                    let fullExtent = image.extent
                    let blurredBase: CIImage = {
                        switch privacyBlur.style {
                        case .mosaic:
                            let pixelScale = max(8.0, min(42.0, Double(min(fullExtent.width, fullExtent.height)) * 0.028 * privacyBlur.intensity))
                            return image.clampedToExtent()
                                .applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: pixelScale])
                                .cropped(to: fullExtent)
                        case .gaussianBlur:
                            let radius = max(6.0, min(36.0, 28.0 * privacyBlur.intensity))
                            return image.clampedToExtent()
                                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                                .cropped(to: fullExtent)
                        }
                    }()
                    for box in activeBoxes {
                        let r = box.rect
                        let px = fullExtent.minX + CGFloat(r.x) * fullExtent.width
                        let pw = CGFloat(r.width) * fullExtent.width
                        let ph = CGFloat(r.height) * fullExtent.height
                        // 좌상단 정규화 Y -> CoreImage 좌하단 Y
                        let py = fullExtent.minY + (1.0 - CGFloat(r.y + r.height)) * fullExtent.height
                        let region = CGRect(x: px, y: py, width: pw, height: ph).intersection(fullExtent)
                        guard region.width >= 2, region.height >= 2 else { continue }
                        image = blurredBase.cropped(to: region).composited(over: image)
                    }
                }
            }

            for layer in colorLayers where layer.active(request.compositionTime.seconds) { image = layer.previewing(image) }

            if let compositor, let overlay = compositor.overlayImage(at: request.compositionTime.seconds) {
                image = overlay.composited(over: image).cropped(to: CGRect(origin: .zero, size: outputSize))
            }

            if renderScale < 1 {
                image = image.transformed(by: CGAffineTransform(scaleX: renderSize.width / outputSize.width,
                                                               y: renderSize.height / outputSize.height))
            }
            request.finish(with: image, context: ciContext)
        })
        videoComp.renderSize = renderSize
        if previewHeight != nil, let track = built.composition.tracks(withMediaType: .video).first,
           project.clips.allSatisfy({ $0.playbackRate == 1 && $0.speedCurve?.isActive != true && $0.freezeFrame == nil }) {
            videoComp.sourceTrackIDForFrameTiming = track.trackID
        }
        return videoComp
    }
}

/// 고급 색상 보정(LUT 프리셋 · `.cube` 3D LUT · HSL · 3-Way 컬러 휠 · 5포인트 톤 커브)을
/// 실시간 프리뷰(`AVVideoComposition` CoreImage 파이프라인)에 GPU 가속으로 렌더링합니다.
private enum AdvancedColorGradingPreview {
    struct ParsedCubeLUT: Sendable {
        let dimension: Int
        let data: Data
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cubeCache: [String: ParsedCubeLUT] = [:]

    static func loadCubeLUT(at path: String) -> ParsedCubeLUT? {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
        let modTime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = "\(path)#\(modTime)"
        if let hit = cacheLock.withLock({ cubeCache[cacheKey] }) {
            return hit
        }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var dim = 0
        var floats: [Float] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("TITLE") || line.hasPrefix("DOMAIN_") {
                continue
            }
            if line.hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let n = Int(parts[1]), n >= 2, n <= 65 {
                    dim = n
                    floats.reserveCapacity(n * n * n * 4)
                }
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 3,
               let r = Float(parts[0]),
               let g = Float(parts[1]),
               let b = Float(parts[2]) {
                floats.append(r)
                floats.append(g)
                floats.append(b)
                floats.append(1.0)
            }
        }
        guard dim >= 2, floats.count == dim * dim * dim * 4 else { return nil }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        let parsed = ParsedCubeLUT(dimension: dim, data: data)
        cacheLock.withLock {
            if cubeCache.count > 8 { cubeCache.removeAll() }
            cubeCache[cacheKey] = parsed
        }
        return parsed
    }

    static func apply(_ adv: AdvancedColorGradingConfig, cubeLUT: ParsedCubeLUT?, to input: CIImage) -> CIImage {
        var img = input

        // 1) 커스텀 .cube 3D LUT 또는 내장 LUT 프리셋
        if let cubeLUT {
            img = img.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": cubeLUT.dimension,
                "inputCubeData": cubeLUT.data,
                "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            ])
        } else {
            switch adv.lutPreset {
            case .none:
                break
            case .tealOrange:
                img = img.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 1.07, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 1.02, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.94, w: 0),
                    "inputBiasVector": CIVector(x: -0.025, y: 0.008, z: 0.035, w: 0)
                ]).applyingFilter("CIColorControls", parameters: [
                    kCIInputContrastKey: 1.08,
                    kCIInputSaturationKey: 1.12
                ])
            case .kodakFilm:
                img = img.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 1.05, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 1.02, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.95, w: 0),
                    "inputBiasVector": CIVector(x: 0.015, y: 0.006, z: -0.018, w: 0)
                ]).applyingFilter("CIColorControls", parameters: [
                    kCIInputContrastKey: 1.06,
                    kCIInputSaturationKey: 1.08
                ])
            case .monoNoir:
                img = img.applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: -0.03,
                    kCIInputContrastKey: 1.25,
                    kCIInputSaturationKey: 0.0
                ])
            case .vividShorts:
                img = img.applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: 0.02,
                    kCIInputContrastKey: 1.12,
                    kCIInputSaturationKey: 1.28
                ])
            case .pastelVlog:
                img = img.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 1.03, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 1.02, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 1.01, w: 0),
                    "inputBiasVector": CIVector(x: 0.015, y: 0.008, z: 0.015, w: 0)
                ]).applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: 0.04,
                    kCIInputContrastKey: 0.94,
                    kCIInputSaturationKey: 0.92
                ])
            }
        }

        // 2) HSL 색상 보정
        if abs(adv.hueShiftDegrees) >= 0.5 {
            img = img.applyingFilter("CIHueAdjust", parameters: [
                kCIInputAngleKey: adv.hueShiftDegrees * .pi / 180.0
            ])
        }
        if abs(adv.hslSaturationDelta) >= 0.01 || abs(adv.hslLuminanceDelta) >= 0.01 {
            img = img.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: max(0.0, 1.0 + adv.hslSaturationDelta),
                kCIInputBrightnessKey: adv.hslLuminanceDelta * 0.5
            ])
        }

        // 3) 3-Way 컬러 휠 (Shadows / Midtones / Highlights)
        if !adv.shadowsWheel.isZero || !adv.midtonesWheel.isZero || !adv.highlightsWheel.isZero {
            let rGain = CGFloat(max(0.2, 1.0 + adv.highlightsWheel.r * 0.55 + adv.midtonesWheel.r * 0.35))
            let gGain = CGFloat(max(0.2, 1.0 + adv.highlightsWheel.g * 0.55 + adv.midtonesWheel.g * 0.35))
            let bGain = CGFloat(max(0.2, 1.0 + adv.highlightsWheel.b * 0.55 + adv.midtonesWheel.b * 0.35))
            let rBias = CGFloat(adv.shadowsWheel.r * 0.30 + adv.midtonesWheel.r * 0.08)
            let gBias = CGFloat(adv.shadowsWheel.g * 0.30 + adv.midtonesWheel.g * 0.08)
            let bBias = CGFloat(adv.shadowsWheel.b * 0.30 + adv.midtonesWheel.b * 0.08)
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: rGain, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: gGain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: bGain, w: 0),
                "inputBiasVector": CIVector(x: rBias, y: gBias, z: bBias, w: 0)
            ])
        }

        // 4) 5포인트 색상 톤 커브
        if !adv.toneCurve.isIdentity {
            let tc = adv.toneCurve
            img = img.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0.0, y: CGFloat(tc.blacks)),
                "inputPoint1": CIVector(x: 0.25, y: CGFloat(tc.shadows)),
                "inputPoint2": CIVector(x: 0.50, y: CGFloat(tc.midtones)),
                "inputPoint3": CIVector(x: 0.75, y: CGFloat(tc.highlights)),
                "inputPoint4": CIVector(x: 1.0, y: CGFloat(tc.whites))
            ])
        }

        return img
    }
}

/// CoreGraphics + NSAttributedString으로 자막을 큐 단위로 래스터화·캐싱해
/// `AVVideoComposition`의 각 프레임에 GPU 합성(하드섭 번인)합니다.
/// 외부 `libass` 없이 한국어·일본어·영어·이모지를 프리뷰와 동일하게 렌더링합니다.
final class SubtitleBurnInCompositor: @unchecked Sendable {
    private let tracks: [EditableSubtitleTrack]
    private let renderSize: CGSize
    private let lock = NSLock()
    private var lastCacheKey: String = ""
    private var cachedOverlay: CIImage?

    init(tracks: [EditableSubtitleTrack], renderSize: CGSize) {
        self.tracks = tracks.filter { $0.isVisible && !$0.cues.isEmpty }
        self.renderSize = renderSize
    }

    func overlayImage(at time: TimeInterval) -> CIImage? {
        guard !tracks.isEmpty else { return nil }
        let active = EditTimelineEngine.activeCues(in: tracks, at: time)
        guard !active.isEmpty else { return nil }

        let hasAnimation = active.contains { $0.cue.styled($0.track.style).animation != .none }
        let frameBucket = hasAnimation ? Int((time * 30.0).rounded()) : 0
        let key = active.map { "\($0.track.id.uuidString):\($0.cue.id.uuidString):\($0.cue.text)" }.joined(separator: "|") + "#\(frameBucket)"
        if let hit = lock.withLock({ key == lastCacheKey ? cachedOverlay : nil }) {
            return hit
        }

        let rendered = renderOverlayCIImage(active: active, at: time, size: renderSize)
        lock.withLock {
            lastCacheKey = key
            cachedOverlay = rendered
        }
        return rendered
    }

    private func renderOverlayCIImage(
        active: [(track: EditableSubtitleTrack, cue: EditableSubtitleCue)],
        at time: TimeInterval,
        size: CGSize
    ) -> CIImage? {
        let width = max(2, Int(size.width.rounded()))
        let height = max(2, Int(size.height.rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))

        // AppKit 좌표계(좌하단 원점)로 NSAttributedString을 그립니다.
        let nsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        defer { NSGraphicsContext.restoreGraphicsState() }

        let scaleFactor = CGFloat(height) / 540.0
        let horizontalMargin = CGFloat(width) * 0.06
        let fullTextWidth = max(120, CGFloat(width) - horizontalMargin * 2)

        // 같은 Y 위치에 여러 트랙이 겹치지 않도록 아래쪽부터 쌓아 올립니다. 2분할 자막은 쪽마다 따로 쌓습니다.
        var bandsByZone: [SubtitleZone?: [ClosedRange<CGFloat>]] = [:]

        for entry in active {
            let style = entry.cue.styled(entry.track.style)
            let zone = entry.cue.zone
            let maxTextWidth = zone == nil ? fullTextWidth : max(100, CGFloat(width) / 2 - horizontalMargin * 2)
            let zoneCenterX: CGFloat = switch zone {
            case .left: CGFloat(width) * 0.25
            case .right: CGFloat(width) * 0.75
            case nil: CGFloat(width) / 2
            }
            var occupiedBands = bandsByZone[zone] ?? []
            defer { bandsByZone[zone] = occupiedBands }
            let frameState = SubtitleEffectEvaluator.evaluate(cue: entry.cue, style: style, at: time)
            let text = frameState.displayText
            guard !text.isEmpty, frameState.opacity > 0.01 else { continue }

            let fontSize = max(12, CGFloat(style.fontSize) * scaleFactor)
            let baseFont = NSFont(name: style.fontName, size: fontSize)
                ?? NSFont.systemFont(ofSize: fontSize, weight: style.isBold ? .bold : .medium)
            var traits: NSFontTraitMask = []
            if style.isBold { traits.insert(.boldFontMask) }
            if style.isItalic { traits.insert(.italicFontMask) }
            let font = traits.isEmpty ? baseFont : NSFontManager.shared.convert(baseFont, toHaveTrait: traits)

            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.lineSpacing = max(2, fontSize * 0.14)

            let fgRGB = SubtitleRenderStyle.parseHexRGB(style.textColorHex)
            let fgColor = NSColor(
                srgbRed: CGFloat(fgRGB.r) / 255.0,
                green: CGFloat(fgRGB.g) / 255.0,
                blue: CGFloat(fgRGB.b) / 255.0,
                alpha: 1.0
            )
            let outRGB = SubtitleRenderStyle.parseHexRGB(style.outlineColorHex)
            let outColor = NSColor(
                srgbRed: CGFloat(outRGB.r) / 255.0,
                green: CGFloat(outRGB.g) / 255.0,
                blue: CGFloat(outRGB.b) / 255.0,
                alpha: 0.95
            )
            let accentRGB = SubtitleRenderStyle.parseHexRGB(style.accentColorHex)
            let accentColor = NSColor(
                srgbRed: CGFloat(accentRGB.r) / 255.0,
                green: CGFloat(accentRGB.g) / 255.0,
                blue: CGFloat(accentRGB.b) / 255.0,
                alpha: 1.0
            )

            let shadow = NSShadow()
            if style.visualEffect == .neonGlow {
                shadow.shadowColor = accentColor.withAlphaComponent(0.95)
                shadow.shadowBlurRadius = max(8, fontSize * 0.45)
                shadow.shadowOffset = .zero
            } else {
                shadow.shadowColor = outColor.withAlphaComponent(CGFloat(style.shadowIntensity) * 0.85)
                shadow.shadowBlurRadius = max(2, CGFloat(style.outlineWidth) * scaleFactor * 1.5)
                shadow.shadowOffset = NSSize(width: 0, height: -max(1, scaleFactor))
            }

            let effectiveStrokeMultiplier: CGFloat = style.visualEffect == .youtubeOutline ? 2.4 : 1.8
            let strokeWidthPercent: CGFloat = style.outlineWidth > 0.05 ? -min(9, CGFloat(style.outlineWidth) * effectiveStrokeMultiplier) : 0
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor,
                .strokeColor: style.visualEffect == .neonGlow ? accentColor : outColor,
                .strokeWidth: strokeWidthPercent,
                .paragraphStyle: paragraph,
                .shadow: shadow,
                .kern: CGFloat(style.letterSpacing) * scaleFactor
            ]

            let attributed: NSMutableAttributedString
            if let activeWordIdx = frameState.activeWordIndex, !frameState.words.isEmpty {
                attributed = NSMutableAttributedString()
                let boldFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                for (wIdx, word) in frameState.words.enumerated() {
                    if wIdx > 0 {
                        attributed.append(NSAttributedString(string: " ", attributes: attrs))
                    }
                    var wordAttrs = attrs
                    if wIdx == activeWordIdx {
                        wordAttrs[.foregroundColor] = accentColor
                        wordAttrs[.font] = boldFont
                    } else if wIdx > activeWordIdx {
                        wordAttrs[.foregroundColor] = fgColor.withAlphaComponent(0.65)
                    }
                    attributed.append(NSAttributedString(string: word, attributes: wordAttrs))
                }
            } else {
                attributed = NSMutableAttributedString(string: text, attributes: attrs)
                if !entry.cue.highlightedKeywords.isEmpty {
                    let highlightFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                    let nsText = text as NSString
                    for kw in entry.cue.highlightedKeywords where kw.count >= 2 {
                        let range = nsText.range(of: kw, options: [.caseInsensitive])
                        if range.location != NSNotFound {
                            attributed.addAttributes([
                                .font: highlightFont,
                                .foregroundColor: accentColor
                            ], range: range)
                        }
                    }
                }
            }

            let measured = attributed.boundingRect(
                with: NSSize(width: maxTextWidth, height: CGFloat(height) * 0.4),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).integral

            let stripeW: CGFloat = style.visualEffect == .broadcastBar ? max(6, fontSize * 0.22) : 0
            let padX = max(12, fontSize * 0.6)
            let padY = max(6, fontSize * 0.3)
            let boxW = min(zone == nil ? CGFloat(width) - 24 : CGFloat(width) / 2 - 16, measured.width + padX * 2 + stripeW)
            let boxH = measured.height + padY * 2

            // positionY: 0.0=상단, 1.0=하단 -> CGContext(좌하단 원점)으로 변환 + 애니메이션 세로 오프셋
            let animOffsetPx = CGFloat(frameState.offsetYFraction) * CGFloat(height)
            var centerY = CGFloat(height) * CGFloat(1.0 - style.positionY) - animOffsetPx
            centerY = min(CGFloat(height) - boxH / 2 - 12, max(boxH / 2 + 12, centerY))

            var boxMinY = centerY - boxH / 2
            var boxMaxY = centerY + boxH / 2
            for band in occupiedBands {
                if boxMinY <= band.upperBound + 6 && boxMaxY >= band.lowerBound - 6 {
                    boxMinY = band.upperBound + 8
                    boxMaxY = boxMinY + boxH
                }
            }
            boxMaxY = min(CGFloat(height) - 12, boxMaxY)
            boxMinY = max(12, boxMaxY - boxH)
            occupiedBands.append(boxMinY...boxMaxY)

            let boxRect = CGRect(
                x: zoneCenterX - boxW / 2,
                y: boxMinY,
                width: boxW,
                height: boxH
            )

            ctx.saveGState()
            ctx.setAlpha(CGFloat(frameState.opacity))
            if abs(frameState.scale - 1.0) > 0.002 {
                let cx = boxRect.midX
                let cy = boxRect.midY
                ctx.translateBy(x: cx, y: cy)
                ctx.scaleBy(x: CGFloat(frameState.scale), y: CGFloat(frameState.scale))
                ctx.translateBy(x: -cx, y: -cy)
            }

            let radius = max(0, CGFloat(style.cornerRadius) * scaleFactor)
            let drawBox = style.visualEffect != .cinemaLetterbox && (style.backgroundOpacity > 0.02 || style.visualEffect == .broadcastBar || style.visualEffect == .glassPill)
            if drawBox {
                let bgRGB = SubtitleRenderStyle.parseHexRGB(style.backgroundColorHex)
                let effAlpha: CGFloat = style.visualEffect == .broadcastBar
                    ? CGFloat(max(0.75, style.backgroundOpacity))
                    : (style.visualEffect == .glassPill ? CGFloat(max(0.45, style.backgroundOpacity * 0.65)) : CGFloat(style.backgroundOpacity))
                let bgColor = NSColor(
                    srgbRed: CGFloat(bgRGB.r) / 255.0,
                    green: CGFloat(bgRGB.g) / 255.0,
                    blue: CGFloat(bgRGB.b) / 255.0,
                    alpha: effAlpha
                )
                let path = NSBezierPath(roundedRect: boxRect, xRadius: radius, yRadius: radius)
                bgColor.setFill()
                path.fill()

                if style.visualEffect == .glassPill {
                    NSColor.white.withAlphaComponent(0.32).setStroke()
                    path.lineWidth = max(1, scaleFactor * 0.8)
                    path.stroke()
                } else if style.visualEffect == .neonGlow && style.backgroundOpacity > 0.05 {
                    accentColor.withAlphaComponent(0.55).setStroke()
                    path.lineWidth = max(1, scaleFactor)
                    path.stroke()
                } else if style.visualEffect == .broadcastBar {
                    let stripeRect = CGRect(x: boxRect.minX, y: boxRect.minY, width: stripeW, height: boxRect.height)
                    accentColor.setFill()
                    NSBezierPath(rect: stripeRect).fill()
                }
            }

            let textRect = CGRect(
                x: boxRect.minX + stripeW + padX,
                y: boxRect.minY + padY,
                width: boxRect.width - stripeW - padX * 2,
                height: boxRect.height - padY * 2
            )
            attributed.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
            ctx.restoreGState()
        }

        guard let cgImage = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }
}

/// 편집 프로젝트를 MP4(하드섭 / 소프트섭 / 무손실 빠른 컷) 또는 자막 파일로 내보내는 실행기입니다.
actor VideoEditExporter {
    /// 마지막 방송 납품 결과(QC 보고서·부가 파일).
    private(set) var lastBroadcastOutput: BroadcastMasterService.Output?
    private var activeExportSession: AVAssetExportSession?
    private var activeFFmpegProcess: Process?
    private var isCancelled = false

    func cancel() {
        isCancelled = true
        activeExportSession?.cancelExport()
        if let proc = activeFFmpegProcess, proc.isRunning {
            proc.terminate()
        }
    }

    /// AVFoundation이 읽을 수 없는 컨테이너만 프로젝트 옆에 오디오 사본을 만듭니다.
    func prepareAudio(_ track: AudioBGMTrack, directory: URL) async throws -> AudioBGMTrack {
        let asset = AVURLAsset(url: track.sourceURL)
        if let source = try? await asset.loadTracks(withMediaType: .audio).first,
           (try? await source.load(.isDecodable)) == true {
            return track
        }
        try checkNotCancelled()
        guard let info = await VideoCompatibilityInspector.shared.inspect(url: track.sourceURL)?.info,
              info.hasAudio else { throw VideoLingoError.mediaHasNoAudio }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        try checkNotCancelled()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appending(path: "audio-\(track.id).m4a")
        let span = track.sourceEnd - track.sourceStart
        do {
            try await runFFmpeg(executable: ffmpeg, arguments: [
                "-v", "error", "-nostdin", "-ss", String(track.sourceStart), "-i", track.sourcePath,
                "-t", String(span), "-map", "0:a:0", "-vn", "-c:a", "aac", "-b:a", "256k", output.path
            ])
            try checkNotCancelled()
            guard try await AVURLAsset(url: output).loadTracks(withMediaType: .audio).first != nil else {
                throw VideoLingoError.mediaHasNoAudio
            }
            var converted = track
            converted.sourcePath = output.path
            converted.sourceDuration = span
            converted.segment?.start = 0
            converted.segment?.end = span
            return converted
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// 별도 저장은 타임라인의 앞 무음과 반복을 제외한 편집 구간 한 번을 출력합니다.
    func exportAudio(_ track: AudioBGMTrack, to destination: URL,
                     onProgress: @escaping @Sendable (Double, String) -> Void) async throws -> URL {
        guard !SafeFile.isSame(track.sourceURL, destination) else {
            throw CocoaError(.fileWriteFileExists)
        }
        var solo = track
        solo.timelineStart = 0
        solo.isLooping = false
        solo.isMuted = false
        let composition = AVMutableComposition()
        let inputs = try await VideoEditCompositionBuilder.insertAudio(
            [solo], into: composition, duration: solo.effectiveDuration, subtitles: [])
        try checkNotCancelled()
        guard !inputs.isEmpty, let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A)
        else { throw VideoLingoError.mediaHasNoAudio }
        let mix = AVMutableAudioMix()
        mix.inputParameters = inputs
        session.audioMix = mix
        session.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
        let file = SafeFile.staging(for: destination)
        activeExportSession = session
        let poll = Task {
            while !Task.isCancelled {
                onProgress(Double(self.activeExportSession?.progress ?? 0), "음성 파일 저장 중…")
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer {
            poll.cancel()
            activeExportSession = nil
            try? FileManager.default.removeItem(at: file)
        }
        try await session.export(to: file, as: .m4a, isolation: self)
        try checkNotCancelled()
        try SafeFile.commit(file, to: destination)
        return destination
    }

    func previewMasterAudio(project: VideoEditProject, at time: Double, bypass: Bool) async throws -> Data {
        let start = min(max(0, time), max(0, project.totalDuration - 0.25))
        let length = min(8, project.totalDuration - start)
        guard length > 0 else { throw VideoLingoError.mediaHasNoAudio }
        let built = try await VideoEditCompositionBuilder.build(project: project)
        try checkNotCancelled()
        guard let session = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetAppleM4A)
            else { throw VideoLingoError.mediaHasNoAudio }
        let file = FileManager.default.temporaryDirectory.appending(path: "mix-\(UUID().uuidString).m4a")
        let wet = file.deletingPathExtension().appendingPathExtension("wav")
        activeExportSession = session
        defer {
            activeExportSession = nil
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: wet)
        }
        session.audioMix = built.audioMix
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48000),
                                        duration: CMTime(seconds: length, preferredTimescale: 48000))
        try await session.export(to: file, as: .m4a, isolation: self)
        try checkNotCancelled()
        let chain = project.exportOptions.masterFilters
        if bypass || chain.isEmpty { return try Data(contentsOf: file) }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("음향 효과를 들으려면 FFmpeg가 필요합니다.")
        }
        try await runFFmpeg(executable: ffmpeg, arguments: ["-v", "error", "-i", file.path,
            "-af", chain.joined(separator: ","), "-t", String(length), "-ar", "48000", wet.path])
        try checkNotCancelled()
        return try Data(contentsOf: wet)
    }

    /// 다 만든 뒤에야 저장할 자리에 넣습니다. 실패하거나 취소하면 그 자리에 있던 파일은 그대로 남습니다.
    func export(
        project: VideoEditProject,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        let sources = project.clips.map(\.sourcePath) + project.overlayClips.map(\.sourcePath) + project.mixTracks.map(\.sourcePath)
        guard !Set(sources).contains(where: { SafeFile.isSame(URL(filePath: $0), destinationURL) }) else {
            throw VideoLingoError.modelUnavailable("편집에 쓰고 있는 원본 파일 위에는 저장할 수 없습니다. 다른 이름을 고르세요.")
        }
        let options = project.exportOptions
        // 방송 납품은 부가 파일과 함께 BroadcastMasterService가 바꿔 넣습니다.
        if options.mode == .subtitleOnly || options.broadcast.isEnabled {
            return try await render(project: project, to: destinationURL, onProgress: onProgress)
        }
        let staged = SafeFile.staging(for: destinationURL)
        defer { try? FileManager.default.removeItem(at: staged) }
        _ = try await render(project: project, to: staged, onProgress: onProgress)
        try checkNotCancelled()
        try SafeFile.commit(staged, to: destinationURL)
        if options.alsoSaveSRTSidecar { writeSidecarSRTIfNonEmpty(tracks: project.subtitleTracks, beside: destinationURL) }
        return destinationURL
    }

    private func render(
        project: VideoEditProject,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        isCancelled = false
        var project = project
        project.clips = EditTimelineEngine.joining(project.clips, scope: .continuous)
        let options = project.exportOptions
        lastBroadcastOutput = nil
        if options.mode != .subtitleOnly, !options.masterAudio.filters.isEmpty,
           FFmpegToolLocator.executable(named: "ffmpeg") == nil {
            throw VideoLingoError.modelUnavailable("EQ와 음향 효과를 적용하려면 FFmpeg가 필요합니다.")
        }

        // 방송 납품: 편집본을 임시 MP4로 만든 뒤 규격 마스터(음량·색 범위·프레임레이트)로 다시 인코딩하고 QC합니다.
        if options.broadcast.isEnabled, options.mode != .subtitleOnly {
            let temp = FileManager.default.temporaryDirectory.appending(path: "vl-broadcast-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: temp) }
            var inner = project
            inner.exportOptions.broadcast.isEnabled = false
            inner.exportOptions.normalizeLoudness = false
            inner.exportOptions.alsoSaveSRTSidecar = false
            _ = try await export(project: inner, to: temp) { p, message in onProgress(p * 0.5, message) }
            try checkNotCancelled()
            let output = try await BroadcastMasterService.master(
                input: temp, output: destinationURL, project: project, options: options.broadcast
            ) { p, message in onProgress(0.5 + p * 0.5, message) }
            lastBroadcastOutput = output
            return output.masterURL
        }

        switch options.mode {
        case .subtitleOnly:
            onProgress(0.3, "자막 파일 생성 중…")
            let content: String = switch options.subtitleFileFormat {
            case .srt: ASSSubtitleExporter.srt(tracks: project.subtitleTracks)
            case .vtt: ASSSubtitleExporter.webVTT(tracks: project.subtitleTracks)
            case .ass: ASSSubtitleExporter.ass(tracks: project.subtitleTracks)
            }
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw VideoLingoError.invalidPayload
            }
            try content.write(to: destinationURL, atomically: true, encoding: .utf8)
            onProgress(1.0, "자막 내보내기 완료")
            return destinationURL

        case .losslessCopyMP4:
            guard !project.clips.isEmpty else { throw VideoLingoError.invalidPayload }
            let canStreamCopy = FFmpegToolLocator.executable(named: "ffmpeg") != nil
                && options.masterFilters.isEmpty
                && project.mixTracks.isEmpty
                && project.dubbingTrack == nil
                && !project.hasActiveVideoFilters
                && project.clips.allSatisfy {
                    abs($0.playbackRate - 1.0) < 0.005
                        && abs($0.volume - 1.0) < 0.01
                        && !$0.isMuted
                        && !$0.hasAudioEnvelope
                }
            // 코덱·크기·방향·fps가 다른 영상은 스트림 복사로 이을 수 없습니다(깨진 화면). 그때는 다시 인코딩합니다.
            let uniformSources = VideoMergePlanner.isUniform(await MergeSourceProbe.infos(for: project.clips), compareFrameRate: true)
            if canStreamCopy && uniformSources {
                try await exportLosslessCopyWithFFmpeg(project: project, to: destinationURL, onProgress: onProgress)
            } else {
                try await exportWithAVFoundation(
                    project: project,
                    to: destinationURL,
                    burnInSubtitles: false,
                    onProgress: onProgress
                )
            }
            onProgress(1.0, "내보내기 완료")
            return destinationURL

        case .softSubtitleMP4:
            guard !project.clips.isEmpty else { throw VideoLingoError.invalidPayload }
            let hasSubtitles = project.subtitleTracks.contains { $0.isVisible && !$0.cues.isEmpty }
            if hasSubtitles, let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") {
                let tempVideo = FileManager.default.temporaryDirectory
                    .appending(path: "vl-edit-soft-\(UUID().uuidString).mp4")
                let tempSRT = FileManager.default.temporaryDirectory
                    .appending(path: "vl-edit-soft-\(UUID().uuidString).srt")
                defer {
                    try? FileManager.default.removeItem(at: tempVideo)
                    try? FileManager.default.removeItem(at: tempSRT)
                }
                try await exportWithAVFoundation(
                    project: project,
                    to: tempVideo,
                    burnInSubtitles: false,
                    progressScale: 0.85,
                    onProgress: onProgress
                )
                try checkNotCancelled()
                onProgress(0.88, "소프트 자막 트랙(mov_text) 병합 중…")
                let srtContent = ASSSubtitleExporter.srt(tracks: project.subtitleTracks)
                try srtContent.write(to: tempSRT, atomically: true, encoding: .utf8)
                try? FileManager.default.removeItem(at: destinationURL)
                try await runFFmpeg(
                    executable: ffmpeg,
                    arguments: [
                        "-y", "-v", "error",
                        "-i", tempVideo.path,
                        "-i", tempSRT.path,
                        "-map", "0:v",
                        "-map", "0:a?",
                        "-map", "1:0",
                        "-c:v", "copy",
                        "-c:a", "copy",
                        "-c:s", "mov_text",
                        "-metadata:s:s:0", "language=kor",
                        "-movflags", "+faststart",
                        destinationURL.path
                    ]
                )
            } else {
                try await exportWithAVFoundation(
                    project: project,
                    to: destinationURL,
                    burnInSubtitles: false,
                    onProgress: onProgress
                )
            }
            onProgress(1.0, "소프트 자막 MP4 내보내기 완료")
            return destinationURL

        case .burnInMP4:
            guard !project.clips.isEmpty else { throw VideoLingoError.invalidPayload }
            try await exportWithAVFoundation(
                project: project,
                to: destinationURL,
                burnInSubtitles: true,
                onProgress: onProgress
            )
            onProgress(1.0, "하드섭 MP4 내보내기 완료")
            return destinationURL
        }
    }

    // MARK: - AVFoundation 하드웨어 가속 내보내기 (하드섭 포함)

    private func exportWithAVFoundation(
        project: VideoEditProject,
        to destinationURL: URL,
        burnInSubtitles: Bool,
        progressScale: Double = 1.0,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        if project.graphicLayers.contains(where: { !$0.hidden }) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("base.mp4")
            var base = project
            base.graphicLayers = []
            base.exportOptions.codec = .h264
            try await exportWithAVFoundation(project: base, to: url, burnInSubtitles: burnInSubtitles, progressScale: progressScale * 0.45, onProgress: onProgress)
            try await compositeGraphics(project, url, destinationURL, progressScale, onProgress)
            return
        }
        // V2 오버레이(B-Roll·PiP·분할 화면) · 클립 전환효과(xfade) 또는 hev1·MKV·WebM·AV1 소스가 포함된 경우 FFmpeg 리얼 코덱/멀티트랙 파이프라인으로 자동 전환합니다.
        let usedLayers = project.overlayClips.filter { $0.videoHidden != true || (!$0.isImage && !$0.isMuted && $0.volume > 0) }
        if let missing = usedLayers.first(where: { !FileManager.default.fileExists(atPath: $0.sourcePath) }) {
            throw VideoLingoError.modelUnavailable("영상 트랙 파일을 찾을 수 없습니다: \(missing.displayName)")
        }
        let hasActiveOverlays = !usedLayers.isEmpty
        let hasActiveTransitions = project.clips.contains { $0.transitionIn.isActive }
        let hasActiveProEffects = !project.trackedAttachments.isEmpty || project.clips.contains { $0.hasActiveProEffects }
            || project.exportOptions.frameRate != .original
            || (project.colorEffect.isEnabled && (project.colorEffect.advanced?.isIdentity == false))
            || (project.dynamicReframe?.isActive == true)
            || project.exportOptions.voiceEnhancement.isActive
        let needsFFmpeg = (hasActiveOverlays || hasActiveTransitions || hasActiveProEffects || project.exportOptions.codec.requiresFFmpeg) ? true : (await clipsRequireFFmpegExport(project.clips))
        if needsFFmpeg {
            try await exportWithFFmpegRealCodec(
                project: project,
                to: destinationURL,
                burnInSubtitles: burnInSubtitles,
                progressScale: progressScale,
                onProgress: onProgress
            )
            return
        }

        onProgress(0.02, "타임라인 컴포지션 준비 중…")
        let built = try await VideoEditCompositionBuilder.build(project: project)
        try checkNotCancelled()

        let preset = project.exportOptions.codec == .hevc
            ? AVAssetExportPresetHEVCHighestQuality
            : AVAssetExportPresetHighestQuality

        guard let session = AVAssetExportSession(asset: built.composition, presetName: preset) else {
            throw VideoLingoError.modelUnavailable("AVAssetExportSession을 초기화할 수 없습니다.")
        }
        activeExportSession = session
        defer { activeExportSession = nil }

        try? FileManager.default.removeItem(at: destinationURL)
        session.outputURL = destinationURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        session.audioMix = built.audioMix

        let hasVisibleCues = burnInSubtitles && project.subtitleTracks.contains { $0.isVisible && !$0.cues.isEmpty }
        if let videoComp = VideoEditCompositionBuilder.makeVideoComposition(
            for: built,
            project: project,
            burnInSubtitles: burnInSubtitles
        ) {
            session.videoComposition = videoComp
        }

        let phaseLabel = hasVisibleCues
            ? "자막·효과 합성 및 VideoToolbox 인코딩 중…"
            : (project.hasActiveVideoFilters || !project.mixTracks.isEmpty ? "화면 효과·오디오 믹스 인코딩 중…" : "영상 인코딩 중…")
        onProgress(0.05 * progressScale, phaseLabel)

        let pollTask = Task {
            while !Task.isCancelled {
                let p = Double(self.activeExportSession?.progress ?? 0)
                onProgress(min(0.99, max(0.05, p)) * progressScale, phaseLabel)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { pollTask.cancel() }

        nonisolated(unsafe) let exportSession = session
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exportSession.exportAsynchronously {
                continuation.resume()
            }
        }

        if isCancelled || session.status == .cancelled {
            try? FileManager.default.removeItem(at: destinationURL)
            throw CancellationError()
        }
        if session.status != .completed {
            try? FileManager.default.removeItem(at: destinationURL)
            // AVAssetExportSession 실패 시 FFmpeg 리얼 코덱 폴백을 자동 시도합니다.
            if FFmpegToolLocator.executable(named: "ffmpeg") != nil {
                try await exportWithFFmpegRealCodec(
                    project: project,
                    to: destinationURL,
                    burnInSubtitles: burnInSubtitles,
                    progressScale: progressScale,
                    onProgress: onProgress
                )
                return
            }
            let detail = session.error?.localizedDescription ?? "알 수 없는 오류(\(session.status.rawValue))"
            throw VideoLingoError.modelUnavailable("영상 내보내기 실패: \(detail)")
        }

        // Phase 3: AI 오디오 어시스턴트 -16 LUFS 라우드니스 정규화 후처리 (비디오는 무손실 copy)
        if !project.exportOptions.masterFilters.isEmpty,
           let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") {
            try checkNotCancelled()
            onProgress(0.95 * progressScale, "마스터 음향 처리 중…")
            let rawTemp = FileManager.default.temporaryDirectory
                .appending(path: "vl-loudnorm-\(UUID().uuidString).mp4")
            try? FileManager.default.removeItem(at: rawTemp)
            try FileManager.default.moveItem(at: destinationURL, to: rawTemp)
            defer { try? FileManager.default.removeItem(at: rawTemp) }
            try await runFFmpeg(
                executable: ffmpeg,
                arguments: [
                    "-y", "-v", "error",
                    "-i", rawTemp.path,
                    "-map", "0:v:0",
                    "-map", "0:a:0?",
                    "-c:v", "copy",
                    "-af", project.exportOptions.masterFilters.joined(separator: ","), "-t", String(project.totalDuration),
                    "-ar", "48000", "-c:a", "aac",
                    "-b:a", "256k",
                    "-movflags", "+faststart",
                    destinationURL.path
                ]
            )
        }
    }

    // MARK: - FFmpeg 리얼 코덱(hev1·MKV·WebM·AV1) VideoToolbox 편집 내보내기

    private func clipsRequireFFmpegExport(_ clips: [VideoClipSegment]) async -> Bool {
        var seen = Set<String>()
        for clip in clips {
            guard seen.insert(clip.sourcePath).inserted else { continue }
            if let assessment = await VideoCompatibilityInspector.shared.inspect(url: clip.sourceURL),
               assessment.needsCompatibilityProxy {
                return true
            }
            let asset = AVURLAsset(url: clip.sourceURL)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return true }
            let decodable = (try? await track.load(.isDecodable)) ?? false
            if !decodable { return true }
        }
        return false
    }

    private func exportWithFFmpegRealCodec(
        project: VideoEditProject,
        to destinationURL: URL,
        burnInSubtitles: Bool,
        progressScale: Double = 1.0,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("FFmpeg가 필요합니다 (`brew install ffmpeg`).")
        }
        try checkNotCancelled()
        try? FileManager.default.removeItem(at: destinationURL)

        let workDir = FileManager.default.temporaryDirectory
            .appending(path: "vl-edit-ffmpeg-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let useHEVC = project.exportOptions.codec == .hevc
        let videoCodec = useHEVC ? "hevc_videotoolbox" : "h264_videotoolbox"
        let hasVisibleCues = burnInSubtitles && project.subtitleTracks.contains { $0.isVisible && !$0.cues.isEmpty }

        let outputCodec: [String] = switch project.exportOptions.codec {
        case .av1: ["-c:v", "libsvtav1", "-preset", "8", "-crf", "28", "-pix_fmt", "yuv420p"]
        case .vp9: ["-c:v", "libvpx-vp9", "-row-mt", "1", "-crf", "30", "-b:v", "0", "-pix_fmt", "yuv420p"]
        case .hevc: ["-c:v", videoCodec, "-q:v", "80", "-tag:v", "hvc1"]
        case .h264: ["-c:v", videoCodec, "-q:v", "80"]
        }

        // 여러 영상 합치기: 크기·방향·fps가 다르면 클립마다 같은 캔버스로 맞춰야 이어 붙이기·전환이 깨지지 않습니다.
        let mergeInfos = await MergeSourceProbe.infos(for: project.clips)
        let mergeNormalize: String? = VideoMergePlanner.isUniform(mergeInfos, compareFrameRate: true) ? nil : {
            let canvas = VideoMergePlanner.canvas(for: mergeInfos, aspect: project.aspectPreset)
            return VideoMergePlanner.ffmpegNormalizeFilter(width: canvas.width, height: canvas.height,
                                                           fps: mergeInfos.first?.fps ?? 30, fit: project.mixedSourceFit)
        }()
        func normalizePartIfNeeded(_ part: URL) async throws {
            guard let mergeNormalize else { return }
            let fitted = part.deletingPathExtension().appendingPathExtension("fit.mp4")
            var fitArgs = ["-y", "-v", "error", "-i", part.path, "-vf", mergeNormalize, "-c:a", "copy", "-c:v", videoCodec, "-q:v", "80"]
            if useHEVC { fitArgs += ["-tag:v", "hvc1"] }
            fitArgs += ["-movflags", "+faststart", fitted.path]
            try await runFFmpeg(executable: ffmpeg, arguments: fitArgs)
            try? FileManager.default.removeItem(at: part)
            try FileManager.default.moveItem(at: fitted, to: part)
        }

        // 1) 클립별 정확한 트리밍 · 배속 · 음량 처리 후 임시 MP4(VideoToolbox 고화질) 생성
        var partURLs: [URL] = []
        var actualPartDurations: [TimeInterval] = []
        let splits = VideoEditCompositionBuilder.audioSplits(for: project.clips)
        let totalClips = max(1, project.clips.count)
        for (idx, clip) in project.clips.enumerated() {
            try checkNotCancelled()
            let baseProgress = 0.05 + 0.60 * (Double(idx) / Double(totalClips))
            onProgress(baseProgress * progressScale, "리얼 코덱 클립 \(idx + 1)/\(totalClips) 처리 중…")

            let partURL = workDir.appending(path: String(format: "clip_%03d.mp4", idx))

            // 1단계 전문 편집 A: 프리즈 프레임(정지 화면) 클립 전용 생성
            if let freeze = clip.freezeFrame {
                let frameImgURL = workDir.appending(path: String(format: "freeze_%03d.png", idx))
                try await runFFmpeg(
                    executable: ffmpeg,
                    arguments: [
                        "-y", "-v", "error",
                        "-ss", String(format: "%.6f", freeze.sourceTime),
                        "-i", clip.sourcePath,
                        "-frames:v", "1",
                        frameImgURL.path
                    ]
                )
                let frameInfo = await ProEditingRenderer.frameInfo(url: clip.sourceURL)
                var vfList = ["scale=\(frameInfo.width):\(frameInfo.height),format=yuv420p"]
                vfList.append(contentsOf: ProEditingFFmpegBuilder.keyframeVideoFilters(
                    keyframes: clip.keyframes, clipDuration: freeze.duration, width: frameInfo.width, height: frameInfo.height, fps: 30))
                let freezeGraph = try Self.proMaskedGraph(clip: clip, chain: vfList, input: "", output: "", index: idx,
                                                          workDir: workDir, width: frameInfo.width, height: frameInfo.height, fps: 30)
                var freezeArgs = [
                    "-y", "-v", "error",
                    "-loop", "1", "-framerate", "30", "-i", frameImgURL.path,
                    "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo",
                    "-map", "0:v:0", "-map", "1:a:0",
                    "-vf", freezeGraph,
                    "-t", String(format: "%.6f", freeze.duration),
                    "-ar", "48000", "-ac", "2", "-c:a", "aac", "-b:a", "256k",
                    "-c:v", videoCodec, "-q:v", "80"
                ]
                if useHEVC { freezeArgs += ["-tag:v", "hvc1"] }
                freezeArgs += ["-movflags", "+faststart", partURL.path]
                try await runFFmpeg(executable: ffmpeg, arguments: freezeArgs)
                try await normalizePartIfNeeded(partURL)
                partURLs.append(partURL)
                actualPartDurations.append(freeze.duration)
                continue
            }

            let info = await VideoCompatibilityInspector.shared.inspect(url: clip.sourceURL)?.info
            let hasRealAudio: Bool
            if let info {
                hasRealAudio = info.hasAudio
            } else {
                let asset = AVURLAsset(url: clip.sourceURL)
                hasRealAudio = ((try? await asset.loadTracks(withMediaType: .audio))?.isEmpty == false)
            }
            let silence = clip.detachedAudioID != nil || clip.isMuted || !hasRealAudio
            let rawTrimDuration = max(0.1, clip.sourceEnd - clip.sourceStart)

            // 1단계 전문 편집 B: 속도 곡선(Speed Ramp) 활성화 시 구간별 가변 배속 합성
            if let curve = clip.speedCurve, curve.isActive {
                let segments = curve.segments(for: rawTrimDuration)
                var complexParts: [String] = []
                var concatInputs = ""
                for (sIdx, seg) in segments.enumerated() {
                    let sStr = String(format: "%.4f", seg.start)
                    let eStr = String(format: "%.4f", seg.end)
                    let rStr = String(format: "%.4f", seg.rate)
                    complexParts.append("[0:v]trim=start=\(sStr):end=\(eStr),setpts=(PTS-STARTPTS)/\(rStr)[sv\(sIdx)]")
                    if silence {
                        let outLen = String(format: "%.4f", max(0.05, (seg.end - seg.start) / seg.rate))
                        complexParts.append("[1:a]atrim=0:\(outLen),asetpts=PTS-STARTPTS[sa\(sIdx)]")
                    } else {
                        let atempo = ProEditingFFmpegBuilder.atempoChain(for: seg.rate).joined(separator: ",")
                        complexParts.append("[0:a]atrim=start=\(sStr):end=\(eStr),asetpts=PTS-STARTPTS,\(atempo)[sa\(sIdx)]")
                    }
                    concatInputs += "[sv\(sIdx)][sa\(sIdx)]"
                }
                complexParts.append("\(concatInputs)concat=n=\(segments.count):v=1:a=1[cv0][ca0]")
                var postV: [String] = []
                var postA: [String] = ["aresample=async=1:first_pts=0", "volume=\(silence ? 0.0 : clip.volume)"]
                if clip.isReversed {
                    postV.append("reverse")
                    if !silence { postA.append("areverse") }
                }
                if let stab = ProEditingFFmpegBuilder.stabilizationFilter(for: clip.stabilization) { postV.append(stab) }
                let curveInfo = await ProEditingRenderer.frameInfo(url: clip.sourceURL)
                postV.append(contentsOf: ProEditingFFmpegBuilder.keyframeVideoFilters(
                    keyframes: clip.keyframes, clipDuration: clip.effectiveDuration,
                    width: curveInfo.width, height: curveInfo.height, fps: curveInfo.fps))
                let curveMasked = clip.mask?.isActive == true
                if !curveMasked, let mergeNormalize { postV.append(mergeNormalize) }
                let vOutLabel: String
                if curveMasked {
                    complexParts.append(try Self.proMaskedGraph(clip: clip, chain: postV, input: "[cv0]", output: "[cvout]", index: idx,
                                                                workDir: workDir, width: curveInfo.width, height: curveInfo.height, fps: curveInfo.fps))
                    vOutLabel = "cvout"
                } else if !postV.isEmpty {
                    complexParts.append("[cv0]\(postV.joined(separator: ","))[cvout]")
                    vOutLabel = "cvout"
                } else {
                    vOutLabel = "cv0"
                }
                complexParts.append("[ca0]\(postA.joined(separator: ","))[caout]")

                var curveArgs = [
                    "-y", "-v", "error",
                    "-ss", String(format: "%.6f", clip.sourceStart),
                    "-t", String(format: "%.6f", rawTrimDuration),
                    "-i", clip.sourcePath
                ]
                if silence { curveArgs += ["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo"] }
                curveArgs += [
                    "-filter_complex", complexParts.joined(separator: ";"),
                    "-map", "[\(vOutLabel)]", "-map", "[caout]",
                    "-ar", "48000", "-ac", "2", "-c:a", "aac", "-b:a", "256k",
                    "-c:v", videoCodec, "-q:v", "80"
                ]
                if useHEVC { curveArgs += ["-tag:v", "hvc1"] }
                curveArgs += ["-movflags", "+faststart", partURL.path]
                try await runFFmpeg(executable: ffmpeg, arguments: curveArgs)
                if curveMasked { try await normalizePartIfNeeded(partURL) }
                partURLs.append(partURL)
                let probedDur = (try? await AVURLAsset(url: partURL).load(.duration).seconds) ?? clip.effectiveDuration
                actualPartDurations.append(probedDur.isFinite && probedDur > 0.1 ? probedDur : clip.effectiveDuration)
                continue
            }

            var args = [
                "-y", "-v", "error",
                "-ss", String(format: "%.6f", clip.sourceStart),
                "-t", String(format: "%.6f", rawTrimDuration),
                "-i", clip.sourcePath
            ]
            let split = splits[idx]
            let extra = split.lead + split.tail
            if silence {
                args += ["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo"]
            } else if extra > 0 {
                args += ["-ss", String(format: "%.6f", max(0, clip.sourceStart - split.lead)),
                         "-t", String(format: "%.6f", rawTrimDuration + extra), "-i", clip.sourcePath]
            }
            args += ["-map", "0:v:0", "-map", (silence || extra > 0) ? "1:a:0" : "0:a:0"]
            // 오디오 PTS를 0부터 깔끔하게 정규화해 -ss 시크 후 무음·싱크 밀림을 방지합니다.
            var videoFilters: [String] = []
            var audioFilters = ["aresample=async=1:first_pts=0", "volume=\(silence ? 0.0 : clip.volume)"]
            if abs(clip.playbackRate - 1.0) > 0.005 {
                videoFilters.append("setpts=PTS/\(clip.playbackRate)")
                if !silence {
                    audioFilters.append(contentsOf: ProEditingFFmpegBuilder.atempoChain(for: clip.playbackRate))
                }
            }
            if clip.isReversed {
                videoFilters.append("reverse")
                if !silence { audioFilters.append("areverse") }
            }
            if let stab = ProEditingFFmpegBuilder.stabilizationFilter(for: clip.stabilization) {
                videoFilters.append(stab)
            }
            if !clip.keyframes.isEmpty || clip.mask?.isActive == true {
                let plainInfo = await ProEditingRenderer.frameInfo(url: clip.sourceURL)
                videoFilters.append(contentsOf: ProEditingFFmpegBuilder.keyframeVideoFilters(
                    keyframes: clip.keyframes, clipDuration: clip.effectiveDuration,
                    width: plainInfo.width, height: plainInfo.height, fps: plainInfo.fps))
                if clip.mask?.isActive == true {
                    args += ["-vf", try Self.proMaskedGraph(clip: clip, chain: videoFilters, input: "", output: "", index: idx,
                                                            workDir: workDir, width: plainInfo.width, height: plainInfo.height, fps: plainInfo.fps)]
                    videoFilters = []
                }
            }
            let plainMasked = clip.mask?.isActive == true
            if !plainMasked, let mergeNormalize { videoFilters.append(mergeNormalize) }
            if !videoFilters.isEmpty {
                args += ["-vf", videoFilters.joined(separator: ",")]
            }
            let audioDuration = clip.effectiveDuration + extra
            let overlapIn = split.lead + (idx > 0 ? splits[idx-1].tail : 0)
            let overlapOut = split.tail + (idx+1 < splits.count ? splits[idx+1].lead : 0)
            if !silence && clip.effectiveFadeIn > 0.001 && overlapIn <= 0.001 {
                let floor = clip.incomingGain > 0 ? ":silence=\(clip.incomingGain)" : ""
                audioFilters.append("afade=t=in:d=\(clip.effectiveFadeIn)\(floor)")
            }
            if !silence && clip.effectiveFadeOut > 0.001 && overlapOut <= 0.001 {
                let floor = clip.outgoingGain > 0 ? ":silence=\(clip.outgoingGain)" : ""
                audioFilters.append("afade=t=out:st=\(audioDuration - clip.effectiveFadeOut):d=\(clip.effectiveFadeOut)\(floor)")
            }
            args += [
                "-af", audioFilters.joined(separator: ","),
                "-ar", "48000", "-ac", "2",
                "-c:a", "aac", "-b:a", "256k",
                "-t", String(format: "%.6f", audioDuration)
            ]
            args += ["-c:v", videoCodec, "-q:v", "80"]
            if useHEVC {
                args += ["-tag:v", "hvc1"]
            }
            args += ["-movflags", "+faststart", partURL.path]
            try await runFFmpeg(executable: ffmpeg, arguments: args)
            if plainMasked { try await normalizePartIfNeeded(partURL) }
            partURLs.append(partURL)
            let probedDur = (try? await AVURLAsset(url: partURL).load(.duration).seconds) ?? clip.effectiveDuration
            actualPartDurations.append(probedDur.isFinite && probedDur > 0.1 ? probedDur : clip.effectiveDuration)
        }

        try checkNotCancelled()
        let mergedURL: URL
        if partURLs.count == 1 {
            // 첫 클립 단독에 진입 전환(암전/화이트/디졸브)이 있으면 페이드 인 적용
            if let firstTr = project.clips.first?.transitionIn, firstTr.isActive {
                onProgress(0.70 * progressScale, "영상 진입 전환 효과 적용 중…")
                let fadedURL = workDir.appending(path: "merged_fade.mp4")
                let colorArg = firstTr.type == .fadeToWhite ? ":color=white" : ""
                let fadeFilter = String(format: "fade=t=in:st=0:d=%.3f%@", min(firstTr.duration, max(0.2, (actualPartDurations.first ?? 1) * 0.5)), colorArg)
                var fArgs: [String] = ["-y", "-v", "error", "-i", partURLs[0].path, "-vf", fadeFilter, "-c:v", videoCodec, "-q:v", "80"]
                if useHEVC { fArgs += ["-tag:v", "hvc1"] }
                fArgs += ["-c:a", "copy", "-movflags", "+faststart", fadedURL.path]
                try await runFFmpeg(executable: ffmpeg, arguments: fArgs)
                mergedURL = fadedURL
            } else {
                mergedURL = partURLs[0]
            }
        } else if let xfadeGraph = VideoTransitionEngine.joinedGraph(clips: project.clips, splits: splits)
            ?? VideoTransitionEngine.buildFFmpegXfadeGraph(
            clipDurations: actualPartDurations,
            transitions: project.clips.map(\.transitionIn),
            hasAudio: true
        ) {
            onProgress(0.70 * progressScale, "클립 전환 효과(xfade) 합성 중…")
            mergedURL = workDir.appending(path: "merged_xfade.mp4")
            var xArgs: [String] = ["-y", "-v", "error"]
            for pURL in partURLs {
                xArgs += ["-i", pURL.path]
            }
            xArgs += ["-filter_complex", xfadeGraph.filterComplex]
            xArgs += ["-map", "[\(xfadeGraph.videoLabel)]"]
            if let audioLbl = xfadeGraph.audioLabel {
                xArgs += ["-map", "[\(audioLbl)]", "-ar", "48000", "-ac", "2", "-c:a", "aac", "-b:a", "256k"]
            } else {
                xArgs += ["-an"]
            }
            xArgs += ["-c:v", videoCodec, "-q:v", "80"]
            if useHEVC { xArgs += ["-tag:v", "hvc1"] }
            xArgs += ["-t", String(project.totalDuration), "-movflags", "+faststart", mergedURL.path]
            try await runFFmpeg(executable: ffmpeg, arguments: xArgs)
        } else {
            onProgress(0.70 * progressScale, "클립 병합 중…")
            let listURL = workDir.appending(path: "concat.txt")
            let listText = partURLs.map { "file '\($0.path.replacingOccurrences(of: "'", with: "'\\''"))'" }.joined(separator: "\n") + "\n"
            try listText.write(to: listURL, atomically: true, encoding: .utf8)
            mergedURL = workDir.appending(path: "merged.mp4")
            try await runFFmpeg(
                executable: ffmpeg,
                arguments: ["-y", "-v", "error", "-f", "concat", "-safe", "0", "-i", listURL.path, "-c", "copy", mergedURL.path]
            )
        }

        // 2) 화면 비율 크롭(동적 리프레임 추적 우선) · 해상도(4K 포함) · 색감(LUT·HSL·컬러휠·곡선) · 프레임레이트 · 하드섭 ASS 번인 필터 구성
        var vfFilters: [String] = []
        if let targetRatio = project.aspectPreset.targetAspectRatio {
            if let dynamicCrop = project.dynamicReframe?.ffmpegDynamicCropFilter(targetAspectRatio: targetRatio) {
                vfFilters.append(dynamicCrop)
            } else {
                let ratioStr = String(format: "%.6f", targetRatio)
                let focus = min(1, max(0, project.cropFocusX))
                vfFilters.append(String(format: "crop='if(gt(iw/ih,%@),ih*%@,iw)':'if(gt(iw/ih,%@),ih,iw/%@)':'(iw-out_w)*%.4f':'(ih-out_h)/2'", ratioStr, ratioStr, ratioStr, ratioStr, focus))
            }
        }
        if let maxLong = project.resolutionPreset.maxLongEdge {
            vfFilters.append("scale='if(gte(iw,ih),min(iw,\(maxLong)),-2)':'if(gte(iw,ih),-2,min(ih,\(maxLong)))'")
        }
        if let fps = project.exportOptions.frameRate.numericValue {
            vfFilters.append("fps=\(fps)")
        }
        if project.colorEffect.isEnabled && !project.colorEffect.isIdentity {
            vfFilters.append(String(
                format: "eq=brightness=%.3f:contrast=%.3f:saturation=%.3f",
                project.colorEffect.brightness,
                project.colorEffect.contrast,
                project.colorEffect.saturation
            ))
            if let adv = project.colorEffect.advanced {
                vfFilters.append(contentsOf: adv.ffmpegFilters())
            }
        }
        let needsCueStyles = project.subtitleTracks.contains { $0.isVisible && $0.cues.contains { $0.ink != nil || $0.wordStarts != nil } }
        let nativeCaptions = hasVisibleCues ? try (needsCueStyles || !TrackedExport.supportsASS(ffmpeg)) : false
        if hasVisibleCues && !nativeCaptions {
            let assURL = workDir.appending(path: "subtitles.ass")
            let assContent = ASSSubtitleExporter.ass(tracks: project.subtitleTracks)
            try assContent.write(to: assURL, atomically: true, encoding: .utf8)
            let escapedPath = assURL.path
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: ":", with: "\\:")
                .replacingOccurrences(of: "'", with: "\\'")
            vfFilters.append("ass='\(escapedPath)'")
        }

        try checkNotCancelled()
        let activeOverlays = project.videoLayers.filter { $0.videoHidden != true }
        let needsMasterAudio = !project.exportOptions.masterFilters.isEmpty
        let needsMix = !project.mixTracks.isEmpty || project.dubbingTrack != nil ||
            project.overlayClips.contains { !$0.isImage && !$0.isMuted && $0.volume > 0 }
        var mixURL: URL?
        if needsMix {
            onProgress(0.74 * progressScale, "오디오 트랙 믹싱 중…")
            var mixProject = project
            let length = try await AVURLAsset(url: mergedURL).load(.duration).seconds
            mixProject.clips = [VideoClipSegment(sourcePath: mergedURL.path, sourceDuration: length)]
            let built = try await VideoEditCompositionBuilder.build(project: mixProject)
            try checkNotCancelled()
            if let mix = built.audioMix {
                let url = workDir.appending(path: "mix.m4a")
                guard let session = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetAppleM4A)
                else { throw VideoLingoError.invalidPayload }
                activeExportSession = session
                defer { activeExportSession = nil }
                session.audioMix = mix
                session.outputURL = url
                session.outputFileType = .m4a
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    session.exportAsynchronously { continuation.resume() }
                }
                try checkNotCancelled()
                guard session.status == .completed else { throw session.error ?? VideoLingoError.invalidPayload }
                mixURL = url
            }
        }
        if !nativeCaptions && project.trackedAttachments.isEmpty && vfFilters.isEmpty && activeOverlays.isEmpty && !needsMasterAudio && mixURL == nil && !project.exportOptions.codec.requiresFFmpeg {
            onProgress(0.92 * progressScale, "최종 파일 저장 중…")
            try FileManager.default.moveItem(at: mergedURL, to: destinationURL)
            return
        }

        let statusDesc: String = {
            if !activeOverlays.isEmpty { return "멀티 비디오 V2 합성(B-Roll·PiP·분할) 및 인코딩 중…" }
            if hasVisibleCues && needsMasterAudio { return "자막 번인 · 마스터 음향 처리 중…" }
            if hasVisibleCues { return "리얼 코덱 자막 번인 · VideoToolbox 인코딩 중…" }
            if needsMasterAudio && vfFilters.isEmpty { return "마스터 음향 처리 중…" }
            return "화면 효과 · VideoToolbox 인코딩 중…"
        }()
        onProgress(0.78 * progressScale, statusDesc)

        var finalArgs: [String] = [
            "-y", "-v", "error",
            "-i", mergedURL.path
        ]

        if nativeCaptions || !activeOverlays.isEmpty || !project.trackedAttachments.isEmpty {
            // V2 오버레이 파일들을 추가 입력으로 연결하고 filter_complex로 합성합니다.
            for ov in activeOverlays {
                if ov.isImage {
                    finalArgs += ["-loop", "1", "-i", ov.sourcePath]
                } else {
                    finalArgs += ["-i", ov.sourcePath]
                }
            }

            // 기준 출력 해상도 측정
            var outW = 1920
            var outH = 1080
            if let inspected = await VideoCompatibilityInspector.shared.inspect(url: mergedURL),
               inspected.info.width > 0, inspected.info.height > 0 {
                let cropGeom = EditTimelineEngine.cropGeometry(
                    sourceWidth: Double(inspected.info.width),
                    sourceHeight: Double(inspected.info.height),
                    aspectPreset: project.aspectPreset,
                    focusX: project.cropFocusX,
                    resolutionPreset: project.resolutionPreset
                )
                outW = cropGeom.outputWidth
                outH = cropGeom.outputHeight
            }

            var complexParts: [String] = []
            // 1) 베이스 영상 크롭·해상도·색감(자막 번인은 오버레이 합성 후 최상단에 적용)
            var basePreFilters: [String] = []
            if let targetRatio = project.aspectPreset.targetAspectRatio {
                if let dynamicCrop = project.dynamicReframe?.ffmpegDynamicCropFilter(targetAspectRatio: targetRatio) {
                    basePreFilters.append(dynamicCrop)
                } else {
                    let ratioStr = String(format: "%.6f", targetRatio)
                    let focus = min(1, max(0, project.cropFocusX))
                    basePreFilters.append(String(format: "crop='if(gt(iw/ih,%@),ih*%@,iw)':'if(gt(iw/ih,%@),ih,iw/%@)':'(iw-out_w)*%.4f':'(ih-out_h)/2'", ratioStr, ratioStr, ratioStr, ratioStr, focus))
                }
            }
            basePreFilters.append("scale=\(outW):\(outH):force_original_aspect_ratio=decrease,pad=\(outW):\(outH):(ow-iw)/2:(oh-ih)/2")
            if let fps = project.exportOptions.frameRate.numericValue {
                basePreFilters.append("fps=\(fps)")
            }
            if project.colorEffect.isEnabled && !project.colorEffect.isIdentity {
                basePreFilters.append(String(
                    format: "eq=brightness=%.3f:contrast=%.3f:saturation=%.3f",
                    project.colorEffect.brightness,
                    project.colorEffect.contrast,
                    project.colorEffect.saturation
                ))
                if let adv = project.colorEffect.advanced {
                    basePreFilters.append(contentsOf: adv.ffmpegFilters())
                }
            }
            complexParts.append("[0:v]\(basePreFilters.joined(separator: ","))[vbase]")

            // 2) V2 오버레이(B-Roll · PiP · 분할 화면) 레이어 합성
            let overlayGraph = MultiVideoEngine.buildOverlayFilterGraph(
                baseLabel: "vbase",
                overlays: activeOverlays,
                inputIndexStart: 1,
                outputWidth: outW,
                outputHeight: outH
            )
            complexParts.append(contentsOf: overlayGraph.filters)
            var finalVideoLabel = overlayGraph.outputLabel

            for (i, item) in project.trackedAttachments.enumerated() {
                try Task.checkCancellation()
                let png = workDir.appending(path: "badge\(i).png")
                try await TrackedExport.render(item, to: png, height: outH)
                finalArgs += ["-loop", "1", "-framerate", "60", "-t", String(max(0.1, item.endTime - item.startTime + 0.05)), "-i", png.path]
                complexParts += TrackedExport.filters(item, index: i + 1 + activeOverlays.count, base: finalVideoLabel, output: "badge\(i)")
                finalVideoLabel = "badge\(i)"
            }
            // 3) 하드섭 자막은 V2 오버레이보다 위에 번인
            if nativeCaptions {
                let sequence = try TrackedExport.subtitleSequence(project, width: outW, height: outH, directory: workDir)
                finalArgs += ["-f", "concat", "-safe", "0", "-i", sequence.path]
                let index = activeOverlays.count + project.trackedAttachments.count + 1
                complexParts.append("[\(finalVideoLabel)][\(index):v]overlay=0:0:eof_action=pass[vsub]")
                finalVideoLabel = "vsub"
            } else if hasVisibleCues {
                let assURL = workDir.appending(path: "subtitles_overlay.ass")
                let assContent = ASSSubtitleExporter.ass(tracks: project.subtitleTracks)
                try assContent.write(to: assURL, atomically: true, encoding: .utf8)
                let escapedPath = assURL.path
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: ":", with: "\\:")
                    .replacingOccurrences(of: "'", with: "\\'")
                complexParts.append("[\(finalVideoLabel)]ass='\(escapedPath)'[vsub]")
                finalVideoLabel = "vsub"
            }

            if let mixURL { finalArgs += ["-i", mixURL.path] }
            let graph = workDir.appending(path: "layers.ffgraph")
            try complexParts.joined(separator: ";").write(to: graph, atomically: true, encoding: .utf8)
            if project.trackedAttachments.isEmpty {
                finalArgs += ["-filter_complex", complexParts.joined(separator: ";")]
            } else {
                finalArgs += ["-/filter_complex", graph.path]
            }
            finalArgs += ["-map", "[\(finalVideoLabel)]"]
            finalArgs += outputCodec
        } else {
            if let mixURL { finalArgs += ["-i", mixURL.path] }
            finalArgs += ["-map", "0:v:0"]
            if !vfFilters.isEmpty { finalArgs += ["-vf", vfFilters.joined(separator: ",")] }
            finalArgs += vfFilters.isEmpty && !project.exportOptions.codec.requiresFFmpeg ? ["-c:v", "copy"] : outputCodec
        }
        finalArgs += ["-map", mixURL == nil ? "0:a?" : "\(activeOverlays.count + project.trackedAttachments.count + (nativeCaptions ? 2 : 1)):a:0"]
        if needsMasterAudio {
            finalArgs += ["-af", project.exportOptions.masterFilters.joined(separator: ","), "-t", String(project.totalDuration), "-ar", "48000", "-ac", "2", "-c:a", "aac", "-b:a", "256k"]
        } else {
            finalArgs += ["-c:a", "copy"]
        }
        finalArgs += ["-movflags", "+faststart", destinationURL.path]
        try await runFFmpeg(executable: ffmpeg, arguments: finalArgs)
    }

    // MARK: - FFmpeg 무손실 빠른 컷·병합

    private func exportLosslessCopyWithFFmpeg(
        project: VideoEditProject,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("ffmpeg를 찾을 수 없습니다.")
        }
        try? FileManager.default.removeItem(at: destinationURL)

        if project.clips.count == 1 {
            let clip = project.clips[0]
            let rawDur = max(0.1, clip.sourceEnd - clip.sourceStart)
            onProgress(0.25, "무손실 빠른 컷 처리 중…")
            try await runFFmpeg(
                executable: ffmpeg,
                arguments: [
                    "-y", "-v", "error",
                    "-ss", String(format: "%.6f", clip.sourceStart),
                    "-t", String(format: "%.6f", rawDur),
                    "-i", clip.sourcePath,
                    "-map", "0:v:0",
                    "-map", "0:a:0?",
                    "-c:v", "copy",
                    "-af", "aresample=async=1:first_pts=0",
                    "-ar", "48000", "-ac", "2",
                    "-c:a", "aac", "-b:a", "256k",
                    "-avoid_negative_ts", "make_zero",
                    "-movflags", "+faststart",
                    destinationURL.path
                ]
            )
            return
        }

        let workDir = FileManager.default.temporaryDirectory
            .appending(path: "vl-edit-concat-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        var segmentFiles: [URL] = []
        let total = Double(project.clips.count)
        for (idx, clip) in project.clips.enumerated() {
            try checkNotCancelled()
            onProgress(0.1 + 0.7 * (Double(idx) / total), "클립 \(idx + 1)/\(project.clips.count) 빠른 추출 중…")
            let partURL = workDir.appending(path: String(format: "part_%03d.mp4", idx))
            let rawDur = max(0.1, clip.sourceEnd - clip.sourceStart)
            // 비디오는 무손실 복사(-c:v copy)로 초고속 유지하되, 오디오는 48kHz stereo AAC로 PTS 0 정규화해
            // 다중 클립 concat 후 QuickTime/AVPlayer에서 소리가 끊기거나 안 나오는 현상을 방지합니다.
            try await runFFmpeg(
                executable: ffmpeg,
                arguments: [
                    "-y", "-v", "error",
                    "-ss", String(format: "%.6f", clip.sourceStart),
                    "-t", String(format: "%.6f", rawDur),
                    "-i", clip.sourcePath,
                    "-map", "0:v:0",
                    "-map", "0:a:0?",
                    "-c:v", "copy",
                    "-af", "aresample=async=1:first_pts=0",
                    "-ar", "48000", "-ac", "2",
                    "-c:a", "aac", "-b:a", "256k",
                    "-avoid_negative_ts", "make_zero",
                    partURL.path
                ]
            )
            segmentFiles.append(partURL)
        }

        try checkNotCancelled()
        onProgress(0.85, "클립 병합 중…")
        let listURL = workDir.appending(path: "concat.txt")
        let listText = segmentFiles.map { url in
            let escaped = url.path.replacingOccurrences(of: "'", with: "'\\''")
            return "file '\(escaped)'"
        }.joined(separator: "\n") + "\n"
        try listText.write(to: listURL, atomically: true, encoding: .utf8)

        try await runFFmpeg(
            executable: ffmpeg,
            arguments: [
                "-y", "-v", "error",
                "-f", "concat",
                "-safe", "0",
                "-i", listURL.path,
                "-c", "copy",
                "-movflags", "+faststart",
                destinationURL.path
            ]
        )
    }

    private func writeSidecarSRTIfNonEmpty(tracks: [EditableSubtitleTrack], beside videoURL: URL) {
        let srt = ASSSubtitleExporter.srt(tracks: tracks)
        guard !srt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let srtURL = videoURL.deletingPathExtension().appendingPathExtension("srt")
        try? srt.write(to: srtURL, atomically: true, encoding: .utf8)
    }

    /// 마스크 PNG를 쓰고 키프레임 체인 뒤에 마스크를 합성하는 필터 그래프를 만듭니다. 마스크가 없으면 체인만 잇습니다.
    static func proMaskedGraph(clip: VideoClipSegment, chain: [String], input: String, output: String, index: Int,
                               workDir: URL, width: Int, height: Int, fps: Double) throws -> String {
        guard let mask = clip.mask, mask.isActive else {
            return input + (chain.isEmpty ? "null" : chain.joined(separator: ",")) + output
        }
        let maskURL = workDir.appending(path: String(format: "mask_%03d.png", index))
        try ProEditingRenderer.writeMaskPNG(mask, width: width & ~1, height: height & ~1, to: maskURL)
        return ProEditingFFmpegBuilder.maskedGraph(chain: chain.joined(separator: ","), input: input, output: output,
                                                   maskPath: maskURL.path, width: width, height: height, fps: fps)
    }

    func checkNotCancelled() throws {
        if isCancelled || Task.isCancelled {
            throw CancellationError()
        }
    }

    func runFFmpeg(executable: URL, arguments: [String]) async throws {
        final class Box: @unchecked Sendable {
            let proc = Process()
            let errPipe = Pipe()
            private let lock = NSLock()
            private var errData = Data()
            func append(_ d: Data) { lock.withLock { errData.append(d) } }
            func finish() -> String {
                errPipe.fileHandleForReading.readabilityHandler = nil
                let tail = errPipe.fileHandleForReading.readDataToEndOfFile()
                return lock.withLock {
                    if !tail.isEmpty { errData.append(tail) }
                    return String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
            }
        }
        let box = Box()
        box.proc.executableURL = executable
        box.proc.arguments = arguments
        box.proc.standardOutput = FileHandle.nullDevice
        box.proc.standardError = box.errPipe
        box.errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { box.append(chunk) }
        }
        activeFFmpegProcess = box.proc
        defer { activeFFmpegProcess = nil }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            box.proc.terminationHandler = { finished in
                let stderr = box.finish()
                if finished.terminationStatus == 0 {
                    continuation.resume()
                } else if finished.terminationReason == .uncaughtSignal {
                    continuation.resume(throwing: CancellationError())
                } else {
                    let msg = stderr.isEmpty ? "코드 \(finished.terminationStatus)" : FFmpegErrorText.brief(stderr)
                    continuation.resume(throwing: VideoLingoError.modelUnavailable("FFmpeg 내보내기 실패: \(msg)"))
                }
            }
            do {
                try box.proc.run()
            } catch {
                box.errPipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }
}
