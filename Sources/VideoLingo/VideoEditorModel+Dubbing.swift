import AppKit
import AVFoundation
import CryptoKit
import VideoLingoCore

extension SpeechVoice {
    var title: String {
        switch self {
        case .woman: String(localized: "여성")
        case .womanBright: String(localized: "여성 · 밝은")
        case .womanLow: String(localized: "여성 · 낮은")
        case .man: String(localized: "남성")
        case .manBright: String(localized: "남성 · 밝은")
        case .manLow: String(localized: "남성 · 낮은")
        }
    }
    /// 고르는 목록의 순서입니다.
    static let choices: [SpeechVoice] = [.woman, .womanBright, .womanLow, .man, .manBright, .manLow]
}

/// 고르기 전에 들어 보는 목소리입니다. 앱에 든 견본을 음성 서버와 같은 방법으로 바꿔 들려줍니다.
@MainActor @Observable
final class VoicePreview {
    static let shared = VoicePreview()
    private(set) var playing: SpeechVoice?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var run = 0

    func toggle(_ voice: SpeechVoice) {
        let wasPlaying = playing
        stop()
        guard wasPlaying != voice, let url = Bundle.main.url(forResource: "voice_\(voice.base.rawValue)", withExtension: "wav", subdirectory: "RemoteWorker"),
              let file = try? AVAudioFile(forReading: url) else { return }
        let engine = AVAudioEngine(), player = AVAudioPlayerNode(), pitch = AVAudioUnitTimePitch()
        pitch.pitch = Float(voice.cents)
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: file.processingFormat)
        engine.connect(pitch, to: engine.mainMixerNode, format: file.processingFormat)
        guard (try? engine.start()) != nil else { return }
        // 첫 문장 남짓이면 충분합니다.
        let rate = file.processingFormat.sampleRate, frames = AVAudioFrameCount(min(Double(file.length), rate * 5))
        player.scheduleSegment(file, startingFrame: 0, frameCount: frames, at: nil)
        player.play()
        self.engine = engine
        playing = voice
        let current = run
        Task {
            try? await Task.sleep(for: .seconds(Double(frames) / rate + 0.3))
            if run == current { stop() }
        }
    }

    func stop() {
        run += 1
        engine?.stop()
        engine = nil
        playing = nil
    }
}

extension VideoEditorModel {
    static let dubbingLanguages: Set<String> = ["ko", "en", "ja", "zh", "de", "fr", "ru", "pt", "es", "it"]

    /// 이 프로젝트의 더빙이 만들어지는 중이면 그 작업입니다.
    var dubbingItem: DubbingCenter.Item? { DubbingCenter.shared.item(project.id).flatMap { $0.isActive ? $0 : nil } }
    var dubClips: [AudioBGMTrack] { project.audioTracks.filter { $0.dub != nil } }

    func dubbingGain(at time: Double) -> Double {
        dubbingQuiet.isEmpty ? 1 : EditorDubbing.gain(at: time, quiet: dubbingQuiet, level: (project.dubbing ?? DubbingSettings()).originalVolume)
    }

    /// 정해 둔 목소리입니다. 고르지 않았으면 인물 뱅크에 등록한 목소리를 씁니다. 둘 다 없는 화자는 더빙을 만들 때 원본 목소리를 듣고 정합니다.
    func dubbingVoices(for speakers: [String]) -> [String: SpeechVoice] {
        (project.dubbing?.voices ?? [:]).filter { speakers.contains($0.key) }
            .merging(FaceBankManager.shared.bank.dubbingVoices(for: speakers)) { chosen, _ in chosen }
    }

