import Foundation

/// 영상 편집 타임라인의 모든 클립·자막 변형 연산을 순수 함수로 제공합니다.
/// UI와 내보내기 파이프라인이 동일한 계산 결과를 공유하며 단위 테스트로 검증됩니다.
public enum EditTimelineEngine {
    public static let minimumClipDuration: TimeInterval = 0.2
    public static let minimumCueDuration: TimeInterval = 0.15

    /// 각 클립이 타임라인에서 차지하는 시작~종료 시각 목록을 계산합니다.
    public static func clipPlacements(in clips: [VideoClipSegment]) -> [TimelineClipPlacement] {
        var cursor: TimeInterval = 0
        var placements: [TimelineClipPlacement] = []
        placements.reserveCapacity(clips.count)
        for (index, clip) in clips.enumerated() {
            let start = cursor
            let end = start + clip.effectiveDuration
            placements.append(TimelineClipPlacement(
                clipIndex: index,
                clip: clip,
                timelineStart: start,
                timelineEnd: end
            ))
            cursor = end
        }
        return placements
    }

    /// 타임라인 시각에 해당하는 클립과 원본 영상 내 대응 시각을 찾습니다.
    public static func locate(
        timelineTime: TimeInterval,
        in clips: [VideoClipSegment]
    ) -> (placement: TimelineClipPlacement, sourceTime: TimeInterval)? {
        locate(timelineTime: timelineTime, placements: clipPlacements(in: clips))
    }

