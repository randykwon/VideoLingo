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
    public private(set) var keepOffsets: [Double] = []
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
        // 모든 시간은 편집 전 기준입니다. 유지 순서(후킹 반복 포함)를 보존하고
        // 각 유지 구간에서만 삭제 범위를 뺀 뒤, 남은 조각에 배속을 적용합니다.
        let merged = AIEditPlanExecutor.mergeOverlappingRanges(cuts, gapTolerance: 0)
        if merged.count < cuts.count { warnings.append("겹치는 삭제 구간은 합쳐서 적용합니다.") }
        let selections = keeps.isEmpty ? [AITimeRange(start: 0, end: total)] : keeps
        if !keeps.isEmpty {
            let ordered = keeps.sorted { $0.start < $1.start }
            if zip(ordered, ordered.dropFirst()).contains(where: { $0.end > $1.start }) {
                warnings.append("겹치는 유지 구간이 있어 일부 장면이 반복됩니다.")
            }
            if !merged.isEmpty {
                guard merged.contains(where: { cut in
                    keeps.contains { $0.start < cut.end && cut.start < $0.end }
                }) else {
                    issue = "삭제 구간이 모두 유지 범위 밖입니다. ‘구간 삭제’를 해제하거나 유지 범위를 바꾸세요."
                    return
                }
                warnings.append("핵심 유지 구간에서 선택한 삭제 부분을 제외합니다.")
            }
        }
        var ranges = [AITimeRange]()
        var keepStarts = Set<Int>()
        for selection in selections {
            let firstPiece = ranges.count
            var cursor = selection.start
            for cut in merged {
                if cut.start >= selection.end { break }
                if cut.end <= cursor { continue }
                if cut.start > cursor { ranges.append(AITimeRange(start: cursor, end: cut.start)) }
                cursor = cut.end
            }
            if cursor < selection.end { ranges.append(AITimeRange(start: cursor, end: selection.end)) }
            if !keeps.isEmpty {
                guard ranges.count > firstPiece else {
                    issue = "삭제 범위에 ‘핵심 유지’ 구간 전체가 포함됩니다. 겹치는 작업을 해제하거나 범위를 조정하세요."
                    return
                }
                keepStarts.insert(firstPiece)
            }
        }
        changes = keeps.count + merged.count
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        var usedRates = Set<Int>()
        var skipped = 0.0
        for (index, range) in ranges.enumerated() {
            if keepStarts.contains(index) { keepOffsets.append(duration) }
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
                        clip.fadeInFloor = nil
                        clip.audioLeadIn = 0
                        clip.transitionIn = VideoClipTransition()
                        clip.autoCutTransition = nil
                    }
                    if last < placement.timelineEnd - 0.00001 {
                        clip.fadeOutDuration = 0
                        clip.fadeOutFloor = nil
                        clip.audioTailOut = 0
                    }
                    clip.id = UUID()
                    clip.sourceStart = sourceIn
                    clip.sourceEnd = sourceOut
                    clip.keepKeyframes(of: placement.clip)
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
                copy.laneID = layer.lane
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
                copy.laneID = audio.lane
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
        for i in project.clips.indices where project.clips[i].detachedAudioID.map(groups.contains) == false {
            project.clips[i].detachedAudioID = nil
        }
        for i in project.overlayClips.indices where project.overlayClips[i].detachedAudioID.map(groups.contains) == false {
            project.overlayClips[i].detachedAudioID = nil
        }
    }
}

extension AIEditPlan {
    /// 묶여 들어온 유지 지점도 각각 승인하고 순서를 바꿀 수 있게 만듭니다.
    public var reviewable: AIEditPlan {
        var plan = self
        plan.operations = operations.flatMap { op -> [AIEditOperation] in
            guard case .keepRanges(let ranges) = op.kind, ranges.count > 1 else { return [op] }
            return ranges.map { AIEditOperation(isEnabled: op.isEnabled, kind: .keepRanges([$0]), reason: op.reason) }
        }
        return plan
    }
}

extension AIEditOperation {
    public var reviewRange: AITimeRange? {
        switch kind {
        case .cutRange(let start, let end), .setSpeed(let start, let end, _):
            return AITimeRange(start: start, end: end)
        case .keepRanges(let ranges): return ranges.first
        default: return nil
        }
    }

