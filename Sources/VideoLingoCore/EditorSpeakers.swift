import Foundation

/// 편집 자막의 화자를 원본 목소리, 얼굴로 찾은 인물과 맞춥니다.
/// 화자 번호는 영상마다 따로 매기므로, 여러 영상에 같은 번호가 있으면 서로 다른 사람으로 봅니다.
public struct EditorSpeakers: Sendable {
    /// 화자 한 명입니다. `id`는 목록에 보이는 이름이기도 합니다.
    public struct Speaker: Sendable, Equatable, Identifiable {
        public let id: String
        /// 자막에 붙어 있는 표시입니다.
        public let label: String
        /// 같은 번호가 여러 영상에 있을 때만 어느 영상의 화자인지 나타냅니다.
        public let source: String?
        public let lines: Int
    }

    public let speakers: [Speaker]
    /// 화자를 살펴볼 자막입니다.
    public let track: EditableSubtitleTrack?
    private let placements: [TimelineClipPlacement]
    private let shared: Set<String>
    private let titles: [String: String]

    /// 읽을 자막에 화자가 없으면 화자가 가장 많이 붙은 자막을 씁니다.
    public init(_ project: VideoEditProject, preferring preferred: EditableSubtitleTrack? = nil) {
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        var sources: [String: Set<String>] = [:], order: [String] = [], counts: [UUID: Int] = [:]
        for clip in project.clips where !order.contains(clip.sourcePath) { order.append(clip.sourcePath) }
        for track in project.subtitleTracks {
            let labels = EditorDubbing.labels(in: track.cues)
            for cue in track.cues {
                guard let label = EditorDubbing.speaker(of: cue, labels) else { continue }
                counts[track.id, default: 0] += 1
                if SpeakerLines.isGeneric(label), let path = Self.source(of: cue, placements) { sources[label, default: []].insert(path) }
            }
        }
        shared = Set(sources.filter { $0.value.count > 1 }.keys)
        var titles: [String: String] = [:]
        for path in order {
            let name = URL(filePath: path).lastPathComponent, used = Set(titles.values)
            titles[path] = used.contains(name) ? (2...).lazy.map { "\(name) (\($0))" }.first { !used.contains($0) } : name
        }
        self.titles = titles
        self.placements = placements
        if let preferred, counts[preferred.id] != nil { track = preferred } else {
            track = project.subtitleTracks.filter { counts[$0.id] != nil }.max { counts[$0.id]! < counts[$1.id]! }
        }
        var found: [String: Speaker] = [:]
        if let track {
            let labels = EditorDubbing.labels(in: track.cues)
            for cue in track.cues {
                guard let label = EditorDubbing.speaker(of: cue, labels) else { continue }
                let path = shared.contains(label) ? Self.source(of: cue, placements) : nil
                let id = Self.id(label, path.flatMap { titles[$0] })
                found[id] = Speaker(id: id, label: label, source: path, lines: (found[id]?.lines ?? 0) + 1)
            }
        }
        speakers = SpeakerLines.sorted(Set(found.keys)).compactMap { found[$0] }
    }

    private static func id(_ label: String, _ title: String?) -> String { title.map { "\(label) · \($0)" } ?? label }

    private static func source(of cue: EditableSubtitleCue, _ placements: [TimelineClipPlacement]) -> String? {
        let middle = (cue.startTime + cue.endTime) / 2
        return placements.first { $0.timelineStart <= middle && middle < $0.timelineEnd }?.clip.sourcePath
    }

    func source(of cue: EditableSubtitleCue) -> String? { Self.source(of: cue, placements) }

    private func id(_ label: String, at cue: EditableSubtitleCue) -> String {
        Self.id(label, shared.contains(label) ? Self.source(of: cue, placements).flatMap { titles[$0] } : nil)
    }

    /// 얼굴과 목소리를 살펴볼 대사입니다. `speaker`는 화자의 `id`입니다.
    public var lines: [DubbingLine] { cues.map(\.line) }

    /// 대사와 그 자막 줄의 번호입니다.
    public var cues: [(id: UUID, line: DubbingLine)] {
        guard let track else { return [] }
        let labels = EditorDubbing.labels(in: track.cues)
        return track.cues.compactMap { cue in
            guard let label = EditorDubbing.speaker(of: cue, labels) else { return nil }
            let text = DubbingPlan.spokenText(cue.text.replacingOccurrences(of: "\n", with: " "), labels: labels)
            return text.isEmpty ? nil : (cue.id, DubbingLine(start: cue.startTime, end: cue.endTime, text: text, speaker: id(label, at: cue)))
        }
    }

    /// 붙일 이름입니다. 이름을 주지 않은 같은 번호의 다른 사람에게는 새 번호를 줍니다.
    public func names(_ chosen: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (id, raw) in chosen {
            let name = SpeakerLabelRewriter.sanitizedSpeakerName(raw.replacingOccurrences(of: "\n", with: " "))
            if !name.isEmpty, name.count <= 40 { result[id] = name }
        }
        var used = Set(result.values).union(speakers.filter { !shared.contains($0.label) }.map(\.label))
        let labels = Set(speakers.map(\.label))
        var number = 1
        for speaker in speakers where result[speaker.id] == nil {
            if !shared.contains(speaker.label) { result[speaker.id] = speaker.label; continue }
            var name = speaker.label
            while used.contains(name) || (name != speaker.label && labels.contains(name)) { name = "화자 \(number)"; number += 1 }
            used.insert(name)
            result[speaker.id] = name
        }
        return result
    }