    /// Placements must come from clipPlacements(in:), in timeline order.
    private static func lowerBound(_ placements: [TimelineClipPlacement], _ before: (TimelineClipPlacement) -> Bool) -> Int {
        var lo = 0, hi = placements.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if before(placements[mid]) { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Use the full snapshot, since the previous clip can be outside the viewport.
    public static func precedingClip(for placement: TimelineClipPlacement,
                                     in placements: [TimelineClipPlacement]) -> VideoClipSegment? {
        let index = placement.clipIndex
        guard index > 0, placements.indices.contains(index),
              placements[index].clip.id == placement.clip.id else { return nil }
        return placements[index - 1].clip
    }

    public static func visiblePlacements(_ placements: [TimelineClipPlacement], in range: ClosedRange<Double>) -> ArraySlice<TimelineClipPlacement> {
        let start = lowerBound(placements) { $0.timelineEnd < range.lowerBound }
        let end = lowerBound(placements) { $0.timelineStart <= range.upperBound }
        return placements[start..<end]
    }

    /// 눈금자에 그릴 눈금 번호. 스크롤 위치는 편집 길이보다 늦게 바뀌므로, 길이가 줄거나 축소된 직후에는
    /// 보이는 첫 눈금이 마지막 눈금보다 뒤일 수 있습니다. 그때는 빈 범위를 돌려줍니다.
    public static func rulerTicks(duration: TimeInterval, step: TimeInterval, pixelsPerSecond: Double, visibleFrom: Double) -> Range<Int> {
        let last = (duration / step).rounded(.up), first = (visibleFrom / (step * pixelsPerSecond)).rounded(.down) - 1
        guard last.isFinite, first.isFinite, last >= 0, last < 1e9, first <= last else { return 0..<0 }
        return Int(max(0, first))..<(Int(last) + 1)
    }

    public static func locate(timelineTime: TimeInterval, placements: [TimelineClipPlacement])
        -> (placement: TimelineClipPlacement, sourceTime: TimeInterval)? {
        guard !placements.isEmpty else { return nil }
        let t = max(0, timelineTime)
        let index = lowerBound(placements) { $0.timelineEnd <= t }
        let placement = placements[min(index, placements.count - 1)]
        let offset = max(0, min(t - placement.timelineStart, placement.clip.effectiveDuration))
        return (placement, min(placement.clip.sourceEnd, placement.clip.sourceStart + offset * placement.clip.playbackRate))
    }

    /// 지정한 타임라인 시각에서 해당 클립을 2개로 분할합니다.
    /// 클립 양 끝에서 minimumClipDuration 미만으로 가까우면 분할하지 않고 원본을 유지합니다.
    public static func splitClip(
        in project: VideoEditProject,
        at timelineTime: TimeInterval
    ) -> (project: VideoEditProject, rightClipID: UUID?) {
        let placements = clipPlacements(in: project.clips)
        guard let target = placements.first(where: { timelineTime > $0.timelineStart && timelineTime < $0.timelineEnd }) else {
            return (project, nil)
        }
        let leftTimelineLength = timelineTime - target.timelineStart
        let rightTimelineLength = target.timelineEnd - timelineTime
        guard leftTimelineLength >= minimumClipDuration, rightTimelineLength >= minimumClipDuration else {
            return (project, nil)
        }

        let clip = target.clip
        let splitSourceTime = clip.sourceStart + leftTimelineLength * clip.playbackRate
        guard splitSourceTime - clip.sourceStart >= minimumClipDuration,
              clip.sourceEnd - splitSourceTime >= minimumClipDuration else {
            return (project, nil)
        }

        let (leftClip, rightClip) = pieces(of: clip, at: splitSourceTime)
        var updated = project
        updated.clips.replaceSubrange(target.clipIndex...target.clipIndex, with: [leftClip, rightClip])
        updated.updatedAt = .now
        return (syncingLinkedAudio(from: project, to: updated) ?? updated, rightClip.id)
    }

    /// 양쪽에서 하나의 원본 시각을 공유합니다. 양 끝의 페이드와 기존 진입 효과만 보존합니다.
    static func pieces(of clip: VideoClipSegment, at sourceTime: Double) -> (VideoClipSegment, VideoClipSegment) {
        var left = clip, right = clip
        left.sourceEnd = sourceTime
        left.fadeOutDuration = 0
        left.fadeOutFloor = nil
        left.audioTailOut = 0
        right.id = UUID()
        right.sourceStart = sourceTime
        right.transitionIn = VideoClipTransition()
        right.autoCutTransition = nil
        right.fadeInDuration = 0
        right.fadeInFloor = nil
        right.audioLeadIn = 0
        left.keepKeyframes(of: clip)
        right.keepKeyframes(of: clip)
        return (left, right)
    }

    public static func isContinuous(_ left: VideoClipSegment, _ right: VideoClipSegment) -> Bool {
        left.sourcePath == right.sourcePath && left.sourceDuration == right.sourceDuration &&
        abs(left.sourceEnd - right.sourceStart) < 0.000001 &&
        left.playbackRate == right.playbackRate && left.volume == right.volume &&
        left.isMuted == right.isMuted && left.detachedAudioID == right.detachedAudioID &&
        left.punchInScale == right.punchInScale &&
        left.fadeOutDuration == 0 && right.fadeInDuration == 0 &&
        left.audioTailOut == 0 && right.audioLeadIn == 0 &&
        !left.hasActiveProEffects && !right.hasActiveProEffects
    }

    public enum JoinScope: Sendable {
        case before(UUID)
        case automatic
        case continuous
    }

    /// 지정한 경계만 제거합니다. 자동 전환은 해당 자동 컷을 되붙일 때만 제거합니다.
    public static func joining(_ clips: [VideoClipSegment], scope: JoinScope) -> [VideoClipSegment] {
        var result = [VideoClipSegment]()
        result.reserveCapacity(clips.count)
        for right in clips {
            let automatic = right.autoCutTransition == right.transitionIn
            let eligible: Bool
            switch scope {
            case .before(let id): eligible = right.id == id && (!right.transitionIn.isActive || automatic)
            case .automatic: eligible = automatic
            case .continuous: eligible = !right.transitionIn.isActive
            }
            guard eligible, let left = result.last, isContinuous(left, right) else {
                result.append(right)
                continue
            }
            let i = result.count - 1
            result[i].sourceEnd = right.sourceEnd
            result[i].fadeOutDuration = right.fadeOutDuration
            result[i].fadeOutFloor = right.fadeOutFloor
            result[i].audioTailOut = right.audioTailOut
        }
        return result
    }

    public static func selectedRange(in clips: [VideoClipSegment], ids: Set<UUID>) -> Range<Int>? {
        guard ids.count >= 2, let start = clips.firstIndex(where: { ids.contains($0.id) }),
              start + ids.count <= clips.count else { return nil }
        let range = start..<(start + ids.count)
        return Set(clips[range].map(\.id)) == ids ? range : nil
    }

    /// 선택 밖의 경계는 유지하고, 일부만 붙일 수 있다면 원본 배열을 변경하지 않습니다.
    public static func mergedSegment(_ selection: ArraySlice<VideoClipSegment>) -> VideoClipSegment? {
        guard selection.count > 1 else { return nil }
        let restored = joining(Array(selection), scope: .automatic)
        let joined = joining(restored, scope: .continuous)
        return joined.count == 1 ? joined.first : nil
    }

    public enum PrecisionEdit: String, CaseIterable, Sendable {
        case rollIn = "앞 경계 롤링"
        case rollOut = "뒤 경계 롤링"
        case slip = "슬립"
        case slide = "슬라이드"
    }

    /// delta는 타임라인 초 단위. 슬립은 소스만, 슬라이드는 양옆 클립만 변경합니다.
    public static func adjusting(_ clips: [VideoClipSegment], at index: Int, tool: PrecisionEdit,
                                 delta: TimeInterval) -> [VideoClipSegment]? {
        guard clips.indices.contains(index), delta.isFinite, delta != 0 else { return nil }
        var result = clips
        let left: Int
        let right: Int
        switch tool {
        case .rollIn: (left, right) = (index - 1, index)
        case .rollOut: (left, right) = (index, index + 1)
        case .slip: (left, right) = (index, index)
        case .slide: (left, right) = (index - 1, index + 1)
        }
        guard clips.indices.contains(left), clips.indices.contains(right) else { return nil }
        result[left].sourceEnd += delta * clips[left].playbackRate
        result[right].sourceStart += delta * clips[right].playbackRate
        for i in [left, right] {
            let c = result[i]
            guard c.sourceStart >= c.audioLeadIn - 1e-8, c.sourceEnd + c.audioTailOut <= c.sourceDuration + 1e-8,
                  c.sourceEnd - c.sourceStart >= minimumClipDuration - 1e-8,
                  c.effectiveDuration >= max(c.fadeInDuration, c.fadeOutDuration) else { return nil }
            result[i].sourceStart = max(0, c.sourceStart)
            result[i].sourceEnd = min(c.sourceDuration, c.sourceEnd)
        }
        return result
    }

    /// 클립을 삭제합니다. rippleSubtitles가 true면 삭제된 클립 구간에 겹친 자막을 잘라내고 이후 자막을 앞당깁니다.
    public static func deleteClip(
        in project: VideoEditProject,
        clipID: UUID,
        rippleSubtitles: Bool = true
    ) -> VideoEditProject {
        let placements = clipPlacements(in: project.clips)
        guard let target = placements.first(where: { $0.clip.id == clipID }) else {
            return project
        }
        var updated = project
        updated.clips.remove(at: target.clipIndex)
        if rippleSubtitles {
            let cutStart = target.timelineStart
            let cutEnd = target.timelineEnd
            let cutDuration = cutEnd - cutStart
            updated.subtitleTracks = updated.subtitleTracks.map { track in
                var modified = track
                modified.cues = rippleCuesAfterRemoval(track.cues, removedStart: cutStart, removedEnd: cutEnd, removedDuration: cutDuration)
                return modified
            }
        }
        updated.updatedAt = .now
        return syncingLinkedAudio(from: project, to: updated) ?? project
    }

    /// 클립의 시작/종료 지점을 트림합니다. rippleSubtitles가 true면 변경된 길이만큼 이후 자막 타임코드를 함께 조정합니다.
    public static func trimClip(
        in project: VideoEditProject,
        clipID: UUID,
        newSourceStart: TimeInterval,
        newSourceEnd: TimeInterval,
        rippleSubtitles: Bool = true
    ) -> VideoEditProject {
        let placements = clipPlacements(in: project.clips)
        guard let target = placements.first(where: { $0.clip.id == clipID }) else {
            return project
        }
        let original = target.clip
        let clampedStart = min(max(0, newSourceStart), max(0, original.sourceDuration - minimumClipDuration))
        let clampedEnd = min(original.sourceDuration, max(clampedStart + minimumClipDuration, newSourceEnd))

        var trimmed = original
        trimmed.sourceStart = clampedStart
        trimmed.sourceEnd = clampedEnd

        let oldDuration = original.effectiveDuration
        let newDuration = trimmed.effectiveDuration
        let delta = newDuration - oldDuration

        var updated = project
        updated.clips[target.clipIndex] = trimmed

        if rippleSubtitles, abs(delta) > 0.0005 {
            let startTrimDelta = (clampedStart - original.sourceStart) / original.playbackRate
            updated.subtitleTracks = updated.subtitleTracks.map { track in
                var modified = track
                var nextCues: [EditableSubtitleCue] = []
                nextCues.reserveCapacity(track.cues.count)
                for cue in track.cues {
                    if cue.endTime <= target.timelineStart {
                        nextCues.append(cue)
                    } else if cue.startTime >= target.timelineEnd {
                        var shifted = cue
                        shifted.startTime = max(0, cue.startTime + delta)
                        shifted.endTime = max(shifted.startTime + minimumCueDuration, cue.endTime + delta)
                        nextCues.append(shifted)
                    } else {
                        // 트림된 클립 내부에 걸친 자막: 앞부분이 잘린 만큼 이동 후 새 클립 끝으로 클램프
                        let newStart = max(target.timelineStart, cue.startTime - startTrimDelta)
                        let newEnd = min(target.timelineStart + newDuration, cue.endTime - startTrimDelta)
                        if newEnd - newStart >= minimumCueDuration {
                            var adjusted = cue
                            adjusted.startTime = newStart
                            adjusted.endTime = newEnd
                            nextCues.append(adjusted)
                        }
                    }
                }
                modified.cues = sortAndNormalizeCues(nextCues)
                return modified
            }
        }
        updated.updatedAt = .now
        return syncingLinkedAudio(from: project, to: updated) ?? project
    }

    /// 클립 순서를 이동합니다.
    public static func moveClip(in project: VideoEditProject, clipID: UUID, by offset: Int) -> VideoEditProject {
        guard let idx = project.clips.firstIndex(where: { $0.id == clipID }) else { return project }
        let destination = idx + offset
        guard project.clips.indices.contains(destination), destination != idx else { return project }
        var updated = project
        let clip = updated.clips.remove(at: idx)
        updated.clips.insert(clip, at: destination)
        updated.updatedAt = .now
        return syncingLinkedAudio(from: project, to: updated) ?? project
    }

    /// 타임라인에 새 자막을 추가합니다.
    public static func addCue(
        in project: VideoEditProject,
        trackID: UUID,
        startTime: TimeInterval,
        duration: TimeInterval = 2.5,
        text: String = "새 자막"
    ) -> (project: VideoEditProject, cueID: UUID?) {
        guard let trackIndex = project.subtitleTracks.firstIndex(where: { $0.id == trackID }) else {
            return (project, nil)
        }
        let maxEnd = max(project.totalDuration, startTime + minimumCueDuration)
        let safeStart = min(max(0, startTime), max(0, maxEnd - minimumCueDuration))
        let safeEnd = min(maxEnd, max(safeStart + minimumCueDuration, safeStart + max(minimumCueDuration, duration)))
        let cue = EditableSubtitleCue(startTime: safeStart, endTime: safeEnd, text: text)
        var updated = project
        updated.subtitleTracks[trackIndex].cues.append(cue)
        updated.subtitleTracks[trackIndex].cues = sortAndNormalizeCues(updated.subtitleTracks[trackIndex].cues)
        updated.updatedAt = .now
        return (updated, cue.id)
    }

    /// 기존 자막을 수정합니다.
    public static func updateCue(
        in project: VideoEditProject,
        trackID: UUID,
        cueID: UUID,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        text: String? = nil,
        speaker: String?? = nil
    ) -> VideoEditProject {
        guard let trackIndex = project.subtitleTracks.firstIndex(where: { $0.id == trackID }),
              let cueIndex = project.subtitleTracks[trackIndex].cues.firstIndex(where: { $0.id == cueID }) else {
            return project
        }
        var updated = project
        var cue = updated.subtitleTracks[trackIndex].cues[cueIndex]
        if let startTime { cue.startTime = max(0, startTime) }
        if let endTime { cue.endTime = max(cue.startTime + minimumCueDuration, endTime) }
        if cue.endTime < cue.startTime + minimumCueDuration {
            cue.endTime = cue.startTime + minimumCueDuration
        }
        if let text { cue.text = text }
        if let speaker { cue.speaker = speaker }
        updated.subtitleTracks[trackIndex].cues[cueIndex] = cue
        updated.subtitleTracks[trackIndex].cues = sortAndNormalizeCues(updated.subtitleTracks[trackIndex].cues)
        updated.updatedAt = .now
        return updated
    }

    /// 자막을 지정 시각(또는 중간점)에서 2개로 분할합니다.
    public static func splitCue(
        in project: VideoEditProject,
        trackID: UUID,
        cueID: UUID,
        at splitTime: TimeInterval? = nil
    ) -> (project: VideoEditProject, rightCueID: UUID?) {
        guard let trackIndex = project.subtitleTracks.firstIndex(where: { $0.id == trackID }),
              let cueIndex = project.subtitleTracks[trackIndex].cues.firstIndex(where: { $0.id == cueID }) else {
            return (project, nil)
        }
        let cue = project.subtitleTracks[trackIndex].cues[cueIndex]
        guard cue.duration >= minimumCueDuration * 2 else { return (project, nil) }
        let targetSplit: TimeInterval = {
            if let splitTime, splitTime > cue.startTime + minimumCueDuration, splitTime < cue.endTime - minimumCueDuration {
                return splitTime
            }
            return (cue.startTime + cue.endTime) / 2
        }()

        // 두 줄로 나눠 둔 자막은 그 줄대로, 아니면 그때까지 말한 데서 나눕니다.
        let spoken = cue.spokenWords
        let (leftText, rightText) = (cue.text.contains("\n") && spoken == nil ? nil : CaptionPhrasing.halves(cue, at: splitTime == nil ? nil : targetSplit)) ?? splitTextBalanced(cue.text)
        var left = cue
        left.endTime = targetSplit
        left.text = leftText
        left = left.speaking(spoken?.filter { ($0.start + $0.end) / 2 < targetSplit })

        let right = EditableSubtitleCue(
            startTime: targetSplit,
            endTime: cue.endTime,
            text: rightText,
            speaker: cue.speaker
        ).speaking(spoken?.filter { ($0.start + $0.end) / 2 >= targetSplit })

        var updated = project
        updated.subtitleTracks[trackIndex].cues.replaceSubrange(cueIndex...cueIndex, with: [left, right])
        updated.subtitleTracks[trackIndex].cues = sortAndNormalizeCues(updated.subtitleTracks[trackIndex].cues)
        updated.updatedAt = .now
        return (updated, right.id)
    }

    /// 선택한 자막과 바로 다음 자막을 하나로 병합합니다.
    public static func mergeCueWithNext(
        in project: VideoEditProject,
        trackID: UUID,
        cueID: UUID
    ) -> VideoEditProject {
        guard let trackIndex = project.subtitleTracks.firstIndex(where: { $0.id == trackID }),
              let cueIndex = project.subtitleTracks[trackIndex].cues.firstIndex(where: { $0.id == cueID }),
              cueIndex + 1 < project.subtitleTracks[trackIndex].cues.count else {
            return project
        }
        var updated = project
        let first = updated.subtitleTracks[trackIndex].cues[cueIndex]
        let second = updated.subtitleTracks[trackIndex].cues[cueIndex + 1]
        var merged = first
        merged.endTime = max(first.endTime, second.endTime)
        let separator = first.text.contains("\n") || second.text.contains("\n") ? "\n" : " "
        merged.text = [first.text, second.text]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: separator)
        merged.speech = nil
        if let a = first.spokenWords, let b = second.spokenWords { merged = merged.speaking(a + b) }
        updated.subtitleTracks[trackIndex].cues.replaceSubrange(cueIndex...(cueIndex + 1), with: [merged])
        updated.updatedAt = .now
        return updated
    }

    /// 자막을 삭제합니다.
    public static func deleteCue(in project: VideoEditProject, trackID: UUID, cueID: UUID) -> VideoEditProject {
        guard let trackIndex = project.subtitleTracks.firstIndex(where: { $0.id == trackID }) else { return project }
        var updated = project
        updated.subtitleTracks[trackIndex].cues.removeAll { $0.id == cueID }
        updated.updatedAt = .now
        return updated
    }

    /// 트랙 전체 자막의 타임코드를 지정한 초(예: +0.2s, -0.2s)만큼 일괄 이동합니다.
    public static func shiftTrackCues(
        in project: VideoEditProject,
        trackID: UUID,
        by deltaSeconds: TimeInterval
    ) -> VideoEditProject {
        guard let trackIndex = project.subtitleTracks.firstIndex(where: { $0.id == trackID }),
              deltaSeconds.isFinite, abs(deltaSeconds) > 0.0001 else {
            return project
        }
        var updated = project
        updated.subtitleTracks[trackIndex].cues = updated.subtitleTracks[trackIndex].cues.compactMap { cue in
            let shiftedStart = cue.startTime + deltaSeconds
            let shiftedEnd = cue.endTime + deltaSeconds
            guard shiftedEnd > minimumCueDuration else { return nil }
            var next = cue
            next.startTime = max(0, shiftedStart)
            next.endTime = max(next.startTime + minimumCueDuration, shiftedEnd)
            return next
        }
        updated.subtitleTracks[trackIndex].cues = sortAndNormalizeCues(updated.subtitleTracks[trackIndex].cues)
        updated.updatedAt = .now
        return updated
    }

    /// 특정 재생 시각에 화면에 표시할 (트랙, 활성 자막) 목록을 이진 탐색으로 빠르게 조회합니다.
    public static func activeCues(
        in tracks: [EditableSubtitleTrack],
        at time: TimeInterval
    ) -> [(track: EditableSubtitleTrack, cue: EditableSubtitleCue)] {
        guard time.isFinite else { return [] }
        var results: [(track: EditableSubtitleTrack, cue: EditableSubtitleCue)] = []
        for track in tracks where track.isVisible && !track.cues.isEmpty {
            if let cue = activeCue(in: track.cues, at: time) {
                results.append((track, cue))
            }
        }
        return results
    }

    public static func activeCue(in sortedCues: [EditableSubtitleCue], at time: TimeInterval) -> EditableSubtitleCue? {
        guard !sortedCues.isEmpty, time.isFinite else { return nil }
        var low = 0
        var high = sortedCues.count
        while low < high {
            let mid = (low + high) / 2
            if sortedCues[mid].startTime <= time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let startIdx = max(0, low - 1)
        // 살짝 겹치는 인접 큐까지 고려해 역방향으로 최대 4개 확인
        for idx in stride(from: startIdx, through: max(0, startIdx - 4), by: -1) {
            let cue = sortedCues[idx]
            if time >= cue.startTime && time < cue.endTime {
                return cue
            }
        }
        return nil
    }

    // MARK: - 화면 크롭 기하 · BGM 오디오 덕킹 구간 계산

    /// 원본 크기와 화면 비율·크롭 가로 중심점(`0...1`)·해상도 프리셋으로
    /// 크롭 사각형(원본 좌표계)과 짝수 픽셀 출력 해상도를 계산합니다.
    public static func cropGeometry(
        sourceWidth: Double,
        sourceHeight: Double,
        aspectPreset: VideoEditAspectPreset,
        focusX: Double = 0.5,
        resolutionPreset: VideoEditResolutionPreset = .original
    ) -> VideoCropGeometry {
        let srcW = max(2, sourceWidth.isFinite ? sourceWidth : 1920)
        let srcH = max(2, sourceHeight.isFinite ? sourceHeight : 1080)
        let clampedFocus = min(1, max(0, focusX.isFinite ? focusX : 0.5))

        var cropX: Double = 0
        var cropY: Double = 0
        var cropW = srcW
        var cropH = srcH

        if let targetAspect = aspectPreset.targetAspectRatio {
            let currentAspect = srcW / srcH
            if currentAspect > targetAspect + 0.001 {
                // 원본이 더 넓음(예: 16:9 -> 9:16 숏폼): 좌우를 크롭하고 focusX 반영
                cropW = srcH * targetAspect
                cropX = (srcW - cropW) * clampedFocus
            } else if currentAspect < targetAspect - 0.001 {
                // 원본이 더 세로로 김: 상하를 중앙 크롭
                cropH = srcW / targetAspect
                cropY = (srcH - cropH) * 0.5
            }
        }

        var outW = cropW
        var outH = cropH
        if let maxLong = resolutionPreset.maxLongEdge {
            let currentLong = max(outW, outH)
            if currentLong > Double(maxLong) {
                let scale = Double(maxLong) / currentLong
                outW *= scale
                outH *= scale
            }
        }

        let evenW = max(2, Int(outW.rounded()) & ~1)
        let evenH = max(2, Int(outH.rounded()) & ~1)
        return VideoCropGeometry(
            cropX: cropX,
            cropY: cropY,
            cropWidth: cropW,
            cropHeight: cropH,
            outputWidth: evenW,
            outputHeight: evenH
        )
    }

    /// 표시 중인 자막 트랙의 발화 구간을 병합해 BGM 오디오 덕킹 구간 목록을 생성합니다.
    public static func bgmDuckingIntervals(
        tracks: [EditableSubtitleTrack],
        totalDuration: TimeInterval,
        padding: TimeInterval = 0.15
    ) -> [ClosedRange<TimeInterval>] {
        let safeTotal = max(0, totalDuration.isFinite ? totalDuration : 0)
        guard safeTotal > 0 else { return [] }
        let raw: [ClosedRange<TimeInterval>] = tracks
            .filter(\.isVisible)
            .flatMap(\.cues)
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .compactMap { cue in
                let start = max(0, cue.startTime - padding)
                let end = min(safeTotal, cue.endTime + padding)
                return end > start ? start...end : nil
            }
            .sorted { $0.lowerBound < $1.lowerBound }

        var merged: [ClosedRange<TimeInterval>] = []
        for interval in raw {
            if let last = merged.last, interval.lowerBound <= last.upperBound + 0.25 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, interval.upperBound)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    // MARK: - 내부 유틸리티

    /// 동일 트랙 내에서 시간 구간이 서로 겹치는 자막 ID 집합을 반환합니다.
    public static func overlappingCueIDs(
        in track: EditableSubtitleTrack,
        tolerance: TimeInterval = 0.015
    ) -> Set<UUID> {
        let sorted = sortAndNormalizeCues(track.cues)
        guard sorted.count >= 2 else { return [] }
        var result = Set<UUID>()
        for i in 0..<(sorted.count - 1) {
            let current = sorted[i]
            let next = sorted[i + 1]
            if current.endTime > next.startTime + tolerance {
                result.insert(current.id)
                result.insert(next.id)
            }
        }
        return result
    }

    /// 트랙 내 겹치는 자막 구간을 앞 자막의 종료 시각을 조정해 자동으로 정리합니다.
    public static func resolveOverlaps(
        in project: VideoEditProject,
        trackID: UUID,
        minimumGap: TimeInterval = 0.02
    ) -> VideoEditProject {
        guard let trackIndex = project.subtitleTracks.firstIndex(where: { $0.id == trackID }) else {
            return project
        }
        var sorted = sortAndNormalizeCues(project.subtitleTracks[trackIndex].cues)
        guard sorted.count >= 2 else { return project }

        var changed = false
        for i in 0..<(sorted.count - 1) {
            let nextStart = sorted[i + 1].startTime
            let maxAllowedEnd = nextStart - minimumGap
            if sorted[i].endTime > nextStart - 0.001 {
                if maxAllowedEnd >= sorted[i].startTime + minimumCueDuration {
                    sorted[i].endTime = maxAllowedEnd
                } else {
                    // 앞 자막이 최소 길이를 확보할 수 없으면 다음 자막 시작을 뒤로 밀어줍니다.
                    sorted[i].endTime = sorted[i].startTime + minimumCueDuration
                    let shiftedStart = sorted[i].endTime + minimumGap
                    sorted[i + 1].startTime = shiftedStart
                    if sorted[i + 1].endTime < shiftedStart + minimumCueDuration {
                        sorted[i + 1].endTime = shiftedStart + minimumCueDuration
                    }
                }
                changed = true
            }
        }
        guard changed else { return project }
        var updated = project
        updated.subtitleTracks[trackIndex].cues = sortAndNormalizeCues(sorted)
        updated.updatedAt = .now
        return updated
    }

    /// 후보 시각을 지정한 임계값 내의 가장 가까운 스냅 대상(클립 경계·플레이헤드·인접 자막)에 자석 정렬합니다.
    public static func snapTime(
        _ candidate: TimeInterval,
        targets: [TimeInterval],
        threshold: TimeInterval
    ) -> (time: TimeInterval, snappedTo: TimeInterval?) {
        guard threshold > 0, !targets.isEmpty else { return (max(0, candidate), nil) }
        var bestTarget: TimeInterval?
        var bestDistance = threshold
        for target in targets {
            let dist = abs(target - candidate)
            if dist <= bestDistance {
                bestDistance = dist
                bestTarget = target
            }
        }
        if let bestTarget {
            return (max(0, bestTarget), bestTarget)
        }
        return (max(0, candidate), nil)
    }

    // MARK: - 내부 유틸

    private static func rippleCuesAfterRemoval(
        _ cues: [EditableSubtitleCue],
        removedStart: TimeInterval,
        removedEnd: TimeInterval,
        removedDuration: TimeInterval
    ) -> [EditableSubtitleCue] {
        var result: [EditableSubtitleCue] = []
        result.reserveCapacity(cues.count)
        for cue in cues {
            if cue.endTime <= removedStart {
                result.append(cue)
            } else if cue.startTime >= removedEnd {
                var shifted = cue
                shifted.startTime = max(0, cue.startTime - removedDuration)
                shifted.endTime = max(shifted.startTime + minimumCueDuration, cue.endTime - removedDuration)
                result.append(shifted)
            } else if cue.startTime < removedStart && cue.endTime > removedEnd {
                // 삭제 구간을 양쪽으로 덮는 긴 자막: 삭제 구간만큼 축소
                var shortened = cue
                shortened.endTime = max(cue.startTime + minimumCueDuration, cue.endTime - removedDuration)
                result.append(shortened)
            } else if cue.startTime < removedStart {
                // 앞부분만 남는 자막
                if removedStart - cue.startTime >= minimumCueDuration {
                    var trimmed = cue
                    trimmed.endTime = removedStart
                    result.append(trimmed)
                }
            } else if cue.endTime > removedEnd {
                // 뒷부분만 남는 자막
                let remaining = cue.endTime - removedEnd
                if remaining >= minimumCueDuration {
                    var trimmed = cue
                    trimmed.startTime = removedStart
                    trimmed.endTime = removedStart + remaining
                    result.append(trimmed)
                }
            }
        }
        return sortAndNormalizeCues(result)
    }

    private static func sortAndNormalizeCues(_ cues: [EditableSubtitleCue]) -> [EditableSubtitleCue] {
        cues.sorted { lhs, rhs in
            if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
            return lhs.endTime < rhs.endTime
        }
    }

    private static func splitTextBalanced(_ text: String) -> (String, String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "") }
        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if lines.count >= 2 {
            let mid = lines.count / 2
            return (lines[..<mid].joined(separator: "\n"), lines[mid...].joined(separator: "\n"))
        }
        let words = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if words.count >= 2 {
            let mid = words.count / 2
            return (words[..<mid].joined(separator: " "), words[mid...].joined(separator: " "))
        }
        let chars = Array(trimmed)
        let mid = max(1, chars.count / 2)
        return (String(chars[..<mid]), String(chars[mid...]))
    }

    // MARK: - 기능 #2: 텍스트 기반 영상 컷 편집 & 오디오 파형 다운샘플링

    /// Descript 스타일 텍스트 기반 컷 편집: 선택한 자막 문장 구간에 해당하는 실제 영상 타임라인 구간을 잘라내고
    /// 뒤쪽 클립과 자막을 자연스럽게 이어 붙입니다.
    public static func cutVideoForCue(
        in project: VideoEditProject,
        trackID: UUID,
        cueID: UUID,
        rippleSubtitles: Bool = true
    ) -> VideoEditProject {
        guard let track = project.subtitleTracks.first(where: { $0.id == trackID }),
              let cue = track.cues.first(where: { $0.id == cueID }) else {
            return project
        }
        let plan = AIEditPlan(
            summary: "텍스트 문장 구간 컷",
            operations: [
                AIEditOperation(kind: .cutRange(start: cue.startTime, end: cue.endTime), reason: "텍스트 기반 컷 삭제")
            ]
        )
        return AIEditPlanExecutor.apply(plan, to: project, rippleSubtitles: rippleSubtitles).project
    }

    /// 16-bit Signed Mono PCM 원시 바이트 배열을 타임라인 파형 그리기용 `[0.0...1.0]` 피크 버킷 배열로 다운샘플링합니다.
    public static func downsamplePCM16ToWaveform(_ pcmData: Data, bucketCount: Int) -> [Float] {
        let sampleCount = pcmData.count / 2
        let targetBuckets = max(1, min(bucketCount, sampleCount))
        guard sampleCount > 0 else { return [] }

        var peaks = [Float](repeating: 0, count: targetBuckets)
        pcmData.withUnsafeBytes { rawBuffer in
            guard let samples = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            let samplesPerBucket = Double(sampleCount) / Double(targetBuckets)
            for b in 0..<targetBuckets {
                let startIdx = Int(Double(b) * samplesPerBucket)
                let endIdx = min(sampleCount, max(startIdx + 1, Int(Double(b + 1) * samplesPerBucket)))
                var maxAbs: Int32 = 0
                for i in startIdx..<endIdx {
                    let v = abs(Int32(samples[i]))
                    if v > maxAbs { maxAbs = v }
                }
                peaks[b] = min(1.0, Float(maxAbs) / 32768.0)
            }
        }
        // 전체 피크 정규화(너무 작은 소리도 시각적으로 구분되게 보정하되 무음은 0 유지)
        let globalMax = peaks.max() ?? 0
        if globalMax > 0.05 && globalMax < 0.85 {
            let gain = 0.92 / globalMax
            for i in peaks.indices {
                peaks[i] = min(1.0, peaks[i] * gain)
            }
        }
        return peaks
    }

    // MARK: - 기능 #3: 프라이버시 블러/모자이크 활성 영역 조회

    /// 지정한 타임라인 시각에 표시되어야 하는 프라이버시 블러/모자이크 박스 목록을 반환합니다.
    public static func activePrivacyBoxes(
        in config: PrivacyBlurConfig,
        at timelineTime: TimeInterval
    ) -> [TimedPrivacyBox] {
        guard config.isEnabled, !config.boxes.isEmpty else { return [] }
        return config.boxes.filter { timelineTime >= $0.startTime && timelineTime <= $0.endTime }
    }
}

extension EditTimelineEngine {
    public enum AudioCut: Sendable { case trimStart, trimEnd, split }