    public func reviewTime(in project: VideoEditProject) -> Double? {
        switch kind {
        case .refineSubtitle(let id, _, _), .highlightKeywords(let id, _):
            for track in project.subtitleTracks {
                if let cue = track.cues.first(where: { $0.id == id }) { return cue.startTime }
            }
            return nil
        default: return previewTime
        }
    }
}

extension AIEditConform {
    /// 스프레드시트에서 수식으로 평가될 수 있는 원본 이름은 텍스트로 내보냅니다.
    public var cutListCSV: String {
        var rows = ["순서,원본 파일,원본 IN(초),원본 OUT(초),결과 IN(초),결과 OUT(초),배속"]
        func seconds(_ t: Double) -> String { String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), t) }
        for p in EditTimelineEngine.clipPlacements(in: clips) {
            var name = p.clip.sourceURL.lastPathComponent
            if let start = name.trimmingCharacters(in: .whitespacesAndNewlines).first, "=+-@".contains(start) { name = "'" + name }
            let quoted = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            rows.append([String(p.clipIndex + 1), quoted, seconds(p.clip.sourceStart), seconds(p.clip.sourceEnd),
                         seconds(p.timelineStart), seconds(p.timelineEnd), seconds(p.clip.playbackRate)].joined(separator: ","))
        }
        return "\u{feff}" + rows.joined(separator: "\r\n") + "\r\n"
    }
}

extension AIEditPlanBuilder {
    /// 오디오 분석은 파일별 원본 좌표로 수행한 후 각 V1 배치의 트림 및 배속을 반영합니다.
    public static func timelineSignals(for project: VideoEditProject,
                                       profiles: [String: VideoEditSignalProfile]) -> VideoEditSignalProfile {
        var result = VideoEditSignalProfile(sourcePath: "", duration: project.totalDuration)
        for placement in EditTimelineEngine.clipPlacements(in: project.clips) {
            let clip = placement.clip
            guard let profile = profiles[clip.sourcePath] else { continue }
            func map(_ t: Double) -> Double { placement.timelineStart + (t - clip.sourceStart) / clip.playbackRate }
            for silence in profile.silences {
                let a = max(clip.sourceStart, silence.start), b = min(clip.sourceEnd, silence.end)
                if b > a { result.silences.append(DetectedSilenceRange(start: map(a), end: map(b))) }
            }
            for scene in profile.sceneCuts where scene.time >= clip.sourceStart && scene.time < clip.sourceEnd {
                result.sceneCuts.append(DetectedSceneCut(time: map(scene.time), score: scene.score))
            }
            for scene in profile.visualScenes where scene.time >= clip.sourceStart && scene.time < clip.sourceEnd {
                result.visualScenes.append(VisualSceneIndexEntry(time: map(scene.time), description: scene.description, tags: scene.tags))
            }
            if profiles.count == 1 { result.detectedFaceFocusX = profile.detectedFaceFocusX }
        }
        return result
    }

    public static func silencePlan(signals: VideoEditSignalProfile, minimum: Double, padding: Double,
                                   protectedCues: [EditableSubtitleCue]) -> AIEditPlan {
        var operations: [AIEditOperation] = []
        var protectedCount = 0
        for silence in signals.silences where silence.duration >= minimum {
            let a = silence.start + padding, b = silence.end - padding
            guard b - a >= 0.25 else { continue }
            let protected = protectedCues.contains { $0.startTime < b && $0.endTime > a }
            if protected { protectedCount += 1 }
            let reason = String(format: "무음 %.2f초", b - a) + (protected ? " · 대사와 겹쳐 제외" : "")
            operations.append(AIEditOperation(isEnabled: !protected, kind: .cutRange(start: a, end: b), reason: reason))
        }
        return AIEditPlan(summary: "무음 후보 \(operations.count)곳 · 대사 보호 \(protectedCount)곳 · 앞뒤 여백 \(Int((padding * 1000).rounded()))ms",
                          operations: operations, engineLabel: "원본별 무음 분석")
    }
}

