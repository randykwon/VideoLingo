import Foundation
import VideoLingoCore

/// 클립 뱅크와 편집 화면을 잇는 동작: 담기(타임라인·멀티 보기·미디어 빈에서)와 꺼내 쓰기(V1·V2·멀티 보기로).
extension VideoEditorModel {
    enum ClipBankPlacement {
        case append, insert, overlay(VideoOverlayLayout)
    }

    private var clipBank: ClipBankManager { ClipBankManager.shared }

    /// 지금 고른 모음(클립 뱅크 패널에서 보고 있는 모음). 새로 담는 클립이 여기로 들어갑니다.
    var clipBankTargetCollection: String {
        get { UserDefaults.standard.string(forKey: "clipBank.targetCollection") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "clipBank.targetCollection") }
    }

    // MARK: - 담기

    /// 타임라인에서 담을 구간들. 구간(⌥I/⌥O)이 표시돼 있으면 그 구간의 원본을, 아니면 선택한 V1 클립들을 씁니다.
    var timelineClipBankCandidates: [ClipBankEntry] {
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        let collection = clipBankTargetCollection
        if let range = markedInterval {
            return placements.compactMap { p -> ClipBankEntry? in
                let lo = max(range.lowerBound, p.timelineStart), hi = min(range.upperBound, p.timelineEnd)
                guard hi - lo >= 0.1 else { return nil }
                // 타임라인 시각 → 원본 시각(속도 1 기준, 속도 조절된 클립은 비율 적용)
                let span = max(0.001, p.timelineEnd - p.timelineStart)
                let srcSpan = p.clip.sourceEnd - p.clip.sourceStart
                let a = p.clip.sourceStart + (lo - p.timelineStart) / span * srcSpan
                let b = p.clip.sourceStart + (hi - p.timelineStart) / span * srcSpan
                return entry(for: p.clip, start: a, end: b, collection: collection)
            }
        }
        let ids = selectedClipIDs.isEmpty ? Set([selectedClipID].compactMap { $0 }) : selectedClipIDs
        return placements.filter { ids.contains($0.clip.id) }
            .map { entry(for: $0.clip, start: $0.clip.sourceStart, end: $0.clip.sourceEnd, collection: collection) }
    }

    private func entry(for clip: VideoClipSegment, start: Double, end: Double, collection: String) -> ClipBankEntry {
        let asset = project.mediaBin.first { $0.sourcePath == clip.sourcePath }
        let named: String? = clip.displayName.isEmpty ? nil : clip.displayName
        let wholeClip = abs(start - clip.sourceStart) < 0.05 && abs(end - clip.sourceEnd) < 0.05
        return ClipBankEntry(
            sourcePath: clip.sourcePath,
            name: wholeClip && named != nil && named != URL(fileURLWithPath: clip.sourcePath).lastPathComponent ? named : nil,
            start: start, end: end, sourceDuration: clip.sourceDuration,
            width: asset?.width ?? 0, height: asset?.height ?? 0,
            collection: collection)
    }

    func addTimelineSelectionToClipBank() {
        let candidates = timelineClipBankCandidates
        guard !candidates.isEmpty else {
            statusMessage = "담을 클립이 없습니다. V1 클립을 선택하거나 ⌥I/⌥O로 구간을 표시하세요."
            return
        }
        clipBank.add(candidates)
        statusMessage = clipBank.statusMessage
    }

    /// 멀티 보기 타일의 IN~OUT 구간을 담습니다(단축키 B).
    func addMultiViewSlotToClipBank(_ target: EditorMultiViewSlot? = nil) {
        guard let slot = target ?? multiViewController.selectedSlot else { return }
        let asset = project.mediaBin.first { $0.id == slot.assetID }
        clipBank.add([ClipBankEntry(
            sourcePath: slot.sourcePath, start: slot.inPoint, end: slot.outPoint, sourceDuration: slot.duration,
            width: asset?.width ?? 0, height: asset?.height ?? 0, collection: clipBankTargetCollection)])
        statusMessage = clipBank.statusMessage
    }

    /// 미디어 빈 에셋의 IN~OUT 구간을 담습니다.
    func addBinAssetToClipBank(_ asset: MediaBinAsset) {
        guard !asset.isImage else { return }
        clipBank.add([ClipBankEntry(
            sourcePath: asset.sourcePath, start: asset.inPoint, end: asset.outPoint ?? asset.duration,
            sourceDuration: asset.duration, width: asset.width, height: asset.height,
            collection: clipBankTargetCollection)])
        statusMessage = clipBank.statusMessage
    }

    // MARK: - 꺼내 쓰기

    /// 클립들을 보이는 순서대로 타임라인에 올립니다. 한 번의 ⌘Z로 모두 되돌립니다.
    func placeClipBankEntries(_ entries: [ClipBankEntry], _ placement: ClipBankPlacement, at dropTime: Double? = nil) {
        let usable = entries.filter { FileManager.default.fileExists(atPath: $0.sourcePath) }
        let missing = entries.count - usable.count
        guard !usable.isEmpty else {
            errorMessage = "클립 원본 파일을 찾을 수 없습니다. 파일을 옮겼거나 지웠는지 확인하세요."
            return
        }
        pause()
        let segments = ClipBankEngine.segments(for: usable)
        let total = segments.reduce(0) { $0 + $1.effectiveDuration }
        var landedAt = currentTime
        var next = project

        switch placement {
        case .append:
            landedAt = EditTimelineEngine.clipPlacements(in: next.clips).last?.timelineEnd ?? 0
            next.clips.append(contentsOf: segments)
        case .insert:
            let at = dropTime ?? currentTime
            let placements = EditTimelineEngine.clipPlacements(in: next.clips)
            var index: Int
            let margin = EditTimelineEngine.minimumClipDuration
            if let hit = placements.first(where: { at >= $0.timelineStart + margin && at <= $0.timelineEnd - margin }) {
                let split = EditTimelineEngine.splitClip(in: next, at: at)
                guard split.rightClipID != nil else {
                    statusMessage = "클립 경계에 더 가깝게 놓거나 분할 가능한 위치를 선택하세요."
                    return
                }
                next = split.project
                index = min(next.clips.count, hit.clipIndex + 1)
                landedAt = at
            } else {
                index = placements.firstIndex(where: { $0.timelineStart >= at - margin }) ?? next.clips.count
                landedAt = index < placements.count ? placements[index].timelineStart : (placements.last?.timelineEnd ?? 0)
            }
            Self.shiftSubtitleCues(in: &next, from: landedAt, by: total)
            for i in next.overlayClips.indices where next.overlayClips[i].timelineStart >= landedAt - 0.01 {
                next.overlayClips[i].timelineStart += total
            }
            next.clips.insert(contentsOf: segments, at: index)
        case .overlay(let layout):
            var cursor = currentTime
            for entry in usable {
                next.overlayClips.append(VideoOverlayClip(
                    sourcePath: entry.sourcePath, displayName: entry.name, sourceDuration: entry.sourceDuration,
                    sourceStart: entry.start, sourceEnd: entry.end, timelineStart: cursor, layout: layout))
                cursor += entry.duration
            }
        }
        if dropTime != nil && !canAddMoreTimelineVideos(adding: next.clips.count - project.clips.count) {
            statusMessage = "분할 후 영상 추가 한도를 초과합니다. 클립 경계에 놓거나 한도를 늘리세요."
            return
        }
        next.updatedAt = .now
        // 미리보기 재구성이 끝나면 새 장면 시작에서 멈춰 있도록 targetTime으로 넘깁니다(바로 seek하면 재구성이 되돌림).
        guard commitProject(next, rebuildComposition: true, targetTime: landedAt + 0.001) else { return }

        if case .overlay = placement {} else {
            selectedClipID = segments.first?.id
            importSubtitlesForClips(segments)
        }
        clipBank.markUsed(usable.map(\.id))
        let what = usable.count == 1 ? "'\(usable[0].name)'" : "클립 \(usable.count)개(\(Self.formatTimestamp(total)))"
        let whereText: String
        switch placement {
        case .append: whereText = "V1 끝에 추가했습니다"
        case .insert: whereText = "\(Self.formatTimestamp(landedAt)) 위치에 끼워 넣었습니다"
        case .overlay: whereText = "V2에 얹었습니다"
        }
        statusMessage = "\(what)를 \(whereText) (⌘Z로 되돌리기)" + (missing > 0 ? " · 원본이 없는 \(missing)개는 건너뜀" : "")
    }

    /// 클립의 원본을 멀티 보기에 띄우고 IN/OUT을 그 구간으로 맞춥니다. 주변 장면을 다시 고를 때 씁니다.
    func openClipBankEntryInMultiView(_ entry: ClipBankEntry) {
        guard FileManager.default.fileExists(atPath: entry.sourcePath) else {
            errorMessage = "클립 원본 파일을 찾을 수 없습니다: \(entry.sourceName)"
            return
        }
        if let existing = project.mediaBin.first(where: { $0.sourcePath == entry.sourcePath }) {
            updateMediaBinAsset(id: existing.id) { $0.inPoint = entry.start; $0.outPoint = entry.end }
        } else {
            let asset = MediaBinAsset(sourcePath: entry.sourcePath, displayName: entry.sourceName,
                                      duration: entry.sourceDuration, width: max(1, entry.width), height: max(1, entry.height),
                                      inPoint: entry.start, outPoint: entry.end)
            mutateProject(rebuildComposition: false) { $0.mediaBin.append(asset) }
        }
        if previewLayoutMode != .multiView { setPreviewLayoutMode(.multiView) } else { syncMultiViewSlots() }
        if let slot = multiViewController.slots.first(where: { $0.sourcePath == entry.sourcePath }) {
            slot.inPoint = entry.start
            slot.outPoint = entry.end
            slot.seek(to: entry.start, exact: true)
            multiViewController.selectedSlotID = slot.id
            statusMessage = "'\(entry.name)' 원본을 멀티 보기에 띄웠습니다. IN/OUT을 다시 잡고 ⏎로 올리거나 B로 다시 담으세요."
        } else {
            statusMessage = "멀티 보기는 영상 \(EditorMultiViewController.maxSlots)개까지 띄웁니다. 미디어 빈에서 다른 영상을 빼고 다시 시도하세요."
        }
    }
}