    /// 원본 목소리를 듣고 남녀에 맞는 목소리를 정합니다. `again`이면 이미 정한 화자도 다시 정합니다.
    func matchDubbingVoices(again: Bool = false, then finish: @escaping @MainActor () -> Void = {}) {
        guard voiceMatching == nil, dubbingItem == nil, let track = dubbingCaptions else { return }
        let speakers = EditorDubbing.speakers(in: track.cues).map(\.name), projectID = project.id
        let asked = Set(speakers).subtracting(again ? [] : Array(dubbingVoices(for: speakers).keys))
        guard !asked.isEmpty else { return finish() }
        let cast = voiceCast(limit: 10)
        voiceMatching = 0
        voiceMatchTask = Task { [weak self] in
            let tones = if let cast { await VoiceCompare.tones(of: cast, among: asked, progress: { self?.voiceMatching = $0 }) } else { [String: VoiceTone]() }
            await FaceBankManager.shared.load()
            guard let self else { return }
            voiceMatching = nil
            guard !Task.isCancelled, project.id == projectID else { return }
            changeDubbing { settings in
                // 듣는 동안 직접 고른 목소리는 그대로 둡니다. 다시 정할 때는 듣기 시작할 때의 목소리만 지웁니다.
                let fixed = settings.voices.filter { !asked.contains($0.key) || !again }
                    .merging(FaceBankManager.shared.bank.dubbingVoices(for: speakers)) { chosen, _ in chosen }
                settings.voices = settings.voices.merging(EditorDubbing.voices(for: speakers, chosen: fixed, tones: tones)) { $1 }
                settings.tones = (settings.tones ?? [:]).filter { !asked.contains($0.key) }.merging(tones) { $1 }
            }
            finish()
        }
    }

    func stopMatchingVoices() { voiceMatchTask?.cancel() }

    /// 미리보기는 0.2초쯤마다 음량을 바꾸므로 조금 앞을 보고 원본을 미리 줄입니다.
    func upcomingDubbingGain(at time: Double) -> Double {
        dubbingQuiet.isEmpty ? 1 : min(dubbingGain(at: time), dubbingGain(at: time + 0.2))
    }

    /// 더빙이 읽을 자막입니다. 타임라인에서 고른 자막과 따로 정합니다.
    var dubbingCaptions: EditableSubtitleTrack? { EditorDubbing.track(in: project, selected: selectedTrackID) }

    func setDubbingReading(_ reading: DubbingReading) {
        changeDubbing { $0.reading = reading; $0.trackID = nil }
    }

    func setDubbingTrack(_ id: UUID?) {
        changeDubbing { $0.trackID = id }
    }

    private func changeDubbing(rebuild: Bool = false, _ change: (inout DubbingSettings) -> Void) {
        mutateProject(rebuildComposition: rebuild) {
            var settings = $0.dubbing ?? DubbingSettings()
            change(&settings)
            $0.dubbing = settings
        }
    }

    func setDubbingVoice(_ voice: SpeechVoice?, for speaker: String) {
        changeDubbing { $0.voices[speaker] = voice }
    }

    /// 타임라인의 자막 시각을 원본 파일의 시각으로 바꿔, 원본 목소리와 얼굴을 볼 수 있게 합니다.
    func voiceCast(limit: Int = 3) -> VoiceCast? {
        guard let track = dubbingCaptions else { return nil }
        let lines = EditorDubbing.lines(track.cues, range: nil, voices: [:]).map { DubbingLine(start: $0.start, end: $0.end, text: $0.text, speaker: $0.speaker) }
        let cast = VoiceCast(lines: lines, language: EditorDubbing.language(of: track), limit: limit, locate: sourceLocator())
        return cast.speakers.isEmpty ? nil : cast
    }

    /// 비교 창에서 같은 사람으로 확인한 화자들을 합칩니다. ⌘Z 한 번으로 되돌립니다.
    func mergeSpeakers(_ names: [String], into keep: String) -> VoiceCompare.Merged? {
        let before = project
        let next = EditorSpeakers(project, preferring: dubbingCaptions).merging(names, into: keep, in: project)
        guard next != before, commitProject(next, rebuildComposition: false), let cast = voiceCast() else { return nil }
        let after = project
        statusMessage = String(localized: "같은 인물을 ‘\(keep)’(으)로 합쳤습니다. ⌘Z로 되돌릴 수 있습니다.")
        return .init(cast: cast) { [weak self] in
            // 그사이 다른 편집을 했으면 엉뚱한 것을 되돌리지 않습니다.
            guard let self, project == after else { return nil }
            undo()
            return project == after ? nil : voiceCast()
        }
    }

