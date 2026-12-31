import AVFoundation
import SwiftUI
import VideoLingoCore

/// 편집 자막의 화자를 원본 목소리와 스캔한 인물에 맞추는 창이 다루는 내용입니다.
struct EditorSpeakerMatch: Identifiable {
    let id = UUID()
    let projectID: UUID
    let trackID: UUID?
    let speakers: EditorSpeakers
    let cast: VoiceCast
    var people: [RecognizedPerson]
    /// 스캔한 인물을 직접 고르면 뱅크에 등록할 얼굴입니다.
    let faces: [FaceSample]
    /// 창을 열 때 이미 골라 둔 더빙 목소리입니다.
    let voices: [String: SpeechVoice]
}

extension VideoEditorModel {
    /// 화자가 붙은 자막이 없으면 까닭을 알리고 nil을 돌려줍니다.
    func speakerMatch() -> EditorSpeakerMatch? {
        let match = speakerMatch(in: project, preferring: dubbingCaptions?.id)
        guard !match.speakers.speakers.isEmpty else {
            errorMessage = String(localized: "자막에 화자가 없습니다. 번역 모드의 화자 메뉴에서 ‘화자 나누기’를 한 뒤 자막을 다시 불러오세요.")
            return nil
        }
        return match
    }

    private func speakerMatch(in project: VideoEditProject, preferring trackID: UUID?) -> EditorSpeakerMatch {
        let speakers = EditorSpeakers(project, preferring: project.subtitleTracks.first { $0.id == trackID })
        let cast = VoiceCast(lines: speakers.lines, language: speakers.track.map(EditorDubbing.language) ?? "", limit: 40, locate: sourceLocator())
        let voices = speakers.speakers.compactMap { speaker in project.dubbing?.voices[speaker.label].map { (speaker.id, $0) } }
        return EditorSpeakerMatch(projectID: project.id, trackID: speakers.track?.id, speakers: speakers, cast: cast,
                                  people: recognizedPeople.filter { $0.recognitionKind != .voice }, faces: lastFaceSamples,
                                  voices: Dictionary(voices) { first, _ in first })
    }

    /// 화자 맞추기 창이 다룰 내용입니다. 읽을 자막이 없으면 까닭을 알리고 nil을 돌려줍니다.
    func speakerSource() -> SpeakerSource? {
        guard let captions = dubbingCaptions else {
            errorMessage = String(localized: "받아쓴 자막이 있어야 화자를 맞출 수 있습니다.")
            return nil
        }
        return speakerSource(after: [], opened: project, captions: captions.id)
    }

    private typealias SpeakerEdit = (VideoEditProject) -> VideoEditProject