    /// 이름과 목소리를 모든 자막 트랙, 만들어 둔 더빙, 장면 색인에 한 번에 적용합니다. 자막의 글과 시각은 바꾸지 않습니다.
    /// `voices`를 주면 거기 없는 화자는 자동으로 돌아갑니다. 주지 않으면 전에 고른 목소리가 이름을 따라갑니다.
    public func applying(names chosen: [String: String], voices: [String: SpeechVoice]? = nil, tones: [String: VoiceTone] = [:], to project: VideoEditProject) -> VideoEditProject {
        let names = names(chosen)
        var next = project, cueNames: [UUID: String] = [:]
        for t in next.subtitleTracks.indices {
            let labels = EditorDubbing.labels(in: next.subtitleTracks[t].cues)
            for c in next.subtitleTracks[t].cues.indices {
                let cue = next.subtitleTracks[t].cues[c]
                guard let label = EditorDubbing.speaker(of: cue, labels), let name = names[id(label, at: cue)] else { continue }
                cueNames[cue.id] = name
                guard name != label else { continue }
                next.subtitleTracks[t].cues[c].speaker = name
                if let written = SpeakerLines.leadingLabel(cue.text), written == label, let close = cue.text.firstIndex(of: "]") {
                    next.subtitleTracks[t].cues[c].text = "[\(name)]" + cue.text[cue.text.index(after: close)...]
                }
            }
        }
        // 같은 번호가 여럿이 아니면 표시만으로 누구인지 압니다.
        let plain = Dictionary(speakers.filter { $0.source == nil }.compactMap { s in names[s.id].map { (s.label, $0) } }) { first, _ in first }
        for i in next.audioTracks.indices {
            guard let dub = next.audioTracks[i].dub, let old = dub.speaker else { continue }
            if let name = dub.cueID.flatMap({ cueNames[$0] }) ?? plain[old], name != old { next.audioTracks[i].dub?.speaker = name }
        }
        if var index = next.footageIndex {
            for i in index.cards.indices {
                guard let old = index.cards[i].speaker else { continue }
                let title = titles[index.cards[i].sourcePath]
                var seen = Set<String>()
                let new = old.components(separatedBy: ", ").map { names[Self.id($0, shared.contains($0) ? title : nil)] ?? $0 }.filter { seen.insert($0).inserted }
                index.cards[i].speaker = new.joined(separator: ", ")
            }
            if index != next.footageIndex { next.footageIndex = index }
        }

        // 한 이름으로 합치면 대사가 많은 화자의 목소리를 따릅니다.
        let settings = project.dubbing ?? DubbingSettings()
        var spoken = settings, taken = Set<String>()
        for speaker in speakers { spoken.voices[speaker.label] = nil; spoken.tones?[speaker.label] = nil }
        for speaker in speakers.sorted(by: { ($1.lines, $0.id) < ($0.lines, $1.id) }) {
            guard let name = names[speaker.id], taken.insert(name).inserted else { continue }
            if let voice = voices == nil ? settings.voices[speaker.label] : voices?[speaker.id] { spoken.voices[name] = voice }
            if let tone = tones[speaker.id] ?? (speaker.source == nil ? settings.tones?[speaker.label] : nil) {
                spoken.tones = (spoken.tones ?? [:]).merging([name: tone]) { $1 }
            }
        }
        if spoken != settings { next.dubbing = spoken }
        return next
    }

    /// 같은 사람으로 확인한 화자들을 한 이름으로 합칩니다. 나머지 화자의 이름, 목소리, 높이는 건드리지 않습니다.
    public func merging(_ labels: [String], into keep: String, in project: VideoEditProject) -> VideoEditProject {
        let joined = Set(labels + [keep]), chosen = project.dubbing?.voices ?? [:], tones = project.dubbing?.tones ?? [:]
        let voice = chosen[keep] ?? labels.lazy.compactMap { chosen[$0] }.first
        var names: [String: String] = [:], voices: [String: SpeechVoice] = [:], heard: [String: VoiceTone] = [:]
        for speaker in speakers {
            let joins = joined.contains(speaker.label)
            names[speaker.id] = joins ? keep : speaker.label
            voices[speaker.id] = joins ? voice : chosen[speaker.label]
            heard[speaker.id] = tones[speaker.label]
        }
        return applying(names: names, voices: voices, tones: heard, to: project)
    }

    /// 말할 때 본 얼굴이 이미 찾아 둔 인물 가운데 누구인지 찾습니다. 비슷한 사람이 둘이면 고르지 않습니다.
    public static func person(like faces: [[Float]], backend: String, among people: [RecognizedPerson]) -> RecognizedPerson? {
        guard let center = FaceBank.center(faces) else { return nil }
        let ranked = people.filter { $0.recognitionKind != .voice && $0.centroidEmbedding.count == center.count && ($0.faceBackend ?? backend) == backend }
            .map { ($0, PersonStoryEngine.cosineDistance(center, $0.centroidEmbedding)) }.sorted { $0.1 < $1.1 }
        guard let best = ranked.first, best.1 <= FaceBank.grouping(backend) else { return nil }
        return ranked.count > 1 && ranked[1].1 - best.1 < FaceBank.margin(backend) ? nil : best.0
    }
}
