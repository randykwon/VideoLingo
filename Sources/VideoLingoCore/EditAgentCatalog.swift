import Foundation

// MARK: - 편집 에이전트 도구 목록 (한곳에서 관리)
// 도구 하나를 여기서 한 번만 정의하면 시스템 프롬프트의 도구 설명, 응답 JSON 스키마, 예시가 함께 만들어집니다.
// 해석은 EditAgentPromptBuilder.decodeAction이 맡고, 테스트가 모든 도구의 예시가 해석되는지 확인합니다.

public struct EditAgentToolSpec: Sendable, Equatable {
    public enum ArgType: Sendable, Equatable {
        case number(min: Double, max: Double)
        case bool
        case text
        case oneOf([String])

        var schema: String {
            switch self {
            case .number(let lo, let hi): #"{"type":"number","minimum":\#(EditAgentCatalog.num(lo)),"maximum":\#(EditAgentCatalog.num(hi))}"#
            case .bool: #"{"type":"boolean"}"#
            case .text: #"{"type":"string"}"#
            case .oneOf(let values): #"{"type":"string","enum":[\#(values.map { EditAgentCatalog.quote($0) }.joined(separator: ","))]}"#
            }
        }

        var hint: String {
            switch self {
            case .number(let lo, let hi): "숫자 \(EditAgentCatalog.num(lo))~\(EditAgentCatalog.num(hi))"
            case .bool: "true|false"
            case .text: "문자열"
            case .oneOf(let values): values.joined(separator: "|")
            }
        }
    }

    public struct Arg: Sendable, Equatable {
        public var name: String
        public var type: ArgType
        public var required: Bool
        public init(_ name: String, _ type: ArgType, required: Bool = true) {
            self.name = name
            self.type = type
            self.required = required
        }
    }

    public enum Group: String, Sendable {
        /// 프로젝트를 바꾸지 않고 정보를 찾아 다음 단계로 돌려줍니다.
        case read
        case edit
        case control
        /// 프로젝트를 바꾸지 않고 사용자에게 고르게 묻습니다.
        case ask
    }

    public var name: String
    public var group: Group
    public var description: String
    public var args: [Arg]
    /// 프롬프트 예시이자 테스트 입력(JSON 객체 문자열).
    public var example: String

    public init(_ name: String, _ group: Group, _ description: String, args: [Arg] = [], example: String = "{}") {
        self.name = name
        self.group = group
        self.description = description
        self.args = args
        self.example = example
    }

    var argsSchema: String {
        let props = args.map { "\(EditAgentCatalog.quote($0.name)):\($0.type.schema)" }.joined(separator: ",")
        let required = args.filter(\.required).map { EditAgentCatalog.quote($0.name) }.joined(separator: ",")
        return #"{"type":"object","additionalProperties":false,"properties":{\#(props)},"required":[\#(required)]}"#
    }

    var promptLine: String {
        let argText = args.isEmpty ? "{}" : "{" + args.map { "\($0.name)\($0.required ? "" : "?"): \($0.type.hint)" }.joined(separator: ", ") + "}"
        return "- \(name) \(argText) — \(description)"
    }
}

public enum EditAgentCatalog {
    static let sfxIDs = ["sfx-whoosh", "sfx-pop", "sfx-ding", "sfx-boom", "sfx-shutter", "sfx-glitch", "sfx-beep", "sfx-riser"]
    static let positions = ["topRight", "topLeft", "center", "bottomRight", "bottomLeft"]

