import Foundation

public enum ProductionTheme: String, Sendable, CaseIterable {
    case music = "뮤직비디오"
    case ad = "CF"
    case film = "영화"
    case sitcom = "시트콤"
    case documentary = "다큐멘터리"
    case vlog = "브이로그"
    public var montage: Bool { self == .music || self == .ad || self == .vlog }
    public var guide: String {
        switch self {
        case .music: "곡 도입 → 박자에 맞춘 교차 편집 → 후반 빠른 컷 → 여운"
        case .ad: "제품 첫인상 → 사용 장면 → 장점 한 줄 → 구매 안내"
        case .film: "오프닝 타이틀 → 대사와 장면 순서 유지 → 저채도 색감 → 엔딩"
        case .sitcom: "대화 순서 유지 → 화자별 자막 → 웃음 표기에서 리액션 강조"
        case .documentary: "주제 제시 → 인터뷰 원음 유지 → 화자 이름표 → 출처"
        case .vlog: "여행지 소개 → 여러 장면의 하이라이트 → 따뜻한 색감"
        }
    }
    public var prompt: String {
        switch self {
        case .music:
            "Melodic synth pop, 116 BPM, clear downbeats, short intro, memorable chorus, drum break and clean ending"
        case .ad:
            "Bright modern instrumental, 125 BPM, immediate sonic hook, punchy bass, short product reveal, final logo sting"
        case .film:
            "Cinematic instrumental score, intimate piano, restrained strings, slow crescendo and soft resolution, no vocals"
        case .sitcom: "Playful comedy instrumental, pizzicato, muted guitar, short upbeat accents, room for dialogue"
        case .documentary: "Minimal documentary underscore, gentle piano and ambient textures, spacious, no vocals"
        case .vlog: "Warm acoustic travel instrumental, sunny guitar, hand claps, relaxed groove, 98 BPM"
        }
    }
    var aliases: [String] {
        switch self {
        case .music: ["뮤직비디오", "뮤비", "musicvideo"]
        case .sitcom: ["시트콤", "시트컴", "sitcom"]
        case .ad: ["cf", "씨에프", "시에프", "광고영상", "광고처럼", "광고를"]
        case .documentary: ["다큐", "documentary"]
        case .vlog: ["브이로그", "vlog"]
        case .film: ["영화", "시네마틱", "cinematic"]
        }
    }

    public static func detect(_ text: String) -> Self? {
        let s = text.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !s.hasPrefix("자막"), !s.contains("자막추가"), !s.contains("효과만"), !s.contains("색감만") else { return nil }
        // Keep the existing tie-break order for prompts mentioning multiple styles.
        let priority: [Self] = [.music, .sitcom, .ad, .documentary, .vlog, .film]
        for theme in priority + allCases.filter({ !priority.contains($0) }) {
            let words = theme.aliases
            guard words.contains(where: s.contains) else { continue }
            if words.contains(s)
                || ["만들", "제작", "처럼", "처림", "스타일", "편집", "느낌", "바꿔", "테마", "풍으로", "만드", "생성"].contains(
                    where: s.contains)
            {
                return theme
            }
        }
        return nil
    }
}

