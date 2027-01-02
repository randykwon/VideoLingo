import Foundation
import NaturalLanguage

/// 서비스에 맡기는 음성 한 줄입니다. 파일이 이미 있으면 다시 만들지 않습니다.
public struct SpeechLine: Codable, Sendable, Equatable {
    public let text: String
    public let language: String
    public let voice: SpeechVoice
    public let file: URL
    /// 같은 글을 다르게 다시 읽을 때의 번호입니다.
    public var take: Int?

    public init(text: String, language: String, voice: SpeechVoice, file: URL, take: Int? = nil) {
        self.take = take
        self.text = text
        self.language = language
        self.voice = voice
        self.file = file
    }
}

/// 타임라인의 오디오 클립이 더빙 한 줄임을 나타냅니다.
public struct DubClipInfo: Codable, Sendable, Equatable {
    public var cueID: UUID?
    public var text: String
    public var speaker: String?
    public var language: String
    public var voice: SpeechVoice
}

/// 더빙으로 읽을 말입니다.
public enum DubbingReading: String, Codable, Sendable, CaseIterable {
    case translation, original
}

/// 프로젝트에 저장하는 더빙 설정입니다.
public struct DubbingSettings: Codable, Sendable, Equatable {
    /// 화자 표시 → 목소리. 화자가 없는 줄은 빈 글자입니다.
    public var voices: [String: SpeechVoice]
    /// 더빙이 나오는 동안 원본 소리의 크기입니다.
    public var originalVolume: Double
    /// 고르지 않았으면 번역이 있을 때 번역을 읽습니다.
    public var reading: DubbingReading?
    /// 같은 말의 자막이 여럿일 때 고른 트랙입니다.
    public var trackID: UUID?
    /// 목소리를 자동으로 정할 때 원본에서 들은 화자의 목소리입니다.
    public var tones: [String: VoiceTone]?

    public init(voices: [String: SpeechVoice] = [:], originalVolume: Double = 0.12) {
        self.voices = voices
        self.originalVolume = min(1, max(0, originalVolume.isFinite ? originalVolume : 0.12))
    }
}

/// 편집 자막을 읽은 음성을 화자별 오디오 트랙의 클립으로 놓습니다.
public enum EditorDubbing {
    public struct Line: Sendable, Equatable {
        public let cueID: UUID
        public let start: Double
        public let end: Double
        public let text: String
        public let speaker: String?
        public let voice: SpeechVoice
    }

    public struct Made: Sendable {
        public let line: Line
        public let file: URL
        public let duration: Double

        public init(line: Line, file: URL, duration: Double) {
            self.line = line
            self.file = file
            self.duration = duration
        }
    }

    // MARK: 읽을 자막

    /// 원어를 받아쓴 자막과 번역한 자막을 나눕니다. 이름을 바꿨거나 불러온 자막은 언어로 가립니다.
    public static func tracks(_ reading: DubbingReading, in project: VideoEditProject) -> [EditableSubtitleTrack] {
        let filled = project.subtitleTracks.filter { !$0.cues.isEmpty }
        func marked(_ track: EditableSubtitleTrack) -> DubbingReading? {
            if track.name.contains("번역") { return .translation }
            return track.name.contains("원문") || track.name.contains("STT") || track.cues.contains { $0.speech != nil } ? .original : nil
        }
        let spoken = Set(filled.filter { marked($0) == .original }.map(language))
        return filled.filter { (marked($0) ?? (spoken.contains(language(of: $0)) ? .original : .translation)) == reading }
    }

    /// 고른 말의 자막이 없으면 있는 쪽을 읽습니다.
    public static func reading(in project: VideoEditProject) -> DubbingReading {
        let chosen = project.dubbing?.reading ?? .translation
        return tracks(chosen, in: project).isEmpty ? (chosen == .translation ? .original : .translation) : chosen
    }

    /// 실제로 읽을 자막입니다. 타임라인에서 다른 말의 자막을 눌러도 읽을 말은 바뀌지 않습니다.
    public static func track(in project: VideoEditProject, selected: UUID?) -> EditableSubtitleTrack? {
        let choices = tracks(reading(in: project), in: project)
        return choices.first { $0.id == project.dubbing?.trackID } ?? choices.first { $0.id == selected } ?? choices.first
    }

