import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers
import VideoLingoCore

// MARK: - VideoEditorModel + 보강 A/B/C (고급 색보정 · AI 음성/EQ · 동적 추적 · 디자인 템플릿 · 스톡/SFX)

extension VideoEditorModel {

    // MARK: - A) 고급 색상 보정 (.cube LUT 포함) & AI 음성 복원 & 채널별 EQ

    func updateAdvancedColorGrading(immediatePreview: Bool = false, _ mutate: (inout AdvancedColorGradingConfig) -> Void) {
        mutateProject(rebuildComposition: immediatePreview) { proj in
            proj.colorEffect.isEnabled = true
            var adv = proj.colorEffect.advanced ?? AdvancedColorGradingConfig()
            mutate(&adv)
            proj.colorEffect.advanced = adv.isIdentity ? nil : adv
        }
        if !immediatePreview && !isUsingMPVEngine {
            advancedColorRebuildTask?.cancel()
            advancedColorRebuildTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self else { return }
                self.rebuildPreviewComposition(resumeAt: self.currentTime, autoPlay: self.isPlaying)
            }
        }
    }

    func chooseCubeLUTWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "3D LUT (.cube) 파일 선택"
        panel.prompt = "LUT 적용"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        updateAdvancedColorGrading(immediatePreview: true) { adv in
            adv.customCubeLUTPath = picked.path
        }
        statusMessage = "3D LUT '\(picked.lastPathComponent)' 적용 완료"
    }

    func updateVoiceEnhancement(_ mutate: (inout VoiceEnhancementConfig) -> Void) {
        mutateProject(rebuildComposition: false) { proj in
            mutate(&proj.exportOptions.voiceEnhancement)
        }
    }

    func auditionVoiceEnhancement(bypass: Bool) {
        stopAudioAudition()
        guard !project.clips.isEmpty else {
            auditionVoiceError = "미리들을 클립이 타임라인에 없습니다."
            return
        }
        isAuditioningVoice = true
        auditionVoiceError = nil
        let snapshot = project
        let playhead = currentTime
        voiceAuditionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let exporter = VideoEditExporter()
                let data = try await exporter.previewMasterAudio(project: snapshot, at: playhead, bypass: bypass)
                try Task.checkCancellation()
                let player = try AVAudioPlayer(data: data)
                player.prepareToPlay()
                self.enhancementAudioPlayer = player
                self.isAuditioningVoice = false
                player.play()
                self.statusMessage = bypass ? "원본 오디오 8초 미리듣기 재생 중…" : "AI 음성 복원 8초 미리듣기 재생 중…"
            } catch is CancellationError {
                self.isAuditioningVoice = false
            } catch {
                self.isAuditioningVoice = false
                self.auditionVoiceError = error.localizedDescription
            }
        }
    }

    func stopAudioAudition() {
        voiceAuditionTask?.cancel()
        voiceAuditionTask = nil
        enhancementAudioPlayer?.stop()
        enhancementAudioPlayer = nil
        previewingSFXID = nil
        isAuditioningVoice = false
    }

    func updateAudioTrackChannelEQ(trackID: UUID, _ mutate: (inout AudioChannelEQConfig) -> Void) {
        mutateProject(channelEQOnly: true) { proj in
            if proj.bgmTrack?.id == trackID {
                var eq = proj.bgmTrack?.channelEQ ?? AudioChannelEQConfig()
                mutate(&eq)
                proj.bgmTrack?.channelEQ = eq.isIdentity ? nil : eq
                return
            }
            if let idx = proj.audioTracks.firstIndex(where: { $0.id == trackID }) {
                var eq = proj.audioTracks[idx].channelEQ ?? AudioChannelEQConfig()
                mutate(&eq)
                proj.audioTracks[idx].channelEQ = eq.isIdentity ? nil : eq
            }
        }
    }

    // MARK: - B) 움직이는 인물 실시간 추적 동적 리프레임

    func runDynamicReframeTracking() {
        guard !project.clips.isEmpty else {
            dynamicTrackingError = "추적할 클립이 타임라인에 없습니다."
            return
        }
        jobRuns[.tracking] = nil
        dynamicTrackingTask?.cancel()
        isRunningDynamicTracking = true
        dynamicTrackingProgress = 0.05
        dynamicTrackingStatus = "움직이는 인물 얼굴 추적 준비 중…"
        dynamicTrackingError = nil

        let clipsSnapshot = project.clips
        let runID = UUID()
        jobRuns[.tracking] = runID
        let input = project
        dynamicTrackingTask = Task(priority: .utility) { [weak self] in
            guard let self, self.jobRuns[.tracking] == runID else { return }
            defer {
                if self.jobRuns[.tracking] == runID {
                    self.jobRuns[.tracking] = nil
                    self.isRunningDynamicTracking = false
                    self.dynamicTrackingTask = nil
                }
            }
            do {
                let track = try await DynamicTrackingService.trackPrimaryPersonForReframe(
                    clips: clipsSnapshot,
                    maxSamples: 60,
                    onProgress: { [weak self] frac, msg in
                        Task { @MainActor in
                            guard self?.jobRuns[.tracking] == runID else { return }
                            self?.dynamicTrackingProgress = frac
                            self?.dynamicTrackingStatus = msg
                        }
                    }
                )
                try Task.checkCancellation()
                guard input.id == self.project.id, Self.sameTiming(input.clips, self.project.clips) else {
                    throw VideoLingoError.modelUnavailable("분석 중 영상 구간이 바뀌었습니다. 다시 실행하세요.")
                }
                self.mutateProject(rebuildComposition: true) { proj in
                    proj.dynamicReframe = track
                    if proj.aspectPreset == .original {
                        proj.aspectPreset = .shortForm9x16
                    }
                }
                self.isRunningDynamicTracking = false
                self.dynamicTrackingStatus = "추적 완료"
                self.statusMessage = "동적 리프레임 인물 추적 완료 (\(track.points.count)개 키포인트)"
            } catch is CancellationError {
                guard self.jobRuns[.tracking] == runID else { return }
                self.isRunningDynamicTracking = false
                self.dynamicTrackingStatus = "추적이 취소되었습니다."
            } catch {
                guard self.jobRuns[.tracking] == runID else { return }
                self.isRunningDynamicTracking = false
                self.dynamicTrackingError = error.localizedDescription
            }
        }
    }

    func clearDynamicReframe() {
        mutateProject(rebuildComposition: true) { proj in
            proj.dynamicReframe = nil
        }
        statusMessage = "동적 리프레임 추적을 해제했습니다."
    }

    func cancelDynamicTracking() {
        jobRuns[.tracking] = nil
        dynamicTrackingTask?.cancel()
        dynamicTrackingTask = nil
        isRunningDynamicTracking = false
        dynamicTrackingStatus = "추적이 취소되었습니다."
    }

    func chooseMotionTrackingImageWithPanel() -> String? {
        let panel = NSOpenPanel()
        panel.title = "물체에 부착할 이미지 선택"
        panel.prompt = "이미지 선택"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .gif, .webP]
        guard panel.runModal() == .OK, let picked = panel.url else { return nil }
        return picked.path
    }

    // MARK: - B) 모션 트래킹 (자막 · 스티커 · 이미지를 물체에 부착)

    func createMotionTrackedAttachment(
        kind: MotionAttachmentKind,
        text: String,
        stickerEmoji: String,
        imagePath: String? = nil,
        initialX: Double,
        initialY: Double,
        duration trackDuration: TimeInterval
    ) {
        if kind == .image, (imagePath?.isEmpty ?? true) {
            dynamicTrackingError = "부착할 이미지를 먼저 선택해 주세요."
            return
        }
        guard let located = EditTimelineEngine.locate(timelineTime: currentTime, in: project.clips) else {
            dynamicTrackingError = "추적을 시작할 클립 위치로 플레이헤드를 이동해 주세요."
            return
        }
        jobRuns[.tracking] = nil
        dynamicTrackingTask?.cancel()
        isRunningDynamicTracking = true
        dynamicTrackingProgress = 0.05
        dynamicTrackingStatus = "물체 모션 트래킹 시작…"
        dynamicTrackingError = nil

        let clip = located.placement.clip
        let srcStart = located.sourceTime
        let tlStart = currentTime
        let maxRemaining = max(0.5, min(trackDuration, located.placement.timelineEnd - tlStart))

        let runID = UUID()
        jobRuns[.tracking] = runID
        let input = project
        dynamicTrackingTask = Task(priority: .utility) { [weak self] in
            guard let self, self.jobRuns[.tracking] == runID else { return }
            defer {
                if self.jobRuns[.tracking] == runID {
                    self.jobRuns[.tracking] = nil
                    self.isRunningDynamicTracking = false
                    self.dynamicTrackingTask = nil
                }
            }
            do {
                let points = try await DynamicTrackingService.trackObject(
                    sourcePath: clip.sourcePath,
                    sourceStart: srcStart,
                    timelineStart: tlStart,
                    duration: maxRemaining,
                    initialCenterX: initialX,
                    initialCenterY: initialY,
                    onProgress: { [weak self] frac, msg in
                        Task { @MainActor in
                            guard self?.jobRuns[.tracking] == runID else { return }
                            self?.dynamicTrackingProgress = frac
                            self?.dynamicTrackingStatus = msg
                        }
                    }
                )
                let attachment = MotionTrackedAttachment(
                    kind: kind,
                    text: text.isEmpty ? "주목!" : text,
                    stickerEmoji: stickerEmoji.isEmpty ? "🔥" : stickerEmoji,
                    imagePath: kind == .image ? imagePath : nil,
                    startTime: tlStart,
                    endTime: tlStart + maxRemaining,
                    points: points
                )
                try Task.checkCancellation()
                guard input.id == self.project.id, Self.sameTiming(input.clips, self.project.clips) else {
                    throw VideoLingoError.modelUnavailable("분석 중 영상 구간이 바뀌었습니다. 다시 실행하세요.")
                }
                self.mutateProject(rebuildComposition: false) { proj in
                    proj.trackedAttachments.append(attachment)
                }
                self.isRunningDynamicTracking = false
                self.dynamicTrackingStatus = "추적 완료"
                self.statusMessage = "모션 트래킹 부착물(\(kind.title)) 생성 완료 (\(points.count)포인트)"
            } catch is CancellationError {
                guard self.jobRuns[.tracking] == runID else { return }
                self.isRunningDynamicTracking = false
                self.dynamicTrackingStatus = "모션 트래킹이 취소되었습니다."
            } catch {
                guard self.jobRuns[.tracking] == runID else { return }
                self.isRunningDynamicTracking = false
                self.dynamicTrackingError = error.localizedDescription
            }
        }
    }

    func removeMotionTrackedAttachment(id: UUID) {
        mutateProject(rebuildComposition: false) { proj in
            proj.trackedAttachments.removeAll { $0.id == id }
        }
    }

    // MARK: - C) 영상 전체 디자인 템플릿 1클릭 적용

    func applyVideoDesignTemplate(_ template: VideoDesignTemplate) {
        mutateProject(rebuildComposition: true) { proj in
            template.apply(to: &proj)
        }
        statusMessage = "🎨 디자인 템플릿 '\(template.title)'을(를) 프로젝트 전체에 적용했습니다 (⌘Z 되돌리기)."
    }

    // MARK: - C) 내장 프로 효과음 미리듣기 · 즉시 삽입 & 온라인 스톡 검색/추가

    func previewBuiltInSFX(_ item: StockMediaItem) {
        if previewingSFXID == item.id {
            stopAudioAudition()
            return
        }
        stopAudioAudition()
        stockError = nil
        previewingSFXID = item.id
        Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await OnlineStockMediaService.materializeSFX(item)
                let player = try AVAudioPlayer(contentsOf: url)
                player.prepareToPlay()
                self.enhancementAudioPlayer = player
                player.play()
                let waitMs = max(300, Int((item.duration * 1000).rounded()) + 120)
                try? await Task.sleep(for: .milliseconds(waitMs))
                if self.previewingSFXID == item.id {
                    self.previewingSFXID = nil
                }
            } catch {
                self.previewingSFXID = nil
                self.stockError = error.localizedDescription
            }
        }
    }

    func insertBuiltInSFXAtPlayhead(_ item: StockMediaItem) {
        stockError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await OnlineStockMediaService.materializeSFX(item)
                let track = AudioBGMTrack(
                    sourcePath: url.path,
                    displayName: "🔊 \(item.title)",
                    sourceDuration: item.duration,
                    timelineStart: self.currentTime,
                    volume: 0.9,
                    isLooping: false,
                    fadeInDuration: 0.0,
                    fadeOutDuration: 0.05,
                    duckDuringSubtitles: false
                )
                self.mutateProject(rebuildComposition: true) { proj in
                    proj = EditTimelineEngine.addAudio(track, to: nil, in: proj)
                }
                self.statusMessage = "🔊 효과음 '\(item.title)'을(를) \(StorySourceTimeRangeSpec.formatTimecode(self.currentTime)) 위치에 추가했습니다."
            } catch {
                self.stockError = error.localizedDescription
            }
        }
    }

    func searchOnlineStockVideos(query: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        UserDefaults.standard.set(pexelsAPIKey, forKey: "VideoLingo.pexelsAPIKey")
        isSearchingStock = true
        stockError = nil
        let key = pexelsAPIKey
        Task { [weak self] in
            guard let self else { return }
            do {
                let items = try await OnlineStockMediaService.searchPexelsVideos(query: q, apiKey: key)
                self.stockSearchResults = items
                self.isSearchingStock = false
            } catch {
                self.stockError = error.localizedDescription
                self.isSearchingStock = false
            }
        }
    }

    func downloadAndAddStockVideoToBin(_ item: StockMediaItem) {
        isSearchingStock = true
        stockError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let localURL = try await OnlineStockMediaService.downloadStockVideo(item)
                self.importURLsToMediaBin([localURL])
                self.isSearchingStock = false
                self.statusMessage = "📥 스톡 영상 '\(item.title)'을(를) 미디어 빈에 추가했습니다."
            } catch {
                self.stockError = error.localizedDescription
                self.isSearchingStock = false
            }
        }
    }
}
