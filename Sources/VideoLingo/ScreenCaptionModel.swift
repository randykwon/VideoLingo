import Foundation
import Observation
import VideoLingoCore

/// 편집 모드에서 화면 속 글자를 읽어 번역 자막으로 붙이는 작업입니다.
@MainActor @Observable
final class ScreenCaptionModel {
    enum Scope: String, CaseIterable, Identifiable {
        case current = "지금 화면", selectedClip = "선택한 클립", allClips = "전체 클립"
        var id: Self { self }
    }

    var scope: Scope = .allClips
    var sourceLanguage = "auto"
    var targetLanguage = "ko"
    var skipsLogos = true
    var placesOnTop = true

    private(set) var running = false
    private(set) var progress = 0.0
    private(set) var status = ""
    private(set) var error: String?
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private var run = UUID()

    static let originalTrackName = "화면 글자 원문"
    static func translatedTrackName(_ language: String) -> String { "\(language.uppercased()) 화면 글자 번역" }

    /// 화면 글자 자막인지입니다. 말 자막을 찾거나 바꾸는 기능은 이 트랙을 건너뜁니다.
    static func owns(_ track: EditableSubtitleTrack) -> Bool {
        track.name == originalTrackName || track.name.hasSuffix(" 화면 글자 번역")
    }

    func cancel() {
        guard running else { return }
        run = UUID()
        task?.cancel()
        task = nil
        running = false
        status = "화면 글자 번역을 중지했습니다."
    }

    func start(_ editor: VideoEditorModel, appModel: AppModel) {
        guard !running else { return }
        error = nil
        let all = EditTimelineEngine.clipPlacements(in: editor.project.clips)
        let playhead = editor.currentTime
        let placements: [TimelineClipPlacement] = switch scope {
        case .allClips: all
        case .selectedClip: all.filter { $0.clip.id == editor.selectedClipID }
        case .current: EditTimelineEngine.locate(timelineTime: playhead, placements: all).map { [$0.placement] } ?? []
        }
        guard !placements.isEmpty else {
            error = scope == .selectedClip ? "타임라인에서 클립을 먼저 선택하세요." : "글자를 읽을 클립이 타임라인에 없습니다."
            return
        }
        let token = UUID()
        run = token
        running = true
        progress = 0
        status = "화면 글자를 읽을 준비 중…"
        let projectID = editor.project.id, clips = editor.project.clips
        let scope = scope, source = sourceLanguage, target = targetLanguage, skipsLogos = skipsLogos

        task = Task(priority: .utility) { [weak self, weak editor] in
            guard let self else { return }
            defer { if self.run == token { self.running = false; self.task = nil } }
            do {
                let original = try await self.read(placements, playhead: scope == .current ? playhead : nil, source: source, target: target,
                                                   skipsLogos: skipsLogos && scope != .current, token: token)
                try Task.checkCancellation()
                guard !original.isEmpty else {
                    throw VideoLingoError.modelUnavailable(scope == .current ? "지금 화면에서 번역할 글자를 찾지 못했습니다." : "번역할 화면 글자를 찾지 못했습니다.")
                }

                self.status = "번역 모델 준비 중…"
                self.progress = 0.75
                let llm = try await AIEditPlannerService.resolveLLM(preference: EditingLLMSettings.shared.preference, appModel: appModel)
                self.status = "화면 글자 \(original.count)개 번역 중…"
                let translated = try await EditorClipSTTService.shared.batchTranslateCues(
                    original, targetLanguage: target, llm: llm,
                    note: "These lines are on-screen text (signs, captions, titles) read by OCR and may contain small recognition errors. \" / \" separates unrelated pieces of text; keep it between the translated pieces."
                ) { fraction in
                    Task { @MainActor [weak self] in
                        if self?.run == token { self?.progress = 0.75 + fraction * 0.24 }
                    }
                }
                try Task.checkCancellation()
                guard let editor, self.run == token, editor.project.id == projectID else { return }
                guard VideoEditorModel.sameTiming(clips, editor.project.clips) else {
                    throw VideoLingoError.modelUnavailable("영상 구간이 바뀌어 자막을 붙이지 않았습니다. 다시 시작하세요.")
                }
                let covered = scope == .current
                    ? original.map { $0.startTime...$0.endTime } : placements.map { $0.timelineStart...$0.timelineEnd }
                self.apply(original, translated, covered: covered, target: target, source: source, to: editor)
                self.progress = 1
                self.status = "화면 글자 자막 \(translated.count)개를 붙였습니다."
                editor.statusMessage = "화면 글자 자막 \(translated.count)개를 붙였습니다 (⌘Z 되돌리기)"
            } catch {
                guard self.run == token, !(error is CancellationError) else { return }
                self.error = error.localizedDescription
                self.status = ""
            }
        }
    }