    /// 두 글자 언어 부호입니다. 언어를 모르는 자막(`auto`)은 글을 보고 정합니다.
    public static func language(of track: EditableSubtitleTrack) -> String {
        let code = track.language.lowercased()
        guard code.isEmpty || code == "auto" || code == "und" else { return String(code.prefix(2)) }
        let labels = labels(in: track.cues), recognizer = NLLanguageRecognizer()
        recognizer.processString(track.cues.prefix(60).map { DubbingPlan.spokenText($0.text, labels: labels) }.joined(separator: "\n"))
        return recognizer.dominantLanguage.map { String($0.rawValue.prefix(2)) } ?? code
    }

    // MARK: 화자

    /// 글 앞의 `[화자 1]`이나 거의 모든 줄에 붙은 `[이름]`만 화자로 봅니다. `[웃음]` 같은 소리 설명은 아닙니다.
    public static func labels(in cues: [EditableSubtitleCue]) -> Set<String> {
        let leading = cues.compactMap { SpeakerLines.leadingLabel($0.text) }
        var labels = Set(leading.filter(SpeakerLines.isGeneric))
        if cues.count >= 2, Double(leading.count) >= Double(cues.count) * 0.9 { labels.formUnion(leading) }
        return labels.union(cues.compactMap { named($0.speaker) })
    }

    private static func named(_ speaker: String?) -> String? {
        guard let name = speaker?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        return SpeakerLines.leadingLabel(name) ?? name
    }

    static func speaker(of cue: EditableSubtitleCue, _ labels: Set<String>) -> String? {
        named(cue.speaker) ?? SpeakerLines.leadingLabel(cue.text).flatMap { labels.contains($0) ? $0 : nil }
    }

    /// 화자와 읽을 줄 수입니다. 화자가 없는 줄은 이름이 빈 글자입니다.
    public static func speakers(in cues: [EditableSubtitleCue], range: Range<Double>? = nil) -> [(name: String, lines: Int)] {
        let counts = Dictionary(lines(cues, range: range, voices: [:]).map { ($0.speaker ?? "", 1) }, uniquingKeysWith: +)
        return SpeakerLines.sorted(Set(counts.keys)).map { ($0, counts[$0] ?? 0) }
    }

    /// 대사에서 부르는 말로 안 화자마다의 성별입니다.
    public static func genders(of speakers: [String], in text: String) -> [String: SpeakerCard.Gender] {
        speakers.reduce(into: [:]) { $0[$1] = SpeakerCard.gender(called: $1, in: text) }
    }

    /// 아직 고르지 않은 화자에게 목소리를 줍니다. 원본 목소리를 들어 봤으면 남녀를 맞추고 그 안에서 겹치지 않게 합니다.
    /// 듣지 못한 화자는 남은 목소리를 차례로 받습니다. `genders`는 부르는 말로 안 성별이고, 들떠서 높아진 목소리보다 믿을 만해 먼저 봅니다.
    public static func voices(for speakers: [String], chosen: [String: SpeechVoice], tones: [String: VoiceTone] = [:], genders: [String: SpeakerCard.Gender] = [:], among available: [SpeechVoice] = SpeechVoice.standard) -> [String: SpeechVoice] {
        var result = chosen.filter { speakers.contains($0.key) }
        for speaker in speakers where result[speaker] == nil {
            let called = genders[speaker]
            guard let tone = tones[speaker] ?? called.map({ VoiceTone(pitch: $0 == .male ? 120 : 210) }) else { continue }
            let isWoman = called.map { $0 == .female } ?? !tone.isLow
            let fitting = available.filter { $0.isWoman == isWoman }
            // 목소리가 모자라면 적게 쓴 목소리부터 나눠 써, 여럿이 한 목소리로 들리지 않게 합니다.
            let used = Dictionary(result.values.map { ($0, 1) }, uniquingKeysWith: +), least = fitting.map { used[$0] ?? 0 }.min()
            result[speaker] = fitting.filter { (used[$0] ?? 0) == least }.min { abs(log2($0.pitch / tone.pitch)) < abs(log2($1.pitch / tone.pitch)) }
        }
        var free = available.filter { !result.values.contains($0) }
        for speaker in speakers where result[speaker] == nil {
            if free.isEmpty { free = available.isEmpty ? SpeechVoice.standard : available }
            result[speaker] = free.removeFirst()
        }
        return result
    }

