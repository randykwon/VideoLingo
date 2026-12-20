import Foundation
import VideoLingoCore

/// 멀티 보기에서 여러 영상의 장면을 골라 타임라인에 올리는 동작(타일 버튼·단축키가 함께 씁니다).
extension VideoEditorModel {
    enum MultiViewPlacement {
        case append, insert, overlay(VideoOverlayLayout)
    }

    var multiViewSelectedSlot: EditorMultiViewSlot? { multiViewController.selectedSlot }

    /// 동기 재생 때 각 원본이 보여야 할 시각. 멀티캠 오디오 동기화 결과가 있으면 그 오프셋을 씁니다.
    func multiViewSyncTargets(at time: TimeInterval) -> [String: TimeInterval] {
        var offsets: [String: Double] = [:]
        for angle in project.multicamSession?.angles ?? [] { offsets[angle.sourcePath] = angle.audioOffsetSeconds }
        return MultiViewPicking.syncedSourceTimes(at: time, clips: project.clips,
                                                  sources: multiViewController.slots.map(\.sourcePath), offsets: offsets)
    }

    /// 1~8번 타일 선택. 고른 타일의 소리만 들리게 합니다.
    func multiViewSelect(index: Int) {
        let slots = multiViewController.slots
        guard slots.indices.contains(index) else { return }
        let slot = slots[index]
        multiViewController.selectedSlotID = slot.id
        if !slot.isAudioActive { multiViewController.toggleSoloAudio(for: slot.id) }
        statusMessage = "#\(index + 1) '\(slot.displayName)' 선택 · I/O로 구간 지정, ⏎로 V1에 추가"
    }

    func multiViewMark(isIn: Bool, slot target: EditorMultiViewSlot? = nil) {
        guard let slot = target ?? multiViewSelectedSlot else { return }
        if isIn {
            let t = min(slot.currentTime, max(0, slot.duration - 0.3))
            slot.inPoint = t
            if slot.outPoint < t + 0.3 { slot.outPoint = slot.duration }
        } else {
            let t = min(slot.duration, slot.currentTime)
            if t < slot.inPoint + 0.3 {
                // OUT을 IN보다 앞에 찍으면 IN을 끌어와 그 앞 구간을 고른 것으로 봅니다.
                slot.inPoint = max(0, t - 0.3)
            }
            slot.outPoint = max(slot.inPoint + 0.3, t)
        }
        let inPoint = slot.inPoint, outPoint = slot.outPoint
        updateMediaBinAsset(id: slot.assetID) { $0.inPoint = inPoint; $0.outPoint = outPoint }
        statusMessage = "'\(slot.displayName)' \(isIn ? "IN" : "OUT") \(Self.formatTimestamp(isIn ? inPoint : outPoint)) · 구간 \(String(format: "%.1f", outPoint - inPoint))초"
    }

    /// 고른 구간을 타임라인에 올리고, 결과 화면을 그 장면으로 옮긴 뒤 다음 장면을 이어서 고르기 쉽게 IN을 방금 OUT으로 옮깁니다.
    func multiViewPlace(_ placement: MultiViewPlacement, slot target: EditorMultiViewSlot? = nil) {
        guard let slot = target ?? multiViewSelectedSlot,
              let asset = project.mediaBin.first(where: { $0.id == slot.assetID }) else { return }
        let usedOut = slot.outPoint
        let entry = ClipBankEntry(sourcePath: slot.sourcePath, name: asset.displayName, start: slot.inPoint, end: slot.outPoint,
                                  sourceDuration: slot.duration, width: asset.width, height: asset.height)
        switch placement {
        case .append: placeClipBankEntries([entry], .append)
        case .insert: placeClipBankEntries([entry], .insert)
        case .overlay(let layout): placeClipBankEntries([entry], .overlay(layout))
        }
        // 다음 장면은 방금 쓴 끝에서 이어서 고릅니다.
        if usedOut < slot.duration - 0.5 {
            slot.inPoint = usedOut
            slot.outPoint = slot.duration
            slot.seek(to: usedOut, exact: true)
        }
    }