    /// 영상 원본은 보존하고 선택한 구간만 별도의 오디오 트랙으로 참조합니다.
    public static func detachAudio(in project: VideoEditProject, clipID: UUID) -> VideoEditProject {
        var next = project
        let group = UUID()
        var track: AudioBGMTrack
        if let placement = clipPlacements(in: project.clips).first(where: { $0.clip.id == clipID }) {
            let clip = placement.clip
            guard clip.detachedAudioID == nil else { return project }
            track = AudioBGMTrack(sourcePath: clip.sourcePath, displayName: clip.displayName,
                sourceDuration: clip.sourceDuration, timelineStart: placement.timelineStart,
                volume: clip.volume, isMuted: clip.isMuted, isLooping: false,
                fadeInDuration: clip.fadeInDuration, fadeOutDuration: clip.fadeOutDuration,
                duckDuringSubtitles: false)
            track.segment = AudioSourceRange(start: clip.sourceStart, end: clip.sourceEnd,
                rate: clip.playbackRate, detachedID: group, originallyMuted: clip.isMuted)
            next.clips[placement.clipIndex].isMuted = true
            next.clips[placement.clipIndex].detachedAudioID = group
        } else if let index = project.overlayClips.firstIndex(where: { $0.id == clipID }) {
            let layer = project.overlayClips[index]
            guard !layer.isImage, layer.detachedAudioID == nil else { return project }
            track = AudioBGMTrack(sourcePath: layer.sourcePath, displayName: layer.displayName,
                sourceDuration: layer.sourceDuration, timelineStart: layer.timelineStart,
                volume: layer.volume == 0 && layer.isMuted ? 1 : layer.volume, isMuted: layer.isMuted,
                isLooping: false, fadeInDuration: 0, fadeOutDuration: 0, duckDuringSubtitles: false)
            track.segment = AudioSourceRange(start: layer.sourceStart, end: layer.sourceEnd, rate: 1,
                detachedID: group, originallyMuted: layer.isMuted)
            next.overlayClips[index].isMuted = true
            next.overlayClips[index].detachedAudioID = group
        } else { return project }
        // 분리한 음성끼리는 겹치지 않는 한 한 트랙에 모읍니다.
        if let lane = next.audioLanes.first(where: { lane in
            lane.items.allSatisfy { $0.segment?.detachedID != nil } && isFree(track, among: lane.items)
        }) {
            track.laneID = lane.id
            track.isSolo = lane.items.first?.isSolo
        }
        next.audioTracks.append(track)
        next.updatedAt = .now
        return next
    }

