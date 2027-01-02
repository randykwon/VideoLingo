import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers
import VideoLingoCore

// MARK: - 멀티 영상 편집 기능 (Phase A: 미디어 빈·프록시 / Phase B: V2 오버레이 / Phase C: 멀티캠 / Phase D: AI 스토리 조립)

extension VideoEditorModel {
    @discardableResult
    func dropMultiViewVideo(_ entry: ClipBankEntry, at seconds: Double, lane: UUID?) -> Bool {
        let focus: EditorFocusedTrack = lane.map(EditorFocusedTrack.videoOverlay) ?? .mainVideo
        guard !lockedLanes.contains(focus) else { statusMessage = "잠긴 영상 트랙입니다."; return false }
        guard canAddMoreTimelineVideos() else { statusMessage = "타임라인 영상 추가 한도에 도달했습니다."; return false }
        let known = project.mediaBin.contains { $0.id == entry.id && $0.sourcePath == entry.sourcePath }
            || project.multicamSession?.angles.contains { $0.id == entry.id && $0.sourcePath == entry.sourcePath } == true
        let analyzed = project.clips.contains { $0.id == entry.id && $0.sourcePath == entry.sourcePath && $0.sourceDuration == entry.sourceDuration }
        guard known || analyzed, seconds.isFinite, entry.start >= 0, entry.end > entry.start,
              entry.end <= entry.sourceDuration, FileManager.default.fileExists(atPath: entry.sourcePath) else {
            statusMessage = "영상 원본과 선택 구간을 확인하세요."; return false
        }
        let time = min(max(0, seconds), project.totalDuration)
        guard let lane else {
            let count = project.clips.count
            placeClipBankEntries([entry], .insert, at: time)
            guard project.clips.count > count else { return false }
            if primarySourceURL == nil { primarySourceURL = entry.sourceURL }
            focusedTrack = focus
            return true
        }
        let layer = VideoOverlayClip(sourcePath: entry.sourcePath, displayName: entry.name,
            sourceDuration: entry.sourceDuration, sourceStart: entry.start, sourceEnd: entry.end,
            timelineStart: time, layout: .fullCutaway, cornerRadius: 0, isMuted: true)
        return placeLayer(layer, in: lane, moving: false)
    }

    @discardableResult
    func placeTimelineVideo(_ id: UUID, at time: Double, in lane: UUID) -> Bool {
        guard time.isFinite else { return false }
        if var layer = project.overlayClips.first(where: { $0.id == id }) {
            layer.timelineStart = max(0, time)
            return placeLayer(layer, in: lane, moving: true)
        }
        guard let clip = project.clips.first(where: { $0.id == id }) else { return false }
        guard canAddMoreTimelineVideos() else { statusMessage = "영상 추가 한도에 도달했습니다."; return false }
        let layer = VideoOverlayClip(sourcePath: clip.sourcePath, displayName: clip.displayName,
            sourceDuration: clip.sourceDuration, sourceStart: clip.sourceStart, sourceEnd: clip.sourceEnd,
            timelineStart: max(0, time), layout: .fullCutaway, cornerRadius: 0, isMuted: true)
        let applied = placeLayer(layer, in: lane, moving: false)
        if applied { statusMessage += " · V1 원본 유지, 원본 구간 영상만 복사" }
        return applied
    }

    private func placeLayer(_ source: VideoOverlayClip, in lane: UUID, moving: Bool) -> Bool {
        let rows = displayedVideoLanes
        guard let index = rows.firstIndex(where: { $0.id == lane }) else { return false }
        let time = source.timelineStart, end = source.timelineEnd
        guard time < project.totalDuration else {
            statusMessage = "먼저 V1을 채우고 영상 길이 안에 놓아 주세요."; return false
        }
        guard !rows[index].items.contains(where: { $0.id != source.id && $0.timelineStart < end - 0.001 && $0.timelineEnd > time + 0.001 }) else {
            statusMessage = "V\(index + 2)에 겹치는 영상이 있습니다. 빈 구간이나 +V로 추가한 트랙에 놓으세요."; return false
        }
        var next = project
        let orders = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
        if moving { next.overlayClips.removeAll { $0.id == source.id } }
        for i in next.overlayClips.indices {
            if let order = orders[next.overlayClips[i].lane] { next.overlayClips[i].layerOrder = order }
        }
        var layer = source
        layer.laneID = lane
        layer.layerOrder = index
        layer.videoHidden = rows[index].items.first?.videoHidden
        next.overlayClips.append(layer)
        guard commitProject(next, rebuildComposition: false) else { return false }
        if moving { extraVideoLaneIDs = rows.map(\.id) }
        focusedTrack = .videoOverlay(lane)
        selectedOverlayID = layer.id
        statusMessage = "V\(index + 2) · \(Self.formatTimestamp(time))에 \(source.displayName) 배치" +
            (end > project.totalDuration ? " · V1이 끝나는 지점까지만 출력됩니다." : " · ⌘Z로 되돌리기")
        return true
    }


    // MARK: - 파생 속성

    var selectedOverlay: VideoOverlayClip? {
        guard let id = selectedOverlayID else { return nil }
        return project.overlayClips.first { $0.id == id }
    }

    var selectedMediaBinAsset: MediaBinAsset? {
        guard let id = selectedMediaBinAssetID else { return project.mediaBin.first }
        return project.mediaBin.first { $0.id == id } ?? project.mediaBin.first
    }

    var activeOverlaysAtPlayhead: [VideoOverlayClip] {
        guard !project.overlayClips.isEmpty else { return [] }
        let all = MultiVideoEngine.activeOverlays(in: project.overlayClips, at: currentTime)
        switch soloVideoTrack {
        case .mainVideo: return []
        // 지웠거나 볼 영상이 없는 트랙을 솔로로 두었으면 모두 보여 줍니다.
        case .videoOverlay(let lane) where soloVideoTrackName != nil: return all.filter { $0.lane == lane }
        default: return all
        }
    }

    /// 트랙 하나만 보기를 켜고 끕니다(같은 트랙을 다시 누르면 모두 보기).
    func toggleSoloVideoTrack(_ track: EditorFocusedTrack) {
        soloVideoTrack = soloVideoTrack == track ? nil : track
        if case .videoOverlay(let lane) = soloVideoTrack, soloVideoTrackName == nil {
            soloVideoTrack = nil
            let index = displayedVideoLanes.firstIndex { $0.id == lane }
            statusMessage = "\(index.map { "V\($0 + 2)" } ?? "이 트랙")에 보이는 영상이 없어 모든 영상 트랙을 그대로 보여 줍니다."
            return
        }
        if let name = soloVideoTrackName {
            statusMessage = "미리보기에서 \(name)만 보는 중입니다. 내보내기에는 영향이 없습니다."
        } else {
            statusMessage = "모든 영상 트랙을 다시 보여 줍니다."
        }
    }

    /// 지금 혼자 보는 트랙 이름(V1, V2…). 없으면 nil.
    /// 비었거나 모두 숨긴 트랙은 혼자 봐도 검은 화면뿐이라, 솔로가 아닌 것으로 봅니다.
    var soloVideoTrackName: String? {
        switch soloVideoTrack {
        case .mainVideo: return "V1"
        case .videoOverlay(let lane):
            guard let index = displayedVideoLanes.firstIndex(where: { $0.id == lane }),
                  displayedVideoLanes[index].items.contains(where: { $0.videoHidden != true }) else { return nil }
            return "V\(index + 2)"
        default: return nil
        }
    }

    var activeMulticamAngleIndex: Int {
        project.multicamSession?.activeAngleIndex(at: currentTime) ?? 0
    }

    var activeTransitionAtPlayhead: ActiveTransitionPreviewState? {
        guard hasPreviewTransitions else { return nil }
        return VideoTransitionEngine.activePreviewState(placements: clipPlacements, at: currentTime)
    }

    /// 현재 타임라인의 모든 클립 경계(2번 클립~끝, 단독 클립이면 1번 클립)에 동일한 영상 전환 효과를 일괄 적용합니다.
    func applyTransitionToAllClips(_ transition: VideoClipTransition) {
        mutateProject(rebuildComposition: false) { proj in
            guard !proj.clips.isEmpty else { return }
            if proj.clips.count == 1 {
                proj.clips[0].transitionIn = transition
            } else {
                for idx in 1..<proj.clips.count {
                    proj.clips[idx].transitionIn = transition
                }
            }
        }
        statusMessage = transition.isActive
            ? "모든 클립 경계에 '\(transition.type.title)' (\(String(format: "%.1fs", transition.duration))) 적용 완료"
            : "모든 클립의 전환 효과를 해제했습니다."
    }

    // MARK: - Phase A: 미디어 빈(Media Bin) 관리 & 자동 720p 프록시

    func ensurePrimaryClipInMediaBin() {
        let existingPaths = Set(project.mediaBin.map(\.sourcePath))
        var missingURLs: [URL] = []
        for clip in project.clips where !existingPaths.contains(clip.sourcePath) {
            missingURLs.append(clip.sourceURL)
        }
        if !missingURLs.isEmpty {
            importURLsToMediaBin(missingURLs, preferredRole: .aRoll)
        }
        // 이미 빈에 있는 항목들의 썸네일이 비어있으면 백그라운드에서 채웁니다.
        for asset in project.mediaBin where mediaBinThumbnails[asset.id] == nil {
            loadThumbnailForBinAsset(asset)
        }
    }

