import AppKit
import AVFoundation
import Foundation
import Observation
import UniformTypeIdentifiers
import VideoLingoCore

/// 편집 모드(`.editing`)의 상태·프리뷰 플레이어·Undo/Redo·자동 저장·내보내기를 총괄하는 뷰모델입니다.
@MainActor
@Observable
final class VideoEditorModel {
    let player = AVPlayer()

    var project = VideoEditProject()
    var selectedClipID: UUID?
    var selectedTrackID: UUID?
    var selectedCueID: UUID?
    var rippleSubtitles = true

    /// 타임라인 확대 배율 (초당 픽셀 수: 12 ~ 180 pt/sec).
    var pixelsPerSecond: Double = 36

    // 프리뷰 재생 상태
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var isPlaying = false
    var isBuildingPreview = false
    var statusMessage = ""
    var errorMessage: String?

    // 내보내기 상태
    var isExporting = false
    var exportProgress: Double = 0
    var exportStatusMessage = ""
    var lastExportedURL: URL?

    // Undo / Redo
    private(set) var canUndo = false
    private(set) var canRedo = false
    @ObservationIgnored private var undoStack: [VideoEditProject] = []
    @ObservationIgnored private var redoStack: [VideoEditProject] = []
    @ObservationIgnored private let maxUndoCount = 50

    // 내부 리소스 관리
    @ObservationIgnored private var primarySourceURL: URL?
    @ObservationIgnored private nonisolated(unsafe) var timeObserver: Any?
    @ObservationIgnored private nonisolated(unsafe) var endObserver: NSObjectProtocol?
    @ObservationIgnored private var compositionBuildTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var activeExporter: VideoEditExporter?

    init() {
        setupTimeObserver()
    }

    // MARK: - 파생 속성

    var clipPlacements: [TimelineClipPlacement] {
        EditTimelineEngine.clipPlacements(in: project.clips)
    }

    var selectedClip: VideoClipSegment? {
        guard let id = selectedClipID else { return nil }
        return project.clips.first { $0.id == id }
    }

    var selectedTrack: EditableSubtitleTrack? {
        if let id = selectedTrackID, let found = project.subtitleTracks.first(where: { $0.id == id }) {
            return found
        }
        return project.subtitleTracks.first
    }

    var selectedCue: EditableSubtitleCue? {
        guard let track = selectedTrack, let cueID = selectedCueID else { return nil }
        return track.cues.first { $0.id == cueID }
    }

    var activeCuesAtPlayhead: [(track: EditableSubtitleTrack, cue: EditableSubtitleCue)] {
        EditTimelineEngine.activeCues(in: project.subtitleTracks, at: currentTime)
    }

    // MARK: - 프로젝트 로드 / 연동