    /// 타임라인의 대사를 원본 파일과 그 안의 시각으로 바꿉니다.
    func sourceLocator() -> (DubbingLine) -> (url: URL, start: Double, end: Double)? {
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        return { line in
            // 거꾸로 재생하거나 빠르기가 변하는 클립의 말은 비교하기 어려워 뺍니다.
            guard let place = placements.first(where: { $0.timelineStart <= line.start && line.start < $0.timelineEnd }),
                  !place.clip.isReversed, place.clip.speedCurve == nil, place.clip.freezeFrame == nil else { return nil }
            func source(_ time: Double) -> Double { place.clip.sourceStart + (time - place.timelineStart) * place.clip.playbackRate }
            return (place.clip.sourceURL, source(line.start), source(min(line.end, place.timelineEnd)))
        }
    }

    func setOriginalVolumeUnderDubbing(_ volume: Double) {
        changeDubbing(rebuild: !isUsingMPVEngine) { $0.originalVolume = volume }
        applyPreviewVolume()
    }

    /// 번역이나 원어 자막을 읽어 화자별 오디오 트랙에 한 줄씩 놓습니다. 구간을 주면 그 안만 바꿉니다.
    func makeDubbing(range: Range<Double>?) {
        guard dubbingItem == nil, voiceMatching == nil, let track = dubbingCaptions else { return }
        let speakers = EditorDubbing.speakers(in: track.cues).map(\.name), voices = dubbingVoices(for: speakers)
        guard voices.count == speakers.count else {
            matchDubbingVoices { [weak self] in self?.makeDubbing(range: range) }
            return
        }
        let lines = EditorDubbing.lines(track.cues, range: range, voices: voices).filter { $0.start < project.totalDuration }
        guard !lines.isEmpty else {
            errorMessage = String(localized: "더빙할 자막이 없습니다. 구간과 자막을 확인하세요.")
            return
        }
        let trackID = track.id
        speak(lines.map { ($0.text, $0.voice) }, language: EditorDubbing.language(of: track)) { [weak self] files, language in
            guard let self else { return "" }
            // 만드는 동안 자막을 고쳤으면 그 줄은 넣지 않습니다. 시각만 바뀌었으면 새 자리에 놓습니다.
            let cues = project.subtitleTracks.first { $0.id == trackID }?.cues ?? []
            let now = Dictionary(EditorDubbing.lines(cues, range: nil, voices: voices).map { ($0.cueID, $0) }) { first, _ in first }
            let made = zip(lines, files).compactMap { line, file -> EditorDubbing.Made? in
                guard let file, let current = now[line.cueID], current.text == line.text else { return nil }
                return .init(line: current, file: file.url, duration: file.duration)
            }
            guard !made.isEmpty else { return String(localized: "넣을 수 있는 더빙이 없습니다") }
            let before = project.audioTracks
            guard commitProject(EditorDubbing.placing(made, language: language, range: range, in: project), rebuildComposition: !isUsingMPVEngine) || project.audioTracks != before
            else { return String(localized: "잠긴 트랙이 있어 더빙을 넣지 못했습니다") }
            // 앞줄이 길어 들어갈 자리가 없던 줄도 빠진 것으로 셉니다.
            let old = Set(before.map(\.id)), added = dubClips.filter { !old.contains($0.id) }.count
            let missing = lines.count - added
            return missing == 0 ? String(localized: "더빙 \(added)줄을 오디오 트랙에 넣었습니다")
                : String(localized: "더빙 \(added)줄을 넣었습니다 · \(missing)줄은 만들지 못했거나, 자막이 바뀌었거나, 자리가 없었습니다")
        }
    }