    // MARK: 줄

    /// 구간을 정하면 절반 넘게 그 안에 있는 자막만 고릅니다.
    public static func lines(_ cues: [EditableSubtitleCue], range: Range<Double>?, voices: [String: SpeechVoice]) -> [Line] {
        let labels = labels(in: cues)
        return cues.compactMap { cue -> Line? in
            if let range {
                let inside = min(cue.endTime, range.upperBound) - max(cue.startTime, range.lowerBound)
                guard inside > 0, inside >= (cue.endTime - cue.startTime) / 2 else { return nil }
            }
            let text = DubbingPlan.spokenText(cue.text.replacingOccurrences(of: "\n", with: " "), labels: labels)
            guard !text.isEmpty else { return nil }
            let speaker = speaker(of: cue, labels)
            return Line(cueID: cue.id, start: cue.startTime, end: cue.endTime, text: text, speaker: speaker, voice: voices[speaker ?? ""] ?? .woman)
        }.sorted { $0.start < $1.start }
    }

    // MARK: 타임라인

    /// 구간 안의 옛 더빙을 새 음성으로 바꿉니다. 구간 밖의 더빙과 다른 오디오는 건드리지 않고 겹치지도 않게 합니다.
    public static func placing(_ made: [Made], language: String, range: Range<Double>?, in project: VideoEditProject) -> VideoEditProject {
        let cues = Set(made.map(\.line.cueID))
        func replaced(_ clip: AudioBGMTrack) -> Bool {
            guard let dub = clip.dub else { return false }
            guard let range else { return true }
            return dub.cueID.map(cues.contains) == true || range.contains(clip.timelineStart)
        }
        var next = project
        next.audioTracks.removeAll(where: replaced)
        let kept = next.audioTracks.filter { $0.dub != nil }
        let first = made.map(\.line.start).min() ?? 0
        let floor = kept.filter { $0.timelineStart < first }.map(\.timelineEnd).max() ?? 0
        let ceiling = kept.map(\.timelineStart).filter { $0 >= first }.min() ?? .infinity
        let total = min(project.totalDuration, ceiling)
        let lines = made.map { DubbingLine(start: max($0.line.start, floor), end: $0.line.end, text: $0.line.text) }
        var lanes: [String: UUID] = [:]
        for clip in kept { lanes[clip.dub?.speaker ?? ""] = lanes[clip.dub?.speaker ?? ""] ?? clip.lane }
        for place in DubbingPlan.place(lines, durations: made.map(\.duration), total: total) {
            let item = made[place.line], line = item.line, key = line.speaker ?? ""
            var clip = clip(item.file, duration: item.duration, start: place.start, info: DubClipInfo(
                cueID: line.cueID, text: line.text, speaker: line.speaker, language: language, voice: line.voice))
            clip.segment = AudioSourceRange(start: 0, end: min(item.duration, place.duration * place.speed), rate: place.speed,
                                            detachedID: nil, originallyMuted: false)
            let lane = lanes[key] ?? UUID()
            clip.laneID = lane
            // 사용자가 옮겨 둔 클립과 겹치면 새 트랙에 놓습니다.
            if !EditTimelineEngine.isFree(clip, among: next.audioTracks.filter { $0.lane == lane }) { clip.laneID = UUID() }
            lanes[key] = clip.lane
            next.audioTracks.append(clip)
        }
        next.updatedAt = .now
        return next
    }

    /// 타임라인에 놓인 더빙 한 줄입니다. 둘로 자른 클립은 한 줄로 봅니다.
    public struct Placed: Sendable, Equatable {
        public let clips: [UUID]
        /// 자막을 고쳤으면 고친 글이고, 화자를 바꿨으면 바꾼 화자입니다.
        public let text: String
        public let speaker: String
        public let language: String
        public let voice: SpeechVoice
        public let file: URL
    }

