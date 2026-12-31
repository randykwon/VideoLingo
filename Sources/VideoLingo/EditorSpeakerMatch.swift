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
    let people: [RecognizedPerson]
    /// 스캔한 인물을 직접 고르면 뱅크에 등록할 얼굴입니다.
    let faces: [FaceSample]
    /// 창을 열 때 이미 골라 둔 더빙 목소리입니다.
    let voices: [String: SpeechVoice]
}

extension VideoEditorModel {
    /// 화자가 붙은 자막이 없으면 까닭을 알리고 nil을 돌려줍니다.
    func speakerMatch() -> EditorSpeakerMatch? {
        let speakers = EditorSpeakers(project, preferring: dubbingCaptions)
        guard let track = speakers.track, !speakers.speakers.isEmpty else {
            errorMessage = String(localized: "자막에 화자가 없습니다. 번역 모드의 화자 메뉴에서 ‘화자 나누기’를 한 뒤 자막을 다시 불러오세요.")
            return nil
        }
        let cast = VoiceCast(lines: speakers.lines, language: EditorDubbing.language(of: track), limit: 40, locate: sourceLocator())
        let voices = speakers.speakers.compactMap { speaker in project.dubbing?.voices[speaker.label].map { (speaker.id, $0) } }
        return EditorSpeakerMatch(projectID: project.id, trackID: track.id, speakers: speakers, cast: cast,
                                  people: recognizedPeople.filter { $0.recognitionKind != .voice }, faces: lastFaceSamples,
                                  voices: Dictionary(voices) { first, _ in first })
    }

    /// 확인한 이름과 목소리를 한 번에 적용합니다. 자막과 더빙은 ⌘Z 한 번으로, 인물 이름은 인물 탭에서 되돌립니다.
    @discardableResult
    func applySpeakerMatch(_ choice: SpeakerPeopleView.Choice, _ match: EditorSpeakerMatch) -> Bool {
        guard project.id == match.projectID else {
            errorMessage = String(localized: "편집 프로젝트가 바뀌어 화자를 맞추지 않았습니다.")
            return false
        }
        // 창이 열린 동안 자막이 바뀌었을 수 있어 지금 자막으로 다시 셉니다.
        let speakers = EditorSpeakers(project, preferring: project.subtitleTracks.first { $0.id == match.trackID })
        let next = speakers.applying(names: choice.names, voices: choice.voices, tones: choice.tones, to: project)
        let isChanged = next != project
        if isChanged, !commitProject(next, rebuildComposition: false) {
            errorMessage = statusMessage
            return false
        }
        let names = speakers.names(choice.names)
        // 사용자가 이미 이름을 붙인 인물은 바꾸지 않습니다.
        let renamed = recognizedPeople.filter { person in
            choice.people[person.id].map { $0 != person.name } == true && PersonIndex.isAutomaticName(person.name)
        }
        if !renamed.isEmpty {
            pushPersonEditUndoSnapshot(actionLabel: String(localized: "화자와 맞추기"))
            for person in renamed { renamePerson(person.id, to: SpeakerLabelRewriter.sanitizedSpeakerName(choice.people[person.id] ?? person.name)) }
            savePersonScanVersion(isAutoSaved: true)
        }
        let count = speakers.speakers.count { names[$0.id] != $0.label }
        if isChanged { statusMessage = count > 0 ? String(localized: "화자 \(count)명의 이름과 목소리를 맞췄습니다. ⌘Z로 되돌릴 수 있습니다.")
            : String(localized: "화자의 더빙 목소리를 맞췄습니다. ⌘Z로 되돌릴 수 있습니다.") }
        return true
    }
}

/// 얼굴·목소리·받아쓰기 화자를 맞춰 인물 뱅크에 등록하는 창을 엽니다. 타임라인 막대, 자막 탭, 인물 탭, 더빙에서 같은 창을 씁니다.
struct EditorSpeakerMatchButton: View {
    let editor: VideoEditorModel
    var title: LocalizedStringKey = "인물 뱅크에 등록 (얼굴·목소리·화자)…"
    var fills = false
    var alignment: Alignment = .center
    /// 누를 수 없는 까닭을 버튼 아래에도 적습니다.
    var explains = false
    @State private var match: EditorSpeakerMatch?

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
                match = editor.speakerMatch()
            } label: {
                Label(title, systemImage: "person.crop.circle.badge.plus").frame(maxWidth: fills ? .infinity : nil, alignment: alignment)
            }
            .disabled(obstacle != nil)
            .help(obstacle ?? String(localized: "받아쓰기의 화자를 얼굴과 목소리에 맞춰 확인하고, 이름·얼굴·목소리를 인물 뱅크에 등록합니다"))
            if explains, let obstacle { Text(obstacle).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .sheet(item: $match) { match in
            SpeakerPeopleView(finder: SpeakerPeopleFinder(match.cast, people: match.people), match: match, registered: { count in
                editor.statusMessage = String(localized: "\(count)명의 얼굴과 목소리를 인물 뱅크에 등록했습니다.")
            }) { editor.applySpeakerMatch($0, match) }
        }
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
