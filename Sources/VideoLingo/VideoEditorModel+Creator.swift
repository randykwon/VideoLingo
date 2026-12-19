import Foundation
import VideoLingoCore

// MARK: - 3단계 콘텐츠 제작: 자동 줌 · 움직이는 스티커

extension VideoEditorModel {
    /// 자막의 강조 지점에 줌인, 화자 전환 컷에 줌아웃을 넣습니다(⌘Z로 되돌리기).
    func applyAutoZoom(_ options: AutoZoomPlanner.Options) {
        guard !project.clips.isEmpty else { statusMessage = "먼저 영상을 열어 주세요."; return }
        let result = AutoZoomPlanner.plan(project: project, options: options)
        guard !result.zoomIns.isEmpty || !result.zoomOuts.isEmpty else {
            let moments = AutoZoomPlanner.moments(in: project)
            statusMessage = moments.isEmpty
                ? "자동 줌: 자막에서 강조할 곳(느낌표·강조어·웃음·화자 전환)을 찾지 못했습니다. 자막을 먼저 만들어 주세요."
                : "자동 줌: 넣을 수 있는 클립이 없습니다(키프레임이 이미 있는 클립 \(result.skippedClips)개 — '기존 키프레임 덮어쓰기'를 켜 보세요)."
            return
        }
        commitProject(result.project, rebuildComposition: true)
        var parts = ["줌인 \(result.zoomIns.count)곳"]
        if !result.zoomOuts.isEmpty { parts.append("화자 전환 줌아웃 \(result.zoomOuts.count)곳") }
        if result.skippedClips > 0 { parts.append("키프레임이 있어 건너뛴 클립 \(result.skippedClips)개") }
        statusMessage = "자동 줌(\(options.style.title)) · " + parts.joined(separator: " · ") + " — ⌘Z로 되돌리기"
    }

    /// 재생 위치에 움직이는 스티커를 넣습니다. 효과음을 고르면 같은 시각에 함께 넣습니다.
    func insertAnimatedSticker(_ preset: StickerLibrary.Preset, animation: StickerLibrary.Animation, duration: TimeInterval,
                               x: Double, y: Double, withSound: Bool) {
        guard !project.clips.isEmpty else { statusMessage = "먼저 영상을 열어 주세요."; return }
        let start = min(max(0, currentTime), max(0, project.totalDuration - 0.4))
        let length = min(duration, max(0.4, project.totalDuration - start))
        let attachment = StickerLibrary.attachment(preset, animation: animation, start: start, duration: length, x: x, y: y)
        mutateProject(rebuildComposition: false) { $0.trackedAttachments.append(attachment) }
        statusMessage = "스티커 '\(preset.title)'(\(animation.title)) \(VideoEditorModel.formatTimestamp(start))에 추가 — ⌘Z로 되돌리기"
        guard withSound, let sound = preset.sound,
              let item = OnlineStockMediaService.builtInSFXCatalog.first(where: { $0.id == "sfx-" + sound }) else { return }
        Task { [weak self] in
            guard let url = try? await OnlineStockMediaService.materializeSFX(item), let self else { return }
            // 스티커가 그 사이 지워졌으면 소리만 남기지 않습니다.
            guard self.project.trackedAttachments.contains(where: { $0.id == attachment.id }) else { return }
            self.mutateProject(rebuildComposition: true) { project in
                project.audioTracks.append(AudioBGMTrack(
                    sourcePath: url.path, displayName: "\(preset.title) 효과음", sourceDuration: item.duration,
                    timelineStart: start, volume: 0.65, isLooping: false, fadeInDuration: 0,
                    fadeOutDuration: 0.05, duckDuringSubtitles: false))
            }
            self.statusMessage = "스티커 '\(preset.title)' + 효과음 추가 — ⌘Z로 되돌리기"
        }
    }

    /// 지금 보이는(재생 위치에 걸친) 스티커를 지웁니다.
    func removeStickersAtPlayhead() {
        let t = currentTime
        let ids = project.trackedAttachments.filter { $0.startTime <= t && $0.endTime >= t }.map(\.id)
        guard !ids.isEmpty else { statusMessage = "재생 위치에 스티커가 없습니다."; return }
        mutateProject(rebuildComposition: false) { $0.trackedAttachments.removeAll { ids.contains($0.id) } }
        statusMessage = "스티커 \(ids.count)개를 지웠습니다 — ⌘Z로 되돌리기"
    }
}