    /// 만들어 둔 더빙을 지금 자막의 화자와 글로 봅니다.
    public static func placed(in project: VideoEditProject, range: Range<Double>? = nil) -> [Placed] {
        let clips = project.audioTracks.filter { $0.dub != nil }.sorted { $0.timelineStart < $1.timelineStart }
        guard !clips.isEmpty else { return [] }
        let tracks = project.subtitleTracks.map { (code: language(of: $0), lines: lines($0.cues, range: nil, voices: [:])) }
        let byID = Dictionary(tracks.flatMap(\.lines).map { ($0.cueID, $0) }) { first, _ in first }
        var groups: [[AudioBGMTrack]] = []
        for clip in clips {
            // 복사한 클립은 같은 곳부터 다시 읽지만, 자른 클립은 앞 조각이 끝난 곳부터 이어집니다.
            let front = groups.lastIndex { group in
                guard let last = group.last, last.dub?.cueID == clip.dub?.cueID, last.sourcePath == clip.sourcePath,
                      let end = last.segment?.end, let start = clip.segment?.start else { return false }
                return start >= end - 0.01
            }
            if let front { groups[front].append(clip) } else { groups.append([clip]) }
        }
        return groups.compactMap { group in
            guard let first = group.first, let dub = first.dub, range?.contains(first.timelineStart) != false else { return nil }
            // 컷 편집으로 자막이 새로 만들어졌으면 같은 자리에서 같은 말을 찾습니다.
            let line = dub.cueID.flatMap { byID[$0] } ?? tracks.lazy.filter { $0.code == dub.language }.flatMap(\.lines)
                .first { $0.start - 0.05 <= first.timelineStart && first.timelineStart < $0.end && $0.text == dub.text }
            return Placed(clips: group.map(\.id), text: line?.text ?? dub.text, speaker: (line == nil ? dub.speaker : line?.speaker) ?? "",
                          language: dub.language, voice: dub.voice, file: first.sourceURL)
        }
    }

    /// 여러 줄을 다시 만든 음성으로 바꿉니다. 자리와 음량, 다른 화자의 더빙은 그대로 둡니다.
    public static func remaking(_ made: [(line: Placed, file: URL, duration: Double, voice: SpeechVoice)], in project: VideoEditProject) -> VideoEditProject {
        var next = project
        let pieces = Set(made.flatMap { $0.line.clips.dropFirst() })
        next.audioTracks.removeAll { pieces.contains($0.id) }
        for item in made {
            guard let id = item.line.clips.first else { continue }
            next = replacing(id, with: item.file, duration: item.duration, voice: item.voice, text: item.line.text, in: next)
            if let index = next.audioTracks.firstIndex(where: { $0.id == id }), var dub = next.audioTracks[index].dub {
                dub.speaker = item.line.speaker.isEmpty ? nil : item.line.speaker
                next.audioTracks[index].dub = dub
                next.audioTracks[index].displayName = name(dub)
            }
        }
        next.updatedAt = .now
        return next
    }

    /// 한 줄만 다시 만든 음성으로 바꿉니다. 자리와 음량은 그대로 둡니다.
    public static func replacing(_ id: UUID, with file: URL, duration: Double, voice: SpeechVoice, text: String, in project: VideoEditProject) -> VideoEditProject {
        guard let old = project.audioTracks.first(where: { $0.id == id }), var dub = old.dub else { return project }
        dub.voice = voice
        dub.text = text
        // 길어져도 같은 트랙의 다음 클립이나 다른 화자의 다음 말과 겹치지 않게 합니다. 원래 겹쳐 있던 말은 그대로 둡니다.
        let following = project.audioTracks.filter {
            $0.id != id && $0.timelineStart > old.timelineStart && ($0.lane == old.lane || ($0.dub != nil && $0.timelineStart >= old.timelineEnd - 0.05))
        }.map(\.timelineStart).min()
        let room = min(following ?? .infinity, project.totalDuration) - old.timelineStart
        let rate = room > 0 ? min(DubbingPlan.maximumSpeed, max(1, duration / room)) : 1
        return EditTimelineEngine.updateAudio(in: project, id: id) {
            $0.sourcePath = file.path(percentEncoded: false)
            $0.sourceDuration = max(0.2, duration)
            $0.displayName = name(dub)
            $0.segment = AudioSourceRange(start: 0, end: min(duration, room * rate), rate: rate, detachedID: nil, originallyMuted: false)
            $0.dub = dub
        }
    }

