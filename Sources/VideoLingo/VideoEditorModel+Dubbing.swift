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
        case .womanYoung: String(localized: "여성 · 20대 발랄한")
        case .womanClear: String(localized: "여성 · 또렷한 아나운서")
        case .womanHusky: String(localized: "여성 · 허스키한")
        case .womanMature: String(localized: "여성 · 50대 차분한")
        case .womanElder: String(localized: "여성 · 70대 어르신")
        case .manYoung: String(localized: "남성 · 20대 활기찬")
        case .manSoft: String(localized: "남성 · 부드러운")
        case .manClear: String(localized: "남성 · 또렷한 아나운서")
        case .manDeep: String(localized: "남성 · 50대 굵은")
        case .manElder: String(localized: "남성 · 70대 어르신")
        }
    }
    /// 지금 고를 수 있는 목소리입니다. 여성, 남성 순서입니다.
    @MainActor static var choices: [SpeechVoice] { women + men }
    @MainActor static var women: [SpeechVoice] { [.woman, .womanBright, .womanLow] + MadeVoices.shared.ready.filter(\.isWoman) }
    @MainActor static var men: [SpeechVoice] { [.man, .manBright, .manLow] + MadeVoices.shared.ready.filter { !$0.isWoman } }

    /// 목소리의 견본입니다. 워커가 만든 목소리는 받아 둔 것이 있을 때만 있습니다.
    var sample: URL? {
        if isMade { return MadeVoices.file(self).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } }
        return Bundle.main.url(forResource: "voice_\(base.rawValue)", withExtension: "wav", subdirectory: "RemoteWorker")
    }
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
        guard wasPlaying != voice, let url = voice.sample,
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
            let genders = EditorDubbing.genders(of: speakers, in: project.subtitleTracks.flatMap(\.cues).map(\.text).joined(separator: "\n"))
            changeDubbing { settings in
                // 듣는 동안 직접 고른 목소리는 그대로 둡니다. 다시 정할 때는 듣기 시작할 때의 목소리만 지웁니다.
                let fixed = settings.voices.filter { !asked.contains($0.key) || !again }
                    .merging(FaceBankManager.shared.bank.dubbingVoices(for: speakers)) { chosen, _ in chosen }
                settings.voices = settings.voices.merging(EditorDubbing.voices(for: speakers, chosen: fixed, tones: tones, genders: genders, among: SpeechVoice.choices)) { $1 }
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
        let trackID = track.id, language = String(EditorDubbing.language(of: track).lowercased().prefix(2))
        // 일부 화자만 다시 만든 음성은 전체를 다시 만들 때도 그대로 씁니다.
        let current = Dictionary(dubClips.compactMap { clip in clip.dub?.cueID.map { ($0, clip.sourceURL) } }) { first, _ in first }
        speak(lines.map { Spoken(text: $0.text, voice: $0.voice, language: language, current: current[$0.cueID]) }) { [weak self] files in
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
        speak([Spoken(text: text, voice: voice, language: dub.language, current: clip.sourceURL, again: "")]) { [weak self] files in
            guard let self else { return "" }
            guard let file = files.first ?? nil, project.audioTracks.contains(where: { $0.id == clip.id }) else { return String(localized: "넣을 수 있는 더빙이 없습니다") }
            commitProject(EditorDubbing.replacing(clip.id, with: file.url, duration: file.duration, voice: voice, text: text, in: project),
                          rebuildComposition: !isUsingMPVEngine)
            return String(localized: "한 줄을 다시 더빙했습니다")
        }
    }

    /// 고른 화자의 만들어 둔 더빙만 다시 읽습니다. 목소리가 그대로면 같은 목소리로 다르게 읽습니다. 자리와 음량, 다른 화자는 그대로 둡니다.
    func remakeDubbing(speakers: [String: SpeechVoice], range: Range<Double>? = nil) {
        guard dubbingItem == nil, voiceMatching == nil else { return }
        let lines = EditorDubbing.placed(in: project, range: range).filter { speakers[$0.speaker] != nil }
        guard !lines.isEmpty else {
            errorMessage = String(localized: "다시 만들 더빙이 없습니다. 화자와 구간을 확인하세요.")
            return
        }
        speak(lines.map { Spoken(text: $0.text, voice: speakers[$0.speaker] ?? $0.voice, language: $0.language, current: $0.file, again: $0.speaker) }) { [weak self] files in
            guard let self else { return "" }
            // 만드는 동안 지웠거나 자막을 고친 줄은 건드리지 않습니다.
            let now = Dictionary(EditorDubbing.placed(in: project).compactMap { line in line.clips.first.map { ($0, line) } }) { first, _ in first }
            let made = zip(lines, files).compactMap { line, file -> (line: EditorDubbing.Placed, file: URL, duration: Double, voice: SpeechVoice)? in
                guard let file, let voice = speakers[line.speaker], let current = line.clips.first.flatMap({ now[$0] }),
                      current.text == line.text, current.speaker == line.speaker else { return nil }
                return (current, file.url, file.duration, voice)
            }
            guard !made.isEmpty else { return String(localized: "넣을 수 있는 더빙이 없습니다") }
            var next = EditorDubbing.remaking(made, in: project)
            var settings = next.dubbing ?? DubbingSettings()
            settings.voices.merge(speakers) { $1 }
            next.dubbing = settings
            guard commitProject(next, rebuildComposition: !isUsingMPVEngine) else { return String(localized: "잠긴 트랙이 있어 더빙을 넣지 못했습니다") }
            let missing = lines.count - made.count
            return missing == 0 ? String(localized: "화자 \(speakers.count)명의 더빙 \(made.count)줄을 다시 만들었습니다")
                : String(localized: "더빙 \(made.count)줄을 다시 만들었습니다 · \(missing)줄은 만들지 못했거나 그사이 바뀌어 전 음성을 그대로 두었습니다")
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

    struct Spoken {
        let text: String
        let voice: SpeechVoice
        let language: String
        /// 지금 타임라인에 있는 음성입니다.
        var current: URL?
        /// 글과 목소리가 그대로여도 다시 읽습니다. 값이 같은 줄은 함께 다시 읽습니다.
        var again: String?
    }

    /// 줄마다 쓸 음성 파일과 읽기 번호를 정합니다.
    static func speechFiles(_ lines: [Spoken], base: (Spoken) -> URL, exists: (URL) -> Bool) -> [SpeechLine] {
        let places = lines.map { line in (line: line, base: base(line)) }
        let now = places.map { place in place.line.current.flatMap { SpeechTake.take(of: $0, from: place.base) } }
        var fresh: [String: [(base: URL, take: Int)]] = [:]
        for (place, take) in zip(places, now) { if let group = place.line.again, let take { fresh[group, default: []].append((place.base, take)) } }
        let takes = fresh.mapValues { SpeechTake.next(for: $0, exists: exists) }
        return zip(places, now).map { place, now in
            var take = 0
            if let now {
                if let group = place.line.again { take = takes[group] ?? 0 }
                else if exists(SpeechTake.file(place.base, take: now)) { take = now }
            }
            return SpeechLine(text: place.line.text, language: place.line.language, voice: place.line.voice,
                              file: SpeechTake.file(place.base, take: take), take: take == 0 ? nil : take)
        }
    }

    /// 뒤에서 음성을 만들고, 다 되면 `finish`로 넘깁니다. 같은 글과 목소리는 전에 만든 파일을 다시 씁니다.
    private func speak(_ lines: [Spoken], finish: @escaping @MainActor ([DubFile?]) -> String) {
        let projectID = project.id
        if let code = lines.map(\.language).first(where: { !Self.dubbingLanguages.contains($0) }) {
            errorMessage = String(localized: "이 자막의 언어(\(code))는 더빙할 수 없습니다. 다른 자막을 골라 주세요.")
            return
        }
        guard let video = primarySourceURL ?? project.clips.first?.sourceURL, let paths = try? AppPaths() else { return }
        let folder = paths.root.appending(path: "EditorDubbing/\(projectID.uuidString)", directoryHint: .isDirectory)
        let remote = DubbingServer.chosen == .remote, engine = remote ? SpeechEngine.chosen.cacheID + "|" : ""
        let asked = Self.speechFiles(lines, base: { line in
            let key = SHA256.hash(data: Data("\(engine)\(remote)|\(line.voice.rawValue)|\(line.language)|\(line.text)".utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
            return folder.appending(path: "line-\(key).\(remote ? "wav" : "m4a")")
        }, exists: { FileManager.default.fileExists(atPath: $0.path) })
        errorMessage = nil
        DubbingCenter.shared.enqueue(.init(
            id: projectID, video: video, options: ProcessingOptions(targetLanguages: Array(Set(lines.map(\.language))).sorted()), paths: paths, lines: asked,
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
                return finish(files)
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
