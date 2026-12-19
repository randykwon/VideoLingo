import AppKit
import Foundation
import UniformTypeIdentifiers
import VideoLingoCore

/// 여러 영상 합치기: 파일 고르기 → 순서·화면 맞춤 정하기 → 타임라인 한 번에 만들기.
extension VideoEditorModel {
    static let mergeVideoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "ts", "m2ts", "mts", "wmv", "3gp"]

    /// 합치기 창을 엽니다. 파일을 미리 넘기면 목록에 담긴 채로 열립니다.
    func openMergeSheet(with urls: [URL] = []) {
        pendingMergeURLs = Self.expandMergeURLs(urls)
        isShowingMergeSheet = true
    }

    /// 폴더는 안의 영상을 이름순으로 펼치고, 영상이 아닌 파일은 뺍니다.
    static func expandMergeURLs(_ urls: [URL]) -> [URL] {
        var result: [URL] = []
        let fm = FileManager.default
        for url in urls where url.isFileURL {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                result += items
                    .filter { mergeVideoExtensions.contains($0.pathExtension.lowercased()) }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            } else if mergeVideoExtensions.contains(url.pathExtension.lowercased()) {
                result.append(url.standardizedFileURL)
            }
        }
        return result
    }

    static func chooseMergeFiles() -> [URL] {
        let panel = NSOpenPanel()
        panel.title = "합칠 영상을 모두 고르세요 (폴더도 됩니다)"
        panel.prompt = "고르기"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audiovisualContent]
        PanelLocationMemory.restore(into: panel, purpose: .video)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return [] }
        PanelLocationMemory.remember(first: panel.urls, purpose: .video)
        return expandMergeURLs(panel.urls)
    }

    /// 지금 타임라인이 '방금 연 영상 하나'뿐이면 합본으로 갈아 끼우는 편이 자연스럽습니다.
    var mergeShouldReplaceByDefault: Bool {
        guard project.clips.count <= 1, project.overlayClips.isEmpty, project.audioTracks.isEmpty else { return false }
        guard let only = project.clips.first else { return true }
        return only.sourceStart < 0.05 && abs(only.sourceEnd - only.sourceDuration) < 0.05 && abs(only.playbackRate - 1) < 0.001
    }

    /// 정한 순서대로 V1에 이어 붙입니다. 한 번의 ⌘Z로 되돌릴 수 있습니다.
    func applyMerge(_ sources: [MergeSourceInfo], aspect: VideoEditAspectPreset, fit: MixedSourceFit,
                    transition: VideoClipTransition, replaceTimeline: Bool) {
        guard !sources.isEmpty else { return }
        // 전환은 영상 사이에만 넣습니다(기존 타임라인 뒤에 붙일 때는 첫 영상 앞에도).
        let joinsExisting = !replaceTimeline && !project.clips.isEmpty
        let clips = sources.enumerated().map { index, source in
            VideoClipSegment(
                sourcePath: source.path,
                displayName: source.displayName,
                sourceDuration: source.duration,
                transitionIn: index > 0 || joinsExisting ? transition : VideoClipTransition()
            )
        }
        var next = project
        let start = replaceTimeline ? 0 : project.totalDuration
        if replaceTimeline {
            next.clips = clips
            // 자막은 각 영상의 자막 파일에서 새 순서대로 다시 불러옵니다.
            for index in next.subtitleTracks.indices { next.subtitleTracks[index].cues = [] }
        } else {
            next.clips += clips
        }
        next.aspectPreset = aspect
        next.mixedSourceFit = fit
        if next.subtitleTracks.isEmpty {
            next.subtitleTracks.append(EditableSubtitleTrack(name: "자막 1", language: preferredSubtitleLanguage))
        }
        next.updatedAt = .now
        if primarySourceURL == nil || replaceTimeline { primarySourceURL = clips[0].sourceURL }
        guard commitProject(next, rebuildComposition: true, targetTime: start) else { return }
        focusedTrack = .mainVideo
        selectedClipID = clips.first?.id
        selectedOverlayID = nil
        selectedCueID = nil
        selectedTrackID = selectedTrackID ?? project.subtitleTracks.first?.id
        importSubtitlesForClips(clips)
        fitTimelineToView()
        let total = clips.reduce(0) { $0 + $1.effectiveDuration }
        statusMessage = "영상 \(clips.count)개를 \(replaceTimeline ? "새 타임라인으로" : "타임라인 끝에") 합쳤습니다 · 총 \(Self.formatTimestamp(total)). ⌘Z로 되돌릴 수 있습니다."
    }
}