    /// 예전 방식의 한 덩어리 더빙을 옮기고 자를 수 있는 클립으로 풉니다.
    public static func splitting(_ project: VideoEditProject) -> VideoEditProject {
        guard let track = project.dubbingTrack else { return project }
        var next = project
        let lane = UUID()
        next.audioTracks += track.segments.map { segment in
            var clip = clip(segment.audioURL, duration: segment.duration, start: segment.timelineStart, info: DubClipInfo(
                cueID: segment.sourceCueID, text: segment.text, speaker: nil, language: track.language, voice: .woman))
            clip.volume = min(1, track.volume)
            clip.isMuted = track.isMuted
            clip.laneID = lane
            return clip
        }
        var settings = project.dubbing ?? DubbingSettings()
        settings.originalVolume = track.muteOriginalDuringDub ? 0 : track.originalAudioDuckingFactor
        next.dubbing = settings
        next.dubbingTrack = nil
        next.updatedAt = .now
        return next
    }

    private static func name(_ dub: DubClipInfo) -> String {
        (dub.speaker.map { "\($0) · " } ?? "") + String(dub.text.prefix(40))
    }

    private static func clip(_ file: URL, duration: Double, start: Double, info: DubClipInfo) -> AudioBGMTrack {
        var clip = AudioBGMTrack(sourcePath: file.path(percentEncoded: false), displayName: name(info), sourceDuration: duration,
                                 timelineStart: start, volume: 1, isLooping: false, fadeInDuration: 0, fadeOutDuration: 0, duckDuringSubtitles: false)
        clip.segment = AudioSourceRange(start: 0, end: duration, rate: 1, detachedID: nil, originallyMuted: false)
        clip.dub = info
        return clip
    }

    // MARK: 원본 소리 줄이기

    static let fade = 0.12

    /// 더빙이 들리거나 더빙한 원래 말이 나오는 구간입니다. 더빙이 먼저 끝나도 원래 말끝이 들리지 않습니다.
    /// 짧은 틈은 이어서 소리가 오르내리지 않게 합니다.
    public static func quietRanges(in project: VideoEditProject) -> [Range<Double>] {
        let clips = project.mixTracks.filter { $0.dub != nil && !$0.isMuted && $0.volume > 0.001 && $0.effectiveDuration > 0 }
        guard !clips.isEmpty else { return [] }
        let cues = project.subtitleTracks.flatMap(\.cues)
        let byID = Dictionary(cues.map { ($0.id, $0) }) { first, _ in first }
        let heard = clips.flatMap { clip -> [Range<Double>] in
            let voice = clip.timelineStart..<clip.timelineEnd
            // 컷 편집으로 자막이 새로 만들어졌으면 같은 자리의 자막을 봅니다.
            let cue = clip.dub?.cueID.flatMap { byID[$0] }
                ?? cues.first { $0.startTime - 0.05 <= clip.timelineStart && clip.timelineStart < $0.endTime }
            guard let cue, cue.endTime > cue.startTime else { return [voice] }
            return [voice, cue.startTime..<cue.endTime]
        }.sorted { $0.lowerBound < $1.lowerBound }
        return heard.reduce(into: []) { result, range in
            if let last = result.last, range.lowerBound - last.upperBound < 0.8 {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { result.append(range) }
        }
    }

    /// 이 시각의 원본 소리 배율입니다.
    public static func gain(at time: Double, quiet: [Range<Double>], level: Double) -> Double {
        // 시작이 `time + fade`보다 앞선 마지막 구간만 보면 됩니다.
        var low = 0, high = quiet.count
        while low < high {
            let middle = (low + high) / 2
            if quiet[middle].lowerBound - fade < time { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return 1 }
        let range = quiet[low - 1]
        if time < range.lowerBound { return 1 - (1 - level) * (time - range.lowerBound + fade) / fade }
        if time <= range.upperBound { return level }
        return min(1, level + (1 - level) * (time - range.upperBound) / (fade * 2))
    }

    /// `gain`이 꺾이는 시각들입니다. 사이는 직선입니다.
    public static func turns(_ quiet: [Range<Double>], from start: Double, to end: Double) -> [Double] {
        let inside = quiet.flatMap { [$0.lowerBound - fade, $0.lowerBound, $0.upperBound, $0.upperBound + fade * 2] }.filter { $0 > start && $0 < end }
        return [start] + inside.sorted() + [end]
    }
}