    /// 같은 영상에서 분할된 조각도 함께 복원합니다. 트랙만 삭제하면 영상은 음소거 상태로 남습니다.
    public static func removeAudio(in project: VideoEditProject, trackID: UUID, restoreOriginal: Bool) -> VideoEditProject {
        guard let track = project.audioTracks.first(where: { $0.id == trackID }) else { return project }
        var next = project
        let group = track.segment?.detachedID
        next.audioTracks.removeAll {
            $0.id == trackID || (restoreOriginal && group != nil && $0.segment?.detachedID == group)
        }
        if let group, !next.audioTracks.contains(where: { $0.segment?.detachedID == group }) {
            let mute = !restoreOriginal || track.segment?.originallyMuted == true
            for i in next.clips.indices where next.clips[i].detachedAudioID == group {
                next.clips[i].detachedAudioID = nil
                next.clips[i].isMuted = mute
            }
            for i in next.overlayClips.indices where next.overlayClips[i].detachedAudioID == group {
                next.overlayClips[i].detachedAudioID = nil
                next.overlayClips[i].isMuted = mute
            }
        }
        next.updatedAt = .now
        return next
    }

    public static func cutAudio(in project: VideoEditProject, trackID: UUID, at time: Double, action: AudioCut) -> VideoEditProject {
        guard let index = project.audioTracks.firstIndex(where: { $0.id == trackID }) else { return project }
        let track = project.audioTracks[index]
        guard track.canCut(at: time), let point = track.sourceTime(at: time) else { return project }
        var next = project
        var left = track, right = track
        let segment = track.segment ?? AudioSourceRange(start: 0, end: track.sourceDuration, rate: 1,
                                                        detachedID: nil, originallyMuted: track.isMuted)
        left.segment = segment
        right.segment = segment
        left.segment?.end = point
        right.segment?.start = point
        right.timelineStart = time
        switch action {
        case .trimStart: next.audioTracks[index] = right
        case .trimEnd: next.audioTracks[index] = left
        case .split:
            left.fadeOutDuration = 0
            right.fadeInDuration = 0
            right.id = UUID()
            right.laneID = left.lane
            next.audioTracks.replaceSubrange(index...index, with: [left, right])
        }
        next.updatedAt = .now
        return next
    }
}

extension EditTimelineEngine {
    public static func cutOverlay(in project: VideoEditProject, id: UUID, at time: Double, action: AudioCut) -> VideoEditProject {
        var layers = project.videoLayers
        guard let i = layers.firstIndex(where: { $0.id == id }) else { return project }
        var left = layers[i], right = layers[i]
        guard time - left.timelineStart >= minimumClipDuration,
              left.timelineEnd - time >= minimumClipDuration else { return project }
        left.sourceEnd = left.sourceStart + (time - left.timelineStart)
        right.sourceStart = left.sourceEnd
        right.timelineStart = time
        switch action {
        case .trimStart: layers[i] = right
        case .trimEnd: layers[i] = left
        case .split:
            right.id = UUID()
            right.laneID = left.lane
            layers.replaceSubrange(i...i, with: [left, right])
        }
        return replacingLayers(in: project, with: layers)
    }
}

// MARK: - 한 트랙에 여러 클립 배치

public protocol TimelineLaneItem: Identifiable, Sendable where ID == UUID {
    var laneID: UUID? { get set }
    var timelineStart: TimeInterval { get set }
    /// 트랙에서 차지하는 끝 시각입니다.
    var laneEnd: TimeInterval { get }
}

extension TimelineLaneItem {
    public var lane: UUID { laneID ?? id }
}

extension VideoOverlayClip: TimelineLaneItem {
    public var laneEnd: TimeInterval { timelineEnd }
}

extension AudioBGMTrack: TimelineLaneItem {
    public var laneEnd: TimeInterval { isLooping ? .infinity : timelineEnd }
}

/// 시작 시각 순으로 정렬된 클립을 담은 타임라인 한 줄입니다.
public struct TimelineLane<Item: TimelineLaneItem>: Identifiable, Sendable {
    public let id: UUID
    public var items: [Item]