    private func read(
        _ placements: [TimelineClipPlacement], playhead: Double?, source: String, target: String, skipsLogos: Bool, token: UUID
    ) async throws -> [EditableSubtitleCue] {
        let step = playhead == nil ? ScreenCaptions.step(total: placements.reduce(0) { $0 + $1.clip.sourceEnd - $1.clip.sourceStart }) : 0.5
        let work = placements.map { placement in
            let times = ScreenCaptions.times(for: placement.clip, step: step)
            // 지금 화면만 볼 때는 그 글자가 언제 나타나고 사라지는지 알 만큼만 앞뒤를 읽습니다.
            guard let playhead, placement.clip.freezeFrame == nil else { return (placement, times) }
            return (placement, times.filter { abs(placement.timelineStart + placement.clip.sceneOffset(for: $0) - playhead) <= 15 })
        }
        let total = max(1, work.reduce(0) { $0 + $1.1.count })
        var before = 0, read: [(placement: TimelineClipPlacement, frames: [ScreenCaptions.Frame])] = []
        for (placement, times) in work where !times.isEmpty {
            let offset = before
            let frames = try await ScreenCaptionService.read(url: placement.clip.sourceURL, times: times, step: step, language: source) { done in
                Task { @MainActor [weak self] in
                    guard let self, self.run == token else { return }
                    let count = offset + done
                    guard Double(count) / Double(total) * 0.74 > self.progress else { return }
                    self.progress = Double(count) / Double(total) * 0.74
                    self.status = "화면 글자 읽는 중 \(count)/\(total)"
                }
            }
            before += times.count
            read.append((placement, frames.map { .init(time: $0.time, lines: ScreenCaptions.readable($0.lines, targetLanguage: target)) }))
        }
        if skipsLogos {
            // 잘게 자른 클립도 같은 영상끼리 모아 봐야 로고를 알아볼 수 있습니다.
            for indices in Dictionary(grouping: read.indices, by: { read[$0].placement.clip.sourcePath }).values {
                var rest = ScreenCaptions.withoutLogos(indices.flatMap { read[$0].frames }, step: step)[...]
                for i in indices {
                    let count = read[i].frames.count
                    read[i].frames = Array(rest.prefix(count))
                    rest = rest.dropFirst(count)
                }
            }
        }
        let cues = read.flatMap { item in
            let clip = item.placement.clip
            let range = clip.freezeFrame.map { $0.sourceTime...($0.sourceTime + 0.1) } ?? clip.sourceStart...max(clip.sourceStart, clip.sourceEnd)
            return ScreenCaptions.cues(ScreenCaptions.captions(from: item.frames, step: step, within: range), in: item.placement)
        }
        guard let playhead else { return cues }
        return cues.filter { $0.startTime - step / 2 <= playhead && playhead <= $0.endTime + step / 2 }.prefix(1).map { $0 }
    }

    /// 읽은 구간의 화면 글자 자막만 바꿉니다. 말 자막과 다른 구간의 자막은 그대로 둡니다.
    private func apply(
        _ original: [EditableSubtitleCue], _ translated: [EditableSubtitleCue], covered: [ClosedRange<Double>],
        target: String, source: String, to editor: VideoEditorModel
    ) {
        var trackID: UUID?
        let y = placesOnTop ? 0.12 : 0.76
        editor.mutateProject { project in
            func put(_ cues: [EditableSubtitleCue], _ name: String, _ language: String, visible: Bool, style: SubtitleRenderStyle) -> UUID {
                let index: Int
                if let found = project.subtitleTracks.firstIndex(where: { $0.name == name }) {
                    index = found
                } else {
                    project.subtitleTracks.append(EditableSubtitleTrack(name: name, language: language, isVisible: visible, style: style))
                    index = project.subtitleTracks.count - 1
                }
                project.subtitleTracks[index].cues.removeAll { cue in
                    covered.contains { cue.endTime > $0.lowerBound + 0.05 && cue.startTime < $0.upperBound - 0.05 }
                }
                project.subtitleTracks[index].cues.append(contentsOf: cues)
                project.subtitleTracks[index].cues.sort { $0.startTime < $1.startTime }
                return project.subtitleTracks[index].id
            }
            func shown(_ cues: [EditableSubtitleCue]) -> [EditableSubtitleCue] {
                cues.map { var cue = $0; cue.text = ScreenCaptions.display(cue.text); return cue }
            }
            trackID = put(shown(translated), Self.translatedTrackName(target), target, visible: true, style: SubtitleRenderStyle(fontSize: 20, positionY: y))
            if let trackID, let i = project.subtitleTracks.firstIndex(where: { $0.id == trackID }) { project.subtitleTracks[i].style.positionY = y }
            _ = put(shown(original), Self.originalTrackName, source, visible: false, style: .secondaryOriginal)
        }
        if let trackID {
            editor.selectedTrackID = trackID
            editor.selectedCueID = translated.first?.id
        }
    }
}