public struct ProductionBrief: Equatable, Sendable {
    public var theme: ProductionTheme
    public var title = "", subtitle = "", ending = ""
    public var length: Double = 0
    public var aspect = VideoEditAspectPreset.landscape16x9
    public var rhythm = 1.0
    public var accents = true
    public var variant = 0
    public init(_ theme: ProductionTheme) {
        self.theme = theme
        if theme == .ad { length = 15 }
    }
    public mutating func configure(_ line: String) -> Bool {
        let s = line.replacingOccurrences(of: " ", with: "")
        let old = self
        if s.contains("세로") || s.contains("쇼츠") || s.contains("9:16") { aspect = .shortForm9x16 }
        if s.contains("가로") || s.contains("16:9") { aspect = .landscape16x9 }
        if s.contains("정사각") { aspect = .square1x1 }
        if s.contains("빠르게") || s.contains("빠른컷") { rhythm = 0.65 }
        if s.contains("느리게") || s.contains("느린컷") { rhythm = 1.5 }
        if let range = s.range(of: #"\d+(초|분)"#, options: .regularExpression), let n = Double(s[range].dropLast()),
            n > 0
        {
            length = min(7200, n * (s[range].last == "분" ? 60 : 1))
        }
        if s.contains("전체길이") || s.contains("전곡") { length = 0 }
        for prefix in ["제목은 ", "제목 ", "제품명은 ", "제품명 ", "아티스트는 ", "핵심 문구 ", "마지막 문구 ", "엔딩 문구 "]
        where line.hasPrefix(prefix) {
            let value = String(line.dropFirst(prefix.count).prefix(120))
            if prefix.contains("엔딩") || prefix.contains("마지막") {
                ending = value
            } else if prefix.contains("아티스트") || prefix.contains("핵심") {
                subtitle = value
            } else {
                title = value
            }
        }
        return old != self
    }
}

public struct ProductionCut: Sendable {
    public let output: VideoEditProject
    public let notes: [String]
    public let beatCount: Int
    public static func make(
        source: VideoEditProject, brief b: ProductionBrief, music: AudioBGMTrack?, beats: [Double],
        lyrics: [EditableSubtitleCue] = []
    ) throws -> Self {
        guard !source.clips.isEmpty else { throw Failure("영상 파일을 추가하세요.") }
        guard b.length.isFinite, b.length >= 0, b.rhythm.isFinite, b.rhythm > 0, b.variant >= 0 else {
            throw Failure("길이와 속도를 확인하세요.")
        }
        let theme = b.theme
        if theme == .music && music == nil { throw Failure("뮤직비디오에 사용할 음악을 선택하세요.") }
        let available = theme == .music ? (music?.effectiveDuration ?? 0) : source.totalDuration
        let duration = b.length > 0 ? (theme == .ad ? b.length : min(available, b.length)) : available
        guard duration.isFinite, duration >= 0.5 else { throw Failure("0.5초 이상의 영상과 음악 구간이 필요합니다.") }
        let marks = beats.filter { $0.isFinite && $0 >= 0 && $0 < duration }.sorted()
        var notes = [String]()
        if b.length > duration + 0.01 { notes.append("요청 길이보다 짧아 사용 가능한 \(String(format:"%.1f",duration))초로 맞췄습니다.") }
        let label =
            b.title.isEmpty
            ? (theme == .music
                ? music.map { URL(fileURLWithPath: $0.sourcePath).deletingPathExtension().lastPathComponent } : nil)
                ?? source.title : b.title
        var p = source
        if theme.montage {
            let pool = source.clips.filter { $0.trimmedSourceDuration >= 0.5 }
            guard let longest = pool.map(\.trimmedSourceDuration).max() else { throw Failure("0.5초 이상인 영상 클립을 추가하세요.") }
            var shots = [VideoClipSegment]()
            var cursor = 0.0
            var beat = 0
            var heads = pool.map(\.sourceStart)
            var previous: Int?
            while cursor < duration - 0.00001 {
                try Task.checkCancellation()
                guard shots.count < 2000 else { throw Failure("컷이 2,000개를 넘습니다. 길이를 줄이거나 긴 원본을 사용하세요.") }
                let fraction = cursor / duration
                let interval: Double =
                    switch theme {
                    case .ad: fraction < 0.18 ? 1.15 : (fraction > 0.7 ? 2.5 : 1.65)
                    case .vlog: 3.5
                    default: fraction < 0.16 || fraction > 0.88 ? 3.6 : (fraction < 0.55 ? 2.2 : 1.25)
                    }
                // Give shorter angles a turn, even when another clip could fill the entire song.
                let start = (shots.count + b.variant % pool.count) % pool.count
                let preferred = pool[start].trimmedSourceDuration
                let pacing = [1.0, 0.83, 1.17][b.variant % 3]
                let openingLimit =
                    shots.isEmpty && pool.count > 1 && duration >= 1 && duration <= 4.5 ? duration * 0.5 : duration
                let target = cursor + min(preferred, interval * b.rhythm * pacing, openingLimit)
                while beat < marks.count && marks[beat] < target - 0.38 { beat += 1 }
                var end = min(target, duration)
                if beat < marks.count, marks[beat] <= target + 0.38, marks[beat] - cursor >= 0.45,
                    marks[beat] - cursor <= preferred
                {
                    end = marks[beat]
                }
                if duration - end < 0.45 {
                    if duration - cursor <= longest + 0.00001 {
                        end = duration
                    } else {
                        end = duration - min(0.45, (duration - cursor) / 2)
                    }
                }
                let span = end - cursor
                guard span >= 0.1 else { throw Failure("영상 구간이 너무 짧습니다.") }
                let order = (0..<pool.count).map { (start + $0) % pool.count }
                let candidates = order.filter { pool[$0].trimmedSourceDuration + 0.00001 >= span }
                guard let index = candidates.first(where: { $0 != previous }) ?? candidates.first else {
                    throw Failure("원본 길이를 확인하세요.")
                }
                let item = pool[index]
                let offset = heads[index] + span <= item.sourceEnd ? heads[index] : item.sourceStart
                shots.append(
                    .init(
                        sourcePath: item.sourcePath, displayName: item.displayName, sourceDuration: item.sourceDuration,
                        sourceStart: offset, sourceEnd: offset + span, isMuted: music != nil))
                heads[index] = offset + span
                previous = index
                cursor = end
            }
            p = VideoEditProject(id: source.id, title: label, clips: shots, mediaBin: source.mediaBin)
            notes.append("V1 원본 구간을 다시 편집합니다. 기존 효과·오버레이·음성·자막 트랙은 제외합니다.")
            if duration > pool.reduce(0, { $0 + $1.trimmedSourceDuration }) + 0.01 {
                notes.append("영상이 부족해 일부 구간을 반복합니다.")
            }
            if music != nil && marks.isEmpty { notes.append("뚜렷한 박자가 없어 테마별 간격으로 컷을 구성했습니다.") }
            if music == nil { notes.append("음악 없이 영상 원음을 사용합니다.") }
        } else if duration < source.totalDuration - 0.001 {
            let op = AIEditOperation(kind: .keepRanges([.init(start: 0, end: duration)]), reason: "테마 길이")
            p =
                AIEditPlanExecutor.apply(.init(summary: "테마 구간", operations: [op]), to: source, rippleSubtitles: true)
                .project
            guard abs(p.totalDuration - duration) < 0.05 else { throw Failure("해당 길이로 자를 수 없습니다. 전체 길이를 선택하세요.") }
            notes.append("앞부분을 사용합니다. 마지막 대사가 잘리지 않는지 확인하세요.")
        }
        p.title = label
        p.aspectPreset = b.aspect
        p.resolutionPreset = .p1080
        p.exportOptions.mode = .burnInMP4
        p.exportOptions.codec = .h264
        p.exportOptions.alsoSaveSRTSidecar = false
        p.exportOptions.broadcast = .init()
        p.bgmTrack = nil
        if var song = music {
            p.audioTracks.removeAll { $0.id == song.id }
            song.id = UUID()
            song.timelineStart = 0
            song.volume = theme.montage ? 0.95 : 0.18
            song.isMuted = false
            song.isLooping = duration > song.effectiveDuration + 0.01
            song.duckDuringSubtitles = !theme.montage
            song.fadeInDuration = 0
            song.fadeOutDuration = min(1, duration * 0.12)
            song.linkedVideoID = nil
            p.bgmTrack = song
            if song.isLooping { notes.append("선택한 음악을 끝까지 반복합니다.") }
        }
        if !lyrics.isEmpty {
            let cues = lyrics.filter { $0.startTime < duration }.map { cue in
                var c = cue
                c.endTime = min(c.endTime, duration)
                return c
            }
            if !cues.isEmpty {
                p.subtitleTracks.append(.init(name: "가사·자막", cues: cues))
            } else {
                notes.append("가사 타임코드가 영상 범위 밖입니다.")
            }
        }
        func overlay(_ kind: GraphicKind, _ text: String, _ t: Double, _ length: Double, _ y: Double) {
            guard !text.isEmpty, t < duration else { return }
            var g = GraphicLayer(kind, start: t, duration: min(duration - t, length), text: text)
            g.y = y
            g.ink = kind == .title ? .white : .yellow
            p.graphicLayers.append(g)
        }
        let intro = min(3, duration * 0.26)
        if !b.title.isEmpty || theme == .music || (theme == .film && label != "새 편집 프로젝트") {
            overlay(.title, label, 0, intro, 0.4)
        }
        overlay(.lower, b.subtitle, theme == .ad ? duration * 0.33 : 0, min(duration * 0.3, 4), 0.67)
        overlay(.title, b.ending, max(0, duration - intro), intro, 0.56)
        switch theme {
        case .music:
            p.colorEffect = .init(contrast: 1.08, saturation: 1.15)
            if b.accents && !marks.isEmpty {
                var pulse = GraphicLayer(.pulse, start: 0, duration: duration)
                pulse.beats = marks
                pulse.opacity = 0.32
                p.graphicLayers.append(pulse)
            }
        case .ad:
            p.colorEffect = .init(contrast: 1.12, saturation: 1.18, sharpness: 0.2)
            if b.title.isEmpty || b.ending.isEmpty { notes.append("제품명과 마지막 행동 유도 문구를 넣으면 광고가 더 명확해집니다.") }
            if b.accents { overlay(.particles, "빛", duration * 0.8, 0.8, 0.5) }
        case .film: p.colorEffect = .init(contrast: 1.16, saturation: 0.78, warmth: -0.09)
        case .vlog:
            p.colorEffect = .init(saturation: 1.12, warmth: 0.14)
            if b.accents { overlay(.particles, "빛", 0, 1.2, 0.5) }
        case .sitcom, .documentary:
            let cues = p.subtitleTracks.filter(\.isVisible).flatMap(\.cues).sorted { $0.startTime < $1.startTime }
            if theme == .sitcom {
                p.colorEffect = .init(brightness: 0.03, saturation: 1.1)
                var id: UUID?
                _ = GraphicCommand(.speakers).apply(to: &p, at: 0, selected: &id, profile: nil)
                if b.accents { p.graphicLayers += p.recommendations(profile: nil, laughsOnly: true) }
            } else {
                var shown = Set<String>()
                for cue in cues {
                    if let name = cue.graphicSpeaker, shown.insert(name).inserted {
                        overlay(.lower, name, cue.startTime, 2.5, 0.65)
                    }
                }
            }
            if cues.isEmpty { notes.append("대사 자막이 없습니다. SRT·VTT를 넣으면 화자와 반응 표기를 활용합니다.") }
        }
        return .init(output: p, notes: notes, beatCount: marks.count)
    }
    public struct Failure: LocalizedError {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }
}