    public init(id: UUID, items: [Item]) {
        self.id = id
        self.items = items
    }
}

extension EditTimelineEngine {
    private static let laneTolerance = 0.000_5

    /// 처음 나오는 순서대로 트랙을 묶습니다.
    public static func lanes<Item: TimelineLaneItem>(_ items: [Item]) -> [TimelineLane<Item>] {
        var result: [TimelineLane<Item>] = []
        var indexes: [UUID: Int] = [:]
        for item in items {
            if let index = indexes[item.lane] {
                result[index].items.append(item)
            } else {
                indexes[item.lane] = result.count
                result.append(TimelineLane(id: item.lane, items: [item]))
            }
        }
        for index in result.indices { result[index].items.sort { $0.timelineStart < $1.timelineStart } }
        return result
    }

    static func isFree<Item: TimelineLaneItem>(_ item: Item, among others: [Item]) -> Bool {
        !others.contains {
            $0.id != item.id && $0.timelineStart < item.laneEnd - laneTolerance
                && item.timelineStart < $0.laneEnd - laneTolerance
        }
    }

    /// 원하는 시각에서 가장 가까운 빈자리에 놓은 클립을 반환합니다.
    static func fitted<Item: TimelineLaneItem>(_ item: Item, near start: Double, among others: [Item], maxStart: Double) -> Item? {
        let wanted = min(maxStart, max(0, start))
        let length = item.laneEnd - item.timelineStart
        return ([wanted] + others.map(\.laneEnd) + others.map { $0.timelineStart - length })
            .filter { $0.isFinite && $0 >= 0 && $0 <= maxStart }
            .sorted { abs($0 - wanted) < abs($1 - wanted) }
            .lazy
            .map { candidate -> Item in
                var copy = item
                copy.timelineStart = candidate
                return copy
            }
            .first { isFree($0, among: others) }
    }

