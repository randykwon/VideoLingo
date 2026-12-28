import Foundation

public struct GraphicCommand: Sendable, Equatable {
    public enum Mode: String, CaseIterable, Sendable {
        case add = "추가"
        case edit = "수정"
        case remove = "삭제"
        case caption = "자막색"
        case speakers = "화자별 색상"
        case suggest = "장면 연출"
        case keywords = "핵심어 강조"
        case laugh = "웃음 연출"
        case news = "방송 연출"
        case picture = "그림 연출"
    }
    public var mode: Mode
    public var kind: GraphicKind?
    public var ink: GraphicInk?
    public var time: Double?
    public var duration: Double?
    public var text: String?
    public var x: Double?, y: Double?, scale: Double?, opacity: Double?
    public var angle: Double?, brightness: Double?, saturation: Double?, blur: Double?
    public var track = false
    /// 모델이 고른 그림. 비어 있으면 규칙으로 고릅니다.
    public var picks: [PictureDirector.Pick] = []
    public init(_ mode: Mode, kind: GraphicKind? = nil) {
        self.mode = mode
        self.kind = kind
    }
    public var summary: String {
        if mode == .picture { return "숫자·비교·장소를 그림으로 보여 주기" }
        return [
            kind?.rawValue ?? "그래픽", mode.rawValue, ink?.rawValue, text.map { String($0.prefix(32)) },
            track ? "객체 추적" : nil,
        ].compactMap { $0 }.joined(separator: " ")
    }