    /// 한 줄을 다른 목소리로, 또는 고친 자막으로 다시 읽습니다.
    func remakeDubbing(_ clip: AudioBGMTrack, voice: SpeechVoice) {
        guard dubbingItem == nil, let dub = clip.dub else { return }
        let line = project.subtitleTracks.lazy
            .filter { $0.language == dub.language || $0.cues.contains { $0.id == dub.cueID } }
            .flatMap { EditorDubbing.lines($0.cues, range: nil, voices: [:]) }.first { $0.cueID == dub.cueID }
        let text = line?.text ?? dub.text
        speak([(text, voice)], language: dub.language) { [weak self] files, _ in
            guard let self else { return "" }
            guard let file = files.first ?? nil, project.audioTracks.contains(where: { $0.id == clip.id }) else { return String(localized: "넣을 수 있는 더빙이 없습니다") }
            commitProject(EditorDubbing.replacing(clip.id, with: file.url, duration: file.duration, voice: voice, text: text, in: project),
                          rebuildComposition: !isUsingMPVEngine)
            return String(localized: "한 줄을 다시 더빙했습니다")
        }
    }

    func removeDubbing(range: Range<Double>?) {
        commitProject(EditorDubbing.placing([], language: "", range: range, in: project), rebuildComposition: true)
        statusMessage = String(localized: "더빙을 지웠습니다. ⌘Z로 되돌릴 수 있습니다.")
    }

    func splitLegacyDubbing() {
        commitProject(EditorDubbing.splitting(project), rebuildComposition: true)
    }

    struct DubFile: Sendable { let url: URL; let duration: Double }

    /// 뒤에서 음성을 만들고, 다 되면 `finish`로 넘깁니다. 같은 글과 목소리는 전에 만든 파일을 다시 씁니다.
    private func speak(_ lines: [(text: String, voice: SpeechVoice)], language code: String,
                       finish: @escaping @MainActor ([DubFile?], String) -> String) {
        let language = String(code.lowercased().prefix(2)), projectID = project.id
        guard Self.dubbingLanguages.contains(language) else {
            errorMessage = String(localized: "이 자막의 언어(\(code))는 더빙할 수 없습니다. 다른 자막을 골라 주세요.")
            return
        }
        guard let video = primarySourceURL ?? project.clips.first?.sourceURL, let paths = try? AppPaths() else { return }
        let folder = paths.root.appending(path: "EditorDubbing/\(projectID.uuidString)", directoryHint: .isDirectory)
        let remote = DubbingServer.chosen == .remote, engine = remote ? SpeechEngine.chosen.cacheID + "|" : ""
        let asked = lines.map { line in
            let key = SHA256.hash(data: Data("\(engine)\(remote)|\(line.voice.rawValue)|\(language)|\(line.text)".utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            return SpeechLine(text: line.text, language: language, voice: line.voice, file: folder.appending(path: "line-\(key).\(remote ? "wav" : "m4a")"))
        }
        errorMessage = nil
        DubbingCenter.shared.enqueue(.init(
            id: projectID, video: video, options: ProcessingOptions(targetLanguages: [language]), paths: paths, lines: asked,
            onLines: { [weak self] in
                let files = await Task.detached(priority: .utility) {
                    var made: [URL: DubFile] = [:]
                    for url in Set(asked.map(\.file)) {
                        guard let length = try? await AVURLAsset(url: url).load(.duration).seconds, length.isFinite, length > 0.05 else { continue }
                        made[url] = DubFile(url: url, duration: length)
                    }
                    return asked.map { made[$0.file] }
                }.value
                guard let self, self.project.id == projectID else {
                    return String(localized: "편집 프로젝트가 바뀌어 넣지 않았습니다. 그 프로젝트에서 다시 만들면 바로 들어갑니다")
                }
                return finish(files, language)
            }, title: project.title))
    }

    func prepareDubPlayer(_ track: AudioBGMTrack) {
        let player = AVPlayer(url: track.sourceURL)
        player.currentItem?.audioTimePitchAlgorithm = .timeDomain
        player.automaticallyWaitsToMinimizeStalling = false
        player.seek(to: CMTime(seconds: track.sourceStart, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        audioPlayers[track.id] = player
    }
}
