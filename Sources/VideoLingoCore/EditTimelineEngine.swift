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
        let placements = clipPlacements(in: clips)
        guard !placements.isEmpty else { return nil }
        let clampedTime = max(0, timelineTime)
        for placement in placements {
            if clampedTime < placement.timelineEnd || placement.clipIndex == placements.count - 1 {
                let offsetInTimeline = max(0, min(clampedTime - placement.timelineStart, placement.clip.effectiveDuration))
                let sourceTime = min(
                    placement.clip.sourceEnd,
                    placement.clip.sourceStart + offsetInTimeline * placement.clip.playbackRate
                )
                return (placement, sourceTime)
            }
        }
        return nil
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

        var leftClip = clip
        leftClip.sourceEnd = splitSourceTime
        leftClip.fadeOutDuration = 0

        var rightClip = VideoClipSegment(
            sourcePath: clip.sourcePath,
            displayName: clip.displayName,
            sourceDuration: clip.sourceDuration,
            sourceStart: splitSourceTime,
            sourceEnd: clip.sourceEnd,
            playbackRate: clip.playbackRate,
            volume: clip.volume,
            isMuted: clip.isMuted,
            fadeInDuration: 0,
            fadeOutDuration: clip.fadeOutDuration
        )

        rightClip.detachedAudioID = clip.detachedAudioID
        var updated = project
        updated.clips.replaceSubrange(target.clipIndex...target.clipIndex, with: [leftClip, rightClip])
        updated.updatedAt = .now
        return (updated, rightClip.id)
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
        return updated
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
        return updated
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
        return updated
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

        let (leftText, rightText) = splitTextBalanced(cue.text)
        var left = cue
        left.endTime = targetSplit
        left.text = leftText

        let right = EditableSubtitleCue(
            startTime: targetSplit,
            endTime: cue.endTime,
            text: rightText,
            speaker: cue.speaker
        )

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
            layers.replaceSubrange(i...i, with: [left, right])
        }
        for index in layers.indices { layers[index].layerOrder = index }
        var next = project
        next.overlayClips = layers
        next.updatedAt = .now
        return next
    }
}