    public static func parse(_ raw: String, playhead: Double) -> EditAgentAction.Kind? {
        if raw.contains("템플릿") { return nil }
        let s = raw.replacingOccurrences(of: " ", with: "")
        func any(_ words: String...) -> Bool { words.contains(where: s.contains) }
        func capture(_ pattern: String) -> String? {
            guard let r = try? NSRegularExpression(pattern: pattern),
                let m = r.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
                let range = Range(m.range(at: 1), in: raw)
            else { return nil }
            return String(raw[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.hasPrefix("자막추가") || s.hasPrefix("여기에자막추가") { return nil }
        if any("중요한단어", "핵심단어", "핵심어", "키워드") && any("강조", "튀어", "노란", "크게") {
            return .graphic(.init(.keywords))
        }
        let figures = FigureReader.read(raw)
        if figures.isEmpty, any("그림", "도형", "그래프", "인포그래픽"), any("숫자", "수치", "장소", "비교", "말에맞", "대사에맞", "내용에맞", "글자대신", "자막대신"),
            any("넣", "보여", "추천", "표시", "연출", "바꿔", "만들"), !any("삭제", "지워", "빼", "비교막대", "숫자세기", "장소핀")
        {
            return .graphic(.init(.picture))
        }
        if any("효과음", "전환효과", "효과전환", "실행취소") { return nil }
        if any("화자별", "사람마다", "화자마다", "화자별로") && any("색", "자막") { return .graphic(.init(.speakers)) }
        if any("웃는장면", "웃음장면", "웃긴장면") { return .graphic(.init(.laugh)) }
        if any("장면별", "장면마다") && any("효과", "연출") { return .graphic(.init(.suggest)) }
        if any("뉴스처럼", "방송스타일", "뉴스스타일") { return .graphic(.init(.news)) }
        let colors: [(GraphicInk, [String])] = [
            (.yellow, ["노란", "노랑", "노랗"]), (.red, ["빨간", "빨강", "빨갛", "붉은"]), (.blue, ["파란", "파랑", "파랗"]),
            (.mint, ["민트", "초록"]), (.white, ["흰", "하얀"]), (.pink, ["핑크", "분홍"]), (.purple, ["보라"]),
            (.black, ["검정", "검은"]),
        ]
        var ink: GraphicInk?
        var latest = s.startIndex
        for (color, names) in colors {
            for name in names {
                if let index = s.range(of: name, options: .backwards)?.lowerBound, index >= latest {
                    latest = index
                    ink = color
                }
            }
        }
        let time = capture(#"(\d+(?:\.\d+)?)\s*초\s*(?:에|부터|지점)"#).flatMap(Double.init)
        let quoted = capture(#"['‘“"]([^'’”"]+)['’”"]"#)
        let changing = any(
            "바꿔", "수정", "변경", "고쳐", "바꾸", "옮겨", "이동", "키워", "줄여", "크게", "작게", "방금", "선택한", "진하게", "연하게", "회전", "돌려",
            "조절")
        let replacement = quoted ?? capture(#"(?:자막|문구|내용|제목|말풍선)(?:을|를|은|는)?\s+(.+?)(?:으?로)\s*(?:바꿔|변경|수정|고쳐)"#)
        if any("자막") && !any("예능", "뒤", "말풍선", "흐르는", "효과", "그래픽") && any("추가", "넣어", "달아") {
            if let text = quoted ?? capture(#"(?:자막을?|자막으로)\s+(.+?)(?:이?라고|라는|이라고|으?로|을|를)?\s*(?:추가|넣어|달아)"#)
                ?? capture(#"^(.+?)(?:이?라고|라는)\s*자막"#)
            {
                if let time { return .addSubtitleAt(time: time, text: text) }
                return .addSubtitleAtPlayhead(text: text)
            }
            return nil
        }
        if any("자막") && !any("예능", "뒤", "말풍선", "흐르는", "효과", "그래픽") {
            if let ink, !any("추가", "넣어"), quoted == nil {
                var c = GraphicCommand(.caption)
                c.ink = ink
                c.time = time
                return .graphic(c)
            }
            if changing, let replacement, !replacement.isEmpty {
                return .editSubtitle(time: time ?? playhead, text: replacement)
            }
            return nil
        }
        var kind = GraphicKind.allCases.sorted { $0.rawValue.count > $1.rawValue.count }.first {
            s.contains($0.rawValue.replacingOccurrences(of: " ", with: ""))
        }
        if any("인물뒤", "사람뒤") {
            kind = .behind
        } else if any("원형", "빨간원", "파란원", "노란원", "원추가") {
            kind = .circle
        } else if any("예능") {
            kind = .pop
        } else if any("가격표") {
            kind = .callout
        } else if any("반짝이", "폭죽") {
            kind = .particles
        } else if any("박자", "비트") && any("효과", "강조") {
            kind = .pulse
        } else if any("배경블러", "배경흐리") {
            kind = .blur
        } else if any("스포트라이트", "조명강조") {
            kind = .spot
        } else if any("비교그래프", "막대그래프") {
            kind = .bars
        } else if any("원그래프", "비율그래프") {
            kind = .gauge
        }
        guard kind != .pen, kind != nil || any("효과", "그래픽", "레이어", "방금", "문구") else { return nil }
        let deleting = any("삭제", "지워", "제거")
        let adding = any("넣", "추가", "만들", "표시", "그려", "강조", "적용", "띄워")
        guard deleting || adding || changing || kind != nil && ink != nil else { return nil }
        var c = GraphicCommand(deleting ? .remove : adding && kind != nil ? .add : .edit, kind: kind)
        c.time = time
        c.ink = ink
        c.track = any("따라", "추적")
        c.duration = capture(#"(\d+(?:\.\d+)?)\s*초\s*(?:동안|간|짜리|로)"#).flatMap(Double.init)
        if any("왼쪽", "좌측") { c.x = 0.23 } else if any("오른쪽", "우측") { c.x = 0.77 }
        if any("위쪽", "상단") { c.y = 0.2 } else if any("아래", "하단") { c.y = 0.8 }
        if any("중앙", "가운데") {
            c.x = 0.5
            c.y = 0.5
        }
        if any("크게", "키워") { c.scale = 1.5 } else if any("작게", "줄여") { c.scale = 0.65 }
        if any("연하게", "반투명") { c.opacity = 0.5 } else if any("진하게") { c.opacity = 1 }
        c.angle = capture(#"(-?\d+(?:\.\d+)?)\s*도\s*(?:로\s*)?(?:회전|돌려)"#).flatMap(Double.init)
        if let percent = capture(#"불투명도(?:를)?\s*(\d+)\s*(?:%|퍼센트)"#).flatMap(Double.init) { c.opacity = percent / 100 }
        if kind == .adjust || any("효과", "레이어") {
            if let value = capture(#"밝기(?:를)?\s*(-?\d+)"#).flatMap(Double.init) { c.brightness = value / 100 }
            if let value = capture(#"채도(?:를)?\s*(\d+)"#).flatMap(Double.init) { c.saturation = value / 100 }
            c.blur = capture(#"(?:블러|흐림)(?:를|을)?\s*(\d+)"#).flatMap(Double.init)
        }
        c.text = quoted ?? (changing && ink == nil && c.scale == nil && c.x == nil && c.y == nil ? replacement : nil)
        if c.mode == .add, kind?.usesText == true, c.text == nil {
            c.text =
                capture(#"(?:말풍선|가격표|제목|이름표|자막)\s*(?:추가|넣어줘)\s+(.+)$"#)
                ?? capture(#"(?:인물|사람)\s*뒤에\s*(.+?)\s*(?:라는|이란)\s*제목"#)
        }
        // "비율 그래프를 80%로 바꿔줘"는 값만 바꿉니다.
        if c.mode == .edit, kind?.isPicture == true, !figures.isEmpty { c.text = figures.map { $0.figure.shown() }.joined(separator: " ") }
        // "찬성 70% 비율 그래프 넣어줘"처럼 그림 이름 앞에 값을 말합니다.
        if c.mode == .add, let kind, kind.isPicture, c.text == nil, let range = raw.range(of: "비율|비교|막대|원 ?그래프|숫자|장소", options: .regularExpression) {
            let before = raw[..<range.lowerBound].replacingOccurrences(of: #"^\s*\d+(?:\.\d+)?\s*초\s*(?:에|부터|지점)\s*"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            c.text = before.isEmpty ? nil : before
        }
        if c.mode == .add && kind?.usesText == true && kind?.isPicture == false && c.text == nil {
            c.text = capture(#"(?:제목|말풍선|가격표|이름표|설명선|자막)(?:에|으로)?\s+(?:추가\s+)?(.+?)(?:을|를)?\s*(?:넣어|추가|띄워)"#)
        }
        if c.mode == .edit && c.x == nil && c.y == nil && c.scale == nil && c.ink == nil && c.duration == nil
            && c.text == nil && c.opacity == nil && c.angle == nil && c.brightness == nil && c.saturation == nil
            && c.blur == nil && !c.track
        {
            return nil
        }
        return .graphic(c)
    }

    public func apply(
        to project: inout VideoEditProject, at playhead: Double, selected: inout UUID?, profile: VideoEditSignalProfile?
    ) -> String? {
        let t = time ?? playhead
        let total = project.totalDuration
        guard total > 0 else { return "먼저 영상을 추가하세요." }
        switch mode {
        case .speakers, .caption:
            var names: [String: GraphicInk] = [:]
            var count = 0
            for i in project.subtitleTracks.indices where project.subtitleTracks[i].isVisible {
                for j in project.subtitleTracks[i].cues.indices {
                    let cue = project.subtitleTracks[i].cues[j]
                    if mode == .speakers {
                        guard let speaker = cue.graphicSpeaker, !speaker.isEmpty else { continue }
                        if names[speaker] == nil { names[speaker] = GraphicInk.allCases[names.count % 7] }
                        project.subtitleTracks[i].cues[j].ink = names[speaker]
                        count += 1
                    } else if cue.startTime <= t && t < cue.endTime, let ink {
                        project.subtitleTracks[i].cues[j].ink = ink
                        return nil
                    }
                }
            }
            return count > 0 ? nil : "대상 자막이나 화자 정보가 없습니다."
        case .keywords:
            var items: [GraphicLayer] = []
            for cue in project.subtitleTracks.filter(\.isVisible).flatMap(\.cues) where items.count < 40 {
                if let time, !(cue.startTime <= time && time < cue.endTime) { continue }
                let words = cue.text.split(whereSeparator: \.isWhitespace).map(String.init)
                let word =
                    text ?? cue.highlightedKeywords.first ?? words.filter { $0.count >= 3 }.max { $0.count < $1.count }
                guard let word, let i = words.firstIndex(where: { $0.contains(word) }) else { continue }
                let offset = cue.wordStarts?.count == words.count ? cue.wordStarts?[i] : nil
                let start = cue.startTime + (offset ?? Double(i) / Double(words.count)) * cue.duration
                guard start < min(total, cue.endTime) else { continue }
                var layer = GraphicLayer(
                    .pop, start: start, duration: min(1, total - start, cue.endTime - start), text: word)
                layer.y = 0.32
                layer.ink = ink ?? .yellow
                items.append(layer)
            }
            guard !items.isEmpty else { return "강조할 단어가 있는 자막이 없습니다." }
            project.graphicLayers += items
            selected = items.first?.id
        case .suggest, .laugh:
            let items = project.recommendations(profile: profile, laughsOnly: mode == .laugh)
            guard !items.isEmpty else { return "새로 연출할 장면이나 웃음 자막이 없습니다." }
            project.graphicLayers += items
            selected = items.last?.id
        case .picture:
            let items = PictureDirector.plan(project, picks: picks)
            guard !items.isEmpty else { return "숫자나 비교, 장소를 말하는 자막이 없거나 이미 그림이 있습니다." }
            for item in items {
                switch item.content {
                case .graphic(let g): project.graphicLayers.append(g)
                case .bRoll(let clip): project.overlayClips.append(clip)
                }
            }
            selected = project.graphicLayers.last?.id
        case .news:
            let g = GraphicLayer(.news, start: 0, duration: total, text: text ?? project.title)
            project.graphicLayers.append(g)
            selected = g.id
        case .add, .edit, .remove:
            let i: Int?
            var g: GraphicLayer
            if mode == .add {
                guard let kind, kind != .pen, t >= 0, t < total else { return "위치와 효과 종류를 확인하세요." }
                i = nil
                g = GraphicLayer(kind, start: t, duration: min(total - t, kind == .pulse ? total : 3), text: text ?? "")
                if kind.isPicture {
                    let said = PictureDirector.cues(project).first { $0.startTime <= t && t < $0.endTime }?.text ?? ""
                    guard g.fill(from: text ?? "") || g.fill(from: said) else {
                        return kind == .place ? "장소 이름을 알려 주세요." : "그래프에 넣을 숫자를 알려 주세요. 예: 찬성 70%"
                    }
                }
                if kind == .pulse {
                    g.beats = project.graphicSignals(profile, beats: true).filter { $0 >= t }.map { $0 - t }
                    guard !g.beats.isEmpty else { return "현재 원본 음원에서 뚜렷한 박자를 찾지 못했습니다." }
                }
            } else {
                let indices = project.graphicLayers.indices.filter {
                    let a = project.graphicLayers[$0]
                    return a.active(t) && (kind == nil || a.kind == kind)
                }
                guard let index = indices.first(where: { project.graphicLayers[$0].id == selected }) ?? indices.last
                else { return "현재 위치에 해당 그래픽이 없습니다." }
                g = project.graphicLayers[index]
                i = index
                guard !g.locked else { return "잠긴 그래픽입니다." }
                if mode == .remove {
                    project.graphicLayers.remove(at: index)
                    selected = nil
                    return nil
                }
            }
            if let ink { g.ink = ink }
            if let text, g.kind.isPicture, mode == .edit {
                let title = g.text, names = g.figures?.map(\.label) ?? []
                if !g.fill(from: text) { g.text = String(text.prefix(40)) } else if g.text.isEmpty { g.text = title }
                for i in (g.figures ?? []).indices where g.figures?[i].label.isEmpty == true && names.indices.contains(i) { g.figures?[i].label = names[i] }
            } else if let text, g.kind.usesText, !g.kind.isPicture { g.text = String(text.prefix(500)) }
            if let duration { g.duration = min(total - g.start, max(0.1, duration)) }
            if let x { g.x = min(1, max(0, x)) }
            if let y { g.y = min(1, max(0, y)) }
            if let scale { g.scale = min(4, max(0.1, scale)) }
            if let angle { g.angle = min(180, max(-180, angle)) }
            if g.kind == .adjust {
                if let brightness { g.brightness = min(1, max(-1, brightness)) }
                if let saturation { g.saturation = min(2, max(0, saturation)) }
                if let blur { g.blur = min(40, max(0, blur)) }
            }
            if let opacity { g.opacity = min(1, max(0, opacity)) }
            if let i, project.graphicLayers[i] == g && !track { return "변경할 수 있는 속성이 없습니다." }
            if let i { project.graphicLayers[i] = g } else { project.graphicLayers.append(g) }
            selected = g.id
        }
        return nil
    }
}