    /// 클립을 옮깁니다. `delta`는 이동할 트랙 수입니다. 대상 트랙에 자리가 없으면 그 너머에 새 트랙을 만듭니다.
    static func moving<Item: TimelineLaneItem>(_ items: [Item], id: UUID, to start: Double, by delta: Int, maxStart: Double) -> [Item] {
        var rows = lanes(items)
        guard let from = rows.firstIndex(where: { $0.items.contains { $0.id == id } }),
              let index = rows[from].items.firstIndex(where: { $0.id == id }) else { return items }
        var item = rows[from].items.remove(at: index)
        let target = from + delta
        let isInside = rows.indices.contains(target)
        let isAtEdge = delta < 0 ? from == 0 : from == rows.count - 1
        if delta == 0 || (!isInside && isAtEdge && rows[from].items.isEmpty) {
            // 이미 가장자리에 있는 단독 트랙은 시각만 바꿉니다.
            rows[from].items.append(fitted(item, near: start, among: rows[from].items, maxStart: maxStart) ?? item)
        } else if isInside, let placed = fitted(item, near: start, among: rows[target].items, maxStart: maxStart),
                  abs(placed.timelineStart - min(maxStart, max(0, start))) <= item.laneEnd - item.timelineStart {
            item = placed
            item.laneID = rows[target].id
            rows[target].items.append(item)
        } else {
            item.timelineStart = min(maxStart, max(0, start))
            item.laneID = UUID()
            let row = TimelineLane(id: item.lane, items: [item])
            let position = isInside ? (delta > 0 ? target + 1 : target) : (delta > 0 ? rows.count : 0)
            rows.insert(row, at: position)
        }
        return flattened(rows)
    }

