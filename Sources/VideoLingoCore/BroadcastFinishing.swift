import Foundation

/// 방송 편집 마감: 컷을 프레임에 맞추고, 컷마다 J/L컷·오디오 크로스페이드를 넣고, 점프컷을 확대로 가립니다.
public enum BroadcastFinishing {
    public struct Options: Sendable, Equatable {
        /// 모든 하드컷에 넣는 기본 오디오 크로스페이드(프레임, 컷 앞뒤 합계).
        public var crossfadeFrames: Int = 2
        /// 장면이 바뀌는 컷에서 다음 소리를 먼저 들려주는 J컷 길이(초).
        public var jCutSeconds: TimeInterval = 0.33
        /// 문장이 컷을 넘어갈 때 앞 소리를 이어 주는 L컷 최대 길이(초).
        public var maxLCutSeconds: TimeInterval = 0.6
        /// 점프컷을 가리는 확대 배율.
        public var punchInScale: Double = 1.12

        public init() {}
    }

    public struct Result: Sendable, Equatable {
        public var project: VideoEditProject
        public var snappedClips = 0
        public var jCuts = 0
        public var lCuts = 0
        public var crossfades = 0
        public var punchIns = 0

        public var summary: String {
            var parts: [String] = []
            if snappedClips > 0 { parts.append("프레임 정렬 \(snappedClips)개") }
            if jCuts > 0 { parts.append("J컷 \(jCuts)") }
            if lCuts > 0 { parts.append("L컷 \(lCuts)") }
            if crossfades > 0 { parts.append("오디오 크로스페이드 \(crossfades)") }
            if punchIns > 0 { parts.append("점프컷 확대 \(punchIns)") }
            return parts.isEmpty ? "고칠 컷이 없습니다" : parts.joined(separator: " · ")
        }
    }

    /// 같은 원본에서 이어지는 연속 구간인지(분할만 한 컷).
    static func isContinuous(_ a: VideoClipSegment, _ b: VideoClipSegment) -> Bool {
        a.sourcePath == b.sourcePath && abs(b.sourceStart - a.sourceEnd) < 0.05
    }

    /// 같은 원본에서 중간을 잘라낸 점프컷인지.
    public static func isJumpCut(_ a: VideoClipSegment, _ b: VideoClipSegment) -> Bool {
        a.sourcePath == b.sourcePath && !isContinuous(a, b)
    }

    public static func apply(to project: VideoEditProject, rate: BroadcastFrameRate, options: Options = Options()) -> Result {
        var p = project
        var result = Result(project: project)
        let frame = rate.seconds(ofFrame: 1)

        // 1) 클립 길이를 정수 프레임으로 맞춰 모든 컷이 프레임 경계에 오게 합니다.
        for i in p.clips.indices {
            let clip = p.clips[i]
            let frames = max(1, rate.frame(at: clip.effectiveDuration))
            let target = rate.seconds(ofFrame: frames) * clip.playbackRate
            let newEnd = min(clip.sourceDuration, clip.sourceStart + target)
            if abs(newEnd - clip.sourceEnd) > 1e-4 {
                p.clips[i].sourceEnd = newEnd
                result.snappedClips += 1
            }
        }

        // 컷 시각(타임라인)과 그 컷을 넘는 대사를 찾기 위한 자막 목록입니다.
        let speech = p.subtitleTracks.filter { $0.isVisible && $0.name != BroadcastLowerThirds.trackName }.flatMap(\.cues)
        var cutTime = 0.0
        var previousPunched = false
        for i in p.clips.indices {
            p.clips[i].audioLeadIn = 0
            p.clips[i].audioTailOut = 0
            if i == 0 { cutTime = p.clips[0].effectiveDuration; previousPunched = p.clips[0].punchInScale != nil; continue }
            let a = p.clips[i - 1], b = p.clips[i]
            defer { cutTime += b.effectiveDuration }
            let canSplit = abs(a.playbackRate - 1) < 0.005 && abs(b.playbackRate - 1) < 0.005
                && a.detachedAudioID == nil && b.detachedAudioID == nil && b.transitionIn.type == .none
            if isContinuous(a, b) { previousPunched = b.punchInScale != nil; continue }

            // 점프컷: 같은 원본에서 중간을 잘랐으면 번갈아 확대해 튀는 느낌을 가립니다.
            if isJumpCut(a, b) {
                let want: Double? = previousPunched ? nil : options.punchInScale
                if p.clips[i].punchInScale != want {
                    p.clips[i].punchInScale = want
                    if want != nil { result.punchIns += 1 }
                }
                previousPunched = want != nil
            } else {
                previousPunched = b.punchInScale != nil
            }
            guard canSplit else { continue }

            let maxLead = min(b.headHandle, a.effectiveDuration * 0.4)
            let maxTail = min(a.tailHandle, b.effectiveDuration * 0.4)
            let base = frame * Double(options.crossfadeFrames) / 2
            var lead = min(base, maxLead)
            var tail = min(base, maxTail)
            // 문장이 컷을 넘어가면 L컷으로 앞 사람 말을 끝까지 들려줍니다.
            let overhang = speech
                .filter { $0.startTime < cutTime - 0.2 && $0.endTime > cutTime + frame }
                .map { $0.endTime - cutTime }
                .max()
            if let overhang, !isJumpCut(a, b), maxTail > base {
                tail = min(overhang, options.maxLCutSeconds, maxTail)
                result.lCuts += 1
            } else if a.sourcePath != b.sourcePath, maxLead > base {
                // 장면이 바뀌면 J컷으로 다음 장면 소리를 먼저 들려줍니다.
                lead = min(options.jCutSeconds, maxLead)
                result.jCuts += 1
            }
            lead = rate.snap(lead)
            tail = rate.snap(tail)
            if lead + tail > 1e-6 {
                p.clips[i].audioLeadIn = lead
                p.clips[i - 1].audioTailOut = tail
                result.crossfades += 1
            }
        }
        result.project = p
        return result
    }
}