    /// `edits`는 창에서 다시 맞춘 내용입니다. 저장할 때 지금 프로젝트에 차례로 적용합니다.
    private func speakerSource(after edits: [SpeakerEdit], opened: VideoEditProject, captions: UUID) -> SpeakerSource {
        let draft = edits.reduce(opened) { $1($0) }, match = speakerMatch(in: draft, preferring: captions), locate = sourceLocator()
        // 화자가 없는 대사도 목소리를 고를 수 있어야 합니다.
        let spoken = draft.subtitleTracks.first { $0.id == captions }
        let plain = spoken.map { EditorDubbing.lines($0.cues, range: nil, voices: [:]) }?.filter { $0.speaker == nil }.map { DubbingLine(start: $0.start, end: $0.end, text: $0.text, speaker: nil) } ?? []
        let language = spoken.map(EditorDubbing.language) ?? match.cast.language
        var chosen = match.voices
        chosen[""] = plain.isEmpty ? nil : draft.dubbing?.voices[""]
        var source = SpeakerSource(people: match.cast,
                                   voices: VoiceCast(lines: match.speakers.lines + plain, language: language, locate: locate), match: match, chosen: chosen)
        var ids: [UUID] = []
        for (id, line) in match.speakers.cues {
            guard let place = locate(line) else { continue }
            ids.append(id)
            source.lines.append(.init(url: place.url, start: place.start, end: place.end, text: line.text, speaker: line.speaker ?? ""))
        }
        let trackID = match.trackID, taken = Set(match.people.map(\.name))
        source.assign = { [weak self] labels in
            guard let self, project.id == opened.id, project.subtitleTracks == opened.subtitleTracks else { return nil }
            let chosen = Dictionary(labels.map { (ids[$0.key], $0.value) }) { first, _ in first }
            let edit: SpeakerEdit = { project in
                EditorSpeakers(project, preferring: project.subtitleTracks.first { $0.id == trackID }).assigning(chosen, avoiding: taken, in: project)
            }
            return speakerSource(after: edits + [edit], opened: opened, captions: captions)
        }
        source.save = { [weak self] choice in
            guard let self else { return "" }
            // 줄마다 다시 맞춘 것은 그때의 자막에만 맞습니다.
            guard edits.isEmpty || project.subtitleTracks == opened.subtitleTracks else {
                return String(localized: "그사이 자막이 바뀌어 저장하지 못했습니다. 창을 닫고 다시 열어 보세요.")
            }
            let before = errorMessage
            guard applySpeakerMatch(choice, match, after: edits) else {
                let problem = errorMessage
                errorMessage = before
                return problem ?? String(localized: "저장하지 못했습니다.")
            }
            return nil
        }
        source.dub = { [weak self] in self?.makeDubbing(range: nil) }
        source.dubObstacle = {
            let engine = SpeechEngine.chosen
            return DubbingServer.chosen == .remote && RemoteWorkerPool.shared.speechWorkers(engine: engine).isEmpty ? DubbingServer.missing(engine) : nil
        }
        source.registered = { [weak self] count in
            self?.statusMessage = String(localized: "\(count)명의 얼굴과 목소리를 인물 뱅크에 등록했습니다.")
        }
        return source
    }

    /// 확인한 이름과 목소리를 한 번에 적용합니다. 자막과 더빙은 ⌘Z 한 번으로, 인물 이름은 인물 탭에서 되돌립니다.
    @discardableResult
    func applySpeakerMatch(_ choice: SpeakerDraft.Choice, _ match: EditorSpeakerMatch, after edits: [(VideoEditProject) -> VideoEditProject] = []) -> Bool {
        guard project.id == match.projectID else {
            errorMessage = String(localized: "편집 프로젝트가 바뀌어 화자를 맞추지 않았습니다.")
            return false
        }
        // 창이 열린 동안 자막이 바뀌었을 수 있어 지금 자막으로 다시 셉니다.
        let base = edits.reduce(project) { $1($0) }
        let speakers = EditorSpeakers(base, preferring: base.subtitleTracks.first { $0.id == match.trackID })
        var next = speakers.applying(names: choice.names, voices: choice.voices, tones: choice.tones, to: base)
        if let voice = choice.voices[""] { next.dubbing = next.dubbing ?? DubbingSettings(); next.dubbing?.voices[""] = voice }
        let outdated = edits.isEmpty ? 0 : EditorSpeakers.outdatedDubs(from: project, to: base)
        let isChanged = next != project
        if isChanged, !commitProject(next, rebuildComposition: false) {
            errorMessage = statusMessage
            return false
        }
        if !choice.joins.isEmpty { joinPeople(choice.joins) }
        let names = speakers.names(choice.names)
        // 사용자가 이미 이름을 붙인 인물은 바꾸지 않습니다.
        let renamed = recognizedPeople.filter { person in
            choice.people[person.id].map { $0 != person.name } == true && PersonIndex.isAutomaticName(person.name)
        }
        if !renamed.isEmpty {
            if choice.joins.isEmpty { pushPersonEditUndoSnapshot(actionLabel: String(localized: "화자와 맞추기")) }
            for person in renamed { renamePerson(person.id, to: SpeakerLabelRewriter.sanitizedSpeakerName(choice.people[person.id] ?? person.name)) }
            savePersonScanVersion(isAutoSaved: true)
        }
        if renamed.isEmpty, !choice.joins.isEmpty { savePersonScanVersion(isAutoSaved: true) }
        let count = speakers.speakers.count { names[$0.id] != $0.label }
        if isChanged { statusMessage = count > 0 ? String(localized: "화자 \(count)명의 이름과 목소리를 맞췄습니다. ⌘Z로 되돌릴 수 있습니다.")
            : String(localized: "화자와 더빙 목소리를 맞췄습니다. ⌘Z로 되돌릴 수 있습니다.") }
        if outdated > 0 { statusMessage += " " + String(localized: "말하는 사람이 바뀐 더빙 \(outdated)줄은 다시 만들어야 합니다.") }
        return true
    }
}