    private static func flattened<Item: TimelineLaneItem>(_ rows: [TimelineLane<Item>]) -> [Item] {
        rows.flatMap { $0.items.sorted { $0.timelineStart < $1.timelineStart } }
    }

    /// 트랙에 클립을 추가합니다. 근처에 빈자리가 없거나 트랙을 지정하지 않으면 새 트랙을 맨 뒤에 만듭니다.
    static func inserting<Item: TimelineLaneItem>(_ item: Item, into lane: UUID?, of items: [Item], maxStart: Double) -> [Item] {
        var copy = item
        copy.laneID = nil
        var rows = lanes(items)
        if let lane, let row = rows.firstIndex(where: { $0.id == lane }),
           var placed = fitted(copy, near: copy.timelineStart, among: rows[row].items, maxStart: maxStart),
           abs(placed.timelineStart - copy.timelineStart) <= copy.laneEnd - copy.timelineStart {
            placed.laneID = lane
            rows[row].items.append(placed)
            return flattened(rows)
        }
        return items + [copy]
    }

    /// 길이가 늘어 이웃과 겹치게 된 클립을 바로 다음 새 트랙으로 옮깁니다.
    static func settling<Item: TimelineLaneItem>(_ items: [Item], id: UUID) -> [Item] {
        var rows = lanes(items)
        guard let row = rows.firstIndex(where: { $0.items.contains { $0.id == id } }),
              let index = rows[row].items.firstIndex(where: { $0.id == id }),
              !isFree(rows[row].items[index], among: rows[row].items) else { return items }
        var item = rows[row].items.remove(at: index)
        item.laneID = UUID()
        rows.insert(TimelineLane(id: item.lane, items: [item]), at: row + 1)
        return flattened(rows)
    }

    static func movingLane<Item: TimelineLaneItem>(_ items: [Item], lane: UUID, by delta: Int) -> [Item] {
        var rows = lanes(items)
        guard let from = rows.firstIndex(where: { $0.id == lane }) else { return items }
        rows.insert(rows.remove(at: from), at: min(rows.count, max(0, from + delta)))
        return flattened(rows)
    }

    private static func maxStart(in project: VideoEditProject) -> Double { max(0, project.totalDuration - 0.1) }

    /// 같은 트랙의 클립은 합성 순서를 공유합니다.
    static func replacingLayers(in project: VideoEditProject, with clips: [VideoOverlayClip]) -> VideoEditProject {
        var next = project
        next.overlayClips = lanes(clips).enumerated().flatMap { order, row in
            row.items.map { clip in
                var copy = clip
                copy.layerOrder = order
                return copy
            }
        }
        next.updatedAt = .now
        return next
    }

    private static func replacingAudio(in project: VideoEditProject, with tracks: [AudioBGMTrack]) -> VideoEditProject {
        var next = project
        next.audioTracks = tracks
        next.updatedAt = .now
        return next
    }

    public static func addOverlay(_ clip: VideoOverlayClip, to lane: UUID?, in project: VideoEditProject) -> VideoEditProject {
        replacingLayers(in: project, with: inserting(clip, into: lane, of: project.videoLayers, maxStart: maxStart(in: project)))
    }

    public static func moveOverlay(in project: VideoEditProject, id: UUID, to start: Double, by delta: Int) -> VideoEditProject {
        replacingLayers(in: project, with: moving(project.videoLayers, id: id, to: start, by: delta, maxStart: maxStart(in: project)))
    }

    public static func moveVideoLane(in project: VideoEditProject, lane: UUID, by delta: Int) -> VideoEditProject {
        replacingLayers(in: project, with: movingLane(project.videoLayers, lane: lane, by: delta))
    }

    /// 시작 시각은 빈자리에 맞추고, 길이는 같은 트랙의 다음 클립 앞까지만 늘립니다.
    public static func updateOverlay(in project: VideoEditProject, id: UUID, _ change: (inout VideoOverlayClip) -> Void) -> VideoEditProject {
        guard let index = project.overlayClips.firstIndex(where: { $0.id == id }) else { return project }
        let old = project.overlayClips[index]
        var clip = old
        change(&clip)
        let start = clip.timelineStart
        clip.timelineStart = old.timelineStart
        let following = project.overlayClips.filter { $0.id != id && $0.lane == old.lane && $0.timelineStart >= old.timelineEnd - laneTolerance }
        if let limit = following.map(\.timelineStart).min(), clip.timelineEnd > limit {
            clip.sourceEnd = clip.sourceStart + limit - clip.timelineStart
        }
        var next = project
        next.overlayClips[index] = clip
        next.updatedAt = .now
        return start == old.timelineStart ? next : moveOverlay(in: next, id: id, to: start, by: 0)
    }

    public static func addAudio(_ track: AudioBGMTrack, to lane: UUID?, in project: VideoEditProject) -> VideoEditProject {
        matchingSolo(replacingAudio(in: project, with: inserting(track, into: lane, of: project.audioTracks, maxStart: maxStart(in: project))), id: track.id)
    }

    public static func moveAudio(in project: VideoEditProject, id: UUID, to start: Double, by delta: Int) -> VideoEditProject {
        let next = replacingAudio(in: project, with: moving(project.audioTracks, id: id, to: start, by: delta, maxStart: maxStart(in: project)))
        return delta == 0 ? next : matchingSolo(next, id: id)
    }

    public static func moveAudioLane(in project: VideoEditProject, lane: UUID, by delta: Int) -> VideoEditProject {
        replacingAudio(in: project, with: movingLane(project.audioTracks, lane: lane, by: delta))
    }

    /// 배속·반복으로 길어져 이웃과 겹치면 새 트랙으로 옮깁니다.
    public static func updateAudio(in project: VideoEditProject, id: UUID, _ change: (inout AudioBGMTrack) -> Void) -> VideoEditProject {
        guard let index = project.audioTracks.firstIndex(where: { $0.id == id }) else { return project }
        let oldStart = project.audioTracks[index].timelineStart
        var track = project.audioTracks[index]
        change(&track)
        let start = track.timelineStart
        track.timelineStart = oldStart
        var next = project
        next.audioTracks[index] = track
        next = replacingAudio(in: next, with: settling(next.audioTracks, id: id))
        return start == oldStart ? next : moveAudio(in: next, id: id, to: start, by: 0)
    }

    /// 솔로는 트랙 단위이므로 옮겨 온 클립이 트랙의 상태를 따릅니다.
    private static func matchingSolo(_ project: VideoEditProject, id: UUID) -> VideoEditProject {
        guard let index = project.audioTracks.firstIndex(where: { $0.id == id }),
              let neighbor = project.audioTracks.first(where: { $0.id != id && $0.lane == project.audioTracks[index].lane }) else { return project }
        var next = project
        next.audioTracks[index].isSolo = neighbor.isSolo
        return next
    }
}

extension EditTimelineEngine {
    /// 선택 순서와 원본 트림을 유지합니다. 분리한 소리는 독립 트랙에 남깁니다.
    public static func mainClips(from project: VideoEditProject, orderedIDs: [UUID], originalSound: Bool) -> [VideoClipSegment] {
        var seen = Set<UUID>()
        return orderedIDs.compactMap { id in
            guard seen.insert(id).inserted,
                  let item = project.overlayClips.first(where: { $0.id == id && !$0.isImage }) else { return nil }
            var clip = VideoClipSegment(id: id, sourcePath: item.sourcePath, displayName: item.displayName,
                sourceDuration: item.sourceDuration, sourceStart: item.sourceStart, sourceEnd: item.sourceEnd,
                volume: originalSound && item.volume == 0 ? 1 : item.volume,
                isMuted: item.detachedAudioID != nil || (!originalSound && item.isMuted))
            clip.detachedAudioID = item.detachedAudioID
            return clip
        }
    }