extension AIEditPlan {
    /// 유지 구간마다 앞부분은 보존하고, 줄일 수 있는 길이에 비례해 OUT 지점을 당깁니다.
    /// 대사 중간이면 시작 또는 끝으로 이동하고 실제 오차는 다음 구간에서 보정합니다.
    public func shorteningKeeps(to target: Double, cues: [EditableSubtitleCue]) -> AIEditPlan? {
        guard target.isFinite, target > 0 else { return nil }
        var next = reviewable
        var indices: [Int] = []
        var length = 0.0
        for (index, op) in next.operations.enumerated() where op.isEnabled {
            switch op.kind {
            case .cutRange, .setSpeed: return nil
            case .keepRanges(let ranges):
                guard let range = ranges.first else { return nil }
                length += range.duration
                indices.append(index)
            default: break
            }
        }
        let minimum = EditTimelineEngine.minimumClipDuration
        var available = length - minimum * Double(indices.count)
        var excess = length - target
        guard excess > 0, available >= excess else { return nil }
        let speech = cues.sorted { $0.startTime < $1.startTime }.reduce(into: [AITimeRange]()) { spans, cue in
            if let last = spans.last, cue.startTime < last.end {
                spans[spans.count - 1].end = max(last.end, cue.endTime)
            } else { spans.append(AITimeRange(start: cue.startTime, end: cue.endTime)) }
        }
        for i in indices {
            guard let range = next.operations[i].reviewRange, available > 0, excess > 0 else { break }
            let room = max(0, range.duration - minimum)
            let wanted = max(range.start + minimum, range.end - excess * room / available)
            var end = wanted
            if let line = speech.first(where: { $0.start < wanted && $0.end > wanted }) {
                let options = [line.start, line.end, range.end].filter { $0 >= range.start + minimum && $0 <= range.end }
                end = options.min { abs($0 - wanted) < abs($1 - wanted) } ?? range.end
            }
            next.operations[i].kind = .keepRanges([AITimeRange(start: range.start, end: min(range.end, end))])
            excess -= range.end - end
            available -= room
        }
        return abs(excess) < length - target ? next : nil
    }
}

extension AIEditPlan {
    /// Restrict time edits to selected V1 placements. Convert keeps to explicit
    /// deletions so the executor never drops footage outside the selection.
    public func restrictingTimeline(to ids: Set<UUID>, in project: VideoEditProject) -> AIEditPlan {
        let spans = EditTimelineEngine.clipPlacements(in:project.clips).filter{ ids.contains($0.clip.id) }
        var result = self
        result.operations = []
        let keeps = operations.filter(\.isEnabled).flatMap { op -> [AITimeRange] in
            if case .keepRanges(let ranges) = op.kind {return ranges}
            return []
        }.sorted{$0.start<$1.start}
        for span in spans {
            func add(_ kind:AIEditOperation.Kind,_ reason:String){
                result.operations.append(.init(kind:kind,reason:reason))
            }
            if !keeps.isEmpty {
                var cursor=span.timelineStart
                for keep in keeps where keep.end>cursor && keep.start<span.timelineEnd {
                    if keep.start-cursor>=0.2 {add(.cutRange(start:cursor,end:keep.start),"선택 클립의 유지 구간 사이 정리")}
                    cursor=max(cursor,keep.end)
                }
                if span.timelineEnd-cursor>=0.2 {add(.cutRange(start:cursor,end:span.timelineEnd),"선택 클립의 제외 구간 정리")}
            }
            for op in operations where op.isEnabled {
                switch op.kind {
                case let .cutRange(a,b):
                    let start=max(a,span.timelineStart),end=min(b,span.timelineEnd)
                    if end-start>=0.2 {add(.cutRange(start:start,end:end),op.reason)}
                case let .setSpeed(a,b,rate):
                    let start=max(a,span.timelineStart),end=min(b,span.timelineEnd)
                    if end-start>=0.2 {add(.setSpeed(start:start,end:end,rate:rate),op.reason)}
                default:break
                }
            }
        }
        result.summary="선택 클립 \(spans.count)개 · 컷과 배속만 적용"
        result.highlights=[]
        return result
    }
}