    /// 현재 플레이어(AppModel)의 영상과 AI 번역 자막을 편집 프로젝트로 즉시 불러옵니다.
    func syncFromAppModel(_ appModel: AppModel, forceReload: Bool = false) {
        guard let mediaURL = appModel.mediaURL?.standardizedFileURL else { return }
        if !forceReload, primarySourceURL == mediaURL, !project.clips.isEmpty {
            return
        }
        primarySourceURL = mediaURL
        undoStack.removeAll()
        redoStack.removeAll()
        updateUndoFlags()

        // 저장된 편집 프로젝트가 있으면 우선 복원합니다.
        if !forceReload, let restored = loadSavedProject(for: mediaURL), !restored.clips.isEmpty {
            project = restored
            selectedClipID = restored.clips.first?.id
            selectedTrackID = restored.subtitleTracks.first?.id
            selectedCueID = restored.subtitleTracks.first?.cues.first?.id
            duration = restored.totalDuration
            currentTime = 0
            statusMessage = "저장된 편집 프로젝트를 불러왔습니다."
            rebuildPreviewComposition(resumeAt: 0, autoPlay: false)
            return
        }

        // 새 편집 프로젝트 생성: 현재 영상 + 기존 STT/번역 자막 자동 가져오기
        let initialDuration = max(1.0, appModel.duration)
        let clip = VideoClipSegment(
            sourcePath: mediaURL.path(percentEncoded: false),
            sourceDuration: initialDuration
        )
        let tracks = buildInitialSubtitleTracks(from: appModel)
        project = VideoEditProject(
            title: mediaURL.deletingPathExtension().lastPathComponent,
            clips: [clip],
            subtitleTracks: tracks
        )
        selectedClipID = clip.id
        selectedTrackID = tracks.first?.id
        selectedCueID = tracks.first?.cues.first?.id
        duration = clip.effectiveDuration
        currentTime = 0
        statusMessage = tracks.flatMap(\.cues).isEmpty
            ? "영상을 편집 타임라인에 불러왔습니다."
            : "영상과 자막 \(project.totalCueCount)개를 불러왔습니다."

        // 실제 정확한 영상 길이를 비동기로 확정해 클립에 반영합니다.
        Task { [weak self] in
            let asset = AVURLAsset(url: mediaURL)
            if let loaded = try? await asset.load(.duration), loaded.seconds.isFinite, loaded.seconds > 0.2 {
                guard let self, self.primarySourceURL == mediaURL else { return }
                if self.project.clips.count == 1,
                   self.project.clips[0].sourceURL.standardizedFileURL == mediaURL,
                   abs(self.project.clips[0].sourceDuration - loaded.seconds) > 0.1 {
                    var updated = self.project
                    updated.clips[0] = VideoClipSegment(
                        id: updated.clips[0].id,
                        sourcePath: mediaURL.path(percentEncoded: false),
                        sourceDuration: loaded.seconds,
                        sourceStart: 0,
                        sourceEnd: loaded.seconds
                    )
                    self.project = updated
                    self.duration = updated.totalDuration
                }
            }
            self?.rebuildPreviewComposition(resumeAt: 0, autoPlay: false)
        }
    }

    /// 번역 모드의 최신 STT·번역 결과를 새 자막 트랙으로 다시 가져옵니다.
    func importSubtitlesFromAppModel(_ appModel: AppModel) {
        let importedTracks = buildInitialSubtitleTracks(from: appModel).filter { !$0.cues.isEmpty }
        guard !importedTracks.isEmpty else {
            errorMessage = "가져올 STT 또는 번역 자막이 아직 없습니다. 먼저 번역 모드에서 자막을 생성하거나 외부 SRT/VTT 파일을 불러오세요."
            return
        }
        mutateProject { proj in
            proj.subtitleTracks.append(contentsOf: importedTracks)
        }
        selectedTrackID = importedTracks.first?.id
        selectedCueID = importedTracks.first?.cues.first?.id
        statusMessage = "AI 자막 \(importedTracks.reduce(0) { $0 + $1.cues.count })개를 트랙으로 가져왔습니다."
    }