    /// 고른 구간(IN~OUT)을 재생 위치에, 고른 영상 트랙(V2 이상)에 전체 화면으로 올립니다.
    /// lane이 nil이면 새 트랙을 만들어 올립니다. 끌어다 놓기 없이 V3·V4에 넣는 길입니다.
    func multiViewPlace(slot: EditorMultiViewSlot, toLane lane: UUID?) {
        guard let asset = project.mediaBin.first(where: { $0.id == slot.assetID }) else { return }
        var target = lane
        if target == nil {
            let before = extraVideoLaneIDs.count
            addEmptyVideoLane()
            guard extraVideoLaneIDs.count > before else { return }
            target = extraVideoLaneIDs.last
        }
        guard let target else { return }
        let entry = ClipBankEntry(id: slot.assetID, sourcePath: slot.sourcePath, name: asset.displayName,
                                  start: slot.inPoint, end: slot.outPoint, sourceDuration: slot.duration)
        let usedOut = slot.outPoint
        guard dropMultiViewVideo(entry, at: currentTime, lane: target) else { return }
        if usedOut < slot.duration - 0.5 {
            slot.inPoint = usedOut
            slot.outPoint = slot.duration
            slot.seek(to: usedOut, exact: true)
        }
    }

    func multiViewStep(by delta: Double) {
        if multiViewController.playbackMode == .synced {
            seek(to: max(0, min(duration, currentTime + delta)))
        } else if let slot = multiViewSelectedSlot {
            slot.seek(to: slot.currentTime + delta, exact: true)
        }
    }

    func multiViewTogglePlay() {
        if multiViewController.playbackMode == .synced {
            togglePlayback()
        } else {
            multiViewSelectedSlot?.togglePlay()
        }
    }

    /// 원본 통째 클립(처음 열었을 때 들어온 것)을 빼고 고른 장면만 남깁니다(⌘Z로 되돌림).
    func keepOnlyPickedScenes() {
        let originals = Set(MultiViewPicking.untouchedOriginalClipIDs(in: project))
        guard !originals.isEmpty, project.clips.count > originals.count else { return }
        var removedDuration = 0.0
        var next = project
        var keptCues: [UUID: [EditableSubtitleCue]] = [:]
        // 원본 통째 구간에 붙어 있던 자막은 함께 빼고, 뒤 장면 자막은 당깁니다.
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        for track in project.subtitleTracks {
            keptCues[track.id] = track.cues.compactMap { cue in
                var shift = 0.0
                for p in placements where originals.contains(p.clip.id) {
                    if cue.startTime >= p.timelineStart - 0.01 && cue.endTime <= p.timelineEnd + 0.01 { return nil }
                    if cue.startTime >= p.timelineEnd - 0.01 { shift += p.timelineEnd - p.timelineStart }
                }
                var moved = cue
                moved.startTime -= shift
                moved.endTime -= shift
                return moved
            }
        }
        for p in placements where originals.contains(p.clip.id) { removedDuration += p.timelineEnd - p.timelineStart }
        next.clips.removeAll { originals.contains($0.id) }
        for index in next.subtitleTracks.indices {
            next.subtitleTracks[index].cues = keptCues[next.subtitleTracks[index].id] ?? next.subtitleTracks[index].cues
        }
        // V2·오디오도 빠진 길이만큼 당깁니다(원본 구간 위에 얹힌 것은 그대로 두면 엉뚱한 곳에 남으므로 뺍니다).
        for p in placements where originals.contains(p.clip.id) {
            next.overlayClips.removeAll { $0.timelineStart >= p.timelineStart - 0.01 && $0.timelineStart < p.timelineEnd - 0.01 }
        }
        for index in next.overlayClips.indices {
            let shift = placements.filter { originals.contains($0.clip.id) && next.overlayClips[index].timelineStart >= $0.timelineEnd - 0.01 }
                .reduce(0) { $0 + ($1.timelineEnd - $1.timelineStart) }
            next.overlayClips[index].timelineStart -= shift
        }
        guard commitProject(next, rebuildComposition: true, targetTime: 0) else { return }
        selectedClipID = project.clips.first?.id
        fitTimelineToView()
        statusMessage = "원본 통째 클립을 빼고 고른 장면 \(project.clips.count)개만 남겼습니다 (\(Self.formatTimestamp(removedDuration)) 줄어듦, ⌘Z로 되돌리기)."
    }
}