    public static let tools: [EditAgentToolSpec] = [
        // 조회
        .init("search_transcript", .read, "대사·자막에서 낱말이나 주제를 찾아 타임라인 시각을 돌려받습니다. 내용으로 가리키는 지시(예: '앵커 소개 부분')는 먼저 이걸로 시각을 찾으세요.",
              args: [.init("query", .text)], example: #"{"query":"인공지능"}"#),
        .init("find_shots", .read, "영상 색인의 샷 카드(화면 설명·화자·샷 크기)에서 장면을 찾습니다.",
              args: [.init("query", .text)], example: #"{"query":"클로즈업"}"#),
        .init("list_clips", .read, "타임라인 클립 목록(번호·시각·원본 파일·배속·효과)을 받습니다.", example: "{}"),
        .init("review_edit", .read, "지금 편집을 점검해 다듬을 곳(늦은 첫머리, 말 없는 빈 구간, 군말, 같은 말 반복, 오래 그대로인 화면, 읽기 어려운 자막)과 시각을 받습니다. '알아서 다듬어줘'·'뭐 고칠까?' 같은 요청에 먼저 쓰세요.", example: "{}"),
        // 타임라인
        .init("random_cut", .edit, "여러 영상 트랙(V1·V2·V3…)에서 장면을 랜덤으로 뽑아 지정한 길이의 새 영상을 만듭니다. '랜덤·무작위로 뽑아/섞어 N분 영상' 요청에 쓰세요.",
              args: [.init("duration", .number(min: 1, max: 7200)), .init("tracks", .text, required: false),
                     .init("clipLength", .number(min: 0.5, max: 120), required: false)],
              example: #"{"duration":180,"tracks":"1,2,3"}"#),
        .init("cut_range", .edit, "구간을 잘라냅니다.", args: [.init("start", .number(min: 0, max: 86400)), .init("end", .number(min: 0, max: 86400))],
              example: #"{"start":0,"end":3}"#),
        .init("keep_range", .edit, "이 구간만 남기고 나머지를 잘라냅니다.", args: [.init("start", .number(min: 0, max: 86400)), .init("end", .number(min: 0, max: 86400))],
              example: #"{"start":10,"end":40}"#),
        .init("set_speed_range", .edit, "구간 배속을 바꿉니다.",
              args: [.init("start", .number(min: 0, max: 86400)), .init("end", .number(min: 0, max: 86400)), .init("rate", .number(min: 0.25, max: 3))],
              example: #"{"start":2,"end":6,"rate":2}"#),
        .init("split_at", .edit, "그 시각에서 클립을 나눕니다.", args: [.init("time", .number(min: 0, max: 86400))], example: #"{"time":5}"#),
        .init("remove_silences", .edit, "긴 무음 구간을 자동으로 잘라냅니다."),
        // 자막
        .init("add_subtitle", .edit, "새 자막을 재생 위치(또는 time)에 추가합니다. 이미 있는 자막을 고칠 때는 쓰지 마세요.", args: [.init("text", .text), .init("time", .number(min: 0, max: 86400), required: false)],
              example: #"{"text":"자막 내용"}"#),
        .init("edit_subtitle", .edit, "이미 있는 자막의 글자를 바꿉니다(줄이기·고치기·다듬기). time은 [대사]에서 그 줄의 시작 시각.", args: [.init("time", .number(min: 0, max: 86400)), .init("text", .text)],
              example: #"{"time":3,"text":"고친 자막"}"#),
        // 연출
        .init("auto_zoom", .edit, "자막 강조 지점(느낌표·강조어·웃음)에 줌인, 화자 전환 컷에 줌아웃을 넣습니다.",
              args: [.init("style", .oneOf(["punch", "smooth", "variety"]))], example: #"{"style":"punch"}"#),
        .init("graphic", .edit, "그래픽 추가·수정·삭제, 기존 자막 색상, 장면 연출. 수정은 현재 시각 선택 그래픽 우선. 좌상단 원점. track은 객체 추적.",
              args: [.init("mode", .oneOf(GraphicCommand.Mode.allCases.map(\.rawValue))),
                     .init("kind", .oneOf(GraphicKind.allCases.filter{$0 != .pen}.map(\.rawValue)), required: false),
                     .init("color", .oneOf(GraphicInk.allCases.map(\.rawValue)), required: false),
                     .init("time", .number(min: 0, max: 86400), required: false),
                     .init("duration", .number(min: 0.1, max: 86400), required: false),
                     .init("text", .text, required: false),
                     .init("x", .number(min: 0, max: 1), required: false),
                     .init("y", .number(min: 0, max: 1), required: false),
                     .init("scale", .number(min: 0.1, max: 4), required: false),
                     .init("opacity", .number(min: 0, max: 1), required: false),
                     .init("angle", .number(min: -180, max: 180), required: false),
                     .init("brightness", .number(min: -1, max: 1), required: false),
                     .init("saturation", .number(min: 0, max: 2), required: false),
                     .init("blur", .number(min: 0, max: 40), required: false),
                     .init("track", .bool, required: false)],
              example: #"{"mode":"추가","kind":"동그라미","color":"빨강"}"#),
        .init("add_sticker", .edit, "움직이는 스티커를 넣습니다(효과음 함께). time을 빼면 재생 위치.",
              args: [.init("sticker", .oneOf(StickerLibrary.catalog.map(\.id))), .init("time", .number(min: 0, max: 86400), required: false),
                     .init("duration", .number(min: 0.6, max: 8), required: false), .init("position", .oneOf(positions), required: false)],
              example: #"{"sticker":"lol","time":4,"duration":2}"#),
        .init("insert_sfx", .edit, "재생 위치에 효과음을 넣습니다.", args: [.init("sfxId", .oneOf(sfxIDs))], example: #"{"sfxId":"sfx-whoosh"}"#),
        .init("apply_transitions", .edit, "모든 클립 사이에 전환을 넣습니다.",
              args: [.init("type", .oneOf(["none", "crossDissolve", "fadeToBlack", "fadeToWhite", "zoomIn", "slideLeft", "wipeLeft"])),
                     .init("duration", .number(min: 0.15, max: 2), required: false)],
              example: #"{"type":"crossDissolve","duration":0.45}"#),
        .init("apply_design_template", .edit, "영상 전체 디자인 템플릿을 적용합니다.",
              args: [.init("template", .oneOf(["shortsViral", "varietyPop", "cinematicVlog", "techReview", "documentaryFilm", "retroVHS"]))],
              example: #"{"template":"varietyPop"}"#),
        .init("set_aspect_ratio", .edit, "화면 비율을 바꿉니다.", args: [.init("preset", .oneOf(["original", "landscape16x9", "shortForm9x16", "square1x1"]))],
              example: #"{"preset":"shortForm9x16"}"#),
        .init("run_dynamic_reframe", .edit, "움직이는 인물을 따라가도록 화면을 다시 잡습니다."),
        .init("clear_dynamic_reframe", .edit, "인물 추적 화면 잡기를 끕니다."),
        // 색·소리
        .init("apply_lut", .edit, "색감 LUT를 적용합니다.", args: [.init("preset", .oneOf(["none", "tealOrange", "kodakFilm", "monoNoir", "vividShorts", "pastelVlog"]))],
              example: #"{"preset":"tealOrange"}"#),
        .init("adjust_color", .edit, "색을 지금 값에서 더하거나 뺍니다(바꿀 값만).",
              args: [.init("brightness", .number(min: -1, max: 1), required: false), .init("contrast", .number(min: -1, max: 1), required: false),
                     .init("saturation", .number(min: -1, max: 1), required: false), .init("warmth", .number(min: -1, max: 1), required: false),
                     .init("reset", .bool, required: false)],
              example: #"{"brightness":0.08,"saturation":0.2}"#),
        .init("configure_voice", .edit, "AI 음성 보정(잡음 제거·대사 복원·잔향 제거).",
              args: [.init("noiseReduction", .bool, required: false), .init("voiceRestoration", .bool, required: false),
                     .init("dereverb", .bool, required: false), .init("strength", .number(min: 0, max: 1), required: false), .init("reset", .bool, required: false)],
              example: #"{"noiseReduction":true,"strength":0.7}"#),
        // 선택 클립
        .init("toggle_reverse", .edit, "선택 클립을 거꾸로 재생합니다.", args: [.init("enable", .bool, required: false)], example: #"{"enable":true}"#),
        .init("set_stabilization", .edit, "선택 클립 흔들림 보정.",
              args: [.init("enabled", .bool), .init("strength", .oneOf(["subtle", "medium", "strong"]), required: false)],
              example: #"{"enabled":true,"strength":"medium"}"#),
        .init("apply_speed_curve", .edit, "선택 클립 속도 곡선 프리셋.",
              args: [.init("preset", .oneOf(["none", "montage", "heroMoment", "bulletTime", "jumpIn", "jumpOut"]))], example: #"{"preset":"heroMoment"}"#),
        .init("insert_freeze_frame", .edit, "재생 위치에 정지 화면을 넣습니다.", args: [.init("duration", .number(min: 0.5, max: 10))], example: #"{"duration":2}"#),
        .init("set_export_preset", .edit, "내보내기 해상도·프레임레이트.",
              args: [.init("resolution", .oneOf(["original", "p720", "p1080", "p2160"]), required: false),
                     .init("frameRate", .oneOf(["original", "fps24", "fps30", "fps60"]), required: false)],
              example: #"{"resolution":"p2160","frameRate":"fps60"}"#),
        // 제어
        .init("seek", .control, "그 시각으로 이동합니다.", args: [.init("time", .number(min: 0, max: 86400))], example: #"{"time":10}"#),
        .init("index_people", .control, "타임라인에 나오는 인물을 얼굴로 구분해 누가 몇 분 몇 초에 나오는지 색인합니다. 편집은 바꾸지 않습니다."),
        .init("find_people_info", .control, "영상에 나오는 인물이 누구인지 이름과 공개 정보(직업·출생 등)를 스스로 찾아 줍니다. '정보 찾기를 자동으로 해줘'·'출연자들이 누군지 알아봐줘'처럼 사람에 대한 정보를 찾아 달라는 요청에 쓰세요(색인이 없으면 알아서 만듭니다). who는 특정 인물 이름('인물 2')이나 '화면'이고, 여러 사람이나 전체면 빼세요.",
              args: [.init("who", .text, required: false)], example: #"{"who":"인물 2"}"#),
        .init("play", .control, "재생합니다."),
        .init("pause", .control, "멈춥니다."),
        .init("undo", .control, "직전 편집을 되돌립니다."),
        // 되묻기
        .init("ask_user", .ask, "가리키는 곳이 여러 군데이거나 무엇을 바꿀지 정할 수 없을 때 편집 대신 묻습니다. options는 '|'로 나눈 짧은 선택지 2~4개(시각 포함). 혼자 쓰세요.",
              args: [.init("question", .text), .init("options", .text, required: false)],
              example: #"{"question":"어느 '인공지능' 부분을 자를까요?","options":"12.3초 소개|48.0초 질문"}"#),
    ]

    public static func spec(_ name: String) -> EditAgentToolSpec? { tools.first { $0.name == name } }
    public static var readToolNames: Set<String> { Set(tools.filter { $0.group == .read }.map(\.name)) }

    /// 시스템 프롬프트. `allowReads`가 거짓이면(마지막 단계) 조회 도구를 빼고 바로 편집하게 합니다.
    public static func systemPrompt(allowReads: Bool) -> String {
        let list = tools.filter { allowReads || $0.group != .read }
        return """
        /no_think
        당신은 macOS 영상 편집 앱 VAutoLang의 편집 에이전트입니다. 사용자의 한국어 요청과 프로젝트 상태를 보고 편집 도구를 고릅니다.
        반드시 JSON 하나로만 답하세요: {"reply":"사용자에게 보여 줄 짧은 한국어 안내","actions":[{"tool":"도구이름","args":{...}}]}

        도구 (?는 생략 가능):
        \(list.map(\.promptLine).joined(separator: "\n"))

        규칙:
        1) 모든 시각은 초 단위이고, 지금 타임라인(요청을 받은 순간) 기준입니다. 여러 구간을 한 번에 자르거나 배속해도 각각 원래 시각 그대로 쓰세요. 앱이 순서를 맞춥니다.
        2) 복합 요청이면 필요한 도구를 모두 actions에 넣으세요.
        3) 질문이거나 할 편집이 없으면 actions를 []로 두고 reply로 답하세요.
        4) 시각은 0 이상, 전체 길이 이하. 같은 도구를 같은 값으로 두 번 넣지 마세요.
        5) 가리키는 곳이 둘 이상이라 어느 것인지 모르겠거나, 자를지 줄일지처럼 뜻이 갈리면 추측하지 말고 ask_user 하나만 넣으세요. 분명하면 묻지 말고 바로 편집하세요.
        6) 요청에 없는 스티커·템플릿·비율·효과음을 멋대로 넣지 마세요. 맞는 도구가 없으면 actions를 []로 두고 reply로 알려 주세요.
        6-1) [이 사용자가 전에 … 유지한 비슷한 요청]이 있으면 그 사용자의 취향(도구·강도·스타일)을 따르세요.

        예시 ([대사]에 "[5.7~7.3초] 현장의 목소리를 들어 보겠습니다"가 있을 때):
        - "현장 목소리 자막 짧게 바꿔줘" → {"reply":"5.7초 자막을 줄였어요","actions":[{"tool":"edit_subtitle","args":{"time":5.7,"text":"현장 목소리 듣기"}}]}
        - "앞 3초 자르고 10~12초 2배속" → {"reply":"앞 3초를 자르고 10~12초를 2배속했어요","actions":[{"tool":"cut_range","args":{"start":0,"end":3}},{"tool":"set_speed_range","args":{"start":10,"end":12,"rate":2}}]}
        - "현장 얘기 나올 때 박수 스티커" → {"reply":"5.7초에 박수 스티커를 넣었어요","actions":[{"tool":"add_sticker","args":{"sticker":"clap","time":5.7}}]}
        - "V1, V2에서 랜덤으로 1분 영상 만들고 디졸브 넣어줘" → {"reply":"V1·V2에서 뽑아 1분 영상을 만들고 디졸브를 넣어요","actions":[{"tool":"random_cut","args":{"duration":60,"tracks":"1,2"}},{"tool":"apply_transitions","args":{"type":"crossDissolve"}}]}
        \(allowReads
            ? "7) 내용으로 가리키는 지시인데 아래 [대사]에 근거가 없으면 search_transcript·find_shots·list_clips만, 무엇을 고칠지 정해 달라는 요청(알아서 다듬기)이면 review_edit만 넣어 보내세요. 결과를 받은 뒤 편집 도구를 고릅니다. 조회와 편집 도구를 섞지 마세요."
            : "7) [조회 결과]를 근거로 바로 편집 도구를 고르세요. 찾지 못했으면 actions를 []로 두고 이유를 reply로 알려 주세요.")
        """
    }

    /// 응답 형식 스키마(서버가 지원하면 문법으로 강제).
    public static func responseSchema(allowReads: Bool) -> LLMResponseSchema {
        let list = tools.filter { allowReads || $0.group != .read }
        let variants = list.map {
            #"{"type":"object","additionalProperties":false,"properties":{"tool":{"const":\#(quote($0.name))},"args":\#($0.argsSchema)},"required":["tool","args"]}"#
        }.joined(separator: ",")
        return LLMResponseSchema(name: allowReads ? "edit_agent" : "edit_agent_final", schemaJSON: #"""
            {"type":"object","additionalProperties":false,"required":["reply","actions"],"properties":{"reply":{"type":"string"},"actions":{"type":"array","maxItems":12,"items":{"anyOf":[\#(variants)]}}}}
            """#)
    }

    static func quote(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    static func num(_ v: Double) -> String {
        v == v.rounded() && abs(v) < 1e9 ? String(Int(v)) : String(v)
    }
}

// MARK: - 내용 근거: 대사·샷·클립을 타임라인 시각으로

public enum EditAgentGrounding {
    public struct Line: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var text: String
        public var speaker: String?
    }

    /// 보이는 첫 자막 트랙의 대사(타임라인 시각).
    public static func transcript(of project: VideoEditProject) -> [Line] {
        let track = project.subtitleTracks.first { $0.isVisible && !$0.cues.isEmpty } ?? project.subtitleTracks.first { !$0.cues.isEmpty }
        return (track?.cues ?? []).sorted { $0.startTime < $1.startTime }.map {
            Line(start: $0.startTime, end: $0.endTime, text: $0.text.replacingOccurrences(of: "\n", with: " "), speaker: $0.speaker)
        }
    }

    static func tokens(_ text: String) -> [String] {
        let stop: Set<String> = ["부분", "장면", "거기", "여기", "좀", "해줘", "해", "줘", "그", "이", "저", "것", "때", "하는", "나오는", "말하는", "얘기"]
        let parts = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 && !stop.contains($0) }
        // 한국어는 조사가 붙어 있어 앞 2~3글자로도 맞춰 봅니다(예: "인공지능이" → "인공지능").
        var out: [String] = []
        for p in parts {
            out.append(p)
            if p.count >= 4 { out.append(String(p.prefix(p.count - 1))) }
        }
        return Array(Set(out))
    }

    static func score(_ text: String, _ query: [String]) -> Int {
        let lower = text.lowercased()
        return query.reduce(0) { $0 + (lower.contains($1) ? $1.count : 0) }
    }

    static func stamp(_ t: Double) -> String { String(format: "%.1f", max(0, t)) }

    public static func searchTranscript(_ project: VideoEditProject, query: String, limit: Int = 8) -> [Line] {
        let q = tokens(query)
        guard !q.isEmpty else { return [] }
        let lines = transcript(of: project)
        var scored: [(index: Int, score: Int)] = []
        for (i, line) in lines.enumerated() {
            let s = score((line.speaker ?? "") + " " + line.text, q)
            if s > 0 { scored.append((i, s)) }
        }
        scored.sort { a, b in a.score != b.score ? a.score > b.score : a.index < b.index }
        let picked: [Line] = scored.prefix(limit).map { lines[$0.index] }
        return picked.sorted { $0.start < $1.start }
    }

    /// 원본 시각 → 타임라인 시각(그 원본 구간을 쓰는 클립 기준, 첫 번째).
    public static func timelineRange(sourcePath: String, start: Double, end: Double, in project: VideoEditProject) -> (Double, Double)? {
        var cursor = 0.0
        for clip in project.clips {
            let d = clip.effectiveDuration
            defer { cursor += d }
            guard clip.sourcePath == sourcePath, end > clip.sourceStart, start < clip.sourceEnd else { continue }
            guard let span = clip.sceneInterval(start: start, end: end) else { continue }
            return (cursor + span.lowerBound, cursor + span.upperBound)
        }
        return nil
    }

    /// Rank visual evidence together with time-aligned dialogue and speaker labels.
    public static func sceneMatches(_ project: VideoEditProject, query: String, limit: Int = 5) -> [String] {
        let cues = transcript(of: project)
        let terms = tokens(query).filter { !["찾아줘", "찾아", "보여줘", "장면을", "검색"].contains($0) }
        var ranked: [(Int, Double, String)] = []
        var covered = Set<Int>()
        for (shot, a, b) in project.footageIndex?.timelineCards(for: project) ?? [] {
            var lo = 0, hi = cues.count
            while lo < hi {
                let m = (lo + hi) / 2
                if cues[m].start < a { lo = m + 1 } else { hi = m }
            }
            var dialogue = [shot.speaker ?? "", shot.transcript]
            var i = max(0, lo - 1)
            while i < cues.count && cues[i].start < b {
                if cues[i].end > a {
                    dialogue += [cues[i].speaker ?? "", cues[i].text]
                    covered.insert(i)
                }
                i += 1
            }
            let visual = ([shot.visual, shot.shot, shot.screenText ?? ""] + shot.tags + (shot.evidence ?? []).map(\.label)).joined(separator: " ")
            let speech = dialogue.filter { !$0.isEmpty }.joined(separator: " ")
            let weight = score(visual, terms) + score(speech, terms)
            if weight > 0 {
                ranked.append((weight, a, "\(stamp(a))~\(stamp(b))초 · \(visual.prefix(95)) · \(speech.prefix(95))"))
            }
        }
        for (i,c) in cues.enumerated() where !covered.contains(i) {
            let line = (c.speaker ?? "") + " " + c.text
            let weight = score(line, terms)
            if weight > 0 { ranked.append((weight, c.start, "\(stamp(c.start))~\(stamp(c.end))초 · 대사 \(line.prefix(120))")) }
        }
        return ranked.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 > $1.0 }.prefix(max(0, limit)).map { $0.2 }
    }

    public static func findShots(_ project: VideoEditProject, query: String, limit: Int = 6) -> [String] {
        guard let shots = project.footageIndex?.cards, !shots.isEmpty else { return ["(영상 색인이 없습니다. AI 탭에서 '영상 색인'을 먼저 만들어야 합니다.)"] }
        let q = tokens(query)
        let hits = shots.map { shot in (shot, score(shot.searchText, q)) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
        guard !hits.isEmpty else { return ["(일치하는 샷 없음)"] }
        return hits.map { shot, _ in
            let where_ = timelineRange(sourcePath: shot.sourcePath, start: shot.start, end: shot.end, in: project)
                .map { "타임라인 \(stamp($0.0))~\(stamp($0.1))초" } ?? "타임라인에 없음"
            return "샷\(shot.id) [\(where_)] \(shot.shot) · \(shot.visual)\(shot.transcript.isEmpty ? "" : " · 대사: \(shot.transcript.prefix(60))")"
        }
    }

    public static func clipList(_ project: VideoEditProject) -> [String] {
        var cursor = 0.0
        return project.clips.enumerated().map { i, clip in
            let d = clip.effectiveDuration
            defer { cursor += d }
            var fx: [String] = []
            if clip.playbackRate != 1 { fx.append("\(clip.playbackRate)배속") }
            if !clip.keyframes.isEmpty { fx.append("키프레임") }
            if clip.isReversed { fx.append("역재생") }
            if clip.speedCurve != nil { fx.append("속도 곡선") }
            if clip.freezeFrame != nil { fx.append("정지 화면") }
            let name = URL(fileURLWithPath: clip.sourcePath).lastPathComponent
            return "#\(i + 1) \(stamp(cursor))~\(stamp(cursor + d))초 \(name) (원본 \(stamp(clip.sourceStart))~\(stamp(clip.sourceEnd))초)\(fx.isEmpty ? "" : " " + fx.joined(separator: "·"))"
        }
    }

    /// 조회 도구 하나를 실행해 결과 글을 돌려줍니다.
    public static func runRead(tool: String, args: [String: Any], project: VideoEditProject) -> String {
        let query = (args["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch tool {
        case "search_transcript":
            let hits = searchTranscript(project, query: query)
            return "search_transcript(\"\(query)\"): " + (hits.isEmpty ? "일치하는 대사 없음" : "\n" + hits.map(format).joined(separator: "\n"))
        case "find_shots":
            return "find_shots(\"\(query)\"):\n" + findShots(project, query: query).joined(separator: "\n")
        case "list_clips":
            return "list_clips:\n" + clipList(project).joined(separator: "\n")
        case "review_edit":
            return EditAgentAnalyst.report(project)
        default:
            return "\(tool): 알 수 없는 조회 도구"
        }
    }

    static func format(_ line: Line) -> String {
        "[\(stamp(line.start))~\(stamp(line.end))초] \(line.speaker.map { "\($0): " } ?? "")\(line.text)"
    }

    /// 프롬프트에 넣을 대사 블록. 짧으면 전부, 길면 요청과 관련된 줄 + 재생 위치 주변만.
    public static func contextBlock(for request: String, project: VideoEditProject, playhead: Double, budget: Int = 2400) -> String {
        let lines = transcript(of: project)
        guard !lines.isEmpty else { return "[대사]\n(자막 없음 — 내용으로 가리키는 지시는 find_shots를 쓰거나 사용자에게 시각을 물어보세요)" }
        let all = lines.map(format)
        if all.joined(separator: "\n").count <= budget {
            return "[대사 — 전체 \(lines.count)줄]\n" + all.joined(separator: "\n")
        }
        var picked = Set(searchTranscript(project, query: request, limit: 10).map(\.start))
        for line in lines where abs(line.start - playhead) < 15 || (line.start <= playhead && line.end >= playhead) { picked.insert(line.start) }
        var out: [String] = []
        var size = 0
        for line in lines where picked.contains(line.start) {
            let s = format(line)
            guard size + s.count < budget else { break }
            out.append(s)
            size += s.count + 1
        }
        return "[대사 — 전체 \(lines.count)줄 중 요청·재생 위치 관련 \(out.count)줄. 더 필요하면 search_transcript]\n" + out.joined(separator: "\n")
    }
}