    private func buildInitialSubtitleTracks(from appModel: AppModel) -> [EditableSubtitleTrack] {
        let aligned = appModel.alignedSentences
        guard !aligned.isEmpty else {
            return [EditableSubtitleTrack(name: "자막 1", language: appModel.selectedLanguage)]
        }

        let translatedCues = aligned.compactMap { item -> EditableSubtitleCue? in
            let text = (item.translatedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return EditableSubtitleCue(
                startTime: item.startTime,
                endTime: max(item.startTime + 0.2, item.endTime),
                text: text,
                speaker: item.speaker
            )
        }
        let originalCues = aligned.compactMap { item -> EditableSubtitleCue? in
            let text = item.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return EditableSubtitleCue(
                startTime: item.startTime,
                endTime: max(item.startTime + 0.2, item.endTime),
                text: text,
                speaker: item.speaker
            )
        }

        var tracks: [EditableSubtitleTrack] = []
        if !translatedCues.isEmpty {
            tracks.append(EditableSubtitleTrack(
                name: "\(appModel.selectedLanguage.uppercased()) 번역 자막",
                language: appModel.selectedLanguage,
                isVisible: true,
                style: SubtitleRenderStyle(),
                cues: translatedCues
            ))
        }
        if !originalCues.isEmpty {
            tracks.append(EditableSubtitleTrack(
                name: "원문 STT 자막",
                language: appModel.sourceLanguage.isEmpty ? "auto" : appModel.sourceLanguage,
                isVisible: translatedCues.isEmpty || appModel.showOriginalWithTranslation,
                style: translatedCues.isEmpty ? SubtitleRenderStyle() : .secondaryOriginal,
                cues: originalCues
            ))
        }
        return tracks.isEmpty ? [EditableSubtitleTrack(name: "자막 1", language: appModel.selectedLanguage)] : tracks
    }

    // MARK: - 재생 제어

    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        if duration > 0 && currentTime >= duration - 0.05 {
            seek(to: 0)
        }
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func seek(to time: TimeInterval) {
        let clamped = duration > 0 ? min(duration, max(0, time)) : max(0, time)
        currentTime = clamped
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    func stepFrame(forward: Bool) {
        pause()
        let step = 1.0 / 30.0
        seek(to: currentTime + (forward ? step : -step))
    }

    func teardown() {
        pause()
        compositionBuildTask?.cancel()
        saveTask?.cancel()
        exportTask?.cancel()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - 클립 편집

    func addClipsWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "타임라인에 추가할 영상을 선택하세요"
        panel.allowedContentTypes = [.mpeg4Movie, .movie, .audiovisualContent]
        panel.allowsMultipleSelection = true
        PanelLocationMemory.restore(into: panel, purpose: .video)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        PanelLocationMemory.remember(first: panel.urls, purpose: .video)
        addClips(panel.urls)
    }

    func addClips(_ urls: [URL]) {
        Task { [weak self] in
            var newSegments: [VideoClipSegment] = []
            for rawURL in urls {
                let std = rawURL.standardizedFileURL
                let asset = AVURLAsset(url: std)
                let dur = (try? await asset.load(.duration).seconds) ?? 0
                guard dur.isFinite, dur > 0.2 else { continue }
                newSegments.append(VideoClipSegment(
                    sourcePath: std.path(percentEncoded: false),
                    sourceDuration: dur
                ))
            }
            guard let self, !newSegments.isEmpty else { return }
            if self.primarySourceURL == nil {
                self.primarySourceURL = newSegments[0].sourceURL
            }
            self.mutateProject(rebuildComposition: true) { proj in
                proj.clips.append(contentsOf: newSegments)
                if proj.subtitleTracks.isEmpty {
                    proj.subtitleTracks.append(EditableSubtitleTrack(name: "자막 1", language: "ko"))
                }
            }
            self.selectedClipID = newSegments.last?.id
            if self.selectedTrackID == nil {
                self.selectedTrackID = self.project.subtitleTracks.first?.id
            }
            self.statusMessage = "클립 \(newSegments.count)개를 타임라인에 추가했습니다."
        }
    }

    func splitAtPlayhead() {
        let result = EditTimelineEngine.splitClip(in: project, at: currentTime)
        guard let rightID = result.rightClipID else {
            statusMessage = "클립 양 끝에서 최소 0.2초 이상 떨어진 위치에서만 분할할 수 있습니다."
            return
        }
        commitProject(result.project, rebuildComposition: true)
        selectedClipID = rightID
        statusMessage = "현재 위치(\(Self.formatTimestamp(currentTime)))에서 클립을 분할했습니다."
    }

    /// 현재 재생 위치를 선택 클립의 시작점(In)으로 설정해 앞부분을 잘라냅니다.
    func trimStartToPlayhead() {
        guard let located = EditTimelineEngine.locate(timelineTime: currentTime, in: project.clips) else { return }
        let clip = located.placement.clip
        guard located.sourceTime > clip.sourceStart + EditTimelineEngine.minimumClipDuration else { return }
        let updated = EditTimelineEngine.trimClip(
            in: project,
            clipID: clip.id,
            newSourceStart: located.sourceTime,
            newSourceEnd: clip.sourceEnd,
            rippleSubtitles: rippleSubtitles
        )
        commitProject(updated, rebuildComposition: true, targetTime: located.placement.timelineStart)
        selectedClipID = clip.id
        statusMessage = "클립 시작점을 현재 위치로 트림했습니다."
    }

    /// 현재 재생 위치를 선택 클립의 종료점(Out)으로 설정해 뒷부분을 잘라냅니다.
    func trimEndToPlayhead() {
        guard let located = EditTimelineEngine.locate(timelineTime: currentTime, in: project.clips) else { return }
        let clip = located.placement.clip
        guard located.sourceTime < clip.sourceEnd - EditTimelineEngine.minimumClipDuration else { return }
        let updated = EditTimelineEngine.trimClip(
            in: project,
            clipID: clip.id,
            newSourceStart: clip.sourceStart,
            newSourceEnd: located.sourceTime,
            rippleSubtitles: rippleSubtitles
        )
        commitProject(updated, rebuildComposition: true, targetTime: min(currentTime, updated.totalDuration))
        selectedClipID = clip.id
        statusMessage = "클립 끝점을 현재 위치로 트림했습니다."
    }

    func trimClip(id: UUID, newSourceStart: TimeInterval, newSourceEnd: TimeInterval) {
        let updated = EditTimelineEngine.trimClip(
            in: project,
            clipID: id,
            newSourceStart: newSourceStart,
            newSourceEnd: newSourceEnd,
            rippleSubtitles: rippleSubtitles
        )
        guard updated != project else { return }
        commitProject(updated, rebuildComposition: true)
    }

    func deleteClip(id: UUID) {
        guard project.clips.count > 1 else {
            statusMessage = "마지막 남은 클립은 삭제할 수 없습니다."
            return
        }
        let updated = EditTimelineEngine.deleteClip(in: project, clipID: id, rippleSubtitles: rippleSubtitles)
        commitProject(updated, rebuildComposition: true)
        if selectedClipID == id {
            selectedClipID = updated.clips.first?.id
        }
        statusMessage = "선택한 클립을 삭제했습니다."
    }

    func moveClip(id: UUID, by offset: Int) {
        let updated = EditTimelineEngine.moveClip(in: project, clipID: id, by: offset)
        guard updated != project else { return }
        commitProject(updated, rebuildComposition: true)
    }

    func updateClip(id: UUID, _ transform: (inout VideoClipSegment) -> Void) {
        guard let idx = project.clips.firstIndex(where: { $0.id == id }) else { return }
        mutateProject(rebuildComposition: true) { proj in
            transform(&proj.clips[idx])
        }
    }

    // MARK: - 자막 트랙 & 큐 편집

    func ensureActiveTrackID() -> UUID {
        if let id = selectedTrackID, project.subtitleTracks.contains(where: { $0.id == id }) {
            return id
        }
        if let first = project.subtitleTracks.first {
            selectedTrackID = first.id
            return first.id
        }
        let newTrack = EditableSubtitleTrack(name: "자막 1", language: "ko")
        mutateProject { proj in
            proj.subtitleTracks.append(newTrack)
        }
        selectedTrackID = newTrack.id
        return newTrack.id
    }

    func addSubtitleTrack(name: String? = nil) {
        let count = project.subtitleTracks.count + 1
        let style: SubtitleRenderStyle = count == 1 ? SubtitleRenderStyle() : .secondaryOriginal
        let track = EditableSubtitleTrack(name: name ?? "자막 트랙 \(count)", language: "ko", style: style)
        mutateProject { proj in
            proj.subtitleTracks.append(track)
        }
        selectedTrackID = track.id
        selectedCueID = nil
    }

    func deleteSubtitleTrack(id: UUID) {
        mutateProject { proj in
            proj.subtitleTracks.removeAll { $0.id == id }
        }
        if selectedTrackID == id {
            selectedTrackID = project.subtitleTracks.first?.id
            selectedCueID = nil
        }
    }

    func updateTrack(id: UUID, _ transform: (inout EditableSubtitleTrack) -> Void) {
        guard let idx = project.subtitleTracks.firstIndex(where: { $0.id == id }) else { return }
        mutateProject { proj in
            transform(&proj.subtitleTracks[idx])
        }
    }

    func addCueAtPlayhead(text: String = "새 자막을 입력하세요") {
        let trackID = ensureActiveTrackID()
        let result = EditTimelineEngine.addCue(
            in: project,
            trackID: trackID,
            startTime: currentTime,
            duration: 2.5,
            text: text
        )
        guard let cueID = result.cueID else { return }
        commitProject(result.project, rebuildComposition: false)
        selectedCueID = cueID
        statusMessage = "자막을 추가했습니다 (\(Self.formatTimestamp(currentTime)))."
    }

    func updateCue(
        trackID: UUID,
        cueID: UUID,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        text: String? = nil,
        recordUndo: Bool = true
    ) {
        let updated = EditTimelineEngine.updateCue(
            in: project,
            trackID: trackID,
            cueID: cueID,
            startTime: startTime,
            endTime: endTime,
            text: text
        )
        guard updated != project else { return }
        if recordUndo {
            commitProject(updated, rebuildComposition: false)
        } else {
            project = updated
            scheduleAutoSave()
        }
    }

    func pushUndoSnapshotBeforeDrag() {
        undoStack.append(project)
        if undoStack.count > maxUndoCount {
            undoStack.removeFirst(undoStack.count - maxUndoCount)
        }
        redoStack.removeAll()
        updateUndoFlags()
    }

    func splitSelectedCue() {
        guard let trackID = selectedTrack?.id, let cueID = selectedCueID else { return }
        let result = EditTimelineEngine.splitCue(
            in: project,
            trackID: trackID,
            cueID: cueID,
            at: currentTime
        )
        guard let rightID = result.rightCueID else { return }
        commitProject(result.project, rebuildComposition: false)
        selectedCueID = rightID
        statusMessage = "자막을 2개로 분할했습니다."
    }

    func mergeSelectedCueWithNext() {
        guard let trackID = selectedTrack?.id, let cueID = selectedCueID else { return }
        let updated = EditTimelineEngine.mergeCueWithNext(in: project, trackID: trackID, cueID: cueID)
        guard updated != project else { return }
        commitProject(updated, rebuildComposition: false)
        statusMessage = "다음 자막과 병합했습니다."
    }

    func deleteSelectedCue() {
        guard let trackID = selectedTrack?.id, let cueID = selectedCueID else { return }
        let updated = EditTimelineEngine.deleteCue(in: project, trackID: trackID, cueID: cueID)
        commitProject(updated, rebuildComposition: false)
        selectedCueID = nil
        statusMessage = "선택한 자막을 삭제했습니다."
    }

    func shiftSelectedTrack(by deltaSeconds: TimeInterval) {
        guard let trackID = selectedTrack?.id else { return }
        let updated = EditTimelineEngine.shiftTrackCues(in: project, trackID: trackID, by: deltaSeconds)
        guard updated != project else { return }
        commitProject(updated, rebuildComposition: false)
        let sign = deltaSeconds >= 0 ? "+" : ""
        statusMessage = "트랙 자막을 \(sign)\(String(format: "%.1f", deltaSeconds))초 이동했습니다."
    }

    func importSubtitleFileWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "가져올 자막 파일(.srt / .vtt)을 선택하세요"
        panel.allowedContentTypes = [
            UTType(filenameExtension: "srt") ?? .plainText,
            UTType(filenameExtension: "vtt") ?? .plainText,
            .plainText
        ]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            errorMessage = "자막 파일을 읽을 수 없습니다: \(url.lastPathComponent)"
            return
        }
        let parsed = SubtitleParser.parse(content)
        guard !parsed.isEmpty else {
            errorMessage = "유효한 타임코드 자막을 찾지 못했습니다."
            return
        }
        let cues = parsed.map { EditableSubtitleCue(startTime: $0.startTime, endTime: $0.endTime, text: $0.text) }
        let track = EditableSubtitleTrack(
            name: url.deletingPathExtension().lastPathComponent,
            language: "ko",
            isVisible: true,
            style: project.subtitleTracks.isEmpty ? SubtitleRenderStyle() : .secondaryOriginal,
            cues: cues
        )
        mutateProject { proj in
            proj.subtitleTracks.append(track)
        }
        selectedTrackID = track.id
        selectedCueID = cues.first?.id
        statusMessage = "외부 자막 \(cues.count)개를 불러왔습니다."
    }