    /// 파일 선택 패널로 여러 영상·이미지·폴더를 미디어 빈에 일괄 가져옵니다.
    func importToMediaBinWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "미디어 빈에 영상·이미지·폴더 가져오기"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .image, .png, .jpeg]
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        importURLsToMediaBin(panel.urls)
    }

    /// 드래그 앤 드롭 또는 패널에서 받은 URL(폴더 포함)을 스캔해 미디어 빈에 추가합니다.
    func importURLsToMediaBin(_ rawURLs: [URL], preferredRole: MediaBinAssetRole? = nil) {
        let projectID = project.id
        let existingPaths = Set(project.mediaBin.map(\.sourcePath))
        mediaBinStatusMessage = "미디어 목록 확인 중…"
        Task { [weak self] in
            let newURLs = await Task.detached(priority: .utility) {
                let supportedExts: Set<String> = [
                    "mp4", "mov", "m4v", "mkv", "webm", "avi", "ts", "m2ts", "wmv",
                    "png", "jpg", "jpeg", "webp", "heic"
                ]
                var expanded: [URL] = []
                let fm = FileManager.default
                for url in rawURLs {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                        if let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                            let mediaItems = items
                                .filter { supportedExts.contains($0.pathExtension.lowercased()) }
                                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                            expanded.append(contentsOf: mediaItems)
                        }
                    } else if fm.fileExists(atPath: url.path), supportedExts.contains(url.pathExtension.lowercased()) || UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
                        expanded.append(url)
                    }
                }
                var queued = existingPaths
                return expanded.map(\.standardizedFileURL).filter { queued.insert($0.path(percentEncoded: false)).inserted }
            }.value
            guard self?.project.id == projectID else { return }
            guard !newURLs.isEmpty else {
                self?.mediaBinStatusMessage = "이미 등록됐거나 가져올 수 있는 파일이 없습니다."
                return
            }
            self?.mediaBinStatusMessage = "미디어 \(newURLs.count)개 분석 중…"
            var inspectedAssets: [MediaBinAsset] = []
            for url in newURLs {
                let asset = await MediaBinIndexerService.inspectAsset(url: url, preferredRole: preferredRole)
                inspectedAssets.append(asset)
            }
            guard let self, self.project.id == projectID, !inspectedAssets.isEmpty else { return }
            // 분석하는 동안 같은 파일을 또 가져왔을 수 있으므로, 넣는 순간 다시 한 번 중복을 거른다.
            var seen = Set(self.project.mediaBin.map(\.sourcePath))
            let fresh = inspectedAssets.filter { seen.insert($0.sourcePath).inserted }
            guard !fresh.isEmpty else {
                self.mediaBinStatusMessage = "이미 미디어 빈에 등록된 파일입니다."
                return
            }
            self.mutateProject(rebuildComposition: false) { proj in
                proj.mediaBin.append(contentsOf: fresh)
            }
            if self.selectedMediaBinAssetID == nil {
                self.selectedMediaBinAssetID = fresh.first?.id
            }
            self.mediaBinStatusMessage = "미디어 \(fresh.count)개를 빈에 추가했습니다."
            for asset in inspectedAssets {
                self.loadThumbnailForBinAsset(asset)
            }
        }
    }

    private func loadThumbnailForBinAsset(_ asset: MediaBinAsset) {
        Task { [weak self] in
            let thumb = await MediaBinIndexerService.generateThumbnail(for: asset)
            guard let self, let thumb else { return }
            self.mediaBinThumbnails[asset.id] = thumb
        }
    }

    func updateMediaBinAsset(id: UUID, _ mutate: (inout MediaBinAsset) -> Void) {
        guard let idx = project.mediaBin.firstIndex(where: { $0.id == id }) else { return }
        mutateProject(rebuildComposition: false) { proj in
            mutate(&proj.mediaBin[idx])
        }
    }

    func removeMediaBinAsset(id: UUID) {
        mutateProject(rebuildComposition: false) { proj in
            proj.mediaBin.removeAll { $0.id == id }
        }
        mediaBinThumbnails.removeValue(forKey: id)
        if selectedMediaBinAssetID == id {
            selectedMediaBinAssetID = project.mediaBin.first?.id
        }
    }

    /// 미디어 빈 에셋의 인/아웃(In/Out) 선택 구간을 메인 타임라인(V1) 끝에 이어 붙입니다.
    func appendBinAssetToV1(_ asset: MediaBinAsset) {
        guard !asset.isImage else {
            addBinAssetToV2Overlay(asset, layout: .pipTopRight)
            return
        }
        let clip = VideoClipSegment(
            sourcePath: asset.sourcePath,
            displayName: asset.displayName,
            sourceDuration: asset.duration,
            sourceStart: asset.inPoint,
            sourceEnd: asset.outPoint
        )
        mutateProject(rebuildComposition: true) { proj in
            proj.clips.append(clip)
        }
        selectedClipID = clip.id
        statusMessage = "'\(asset.displayName)' (\(String(format: "%.1fs", clip.effectiveDuration)))를 V1 타임라인에 추가했습니다."
        importSubtitlesForClips([clip])
    }

    /// 미디어 빈 에셋의 인/아웃 구간을 현재 플레이헤드 위치에 V1 클립으로 끼워 넣습니다(Insert).
    func insertBinAssetAtPlayheadV1(_ asset: MediaBinAsset) {
        guard !asset.isImage else {
            addBinAssetToV2Overlay(asset, layout: .fullCutaway)
            return
        }
        let newClip = VideoClipSegment(
            sourcePath: asset.sourcePath,
            displayName: asset.displayName,
            sourceDuration: asset.duration,
            sourceStart: asset.inPoint,
            sourceEnd: asset.outPoint
        )
        mutateProject(rebuildComposition: true) { proj in
            let placements = EditTimelineEngine.clipPlacements(in: proj.clips)
            if let hit = placements.first(where: { currentTime > $0.timelineStart + 0.15 && currentTime < $0.timelineEnd - 0.15 }) {
                // 현재 클립을 플레이헤드에서 분할하고 가운데에 삽입
                let splitRes = EditTimelineEngine.splitClip(in: proj, at: currentTime)
                proj = splitRes.project
                let insertIdx = min(proj.clips.count, hit.clipIndex + 1)
                Self.shiftSubtitleCues(in: &proj, from: currentTime, by: newClip.effectiveDuration)
                proj.clips.insert(newClip, at: insertIdx)
            } else {
                let insertIdx = placements.firstIndex(where: { $0.timelineStart >= currentTime }) ?? proj.clips.count
                if insertIdx < placements.count {
                    Self.shiftSubtitleCues(in: &proj, from: placements[insertIdx].timelineStart, by: newClip.effectiveDuration)
                }
                proj.clips.insert(newClip, at: insertIdx)
            }
        }
        selectedClipID = newClip.id
        statusMessage = "'\(asset.displayName)'를 현재 위치(\(VideoEditorModel.formatTimestamp(currentTime)))에 삽입했습니다."
        importSubtitlesForClips([newClip])
    }

    /// 파일 목록의 영상을 미디어 빈에 넣지 않고 재생 위치의 V1에 바로 끼워 넣습니다.
    func insertFileAtPlayheadV1(_ url: URL) {
        let projectID = project.id
        let url = url.standardizedFileURL
        Task { [weak self] in
            let asset = await MediaBinIndexerService.inspectAsset(url: url, preferredRole: nil)
            // inspectAsset은 못 읽은 파일에도 기본 길이 5초를 넣으므로, 실제로 읽힌 영상인지 따로 봅니다.
            var readable = !asset.codecName.isEmpty
            if !readable { readable = (try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).isEmpty) == false }
            guard let self, self.project.id == projectID else { return }
            guard readable else {
                self.errorMessage = "일부 영상 파일을 읽을 수 없습니다."
                return
            }
            if self.primarySourceURL == nil { self.primarySourceURL = url }
            self.insertBinAssetAtPlayheadV1(asset)
        }
    }

    /// 지금 프로젝트의 타임라인·미디어 빈·멀티캠이 이 파일을 쓰는지 봅니다.
    func usesSourceFile(_ url: URL) -> Bool {
        var paths = Set(project.clips.map(\.sourcePath))
        paths.formUnion(project.overlayClips.map(\.sourcePath))
        paths.formUnion(project.mediaBin.map(\.sourcePath))
        paths.formUnion(project.multicamSession?.angles.map(\.sourcePath) ?? [])
        paths.formUnion((project.audioTracks + [project.bgmTrack].compactMap { $0 }).map(\.sourcePath))
        let target = url.diskFreeFileURL
        return paths.contains { URL(filePath: $0).diskFreeFileURL == target }
    }

    /// 4K / 비표준 코덱 미디어 빈 에셋에 대해 백그라운드 720p H.264 경량 프록시를 생성합니다.
    func generateProxyForAsset(id: UUID) {
        guard let asset = project.mediaBin.first(where: { $0.id == id }), !asset.isImage else { return }
        guard proxyProgressByAssetID[id] == nil else { return }

        proxyProgressByAssetID[id] = 0.02
        mediaBinStatusMessage = "'\(asset.displayName)' 720p 경량 프록시 생성 중…"

        Task { [weak self] in
            do {
                let proxyURL = try await EditorProxyManager.shared.generateProxy(
                    for: asset.sourceURL,
                    duration: asset.duration,
                    onProgress: { [weak self] p in
                        Task { @MainActor [weak self] in
                            self?.proxyProgressByAssetID[id] = p
                        }
                    }
                )
                guard let self else { return }
                self.proxyProgressByAssetID.removeValue(forKey: id)
                if let idx = self.project.mediaBin.firstIndex(where: { $0.id == id }) {
                    self.project.mediaBin[idx].proxyPath = proxyURL.path(percentEncoded: false)
                    self.scheduleAutoSave()
                }
                self.mediaBinStatusMessage = "'\(asset.displayName)' 720p 프록시 준비 완료 (내보내기는 원본 화질 사용)"
                if self.project.useProxiesForPreview {
                    self.rebuildPreviewComposition(resumeAt: self.currentTime, autoPlay: self.isPlaying)
                }
            } catch {
                guard let self else { return }
                self.proxyProgressByAssetID.removeValue(forKey: id)
                self.mediaBinStatusMessage = "프록시 생성 실패: \(error.localizedDescription)"
            }
        }
    }

    /// 프록시가 권장되는 모든 미디어 빈 에셋에 대해 일괄 백그라운드 720p 프록시를 생성합니다.
    func generateRecommendedProxiesInBackground() {
        let targets = project.mediaBin.filter { !$0.isImage && $0.proxyPath == nil }
        guard !targets.isEmpty else {
            mediaBinStatusMessage = "모든 영상의 경량 프록시가 이미 준비되어 있습니다."
            return
        }
        proxyBatchTask?.cancel()
        mediaBinStatusMessage = "영상 \(targets.count)개 720p 경량 프록시 일괄 생성 중…"
        proxyBatchTask = Task { [weak self] in
            for asset in targets {
                guard !Task.isCancelled, let self else { break }
                self.proxyProgressByAssetID[asset.id] = 0.02
                if let proxyURL = try? await EditorProxyManager.shared.generateProxy(
                    for: asset.sourceURL,
                    duration: asset.duration,
                    onProgress: { [weak self] p in
                        Task { @MainActor [weak self] in
                            self?.proxyProgressByAssetID[asset.id] = p
                        }
                    }
                ) {
                    if let idx = self.project.mediaBin.firstIndex(where: { $0.id == asset.id }) {
                        self.project.mediaBin[idx].proxyPath = proxyURL.path(percentEncoded: false)
                    }
                }
                self.proxyProgressByAssetID.removeValue(forKey: asset.id)
            }
            guard let self else { return }
            self.scheduleAutoSave()
            self.mediaBinStatusMessage = "720p 프록시 일괄 생성 완료 (내보내기는 원본 4K 자동 사용)"
            if self.project.useProxiesForPreview {
                self.rebuildPreviewComposition(resumeAt: self.currentTime, autoPlay: self.isPlaying)
            }
        }
    }

    func toggleProxyPreviewMode(_ enabled: Bool) {
        mutateProject(rebuildComposition: true) { proj in
            proj.useProxiesForPreview = enabled
        }
        statusMessage = enabled
            ? "프리뷰 프록시 모드 켜짐 (720p 부드러운 편집 · 내보내기는 원본)"
            : "프리뷰 원본 화질 모드 켜짐"
    }

    // MARK: - Phase B: V2 멀티 비디오 오버레이 (B-Roll · PiP · 분할 화면)

    /// 파일 선택 패널로 V2 오버레이(B-Roll 영상 또는 PNG/JPG 이미지)를 현재 재생 위치에 즉시 추가합니다.
    func addOverlayClipWithPanel(layout: VideoOverlayLayout = .pipTopRight, lane: UUID? = nil) {
        let panel = NSOpenPanel()
        panel.title = lane == nil ? "영상 또는 이미지 트랙 추가" : "트랙에 영상 또는 이미지 추가"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .image, .png, .jpeg]
        guard panel.runModal() == .OK else { return }
        dropLayers(panel.urls, at: currentTime, layout: layout, lane: lane)
    }

    /// 미디어 빈 에셋을 현재 플레이헤드 위치의 V2 오버레이 트랙에 추가합니다.
    func addBinAssetToV2Overlay(_ asset: MediaBinAsset, layout: VideoOverlayLayout = .fullCutaway, at time: Double? = nil, lane: UUID? = nil) {
        guard canAddMoreTimelineVideos() else {
            statusMessage = "현재 최대 영상 설정(\(timelineMaxVideoLimit)개)에 도달했습니다. 타임라인 상단 ‘\(timelineVideoLimitBadge)’ 또는 채널 관리에서 한도를 늘리거나 ‘무제한’으로 변경하세요."
            return
        }
        let defaultLen = asset.isImage ? 5.0 : min(asset.selectedDuration, max(3.0, min(10.0, asset.selectedDuration)))
        var overlay = VideoOverlayClip(
            sourcePath: asset.sourcePath,
            displayName: asset.displayName,
            isImage: asset.isImage,
            sourceDuration: asset.duration,
            sourceStart: asset.inPoint,
            sourceEnd: time == nil ? min(asset.duration, asset.inPoint + defaultLen) : asset.outPoint,
            timelineStart: max(0, time ?? currentTime),
            layout: layout,
            pipScale: asset.isImage ? 0.22 : 0.32,
            cornerRadius: layout == .fullCutaway || layout == .splitLeftRight || layout == .splitTopBottom ? 0 : 12,
            isMuted: true,
            layerOrder: (project.overlayClips.map(\.layerOrder).max() ?? -1) + 1
        )
        // 기존 트랙에 이어 붙이는 클립은 그 트랙의 화면 배치를 따릅니다.
        if let lane, let sample = project.videoLanes.first(where: { $0.id == lane })?.items.first {
            overlay.layout = sample.layout
            overlay.pipScale = sample.pipScale
            overlay.cornerRadius = sample.cornerRadius
            overlay.opacity = sample.opacity
            overlay.videoHidden = sample.videoHidden
        }
        commitProject(EditTimelineEngine.addOverlay(overlay, to: lane, in: project), rebuildComposition: false)
        selectedOverlayID = overlay.id
        let row = project.videoLanes.firstIndex { $0.items.contains { $0.id == overlay.id } } ?? 0
        statusMessage = "V\(row + 2) 트랙에 '\(asset.displayName)' (\(overlay.layout.shortTitle))를 추가했습니다."
    }

    func updateOverlay(id: UUID, _ mutate: (inout VideoOverlayClip) -> Void) {
        guard project.overlayClips.contains(where: { $0.id == id }) else { return }
        commitProject(EditTimelineEngine.updateOverlay(in: project, id: id, mutate), rebuildComposition: false)
    }

    func toggleVideoLane(_ lane: TimelineLane<VideoOverlayClip>) {
        let hide = lane.items.contains { $0.videoHidden != true }
        mutateProject(rebuildComposition: false) { proj in
            for i in proj.overlayClips.indices where proj.overlayClips[i].lane == lane.id {
                proj.overlayClips[i].videoHidden = hide
            }
        }
    }

    func moveVideoLane(_ id: UUID, by delta: Int) {
        commitProject(EditTimelineEngine.moveVideoLane(in: project, lane: id, by: delta), rebuildComposition: false)
    }

    func deleteVideoLane(_ id: UUID) {
        mutateProject(rebuildComposition: false) { $0.overlayClips.removeAll { $0.lane == id } }
        if selectedOverlay == nil { selectedOverlayID = project.overlayClips.first?.id }
        statusMessage = "영상 트랙을 삭제했습니다."
    }

    func deleteOverlay(id: UUID) {
        mutateProject(rebuildComposition: false) { proj in
            proj.overlayClips.removeAll { $0.id == id }
        }
        if let p = overlayPlayers.removeValue(forKey: id) {
            p.pause()
        }
        if selectedOverlayID == id {
            selectedOverlayID = project.overlayClips.first?.id
        }
        statusMessage = "영상 클립을 삭제했습니다."
    }

    /// 클립마다 디코더가 필요하므로 클립이 많으면 재생 헤드 근처의 것만 준비합니다.
    private func overlaysNeedingPlayers(at time: Double) -> [VideoOverlayClip] {
        let videos = project.overlayClips.filter { !$0.isImage }
        guard videos.count > 8 else { return videos }
        return videos.filter { time >= $0.timelineStart - 5 && time < $0.timelineEnd + 1 }
    }

    func refreshOverlayPlayerPool(at time: Double? = nil) {
        let needed = overlaysNeedingPlayers(at: time ?? currentTime)
        let validIDs = Set(needed.map(\.id))
        for (id, player) in overlayPlayers where !validIDs.contains(id) {
            player.pause()
            overlayPlayers.removeValue(forKey: id)
            preparedOverlayStarts[id] = nil
        }

        let proxyMap: [String: String] = project.useProxiesForPreview
            ? Dictionary(
                project.mediaBin.compactMap { asset in
                    guard let p = asset.proxyPath, FileManager.default.fileExists(atPath: p) else { return nil }
                    return (asset.sourcePath, p)
                },
                uniquingKeysWith: { first, _ in first }
            )
            : [:]

        for ov in project.overlayClips.filter(\.isImage) + needed {
            if ov.isImage {
                if overlayImageCache[ov.sourcePath] == nil,
                   let img = NSImage(contentsOf: ov.sourceURL) {
                    overlayImageCache[ov.sourcePath] = img
                }
            } else if overlayPlayers[ov.id] == nil {
                let targetURL = proxyMap[ov.sourcePath].map { URL(fileURLWithPath: $0) }
                    ?? MediaReadCache.resolvedURL(for: ov.sourceURL)
                let p = AVPlayer(url: targetURL)
                MediaReadCache.tuneForSlowSource(p.currentItem, sources: [targetURL])
                p.isMuted = ov.isMuted || isPreviewMuted
                p.volume = Float(ov.volume * previewVolume)
                overlayPlayers[ov.id] = p
            }
        }
    }

    func cachedOverlayImage(for overlay: VideoOverlayClip) -> NSImage? {
        if let hit = overlayImageCache[overlay.sourcePath] { return hit }
        if let loaded = NSImage(contentsOf: overlay.sourceURL) {
            overlayImageCache[overlay.sourcePath] = loaded
            return loaded
        }
        return nil
    }

    /// 메인 플레이헤드(`time`)에 맞춰 활성 V2 오버레이 플레이어와 멀티캠 4대 플레이어를 부드럽게 동기화합니다.
    func syncSecondaryPlayers(playing: Bool, at time: TimeInterval, forceSeek: Bool) {
        if playing && !forceSeek && abs(time - lastOverlaySyncTime) < 0.075 {
            // 재생 중 과도한 빈도의 싱크 호출을 12Hz 이하로 제한
            return
        }
        lastOverlaySyncTime = time
        syncAudioLayers(playing: playing, at: time, forceSeek: forceSeek)

        // 1) V2 오버레이 플레이어 동기화
        if !project.overlayClips.isEmpty {
            if Set(overlaysNeedingPlayers(at: time).map(\.id)) != Set(overlayPlayers.keys) {
                refreshOverlayPlayerPool(at: time)
            }
            for ov in project.overlayClips where !ov.isImage {
                guard let p = overlayPlayers[ov.id] else { continue }
                let mute = ov.isMuted || isPreviewMuted
                if p.isMuted != mute { p.isMuted = mute }
                let gain = Float(ov.volume * previewVolume)
                if p.volume != gain { p.volume = gain }
                let isActive = (ov.videoHidden != true || !ov.isMuted) && time >= ov.timelineStart - 0.02 && time < ov.timelineEnd
                if isActive {
                    preparedOverlayStarts[ov.id] = nil
                    let targetSourceTime = min(ov.sourceEnd, max(ov.sourceStart, ov.sourceStart + (time - ov.timelineStart)))
                    let currentSec = p.currentTime().seconds
                    let drift = currentSec.isFinite ? abs(currentSec - targetSourceTime) : 99
                    if forceSeek || (drift > 0.25 && p.timeControlStatus != .waitingToPlayAtSpecifiedRate) {
                        let tol = forceSeek ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)
                        p.seek(to: CMTime(seconds: targetSourceTime, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
                    }
                    if playing && p.timeControlStatus == .paused {
                        p.play()
                    } else if !playing && p.timeControlStatus != .paused {
                        p.pause()
                    }
                } else {
                    if p.timeControlStatus != .paused { p.pause() }
                    // Position the next cutaway while it is still off screen.
                    if playing, time < ov.timelineStart, ov.timelineStart - time <= 1.25,
                       preparedOverlayStarts[ov.id] != ov.sourceStart {
                        preparedOverlayStarts[ov.id] = ov.sourceStart
                        p.seek(to: CMTime(seconds: ov.sourceStart, preferredTimescale: 600),
                               toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                }
            }
        }

        // 2) 멀티 보기 편집 (동기 재생 모드일 때 최대 8영상 타임라인 동기화)
        if previewLayoutMode == .multiView {
            multiViewController.syncAllSlots(playing: playing, targets: multiViewSyncTargets(at: time), forceSeek: forceSeek)
        }

        // 3) 멀티캠 4분할 모니터 플레이어 동기화
        if isMulticamMode, let session = project.multicamSession {
            if multicamPlayers.count != session.angles.count {
                rebuildMulticamPlayers(for: session)
            }
            for (idx, angle) in session.angles.enumerated() where multicamPlayers.indices.contains(idx) {
                let p = multicamPlayers[idx]
                p.isMuted = true // 멀티캠 모니터 오디오는 메인/마스터 플레이어가 담당해 에코 방지
                let targetSrc = angle.sourceTime(at: time)
                let currentSec = p.currentTime().seconds
                let drift = currentSec.isFinite ? abs(currentSec - targetSrc) : 99
                if forceSeek || (drift > 0.28 && p.timeControlStatus != .waitingToPlayAtSpecifiedRate) {
                    let tol = forceSeek ? CMTime.zero : CMTime(seconds: 0.12, preferredTimescale: 600)
                    p.seek(to: CMTime(seconds: targetSrc, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
                }
                let inRange = time >= angle.audioOffsetSeconds - 0.05 && targetSrc < angle.duration - 0.05
                if playing && inRange && p.timeControlStatus == .paused {
                    p.play()
                } else if (!playing || !inRange) && p.timeControlStatus != .paused {
                    p.pause()
                }
            }
        }
    }

    // MARK: - 멀티 보기 편집 모드 전환 (단일 · 멀티 보기 · 멀티캠)

    func setPreviewLayoutMode(_ mode: EditorPreviewLayoutMode) {
        if previewLayoutMode == .multicam && mode != .multicam {
            for p in multicamPlayers { p.pause() }
        }
        if previewLayoutMode == .multiView && mode != .multiView {
            multiViewController.stopPollingAndPauseAll()
        }
        previewLayoutMode = mode
        switch mode {
        case .single:
            break
        case .multiView:
            ensurePrimaryClipInMediaBin()
            syncMultiViewSlots()
            multiViewController.startPolling()
            if multiViewController.playbackMode == .synced {
                multiViewController.syncAllSlots(playing: isPlaying, targets: multiViewSyncTargets(at: currentTime), forceSeek: true)
            }
        case .multicam:
            openOrCreateMulticamSession()
        }
    }

    func syncMultiViewSlots() {
        multiViewController.syncSlots(with: project.mediaBin, useProxy: project.useProxiesForPreview)
    }

    /// 멀티 보기 슬롯의 현재 재생 위치 기준 [current - preRoll ... current + postRoll] 구간을 원클릭으로 V1 타임라인에 추가합니다.
    func quickCutMultiViewSlot(_ slot: EditorMultiViewSlot, preRoll: Double = 1.0, postRoll: Double = 4.0) {
        let start = max(0, slot.currentTime - preRoll)
        let end = min(slot.duration, max(start + 0.5, slot.currentTime + postRoll))
        guard end - start >= 0.3 else { return }

        let clip = VideoClipSegment(
            sourcePath: slot.sourcePath,
            displayName: slot.displayName,
            sourceDuration: slot.duration,
            sourceStart: start,
            sourceEnd: end
        )
        mutateProject(rebuildComposition: true) { proj in
            proj.clips.append(clip)
        }
        selectedClipID = clip.id
        statusMessage = "⚡ '\(slot.displayName)' \(VideoEditorModel.formatTimestamp(start))–\(VideoEditorModel.formatTimestamp(end)) (\(String(format: "%.1fs", clip.effectiveDuration))) 퀵 컷 추가 (⌘Z 되돌리기)"
        importSubtitlesForClips([clip])
    }

    /// 멀티 보기 전체 슬롯(또는 동기 재생 시 메인 타임라인)을 지정한 초만큼 앞/뒤로 이동합니다.
    func stepMultiViewSlots(by delta: Double) {
        if multiViewController.playbackMode == .synced {
            seek(to: max(0, min(duration, currentTime + delta)))
        } else {
            for slot in multiViewController.slots {
                slot.seek(to: slot.currentTime + delta, exact: false)
            }
        }
    }

    /// 멀티 보기에 열려 있는 2~4개 영상의 IN~OUT 구간을 한 번에 분할 화면(좌우 2분할 · 상하 2분할 · 4분할 그리드)으로 타임라인에 배치합니다.
    func composeSplitScreenFromMultiView(layout: VideoOverlayLayout) {
        let slots = multiViewController.slots
        let neededCount = layout == .splitGridBottomRight ? min(4, slots.count) : 2
        guard slots.count >= 2 else {
            errorMessage = "분할 화면을 구성하려면 멀티 보기에 2개 이상의 영상이 필요합니다."
            return
        }

        let picked = Array(slots.prefix(neededCount))
        let commonDuration = max(1.0, picked.map(\.selectedDuration).min() ?? 5.0)
        let baseStart = project.totalDuration

        let baseSlot = picked[0]
        let baseClip = VideoClipSegment(
            sourcePath: baseSlot.sourcePath,
            displayName: baseSlot.displayName,
            sourceDuration: baseSlot.duration,
            sourceStart: baseSlot.inPoint,
            sourceEnd: min(baseSlot.duration, baseSlot.inPoint + commonDuration)
        )

        var next = project
        next.clips.append(baseClip)

        let overlayLayouts: [VideoOverlayLayout]
        if layout == .splitGridBottomRight {
            // V1이 좌상단(0,0,0.5,0.5)에 자동 배치되고, 나머지 슬롯을 우상단·좌하단·우하단에 배치
            switch picked.count {
            case 2: overlayLayouts = [.splitGridBottomRight]
            case 3: overlayLayouts = [.pipTopRight, .splitGridBottomRight]
            default: overlayLayouts = [.pipTopRight, .pipBottomLeft, .splitGridBottomRight]
            }
        } else {
            overlayLayouts = [layout]
        }

        var nextOrder = (next.overlayClips.map(\.layerOrder).max() ?? -1) + 1
        for (offset, ovLayout) in overlayLayouts.enumerated() {
            let slotIndex = offset + 1
            guard slotIndex < picked.count else { break }
            let slot = picked[slotIndex]
            let ov = VideoOverlayClip(
                sourcePath: slot.sourcePath,
                displayName: slot.displayName,
                isImage: false,
                sourceDuration: slot.duration,
                sourceStart: slot.inPoint,
                sourceEnd: min(slot.duration, slot.inPoint + commonDuration),
                timelineStart: baseStart,
                layout: ovLayout,
                pipScale: layout == .splitGridBottomRight ? 0.46 : 0.32,
                cornerRadius: 0,
                isMuted: true,
                layerOrder: nextOrder
            )
            nextOrder += 1
            next = EditTimelineEngine.addOverlay(ov, to: nil, in: next)
        }

        commitProject(next, rebuildComposition: true)
        selectedClipID = baseClip.id
        seek(to: baseStart)
        statusMessage = "\(picked.count)개 영상을 '\(layout.title)' (\(String(format: "%.1fs", commonDuration)))으로 타임라인에 일괄 배치했습니다."
        importSubtitlesForClips([baseClip])
    }

    // MARK: - Phase C: 멀티캠 자동 동기화 · 라이브 스위칭(1~4) · AI SmartSwitch

    /// 미디어 빈의 영상들(최대 4대)로 멀티캠 세션을 생성하거나 엽니다.
    func openOrCreateMulticamSession() {
        if project.multicamSession == nil {
            let videoAssets = project.mediaBin.filter { !$0.isImage }
            let seedAssets = Array(videoAssets.prefix(4))
            let angles = seedAssets.enumerated().map { idx, asset in
                MulticamAngle(
                    label: "CAM \(idx + 1)",
                    sourcePath: asset.sourcePath,
                    duration: asset.duration,
                    isAudioMaster: idx == 0
                )
            }
            let initialCuts = angles.isEmpty ? [] : [MulticamCutEvent(timelineTime: 0, angleIndex: 0, reason: "시작 앵글")]
            mutateProject(rebuildComposition: false) { proj in
                proj.multicamSession = MulticamSession(
                    name: "\(proj.title) 멀티캠",
                    angles: angles,
                    cuts: initialCuts
                )
            }
        }
        isMulticamMode = true
        if let session = project.multicamSession {
            rebuildMulticamPlayers(for: session)
            syncSecondaryPlayers(playing: isPlaying, at: currentTime, forceSeek: true)
        }
    }

    func closeMulticamMode() {
        isMulticamMode = false
        for p in multicamPlayers { p.pause() }
    }

    /// 미디어 빈 에셋을 멀티캠 앵글(최대 4대)에 추가합니다.
    func addBinAssetToMulticam(_ asset: MediaBinAsset) {
        guard !asset.isImage else { return }
        mutateProject(rebuildComposition: false) { proj in
            var session = proj.multicamSession ?? MulticamSession(name: "\(proj.title) 멀티캠")
            guard session.angles.count < 4 else { return }
            guard !session.angles.contains(where: { $0.sourcePath == asset.sourcePath }) else { return }
            let idx = session.angles.count
            session.angles.append(MulticamAngle(
                label: "CAM \(idx + 1)",
                sourcePath: asset.sourcePath,
                duration: asset.duration,
                isAudioMaster: idx == 0
            ))
            if session.cuts.isEmpty {
                session.cuts = [MulticamCutEvent(timelineTime: 0, angleIndex: 0, reason: "시작 앵글")]
            }
            proj.multicamSession = session
        }
        if let session = project.multicamSession {
            isMulticamMode = true
            rebuildMulticamPlayers(for: session)
            syncSecondaryPlayers(playing: isPlaying, at: currentTime, forceSeek: true)
            multicamStatusMessage = "CAM \(session.angles.count) ('\(asset.displayName)') 추가됨"
        }
    }

    func removeMulticamAngle(id: UUID) {
        mutateProject(rebuildComposition: false) { proj in
            guard var session = proj.multicamSession else { return }
            session.angles.removeAll { $0.id == id }
            for i in session.angles.indices {
                session.angles[i].label = "CAM \(i + 1)"
            }
            session.cuts = session.cuts.filter { $0.angleIndex < session.angles.count }
            proj.multicamSession = session
        }
        if let session = project.multicamSession {
            rebuildMulticamPlayers(for: session)
        }
    }

    private func rebuildMulticamPlayers(for session: MulticamSession) {
        for p in multicamPlayers { p.pause() }
        let proxyMap: [String: String] = project.useProxiesForPreview
            ? Dictionary(
                project.mediaBin.compactMap { asset in
                    guard let p = asset.proxyPath, FileManager.default.fileExists(atPath: p) else { return nil }
                    return (asset.sourcePath, p)
                },
                uniquingKeysWith: { first, _ in first }
            )
            : [:]

        multicamPlayers = session.angles.map { angle in
            let url = proxyMap[angle.sourcePath].map { URL(fileURLWithPath: $0) }
                ?? MediaReadCache.resolvedURL(for: angle.sourceURL)
            let p = AVPlayer(url: url)
            MediaReadCache.tuneForSlowSource(p.currentItem, sources: [angle.sourceURL])
            p.isMuted = true
            return p
        }
    }

    /// 현재 재생 위치에서 카메라 앵글(1~4, 0-based index)을 라이브 스위칭(컷 포인트 기록)합니다.
    func switchMulticamAngle(to angleIndex: Int) {
        guard let session = project.multicamSession,
              session.angles.indices.contains(angleIndex) else { return }
        let t = max(0, currentTime)
        let label = session.angles[angleIndex].label
        mutateProject(rebuildComposition: false) { proj in
            guard var s = proj.multicamSession else { return }
            // 0.2초 이내 기존 컷이 있으면 교체, 아니면 새로 기록
            if let nearIdx = s.cuts.firstIndex(where: { abs($0.timelineTime - t) < 0.20 }) {
                s.cuts[nearIdx].angleIndex = angleIndex
                s.cuts[nearIdx].reason = "라이브 전환 (\(label))"
            } else {
                s.cuts.append(MulticamCutEvent(timelineTime: t, angleIndex: angleIndex, reason: "라이브 전환 (\(label))"))
                s.cuts.sort { $0.timelineTime < $1.timelineTime }
            }
            proj.multicamSession = s
        }
        multicamStatusMessage = "\(VideoEditorModel.formatTimestamp(t)) → \(label) 전환 기록됨"
    }

    /// Phase C: 오디오 파형 교차 상관(Cross-Correlation)으로 멀티캠 앵글 오프셋을 자동 동기화합니다.
    func runMulticamAudioSync() {
        guard let session = project.multicamSession, session.angles.count >= 2 else {
            multicamStatusMessage = "멀티캠 앵글을 2개 이상 추가해 주세요."
            return
        }
        guard !isSyncingMulticam else { return }
        multicamSyncTask?.cancel()
        isSyncingMulticam = true
        multicamSyncProgress = 0.05
        multicamStatusMessage = "오디오 파형 추출 및 동기화 준비 중…"
        let anglesSnapshot = session.angles

        multicamSyncTask = Task { [weak self] in
            do {
                let res = try await MulticamSyncService.syncAndAnalyze(angles: anglesSnapshot) { [weak self] p, msg in
                    Task { @MainActor [weak self] in
                        self?.multicamSyncProgress = p
                        self?.multicamStatusMessage = msg
                    }
                }
                guard let self else { return }
                self.mutateProject(rebuildComposition: false) { proj in
                    proj.multicamSession?.angles = res.angles
                    proj.multicamSession?.isAudioSynced = true
                }
                self.isSyncingMulticam = false
                self.multicamSyncProgress = 1.0
                self.multicamStatusMessage = res.syncSummary
                self.syncSecondaryPlayers(playing: self.isPlaying, at: self.currentTime, forceSeek: true)
            } catch {
                guard let self else { return }
                self.isSyncingMulticam = false
                self.multicamStatusMessage = "오디오 동기화 오류: \(error.localizedDescription)"
            }
        }
    }

    /// Phase C: DaVinci Resolve 20 스타일 AI SmartSwitch — 발화 에너지 기반으로 1클릭 자동 앵글 전환 컷을 생성합니다.
    func runMulticamAISmartSwitch() {
        guard let session = project.multicamSession, session.angles.count >= 2 else {
            multicamStatusMessage = "AI SmartSwitch를 사용하려면 2개 이상의 카메라 앵글이 필요합니다."
            return
        }
        // 아직 에너지 엔벨로프가 추출되지 않았다면 먼저 오디오 분석·동기화를 실행한 뒤 SmartSwitch 적용
        let needsAnalysis = session.angles.contains { $0.energyEnvelope.isEmpty }
        if needsAnalysis {
            guard !isSyncingMulticam else { return }
            multicamSyncTask?.cancel()
            isSyncingMulticam = true
            multicamSyncProgress = 0.05
            multicamStatusMessage = "AI SmartSwitch용 오디오 에너지 분석 중…"
            let snapshot = session.angles
            multicamSyncTask = Task { [weak self] in
                do {
                    let res = try await MulticamSyncService.syncAndAnalyze(angles: snapshot) { [weak self] p, msg in
                        Task { @MainActor [weak self] in
                            self?.multicamSyncProgress = p
                            self?.multicamStatusMessage = msg
                        }
                    }
                    guard let self else { return }
                    let cuts = MultiVideoEngine.generateSmartSwitchCuts(angles: res.angles)
                    self.mutateProject(rebuildComposition: false) { proj in
                        proj.multicamSession?.angles = res.angles
                        proj.multicamSession?.isAudioSynced = true
                        proj.multicamSession?.cuts = cuts
                    }
                    self.isSyncingMulticam = false
                    self.multicamSyncProgress = 1.0
                    self.multicamStatusMessage = "AI SmartSwitch 완료: 앵글 전환 \(cuts.count)회 자동 생성!"
                } catch {
                    guard let self else { return }
                    self.isSyncingMulticam = false
                    self.multicamStatusMessage = "SmartSwitch 실패: \(error.localizedDescription)"
                }
            }
            return
        }

        let cuts = MultiVideoEngine.generateSmartSwitchCuts(angles: session.angles)
        mutateProject(rebuildComposition: false) { proj in
            proj.multicamSession?.cuts = cuts
        }
        multicamStatusMessage = "AI SmartSwitch 완료: 앵글 전환 \(cuts.count)회 자동 생성!"
    }

    /// 멀티캠 세션의 전환 컷들을 실제 V1 타임라인 클립으로 반영(실체화)합니다 (⌘Z로 복구 가능).
    func applyMulticamToV1Timeline() {
        guard let session = project.multicamSession else { return }
        let result = MultiVideoEngine.materializeMulticam(session: session)
        let clips = result.clips
        guard !clips.isEmpty else {
            multicamStatusMessage = "V1으로 반영할 유효한 멀티캠 구간이 없습니다."
            return
        }
        mutateProject(rebuildComposition: true) { proj in
            proj.clips = clips
            // 이전에 반영한 멀티캠 분할·PiP 트랙은 새 결과로 바꿉니다.
            proj.overlayClips.removeAll { $0.laneID == session.id }
            let top = (proj.overlayClips.map(\.layerOrder).max() ?? -1) + 1
            proj.overlayClips += result.overlays.map { overlay in
                var copy = overlay
                copy.layerOrder = top
                return copy
            }
        }
        selectedClipID = clips.first?.id
        fitTimelineToView()
        let extra = result.overlays.isEmpty ? "" : ", 분할·PiP \(result.overlays.count)개"
        statusMessage = "멀티캠 컷 \(clips.count)개\(extra)를 타임라인에 반영했습니다 (⌘Z로 복구 가능)."
        multicamStatusMessage = "V1 타임라인 반영 완료 (\(clips.count)클립\(extra))"
        importSubtitlesForClips(clips)
    }

    // MARK: - Phase D: 미디어 빈 Apple Vision 일괄 인덱싱 & LLM 멀티클립 자동 조립

    /// 미디어 빈의 모든 영상/이미지를 Apple Vision으로 태깅하고 A-Roll / B-Roll을 자동 분류합니다.
    func indexMediaBinWithVision() {
        guard !project.mediaBin.isEmpty, !isIndexingMediaBin else { return }
        binIndexTask?.cancel()
        isIndexingMediaBin = true
        mediaBinStatusMessage = "Apple Vision으로 미디어 빈 장면 태깅 중…"
        let snapshot = project.mediaBin

        binIndexTask = Task { [weak self] in
            var updated = snapshot
            for (idx, asset) in snapshot.enumerated() {
                guard !Task.isCancelled else { break }
                await MainActor.run { [weak self] in
                    self?.mediaBinStatusMessage = "Vision 태깅·OCR (\(idx + 1)/\(snapshot.count)): \(asset.displayName)"
                }
                let result = await MediaBinIndexerService.indexAssetWithVision(asset)
                updated[idx].screenSamples = result.samples
                updated[idx].visualTags = result.tags
                updated[idx].role = result.suggestedRole
            }
            guard let self else { return }
            // 태깅하는 동안 빈에 추가·삭제된 항목은 그대로 두고, 태그와 역할만 반영한다.
            let tagged = Dictionary(updated.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            self.mutateProject(rebuildComposition: false) { proj in
                for idx in proj.mediaBin.indices {
                    guard let result = tagged[proj.mediaBin[idx].id] else { continue }
                    proj.mediaBin[idx].screenSamples = result.screenSamples
                    proj.mediaBin[idx].visualTags = result.visualTags
                    proj.mediaBin[idx].role = result.role
                }
            }
            self.isIndexingMediaBin = false
            self.mediaBinStatusMessage = "미디어 \(updated.count)개 Apple Vision 태깅 & A/B-Roll 분류 완료!"
        }
    }

    /// LLM(또는 미설정 시 스마트 휴리스틱)으로 미디어 빈의 다중 영상 A-Roll + B-Roll 스토리 조립 계획을 생성합니다.
    func runLLMMultiClipAssembly(appModel: AppModel) {
        guard !project.mediaBin.isEmpty, !isRunningMultiClipAssembly else { return }
        multiClipTask?.cancel()
        isRunningMultiClipAssembly = true
        multiClipErrorMessage = nil
        pendingMultiClipPlan = nil

        let prompt = multiClipPromptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "A-Roll 메인 영상들을 자연스러운 스토리 흐름으로 엮고, 설명 구간에 어울리는 B-Roll을 V2 오버레이로 자동 배치해줘"
            : multiClipPromptText
        let targetSec = multiClipTargetSeconds
        let snapshotAssets = project.mediaBin
        let preference = aiEditPreference

        multiClipTask = Task { [weak self] in
            do {
                let resolvedLLM = try? await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel)
                let plan = try await MultiClipAIAssemblerService.assemble(
                    assets: snapshotAssets,
                    userPrompt: prompt,
                    targetSeconds: targetSec,
                    llm: resolvedLLM
                )
                guard let self else { return }
                self.pendingMultiClipPlan = plan
                self.isRunningMultiClipAssembly = false
            } catch is CancellationError {
                guard let self else { return }
                self.isRunningMultiClipAssembly = false
            } catch {
                guard let self else { return }
                self.isRunningMultiClipAssembly = false
                self.multiClipErrorMessage = error.localizedDescription
            }
        }
    }

    /// 검토한 LLM 멀티클립 조립 계획을 V1 + V2 타임라인에 1클릭 비파괴 적용합니다 (⌘Z 지원).
    func applyPendingMultiClipPlan() {
        guard let plan = pendingMultiClipPlan else { return }
        mutateProject(rebuildComposition: true) { proj in
            MultiVideoEngine.applyMultiClipPlan(plan, to: &proj)
        }
        selectedClipID = project.clips.first?.id
        selectedOverlayID = project.overlayClips.first?.id
        pendingMultiClipPlan = nil
        refreshOverlayPlayerPool()
        fitTimelineToView()
        statusMessage = "AI 멀티클립 스토리 적용 완료: V1 \(project.clips.count)클립 + V2 \(project.overlayClips.count)오버레이 (⌘Z 복구)"
    }

    // MARK: - 영상뱅크 · BGM 뱅크 영구 소재 적용

    enum VideoBankInsertMode {
        case prependIntro
        case appendV1
        case insertAtPlayhead
        case overlayV2(VideoOverlayLayout)
        case copyToMediaBin
    }

    func applyVideoBankItem(_ item: EditorBankItem, mode: VideoBankInsertMode) {
        guard FileManager.default.fileExists(atPath: item.sourcePath) else {
            errorMessage = "영상뱅크 원본 파일을 찾을 수 없습니다: \(item.displayName)"
            return
        }
        let binAsset = MediaBinAsset(
            sourcePath: item.sourcePath,
            displayName: item.displayName,
            role: item.isImage ? .graphic : .bRoll,
            duration: item.duration,
            width: item.width,
            height: item.height,
            codecName: item.codecName,
            isImage: item.isImage,
            visualTags: item.tags
        )

        switch mode {
        case .prependIntro:
            guard !item.isImage else {
                addBinAssetToV2Overlay(binAsset, layout: .fullCutaway)
                break
            }
            let introClip = VideoClipSegment(
                sourcePath: item.sourcePath,
                displayName: item.displayName,
                sourceDuration: item.duration
            )
            let shift = introClip.effectiveDuration
            mutateProject(rebuildComposition: true) { proj in
                proj.clips.insert(introClip, at: 0)
                if rippleSubtitles {
                    for tIdx in proj.subtitleTracks.indices {
                        for cIdx in proj.subtitleTracks[tIdx].cues.indices {
                            proj.subtitleTracks[tIdx].cues[cIdx].startTime += shift
                            proj.subtitleTracks[tIdx].cues[cIdx].endTime += shift
                        }
                    }
                    for oIdx in proj.overlayClips.indices {
                        proj.overlayClips[oIdx].timelineStart += shift
                    }
                }
            }
            selectedClipID = introClip.id
            statusMessage = "영상뱅크 '\(item.displayName)'을(를) 타임라인 맨 앞(인트로)에 추가했습니다."
            importSubtitlesForClips([introClip])

        case .appendV1:
            appendBinAssetToV1(binAsset)

        case .insertAtPlayhead:
            insertBinAssetAtPlayheadV1(binAsset)

        case .overlayV2(let layout):
            addBinAssetToV2Overlay(binAsset, layout: layout)

        case .copyToMediaBin:
            if !project.mediaBin.contains(where: { $0.sourcePath == binAsset.sourcePath }) {
                mutateProject(rebuildComposition: false) { proj in
                    proj.mediaBin.append(binAsset)
                }
            }
            syncMultiViewSlots()
            statusMessage = "'\(item.displayName)'을(를) 현재 프로젝트 미디어 빈으로 가져왔습니다."
        }
        EditorAssetBankManager.shared.markUsed(id: item.id)
    }

    func applyBGMBankItem(_ item: EditorBankItem) {
        guard item.kind == .bgm, FileManager.default.fileExists(atPath: item.sourcePath) else {
            errorMessage = "BGM 파일을 찾을 수 없습니다: \(item.displayName)"
            return
        }
        EditorAssetBankManager.shared.stopPreview()
        let track = AudioBGMTrack(
            sourcePath: item.sourcePath,
            displayName: item.displayName,
            sourceDuration: item.duration,
            volume: project.bgmTrack?.volume ?? 0.30,
            isLooping: true,
            fadeInDuration: 1.0,
            fadeOutDuration: 1.5,
            duckDuringSubtitles: true
        )
        mutateProject(rebuildComposition: true) { proj in
            proj.bgmTrack = track
        }
        EditorAssetBankManager.shared.markUsed(id: item.id)
        statusMessage = "BGM 뱅크 '\(item.displayName)' 적용 완료 (자동 반복 · 자막 구간 덕킹 활성)"
    }
}

extension VideoEditorModel {
    func insertionIndex(at time: Double) -> Int {
        clipPlacements.firstIndex { time < $0.timelineStart + $0.clip.effectiveDuration / 2 } ?? project.clips.count
    }

    func chooseAudioLayers(lane: UUID? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { addAudioLayers(panel.urls, at: currentTime, lane: lane) }
    }

    func addAudioLayers(_ urls: [URL], at time: Double, lane: UUID? = nil) {
        let projectID = project.id
        Task {
            var tracks: [AudioBGMTrack] = []
            for url in urls where url.isFileURL {
                let asset = AVURLAsset(url: url)
                guard let duration = try? await asset.load(.duration).seconds,
                      duration.isFinite, duration >= 0.2,
                      (try? await asset.loadTracks(withMediaType: .audio).isEmpty) == false else { continue }
                tracks.append(AudioBGMTrack(sourcePath: url.path, sourceDuration: duration,
                    timelineStart: time, volume: 1, isLooping: false, fadeInDuration: 0,
                    fadeOutDuration: 0, duckDuringSubtitles: false))
            }
            guard project.id == projectID else { return }
            if tracks.count != urls.count { errorMessage = "일부 파일에 재생 가능한 오디오가 없습니다." }
            guard !tracks.isEmpty else { return }
            var next = project
            var start = time
            for var track in tracks {
                track.timelineStart = start
                if let sample = next.audioLanes.first(where: { $0.id == lane })?.items.first { track.isMuted = sample.isMuted }
                next = EditTimelineEngine.addAudio(track, to: lane, in: next)
                // 한 트랙에 넣는 여러 파일은 차례로 이어 붙입니다.
                if lane != nil, let placed = next.audioTracks.first(where: { $0.id == track.id }) { start = placed.timelineEnd }
            }
            commitProject(next, rebuildComposition: !isUsingMPVEngine)
            statusMessage = lane == nil ? "오디오 트랙 \(tracks.count)개 추가" : "오디오 클립 \(tracks.count)개 추가"
        }
    }

    func editAudio(_ id: UUID, _ change: (inout AudioBGMTrack) -> Void) {
        if let track = project.audioTracks.first(where: { $0.id == id }), track.linkedVideoID != nil {
            var edited = track
            change(&edited)
            if edited.timelineStart != track.timelineStart {
                moveAudio(id, to: edited.timelineStart, by: 0)
                return
            }
            guard edited.segment == track.segment, !edited.isLooping else {
                statusMessage = "배속은 연결된 영상에서 조정하세요. 반복하려면 연결을 해제하세요."
                return
            }
        }
        let next = EditTimelineEngine.updateAudio(in: project, id: id, change)
        guard next.audioTracks != project.audioTracks else { return }
        let added = next.audioLanes.count > project.audioLanes.count
        commitProject(next, rebuildComposition: !isUsingMPVEngine)
        if added { statusMessage = "다음 클립과 겹쳐 새 트랙으로 옮겼습니다." }
    }

    func moveMainVideo(_ video: UUID, to start: Double) {
        guard let index = project.clips.firstIndex(where: { $0.id == video }) else { return }
        // 이동 중인 쌍을 제외해야 실제 드롭 위치와 리플 재배치 후 경계가 일치합니다.
        var cursor = 0.0, destination = 0
        for clip in project.clips where clip.id != video {
            if start < cursor + clip.effectiveDuration / 2 { break }
            cursor += clip.effectiveDuration
            destination += 1
        }
        moveClip(id: video, by: destination - index)
    }

    func moveAudio(_ id: UUID, to start: Double, by delta: Int) {
        if let track = project.audioTracks.first(where: { $0.id == id }), let video = track.linkedVideoID {
            if project.overlayClips.contains(where: { $0.id == video }) {
                moveLayer(video, to: start, by: 0)
                return
            }
            moveMainVideo(video, to: start)
            return
        }
        let next = EditTimelineEngine.moveAudio(in: project, id: id, to: start, by: delta)
        guard next.audioTracks != project.audioTracks else { return }
        commitProject(next, rebuildComposition: !isUsingMPVEngine)
    }

    func moveAudioLane(_ id: UUID, by delta: Int) {
        commitProject(EditTimelineEngine.moveAudioLane(in: project, lane: id, by: delta), rebuildComposition: false)
    }

    func editAudioLane(_ id: UUID, _ change: (inout AudioBGMTrack) -> Void) {
        mutateProject(rebuildComposition: !isUsingMPVEngine) { proj in
            for i in proj.audioTracks.indices where proj.audioTracks[i].lane == id { change(&proj.audioTracks[i]) }
        }
    }

    func deleteAudioLane(_ id: UUID) {
        let clips = project.audioTracks.filter { $0.lane == id }
        guard !clips.isEmpty else { return }
        guard !clips.contains(where: { $0.linkedVideoID != nil }) else {
            errorMessage = "영상에 연결된 음성이 있습니다. 연결 해제 후 트랙을 삭제하세요."
            return
        }
        let next = clips.reduce(project) { EditTimelineEngine.removeAudio(in: $0, trackID: $1.id, restoreOriginal: false) }
        commitProject(next, rebuildComposition: true)
        statusMessage = "오디오 트랙을 삭제했습니다."
    }

    enum DropLane { case main, overlay, audio }

    @discardableResult
    func acceptFiles(_ urls: [URL], at time: Double, lane: DropLane, track: UUID? = nil) -> Bool {
        var clips: [URL] = [], audio: [URL] = [], layers: [URL] = []
        let start = min(max(0, time), max(0, duration - 0.1))
        let files = urls.filter(\.isFileURL)
        for url in files {
            let ext = url.pathExtension.lowercased()
            let type = UTType(filenameExtension: ext)
            if ["srt", "vtt", "videolingo", "videllingo"].contains(ext) {
                importSubtitleFile(url)
            } else if type?.conforms(to: .image) == true {
                layers.append(url)
            } else if lane == .audio || type?.conforms(to: .audio) == true || ["flac", "ogg", "opus"].contains(ext) {
                audio.append(url)
            } else if lane == .overlay {
                layers.append(url)
            } else {
                clips.append(url)
            }
        }
        if !clips.isEmpty { addClips(clips, at: time) }
        if !layers.isEmpty { dropLayers(layers, at: start, lane: lane == .overlay ? track : nil) }
        if !audio.isEmpty { addAudioLayers(audio, at: start, lane: lane == .audio ? track : nil) }
        return !files.isEmpty
    }

    private func dropLayers(_ urls: [URL], at time: Double, layout: VideoOverlayLayout = .pipTopRight, lane: UUID? = nil) {
        let projectID = project.id
        Task {
            var time = time
            for url in urls where url.isFileURL {
                let asset = await MediaBinIndexerService.inspectAsset(url: url, preferredRole: .bRoll)
                guard project.id == projectID else { return }
                let hasVideo = asset.isImage ? true : (try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).isEmpty) == false
                guard hasVideo else {
                    errorMessage = "미리보기에서 지원하지 않는 영상입니다. 변환 후 추가하세요."
                    continue
                }
                let occupied = MultiVideoEngine.activeOverlays(in: project.overlayClips, at: time).map(\.layout)
                let corners: [VideoOverlayLayout] = [.pipTopRight, .pipTopLeft, .pipBottomRight, .pipBottomLeft]
                let position = layout == .pipTopRight ? corners.first { !occupied.contains($0) } ?? layout : layout
                if let source = project.mediaBin.first(where: { $0.sourcePath == asset.sourcePath }) {
                    addBinAssetToV2Overlay(source, layout: position, at: time, lane: lane)
                } else {
                    project.mediaBin.append(asset)
                    loadThumbnailForBinAsset(asset)
                    addBinAssetToV2Overlay(asset, layout: position, at: time, lane: lane)
                }
                // 한 트랙에 넣는 여러 파일은 차례로 이어 붙입니다.
                if lane != nil, let placed = selectedOverlay { time = placed.timelineEnd }
            }
        }
    }

    func layerStart(_ seconds: Double) -> Double {
        defer { clearSnapGuide() }
        return min(max(0, duration - 0.1), snapTimelineTime(seconds))
    }

    func moveLayer(_ id: UUID, to start: Double, by delta: Int) {
        let next = EditTimelineEngine.moveOverlay(in: project, id: id, to: start, by: delta)
        guard next.overlayClips != project.overlayClips else { return }
        commitProject(next, rebuildComposition: false)
    }

    // libmpv plays V1 directly, bypassing the AVComposition audio mix.
    func syncAudioLayers(playing: Bool, at time: Double, forceSeek: Bool) {
        let tracks = isUsingMPVEngine ? project.mixTracks : []
        for (id, player) in audioPlayers where !tracks.contains(where: { $0.id == id }) {
            player.pause()
            audioPlayers[id] = nil
            audioStarts[id] = nil
        }
        for track in tracks {
            let elapsed = time - track.timelineStart
            guard !track.isMuted, time < duration, let position = track.sourceTime(at: time) else {
                let soon = track.dub != nil && !track.isMuted && playing && (-1.5..<0).contains(elapsed)
                if !soon || forceSeek {
                    audioPlayers[track.id]?.pause()
                    audioStarts[track.id] = nil
                }
                // 더빙은 수백 줄이라 곧 나올 것만 준비해 두고 지난 것은 버립니다.
                if soon {
                    if audioPlayers[track.id] == nil { prepareDubPlayer(track) }
                    // 시각은 0.2초쯤마다 오므로 시작을 미리 맞춰 두어야 첫마디가 잘리지 않습니다.
                    if elapsed > -0.6, audioStarts[track.id] == nil, let player = audioPlayers[track.id], player.currentItem?.status == .readyToPlay {
                        player.isMuted = isPreviewMuted
                        player.volume = Float(min(1, track.volume) * previewVolume)
                        startAudio(track, player, from: track.sourceStart, after: -elapsed)
                    }
                } else if track.dub != nil { audioPlayers[track.id] = nil }
                continue
            }
            let player = audioPlayers[track.id] ?? AVPlayer(url: track.sourceURL)
            if audioPlayers[track.id] == nil {
                player.currentItem?.audioTimePitchAlgorithm = .timeDomain
                player.automaticallyWaitsToMinimizeStalling = false
                audioPlayers[track.id] = player
                Task { @MainActor [weak player, channelBus] in
                    guard let item = player?.currentItem,
                          let src = try? await item.asset.loadTracks(withMediaType: .audio).first else { return }
                    let params = AVMutableAudioMixInputParameters(track: src)
                    do {
                        try ChannelProcessing.install(track, on: params, bus: channelBus)
                        let mix = AVMutableAudioMix()
                        mix.inputParameters = [params]
                        item.audioMix = mix
                    } catch { NSLog("Channel EQ: %@", error.localizedDescription) }
                }
            }
            let span = min(duration - track.timelineStart, track.isLooping ? duration : track.effectiveDuration)
            let fadeIn = min(track.fadeInDuration, span * 0.45)
            let fadeOut = min(track.fadeOutDuration, span * 0.45)
            let gain = min(1, fadeIn > 0.05 ? elapsed / fadeIn : 1, fadeOut > 0.05 ? (span - elapsed) / fadeOut : 1)
            player.isMuted = isPreviewMuted
            let original = track.segment?.detachedID != nil ? dubbingGain(at: time) : 1
            player.volume = Float(min(1, track.volume) * max(0, gain) * original * previewVolume)
            let away = abs(player.currentTime().seconds - position) > 0.25 * max(1, track.playbackRate)
            guard playing else {
                player.pause()
                audioStarts[track.id] = nil
                if forceSeek || away { player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
                continue
            }
            // 재생 중에 자주 다시 감으면 소리가 계속 끊깁니다. 화면과 같은 때에 한 번 맞춰 시작하고, 어긋났을 때만 드물게 고칩니다.
            let rate = Float(track.playbackRate), now = CACurrentMediaTime(), started = audioStarts[track.id]
            guard player.currentItem?.status == .readyToPlay,
                  forceSeek || started == nil || (away || player.rate != rate) && now - (started ?? 0) > 0.6 else { continue }
            startAudio(track, player, from: position + 0.03 * track.playbackRate, after: 0.03)
        }
    }

    private func startAudio(_ track: AudioBGMTrack, _ player: AVPlayer, from position: Double, after delay: Double) {
        let start = CACurrentMediaTime() + delay
        audioStarts[track.id] = start
        player.setRate(Float(track.playbackRate), time: CMTime(seconds: position, preferredTimescale: 48_000),
                       atHostTime: CMTime(seconds: start, preferredTimescale: 1_000_000_000))
    }
}

extension VideoEditorModel {
    func appendMainSequence(_ clips: [VideoClipSegment], movingLayers: Bool = false, soundtrack: AudioBGMTrack? = nil) {
        guard let first = clips.first else { return }
        let start = project.totalDuration
        var next = project
        if movingLayers {
            let ids = Set(clips.map(\.id))
            next.overlayClips.removeAll { ids.contains($0.id) }
        }
        next.clips += clips
        if var soundtrack {
            soundtrack.timelineStart = start
            if next.audioTracks.contains(where: { $0.isSolo == true }) { soundtrack.isSolo = true }
            next.audioTracks.append(soundtrack)
        }
        if next.subtitleTracks.isEmpty {
            next.subtitleTracks.append(EditableSubtitleTrack(name: "자막 1", language: preferredSubtitleLanguage))
        }
        next.updatedAt = .now
        if primarySourceURL == nil { primarySourceURL = first.sourceURL }
        commitProject(next, rebuildComposition: true, targetTime: start)
        focusedTrack = .mainVideo
        selectedClipID = first.id
        selectedOverlayID = nil
        selectedCueID = nil
        selectedAudioTrackID = nil
        selectedTrackID = selectedTrackID ?? project.subtitleTracks.first?.id
        refreshOverlayPlayerPool(at: start)
        importSubtitlesForClips(clips)
        fitTimelineToView()
        statusMessage = "V1 끝에 영상 \(clips.count)개를 이어 붙였습니다. ⌘Z로 되돌릴 수 있습니다."
    }
}


extension VideoEditorModel {
    func placeScenes(_ entries: [ClipBankEntry], at time: Double, lane: UUID?) {
        guard !entries.isEmpty, time.isFinite, time >= 0, canAddMoreTimelineVideos(adding:entries.count),
              entries.allSatisfy({ FileManager.default.isReadableFile(atPath:$0.sourcePath) }) else {
            statusMessage = "원본이나 영상 추가 한도를 확인하세요."; return
        }
        guard let lane else {
            let old = project.clips.count
            placeClipBankEntries(entries,.insert,at:time)
            if project.clips.count > old && primarySourceURL == nil { primarySourceURL = entries.first?.sourceURL }
            return
        }
        let rows = displayedVideoLanes
        guard let index = rows.firstIndex(where: { $0.id == lane }), !lockedLanes.contains(.videoOverlay(lane)) else {
            statusMessage = "대상 트랙이 없거나 잠겨 있습니다."; return
        }
        let end = time + ClipBankEngine.totalDuration(entries)
        guard end <= project.totalDuration + 0.001,
              !rows[index].items.contains(where: { $0.timelineStart < end-0.001 && $0.timelineEnd > time+0.001 }) else {
            statusMessage = "V\(index+2)의 빈 구간과 V1 길이를 확인하세요. 아무것도 추가하지 않았습니다."; return
        }
        var next = project
        var cursor = time
        let order = Dictionary(uniqueKeysWithValues:rows.enumerated().map { ($0.element.id,$0.offset) })
        for i in next.overlayClips.indices {
            if let n = order[next.overlayClips[i].lane] { next.overlayClips[i].layerOrder = n }
        }
        for e in entries {
            var clip = VideoOverlayClip(sourcePath:e.sourcePath,displayName:e.name,sourceDuration:e.sourceDuration,
                sourceStart:e.start,sourceEnd:e.end,timelineStart:cursor,layout:.fullCutaway,cornerRadius:0,isMuted:true,layerOrder:index)
            clip.laneID = lane
            clip.videoHidden = rows[index].items.first?.videoHidden
            next.overlayClips.append(clip)
            cursor += e.duration
        }
        guard commitProject(next,rebuildComposition:false) else { return }
        focusedTrack = .videoOverlay(lane)
        selectedOverlayID = next.overlayClips.last?.id
        statusMessage = "장면 \(entries.count)개를 V\(index+2)에 배치했습니다. ⌘Z로 복원할 수 있습니다."
    }
}