/// 얼굴·목소리·받아쓰기 화자를 맞춰 인물 뱅크에 등록하고 더빙하는 창을 엽니다. 타임라인 막대, 자막 탭, 인물 탭, 더빙에서 같은 창을 씁니다.
struct EditorSpeakerMatchButton: View {
    let editor: VideoEditorModel
    var title: LocalizedStringKey = "화자 맞추기 · 인물 등록…"
    var symbol = "person.crop.circle.badge.plus"
    var step = SpeakerDraft.Step.people
    var fills = false
    var alignment: Alignment = .center
    /// 누를 수 없는 까닭을 버튼 아래에도 적습니다.
    var explains = false
    @State private var draft: SpeakerDraft?

    private var obstacle: String? {
        if !editor.project.subtitleTracks.contains(where: { !$0.cues.isEmpty }) { return String(localized: "받아쓴 자막이 있어야 화자를 맞출 수 있습니다.") }
        if editor.isScanningPeople { return String(localized: "인물 스캔이 끝나면 등록할 수 있습니다.") }
        if editor.dubbingItem != nil || editor.voiceMatching != nil { return String(localized: "더빙 작업이 끝나면 등록할 수 있습니다.") }
        return nil
    }

    var body: some View {
        let obstacle = obstacle
        VStack(alignment: .leading, spacing: 4) {
            Button {
                editor.pause()
                draft = editor.speakerSource().map { SpeakerDraft($0, step: step, registers: true) }
            } label: {
                Label(title, systemImage: symbol).frame(maxWidth: fills ? .infinity : nil, alignment: alignment)
            }
            .disabled(obstacle != nil)
            .help(obstacle ?? String(localized: "받아쓰기의 화자를 얼굴과 목소리에 맞춰 확인하고, 더빙 목소리를 고르고, 인물 뱅크에 등록합니다"))
            if explains, let obstacle { Text(obstacle).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .sheet(item: $draft) { SpeakerMatchView(draft: $0) }
    }
}

/// 화자의 원본 목소리를 들려줍니다. 원본은 읽기만 합니다.
@MainActor @Observable
final class OriginalVoice {
    private(set) var playing: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var task: Task<Void, Never>?

    func toggle(_ speaker: VoiceCast.Speaker) {
        let same = playing == speaker.name
        stop()
        guard !same else { return }
        VoicePreview.shared.stop()
        playing = speaker.name
        // 앞, 가운데, 끝에서 한 줄씩 듣습니다.
        let samples = SpeakerPeopleFinder.spread(speaker.samples).prefix(3)
        task = Task {
            for sample in samples {
                let file = FileManager.default.temporaryDirectory.appending(path: "speaker-\(UUID().uuidString).m4a")
                defer { try? FileManager.default.removeItem(at: file) }
                guard await VoiceCompare.extract(sample, to: file), !Task.isCancelled, let player = try? AVAudioPlayer(contentsOf: file) else { continue }
                self.player = player
                player.play()
                try? await Task.sleep(for: .seconds(player.duration + 0.3))
                if Task.isCancelled { return }
            }
            if !Task.isCancelled { stop() }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        playing = nil
    }
}