    // MARK: - BGM · 화면 효과 · 비율/크롭

    func chooseBGMTrackWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "배경 음악(BGM) 오디오 파일을 선택하세요"
        panel.allowedContentTypes = [.audio, .mp3, .mpeg4Audio, .wav, .aiff]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setBGMTrack(url: url)
    }

    func setBGMTrack(url: URL) {
        let std = url.standardizedFileURL
        Task { [weak self] in
            let asset = AVURLAsset(url: std)
            let dur = (try? await asset.load(.duration).seconds) ?? 30
            let safeDur = (dur.isFinite && dur > 0.2) ? dur : 30
            guard let self else { return }
            let bgm = AudioBGMTrack(
                sourcePath: std.path(percentEncoded: false),
                sourceDuration: safeDur
            )
            self.mutateProject(rebuildComposition: true) { proj in
                proj.bgmTrack = bgm
            }
            self.statusMessage = "BGM 트랙을 추가했습니다: \(bgm.displayName)"
        }
    }

    func removeBGMTrack() {
        guard project.bgmTrack != nil else { return }
        mutateProject(rebuildComposition: true) { proj in
            proj.bgmTrack = nil
        }
        statusMessage = "BGM 트랙을 제거했습니다."
    }

    func updateBGMTrack(_ transform: (inout AudioBGMTrack) -> Void) {
        guard project.bgmTrack != nil else { return }
        mutateProject(rebuildComposition: true) { proj in
            if var bgm = proj.bgmTrack {
                transform(&bgm)
                proj.bgmTrack = bgm
            }
        }
    }

    func updateColorEffect(_ transform: (inout VideoEditColorEffect) -> Void) {
        mutateProject(rebuildComposition: true) { proj in
            transform(&proj.colorEffect)
        }
    }

    func importColorEffectFromAppModel(_ appModel: AppModel) {
        let a = appModel.videoAppearance
        updateColorEffect { effect in
            effect.isEnabled = appModel.videoAppearanceEnabled
            effect.brightness = a.brightness
            effect.contrast = a.contrast
            effect.saturation = a.saturation
            effect.warmth = a.warmth
            effect.sharpness = a.sharpness
        }
        statusMessage = "플레이어 화면 조정값을 편집 효과로 가져왔습니다."
    }

    func updateAspectPreset(_ preset: VideoEditAspectPreset) {
        guard project.aspectPreset != preset else { return }
        mutateProject(rebuildComposition: true) { proj in
            proj.aspectPreset = preset
        }
        statusMessage = "화면 비율을 '\(preset.title)'(으)로 변경했습니다."
    }

    func updateCropFocusX(_ focusX: Double) {
        let clamped = min(1, max(0, focusX))
        guard abs(project.cropFocusX - clamped) > 0.005 else { return }
        mutateProject(rebuildComposition: true) { proj in
            proj.cropFocusX = clamped
        }
    }

    func updateResolutionPreset(_ preset: VideoEditResolutionPreset) {
        guard project.resolutionPreset != preset else { return }
        mutateProject(rebuildComposition: true) { proj in
            proj.resolutionPreset = preset
        }
    }

    // MARK: - Undo / Redo

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        let needsRebuild = needsPreviewRebuild(from: project, to: previous)
        redoStack.append(project)
        project = previous
        duration = previous.totalDuration
        updateUndoFlags()
        scheduleAutoSave()
        if needsRebuild {
            rebuildPreviewComposition(resumeAt: min(currentTime, duration), autoPlay: isPlaying)
        }
        statusMessage = "실행 취소"
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        let needsRebuild = needsPreviewRebuild(from: project, to: next)
        undoStack.append(project)
        project = next
        duration = next.totalDuration
        updateUndoFlags()
        scheduleAutoSave()
        if needsRebuild {
            rebuildPreviewComposition(resumeAt: min(currentTime, duration), autoPlay: isPlaying)
        }
        statusMessage = "다시 실행"
    }

    private func needsPreviewRebuild(from old: VideoEditProject, to new: VideoEditProject) -> Bool {
        old.clips != new.clips
            || old.bgmTrack != new.bgmTrack
            || old.colorEffect != new.colorEffect
            || old.aspectPreset != new.aspectPreset
            || abs(old.cropFocusX - new.cropFocusX) > 0.001
            || old.resolutionPreset != new.resolutionPreset
    }

    // MARK: - 내보내기

    func exportWithSavePanel() {
        guard !isExporting else { return }
        let options = project.exportOptions
        let panel = NSSavePanel()
        panel.title = "편집 결과 내보내기"
        let baseName = project.title.isEmpty ? "edited-video" : "\(project.title)-edited"
        if options.mode == .subtitleOnly {
            let ext = options.subtitleFileFormat.fileExtension
            panel.nameFieldStringValue = "\(baseName).\(ext)"
            panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .plainText]
        } else {
            panel.nameFieldStringValue = "\(baseName).mp4"
            panel.allowedContentTypes = [.mpeg4Movie]
        }
        if let dir = primarySourceURL?.deletingLastPathComponent() {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }
        startExport(to: destinationURL)
    }

    func startExport(to destinationURL: URL) {
        guard !isExporting else { return }
        let snapshotProject = project
        let exporter = VideoEditExporter()
        activeExporter = exporter
        isExporting = true
        exportProgress = 0
        exportStatusMessage = "내보내기 준비 중…"
        errorMessage = nil
        lastExportedURL = nil

        let progressHandler: @Sendable (Double, String) -> Void = { [weak self] progress, message in
            Task { @MainActor [weak self] in
                self?.exportProgress = progress
                self?.exportStatusMessage = message
            }
        }
        exportTask = Task { [weak self] in
            do {
                let output = try await exporter.export(project: snapshotProject, to: destinationURL, onProgress: progressHandler)
                guard let self else { return }
                self.isExporting = false
                self.exportProgress = 1.0
                self.lastExportedURL = output
                self.exportStatusMessage = "내보내기 완료: \(output.lastPathComponent)"
                self.statusMessage = "저장 완료: \(output.lastPathComponent)"
            } catch is CancellationError {
                guard let self else { return }
                self.isExporting = false
                self.exportStatusMessage = "내보내기를 취소했습니다."
            } catch {
                guard let self else { return }
                self.isExporting = false
                self.exportStatusMessage = ""
                self.errorMessage = error.localizedDescription
            }
            self?.activeExporter = nil
        }
    }

    func cancelExport() {
        let exporter = activeExporter
        Task { await exporter?.cancel() }
        exportTask?.cancel()
    }

    // MARK: - 내부 구현

    private func mutateProject(
        rebuildComposition: Bool = false,
        _ block: (inout VideoEditProject) -> Void
    ) {
        var copy = project
        block(&copy)
        copy.updatedAt = .now
        commitProject(copy, rebuildComposition: rebuildComposition)
    }

    private func commitProject(
        _ next: VideoEditProject,
        rebuildComposition: Bool,
        targetTime: TimeInterval? = nil
    ) {
        undoStack.append(project)
        if undoStack.count > maxUndoCount {
            undoStack.removeFirst(undoStack.count - maxUndoCount)
        }
        redoStack.removeAll()
        project = next
        duration = next.totalDuration
        updateUndoFlags()
        scheduleAutoSave()
        if rebuildComposition {
            let resume = min(targetTime ?? currentTime, max(0, duration))
            rebuildPreviewComposition(resumeAt: resume, autoPlay: isPlaying)
        }
    }

    private func updateUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    private func rebuildPreviewComposition(resumeAt time: TimeInterval, autoPlay: Bool) {
        compositionBuildTask?.cancel()
        let snapshotProject = project
        guard !snapshotProject.clips.isEmpty else {
            player.pause()
            player.replaceCurrentItem(with: nil)
            isPlaying = false
            duration = 0
            return
        }
        isBuildingPreview = true
        compositionBuildTask = Task { [weak self] in
            do {
                let built = try await VideoEditCompositionBuilder.build(project: snapshotProject)
                guard let self, !Task.isCancelled else { return }
                let item = AVPlayerItem(asset: built.composition)
                item.audioMix = built.audioMix
                item.videoComposition = VideoEditCompositionBuilder.makeVideoComposition(
                    for: built,
                    project: snapshotProject,
                    burnInSubtitles: false
                )
                self.installEndObserver(for: item)
                self.player.replaceCurrentItem(with: item)
                let total = built.composition.duration.seconds
                if total.isFinite, total > 0 {
                    self.duration = total
                }
                let clamped = min(max(0, time), max(0, self.duration))
                self.currentTime = clamped
                if clamped > 0.01 {
                    await self.player.seek(
                        to: CMTime(seconds: clamped, preferredTimescale: 600),
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                }
                if autoPlay {
                    self.player.play()
                    self.isPlaying = true
                }
            } catch is CancellationError {
                return
            } catch {
                self?.errorMessage = "프리뷰 구성 실패: \(error.localizedDescription)"
            }
            self?.isBuildingPreview = false
        }
    }

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let sec = time.seconds
                if sec.isFinite {
                    let clamped = max(0, sec)
                    if abs(self.currentTime - clamped) > 0.005 {
                        self.currentTime = clamped
                    }
                }
                let running = self.player.timeControlStatus == .playing
                if self.isPlaying != running { self.isPlaying = running }
            }
        }
    }

    private func installEndObserver(for item: AVPlayerItem) {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPlaying = false
            }
        }
    }

    // MARK: - 프로젝트 자동 저장 / 복원

    private func projectFileURL(for mediaURL: URL) -> URL {
        let dir = MediaSidecarStore.existingResultsDirectoryURL(for: mediaURL)
            ?? MediaSidecarStore.directoryURL(for: mediaURL)
        return dir.appending(path: "edit-project.json")
    }

    private func loadSavedProject(for mediaURL: URL) -> VideoEditProject? {
        let url = projectFileURL(for: mediaURL)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(VideoEditProject.self, from: data)
    }

    private func scheduleAutoSave() {
        saveTask?.cancel()
        guard let mediaURL = primarySourceURL else { return }
        let snapshot = project
        let fileURL = projectFileURL(for: mediaURL)
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                let dir = fileURL.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let data = try? encoder.encode(snapshot) {
                    try? data.write(to: fileURL, options: .atomic)
                }
            }.value
        }
    }

    static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        let totalTenths = Int((safe * 10).rounded(.down))
        let tenths = totalTenths % 10
        let totalSec = totalTenths / 10
        let mins = (totalSec / 60) % 60
        let hours = totalSec / 3600
        let secs = totalSec % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%d", hours, mins, secs, tenths)
        }
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }
}
