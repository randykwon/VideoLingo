import Foundation

/// 모든 지시의 시각은 편집 전 타임라인 기준입니다. 같은 매핑을 예상 길이, 미리보기, 적용에 사용합니다.
public struct AIEditConform: Sendable {
    public struct Span: Sendable {
        public let start: Double
        public var end: Double
        public let output: Double
        public let scale: Double

        func map(_ time: Double) -> Double { output + (time - start) * scale }
        func overlap(_ first: Double, _ last: Double) -> Range<Double>? {
            let a = max(first, start), b = min(last, end)
            return b > a ? a..<b : nil
        }
    }

    public private(set) var spans: [Span] = []
    public private(set) var clips: [VideoClipSegment] = []
    public private(set) var duration: Double = 0
    public private(set) var issue: String?
    public private(set) var warnings: [String] = []
    public private(set) var changes = 0

    public init(_ plan: AIEditPlan, project: VideoEditProject) {
        let total = project.totalDuration
        var keeps: [AITimeRange] = [], cuts: [AITimeRange] = []
        var speeds: [(range: AITimeRange, rate: Double)] = []
        for op in plan.operations where op.isEnabled {
            switch op.kind {
            case .cutRange(let a, let b): cuts.append(AITimeRange(start: a, end: b))
            case .keepRanges(let ranges): keeps += ranges
            case .setSpeed(let a, let b, let rate):
                guard rate.isFinite, (0.25...3).contains(rate) else { issue = "배속을 0.25~3배로 조정하세요."; return }
                speeds.append((AITimeRange(start: a, end: b), rate))
            case .refineSubtitle(_, _, let text):
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { issue = "빈 자막 교정 문구를 확인하세요."; return }
            default: continue
            }
        }
        guard !keeps.isEmpty || !cuts.isEmpty || !speeds.isEmpty else {
            clips = project.clips
            duration = total
            return
        }
        guard keeps.isEmpty || cuts.isEmpty else {
            issue = "유지와 삭제가 섞여 있습니다. 한 종류만 선택하세요."
            return
        }
        let minimum = EditTimelineEngine.minimumClipDuration
        guard (keeps + cuts + speeds.map(\.range)).allSatisfy({
            $0.start >= 0 && $0.end <= total + 0.000001 && $0.duration >= minimum - 0.000001
        }) else { issue = "범위를 타임라인 안에서 0.2초 이상으로 지정하세요."; return }

        speeds.sort { $0.range.start < $1.range.start }
        if zip(speeds, speeds.dropFirst()).contains(where: { $0.range.end > $1.range.start }) {
            issue = "배속 구간이 서로 겹칩니다. 경계를 조정하거나 한 항목을 해제하세요."
            return
        }
        if !speeds.isEmpty && project.overlayClips.contains(where: { layer in
            !layer.isImage && speeds.contains { $0.range.start < layer.timelineEnd && $0.range.end > layer.timelineStart }
        }) {
            issue = "추가 영상과 겹치는 배속 지시가 있습니다. 해당 배속을 해제하거나 범위를 조정하세요."
            return
        }
        var ranges = keeps
        if keeps.isEmpty {
            let merged = AIEditPlanExecutor.mergeOverlappingRanges(cuts, gapTolerance: 0)
            if merged.count < cuts.count { warnings.append("겹치는 삭제 구간은 합쳐서 적용합니다.") }
            var cursor = 0.0
            for cut in merged {
                if cut.start > cursor { ranges.append(AITimeRange(start: cursor, end: cut.start)) }
                cursor = cut.end
            }
            if cursor < total { ranges.append(AITimeRange(start: cursor, end: total)) }
            changes = merged.count
        } else {
            changes = keeps.count
            let ordered = keeps.sorted { $0.start < $1.start }
            if zip(ordered, ordered.dropFirst()).contains(where: { $0.end > $1.start }) {
                warnings.append("겹치는 유지 구간이 있어 일부 장면이 반복됩니다.")
            }
        }
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        var usedRates = Set<Int>()
        var skipped = 0.0
        for range in ranges {
            for placement in placements where placement.timelineStart < range.end && placement.timelineEnd > range.start {
                let a = max(range.start, placement.timelineStart), b = min(range.end, placement.timelineEnd)
                let points = [a] + speeds.flatMap { [$0.range.start, $0.range.end] }.filter { $0 > a && $0 < b } + [b]
                for (first, last) in zip(points, points.dropFirst()) where last > first {
                    var clip = placement.clip
                    let originalRate = clip.playbackRate
                    let offset = first - placement.timelineStart
                    let sourceIn = clip.sourceStart + offset * originalRate
                    let sourceOut = min(clip.sourceEnd, clip.sourceStart + (last - placement.timelineStart) * originalRate)
                    guard sourceOut - sourceIn >= 0.05 else { skipped += last - first; continue }
                    if let i = speeds.firstIndex(where: { $0.range.start <= first && $0.range.end > first }),
                       speeds[i].rate != originalRate {
                        clip.playbackRate = speeds[i].rate
                        usedRates.insert(i)
                    }
                    if offset > 0.00001 {
                        clip.fadeInDuration = 0
                        clip.transitionIn = VideoClipTransition()
                    }
                    if last < placement.timelineEnd - 0.00001 { clip.fadeOutDuration = 0 }
                    clip.id = UUID()
                    clip.sourceStart = sourceIn
                    clip.sourceEnd = sourceOut
                    let scale = originalRate / clip.playbackRate
                    if let previous = spans.last, abs(previous.end - first) < 0.000001 && previous.scale == scale {
                        spans[spans.count - 1].end = last
                    } else {
                        spans.append(Span(start: first, end: last, output: duration, scale: scale))
                    }
                    clips.append(clip)
                    duration += clip.effectiveDuration
                }
            }
        }
        changes += usedRates.count
        if usedRates.count < speeds.count { warnings.append("유지 범위 밖이거나 기존과 같은 배속은 적용되지 않습니다.") }
        if skipped > 0 { warnings.append(String(format: "원본 길이 0.05초 미만 조각 총 %.3f초가 제외됩니다.", skipped)) }
        if duration < minimum { issue = "결과가 0.2초보다 짧습니다. 삭제 구간을 줄이세요."; return }
        if changes == 0 { clips = project.clips; duration = total; spans = []; return }
        if project.bgmTrack != nil || project.audioTracks.contains(where: \.isLooping) {
            warnings.append("BGM과 반복 오디오는 기존 시작 시각을 유지합니다.")
        }
        if project.dubbingTrack?.segments.isEmpty == false {
            warnings.append("컷 경계에 걸리거나 배속이 바뀐 더빙은 제외됩니다. 적용 후 다시 생성하세요.")
        }
        for audio in project.audioTracks where !audio.isLooping {
            for span in spans where span.overlap(audio.timelineStart, audio.timelineEnd) != nil {
                if !(0.25...4).contains(audio.playbackRate / span.scale) {
                    issue = "오디오 배속 한도를 넘습니다. 배속 범위나 값을 조정하세요."
                    return
                }
            }
        }
        if project.multicamSession != nil { warnings.append("멀티캠의 기존 전환 시각은 다시 동기화되지 않습니다.") }
    }

