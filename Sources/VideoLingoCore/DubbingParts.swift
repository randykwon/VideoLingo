import Foundation

/// 긴 영상을 정한 길이로 나눠 한 편씩 더빙하고 내보낼 때 쓰는 계산입니다.
public enum DubbingParts {
    /// `length`초쯤마다 나눕니다. 말이 끊기지 않게 가까운 자막 사이의 빈 곳에서 나누고, 끝에 짧게 남은 조각은 앞에 붙입니다.
    public static func ranges(duration: Double, length: Double, cues: [EditableSubtitleCue]) -> [Range<Double>] {
        guard duration > 0 else { return [] }
        guard length >= 10, duration > length * 1.25 else { return [0..<duration] }
        let reach = min(15, length / 6)
        var spoken: [(start: Double, end: Double)] = []
        for cue in cues.sorted(by: { $0.startTime < $1.startTime }) {
            if let last = spoken.last, cue.startTime <= last.end { spoken[spoken.count - 1].end = max(last.end, cue.endTime) }
            else { spoken.append((cue.startTime, cue.endTime)) }
        }
        var cuts: [Double] = [0]
        var wanted = length
        while duration - wanted > length * 0.25 {
            // 빈 곳이 넓을수록, 정한 시각에 가까울수록 좋습니다.
            let gaps = zip(spoken, spoken.dropFirst()).compactMap { a, b -> (time: Double, score: Double)? in
                let time = min(max(wanted, a.end), b.start)
                guard abs(time - wanted) <= reach else { return nil }
                let middle = abs(wanted - time) < 0.001 ? time : (a.end + b.start) / 2
                return (middle, min(1, b.start - a.end) - abs(middle - wanted) / reach)
            }
            let cut = gaps.max { $0.score < $1.score }?.time ?? wanted
            if cut - cuts.last! >= length / 2 { cuts.append(cut) }
            wanted += length
        }
        return zip(cuts, cuts.dropFirst() + [duration]).map { $0..<$1 }
    }

    /// 한 편만 담은 프로젝트입니다. 시각을 0부터로 옮깁니다. `language`를 주면 그 말의 자막만 보이게 합니다.
    public static func excerpt(_ range: Range<Double>, of project: VideoEditProject, language: String? = nil) -> VideoEditProject {
        let shift = range.lowerBound, length = range.upperBound - range.lowerBound
        var next = project
        for time in [range.lowerBound, range.upperBound] { next = EditTimelineEngine.splitClip(in: next, at: time).project }
        next.clips = EditTimelineEngine.clipPlacements(in: next.clips).filter { range.contains(($0.timelineStart + $0.timelineEnd) / 2) }.map(\.clip)
        next.subtitleTracks = project.subtitleTracks.map { track in
            var track = track
            track.cues = track.cues.compactMap { cue in
                let start = max(cue.startTime, range.lowerBound), end = min(cue.endTime, range.upperBound)
                // 경계에 걸친 자막은 더 많이 있는 쪽에만 둡니다.
                guard end - start > 0, end - start >= (cue.endTime - cue.startTime) / 2 else { return nil }
                var cue = cue
                cue.startTime = start - shift
                cue.endTime = end - shift
                return cue
            }
            if let language {
                // 완성한 영상에는 작업할 때 쓰는 `[화자 1]` 같은 표시를 남기지 않습니다.
                let labels = EditorDubbing.labels(in: track.cues)
                for index in track.cues.indices { track.cues[index].text = SpeakerLines.removing(labels, from: track.cues[index].text) }
                if EditorDubbing.language(of: track) != language.prefix(2) { track.isVisible = false }
            }
            return track
        }
        next.audioTracks = project.audioTracks.compactMap { track in
            var track = track
            if track.isLooping { track.timelineStart = max(0, track.timelineStart - shift); return track }
            let start = max(track.timelineStart, range.lowerBound), end = min(track.timelineEnd, range.upperBound)
            guard end - start > 0.05 else { return nil }
            // 더빙 한 줄은 시작한 편에만 두어 다음 편이 말꼬리로 시작하지 않게 합니다.
            if track.dub != nil, track.timelineStart < range.lowerBound { return nil }
            let rate = track.playbackRate, from = track.sourceStart + (start - track.timelineStart) * rate
            var segment = track.segment ?? AudioSourceRange(start: 0, end: track.sourceDuration, rate: 1, originallyMuted: false)
            segment.start = from
            segment.end = from + (end - start) * rate
            track.segment = segment
            track.timelineStart = start - shift
            return track
        }
        next.bgmTrack?.timelineStart = max(0, (project.bgmTrack?.timelineStart ?? 0) - shift)
        next.overlayClips = project.overlayClips.filter { $0.timelineStart < range.upperBound && $0.timelineEnd > range.lowerBound }.map {
            var clip = $0
            clip.timelineStart = max(0, $0.timelineStart - shift)
            return clip
        }
        next.graphicLayers = project.graphicLayers.filter { $0.start < range.upperBound && $0.end > range.lowerBound }.map {
            var layer = $0
            layer.start = max(0, $0.start - shift)
            layer.duration = min($0.end - shift, length) - layer.start
            return layer
        }
        next.footageIndex = nil
        return next
    }

    /// 파일 이름에 쓸 수 없는 글자를 빼고 너무 길지 않게 줄입니다.
    public static func fileName(_ title: String, limit: Int = 150) -> String {
        // 디스크에 따라 한글이 낱자로 풀려 있어, 그대로 세면 이름이 절반도 남지 않습니다.
        let plain = title.precomposedStringWithCanonicalMapping.replacing(/\s*\[[A-Za-z0-9_\-]{11}\]$/, with: "").map { "/:\\?*\"<>|\n\r\t".contains($0) ? " " : $0 }
        var name = String(plain).split(separator: " ").joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        while name.utf8.count > limit { name.removeLast() }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return name.isEmpty ? "영상" : name
    }
}