    /// 현재 재생 중인 영상들의 뒷부분만 전환합니다. nil은 V1 복귀입니다.
    public static func switchPicture(in project: VideoEditProject, at time: Double, to id: UUID?) -> VideoEditProject? {
        let active = project.videoLayers.filter { !$0.isImage && $0.timelineStart <= time && time < $0.timelineEnd }
        guard id == nil || active.contains(where: { $0.id == id }) else { return nil }
        var next = project
        for layer in active {
            let show = layer.id == id
            if show ? (layer.videoHidden != true && layer.layout == .fullCutaway && layer.opacity == 1 && layer.cornerRadius == 0) : layer.videoHidden == true { continue }
            var target = layer.id
            if time > layer.timelineStart {
                let cut = cutOverlay(in: next, id: layer.id, at: time, action: .split)
                guard let right = cut.overlayClips.first(where: { $0.lane == layer.lane && $0.timelineStart == time }) else { return nil }
                next = cut
                target = right.id
            }
            guard let i = next.overlayClips.firstIndex(where: { $0.id == target }) else { return nil }
            next.overlayClips[i].videoHidden = !show
            if show {
                next.overlayClips[i].layout = .fullCutaway
                next.overlayClips[i].opacity = 1
                next.overlayClips[i].cornerRadius = 0
            }
        }
        if next != project { next.updatedAt = .now }
        return next
    }
}

extension EditTimelineEngine {
    /// V1은 누적 시각, 추가 영상은 각 클립의 개별 배치 시각을 사용합니다.
    public static func detachedPlacements(in project: VideoEditProject) -> [TimelineClipPlacement] {
        var result = clipPlacements(in: project.clips).filter { $0.clip.detachedAudioID != nil }
        for (index, layer) in project.overlayClips.enumerated() where layer.detachedAudioID != nil && !layer.isImage {
            var clip = VideoClipSegment(id: layer.id, sourcePath: layer.sourcePath, sourceDuration: layer.sourceDuration,
                                        sourceStart: layer.sourceStart, sourceEnd: layer.sourceEnd)
            clip.detachedAudioID = layer.detachedAudioID
            result.append(TimelineClipPlacement(clipIndex: index, clip: clip, timelineStart: layer.timelineStart,
                                                timelineEnd: layer.timelineEnd))
        }
        return result
    }

    /// 같은 원본에서 분리된 음성만 연결합니다. 위치만 달라졌다면 영상 시작점에 맞춥니다.
    public static func settingLink(in project: VideoEditProject, videoID: UUID, audioID: UUID,
                                   linked: Bool) -> VideoEditProject? {
        guard let p = detachedPlacements(in: project).first(where: { $0.clip.id == videoID }),
              let group = p.clip.detachedAudioID,
              let i = project.audioTracks.firstIndex(where: { $0.id == audioID }),
              project.audioTracks[i].segment?.detachedID == group else { return nil }
        var next = project
        let audio = project.audioTracks[i]
        if linked {
            guard !audio.isLooping, audio.linkedVideoID == nil,
                  !project.audioTracks.contains(where: { $0.linkedVideoID == videoID }),
                  abs(audio.effectiveDuration - p.clip.effectiveDuration) < 0.001,
                  abs(audio.playbackRate - p.clip.playbackRate) < 0.001,
                  audio.sourcePath != p.clip.sourcePath || abs(audio.sourceStart - p.clip.sourceStart) < 0.001
            else { return nil }
            next.audioTracks[i].timelineStart = p.timelineStart
            next.audioTracks[i].linkedVideoID = videoID
            if !isFree(next.audioTracks[i], among: project.audioTracks.filter({ $0.lane == audio.lane })) {
                next.audioTracks[i].laneID = UUID()
            }
        } else {
            guard audio.linkedVideoID == videoID else { return nil }
            next.audioTracks[i].linkedVideoID = nil
        }
        next.updatedAt = .now
        return next
    }

    /// 영상 편집 전후를 비교해 분할된 조각의 원본 오프셋과 레인, 페이드, 음량을 유지합니다.
    public static func syncingLinkedAudio(from old: VideoEditProject, to next: VideoEditProject) -> VideoEditProject? {
        guard old.clips != next.clips || old.overlayClips != next.overlayClips,
              next.audioTracks.contains(where: { $0.linkedVideoID != nil }) else { return next }
        let placements = detachedPlacements(in: next)
        let previous = detachedPlacements(in: old).map(\.clip)
        let oldIDs = Set(previous.map(\.id))
        let newIDs = Set(placements.map { $0.clip.id })
        let linkedIDs = Set(next.audioTracks.compactMap(\.linkedVideoID))
        var output = next
        var tracks = next.audioTracks.filter { $0.linkedVideoID == nil }
        var used = Set<UUID>()
        for audio in next.audioTracks {
            guard let id = audio.linkedVideoID else { continue }
            guard let base = previous.first(where: { $0.id == id }),
                  let group = base.detachedAudioID, group == audio.segment?.detachedID else {
                tracks.append(audio)
                continue
            }
            let offset = audio.sourceStart - base.sourceStart
            for p in placements where p.clip.detachedAudioID == group {
                let clip = p.clip
                let original = clip.id == id
                guard original || (!linkedIDs.contains(clip.id) && !oldIDs.contains(clip.id) && clip.sourceStart >= base.sourceStart - 0.000001
                    && clip.sourceEnd <= base.sourceEnd + 0.000001) else { continue }
                guard used.insert(clip.id).inserted else { continue }
                let start = offset + clip.sourceStart, end = offset + clip.sourceEnd
                guard start >= -0.000001, end <= audio.sourceDuration + 0.000001 else { return nil }
                var part = audio
                if !original {
                    part.id = UUID()
                    part.laneID = audio.lane
                    part.fadeInDuration = 0
                }
                if clip.sourceEnd > base.sourceEnd, let endPart = previous.first(where: { candidate in
                    candidate.detachedAudioID == group && abs(candidate.sourceEnd - clip.sourceEnd) < 0.000001
                        && !newIDs.contains(candidate.id)
                }), let endAudio = old.audioTracks.first(where: { $0.linkedVideoID == endPart.id }) {
                    part.fadeOutDuration = endAudio.fadeOutDuration
                }
                if clip.sourceEnd < base.sourceEnd && placements.contains(where: {
                    $0.clip.detachedAudioID == group && !oldIDs.contains($0.clip.id)
                        && abs($0.clip.sourceStart - clip.sourceEnd) < 0.000001
                }) { part.fadeOutDuration = 0 }
                part.linkedVideoID = clip.id
                part.timelineStart = p.timelineStart
                part.segment?.start = max(0, start)
                part.segment?.end = min(audio.sourceDuration, end)
                part.segment?.rate = clip.playbackRate
                if !isFree(part, among: tracks.filter({ $0.lane == part.lane })) { part.laneID = UUID() }
                tracks.append(part)
            }
        }
        output.audioTracks = tracks
        return output
    }
}