    public func outputTime(for time: Double) -> Double {
        if let span = spans.first(where: { $0.start <= time && time < $0.end }) { return span.map(time) }
        return spans.first(where: { $0.start >= time })?.output ?? (spans.isEmpty ? time : duration)
    }

    func apply(to project: inout VideoEditProject, rippleSubtitles: Bool) {
        guard issue == nil, changes > 0 else { return }
        project.clips = clips
        if rippleSubtitles {
            for i in project.subtitleTracks.indices {
                let cues = project.subtitleTracks[i].cues
                var result: [EditableSubtitleCue] = []
                for span in spans {
                    for var cue in cues where cue.startTime < span.end && cue.endTime > span.start {
                        cue.id = UUID()
                        cue.startTime = span.map(max(span.start, cue.startTime))
                        cue.endTime = span.map(min(span.end, cue.endTime))
                        if cue.endTime - cue.startTime >= EditTimelineEngine.minimumCueDuration { result.append(cue) }
                    }
                }
                project.subtitleTracks[i].cues = result.sorted { $0.startTime < $1.startTime }
            }
        }
        project.privacyBlur.boxes = project.privacyBlur.boxes.flatMap { box in
            spans.compactMap { span -> TimedPrivacyBox? in
                guard let part = span.overlap(box.startTime, box.endTime) else { return nil }
                var copy = box
                copy.id = UUID()
                copy.startTime = span.map(part.lowerBound)
                copy.endTime = span.map(part.upperBound)
                return copy
            }
        }
        if var dub = project.dubbingTrack {
            dub.segments = spans.flatMap { span in
                dub.segments.compactMap { segment -> DubbingSegment? in
                    guard span.scale == 1, segment.timelineStart >= span.start, segment.timelineEnd <= span.end else { return nil }
                    var copy = segment
                    copy.id = UUID()
                    copy.timelineStart = span.map(segment.timelineStart)
                    return copy
                }
            }
            project.dubbingTrack = dub
        }
        project.overlayClips = project.overlayClips.flatMap { layer in
            spans.compactMap { span -> VideoOverlayClip? in
                guard let part = span.overlap(layer.timelineStart, layer.timelineEnd) else { return nil }
                var copy = layer
                copy.id = UUID()
                copy.timelineStart = span.map(part.lowerBound)
                if layer.isImage {
                    copy.sourceStart = 0
                    copy.sourceEnd = span.map(part.upperBound) - copy.timelineStart
                    copy.sourceDuration = max(layer.sourceDuration, copy.sourceEnd)
                } else {
                    copy.sourceStart += part.lowerBound - layer.timelineStart
                    copy.sourceEnd = layer.sourceStart + part.upperBound - layer.timelineStart
                }
                return copy
            }
        }
        project.audioTracks = project.audioTracks.flatMap { audio -> [AudioBGMTrack] in
            if audio.isLooping { return [audio] }
            return spans.compactMap { span -> AudioBGMTrack? in
                guard let part = span.overlap(audio.timelineStart, audio.timelineEnd) else { return nil }
                var copy = audio
                copy.id = UUID()
                copy.timelineStart = span.map(part.lowerBound)
                copy.segment = AudioSourceRange(
                    start: audio.sourceStart + (part.lowerBound - audio.timelineStart) * audio.playbackRate,
                    end: min(audio.sourceEnd, audio.sourceStart + (part.upperBound - audio.timelineStart) * audio.playbackRate),
                    rate: audio.playbackRate / span.scale, detachedID: audio.segment?.detachedID,
                    originallyMuted: audio.segment?.originallyMuted ?? audio.isMuted)
                if part.lowerBound > audio.timelineStart { copy.fadeInDuration = 0 }
                if part.upperBound < audio.timelineEnd { copy.fadeOutDuration = 0 }
                return copy
            }
        }
        let groups = Set(project.audioTracks.compactMap { $0.segment?.detachedID })
        for i in project.clips.indices where !groups.contains(project.clips[i].detachedAudioID ?? UUID()) {
            project.clips[i].detachedAudioID = nil
        }
        for i in project.overlayClips.indices where !groups.contains(project.overlayClips[i].detachedAudioID ?? UUID()) {
            project.overlayClips[i].detachedAudioID = nil
        }
    }
}
