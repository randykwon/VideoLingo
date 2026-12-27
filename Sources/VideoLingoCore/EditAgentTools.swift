import Foundation

// MARK: - 대신 해주는 말로 편집 에이전트 도구 체계 (Phase 1)

/// 에이전트 챗봇이 타임라인·색보정·음성·효과음·전환·전문편집을 직접 수행하는 단위 작업입니다.
public struct EditAgentAction: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        case setAspectRatio(VideoEditAspectPreset)
        case runDynamicReframe
        case clearDynamicReframe
        case applyDesignTemplate(VideoDesignTemplate)
        case applyLUTPreset(BuiltInLUTPreset)
        case adjustColor(
            brightnessDelta: Double?,
            contrastDelta: Double?,
            saturationDelta: Double?,
            warmthDelta: Double?,
            reset: Bool
        )
        case configureVoiceEnhancement(
            noiseReduction: Bool?,
            voiceRestoration: Bool?,
            dereverb: Bool?,
            strength: Double?,
            reset: Bool
        )
        /// time이 nil이면 재생 위치.
        case insertSFX(sfxID: String, title: String, time: Double? = nil)
        case applyTransitionToAllClips(type: VideoTransitionType, duration: Double)
        case toggleReverseSelectedClip(enable: Bool?)
        case setStabilizationSelectedClip(enabled: Bool, strength: StabilizationStrength)
        case applySpeedCurvePreset(SpeedCurvePreset)
        case insertFreezeFrame(duration: Double, time: Double? = nil)
        case setExportPreset(resolution: VideoEditResolutionPreset?, frameRate: VideoEditFrameRatePreset?)
        case cutRange(start: Double, end: Double)
        case keepRange(start: Double, end: Double)
        case setSpeedRange(start: Double, end: Double, rate: Double)
        case splitAt(time: Double)
        case addSubtitleAtPlayhead(text: String)
        case addSubtitleAt(time: Double, text: String)
        case editSubtitle(time: Double, text: String)
        case styleSubtitles(EditSubtitleStyle)
        /// 영상은 두고 자막만 지우기. 시각이 없으면 전부.
        case removeSubtitles(start: Double?, end: Double?)
        /// 자막 시각 옮기기·보이는 시간 늘이기. 시각이 없으면 전부.
        case timeSubtitle(time: Double?, shift: Double, extend: Double)
        /// 자막 전체를 한 가지 방식으로 다시 쓰기(번역·말투). lines는 실행 전에 앱이 모델에게 나눠 물어 채웁니다.
        case rewriteSubtitles(instruction: String, lines: [SubtitleRewrite])
        /// 긴 자막을 뜻에 맞게 나누기. marks는 실행 전에 앱이 모델에게 물어 채우고, 비어 있으면 규칙으로만 나눕니다.
        case phraseSubtitles(marks: [CaptionMarks])
        case removeStickers(id: String?, time: Double?)
        /// 클립 순서. 번호는 1부터.
        case moveClip(from: Int, to: Int, swap: Bool)
        case setVolume(EditSoundCommand)
        case colorRange(EditColorRange)
        case autoZoom(style: String)
        case graphic(GraphicCommand)
        case addSticker(id: String, time: Double?, duration: Double, position: String)
        case randomCut(RandomTrackCut)
        case indexPeople
        /// 인물의 이름과 공개 정보를 스스로 찾기. nil이면 아직 모르는 사람들.
        case findPeopleInfo(who: String?)
        case removeSilences
        case seek(time: Double)
        case play
        case pause
        case undo
    }

    public let id: UUID
    public var kind: Kind
    public var isEnabled: Bool
    public var summary: String

    public init(id: UUID = UUID(), kind: Kind, isEnabled: Bool = true, summary: String? = nil) {
        self.id = id
        self.kind = kind
        self.isEnabled = isEnabled
        self.summary = summary ?? Self.defaultSummary(for: kind)
    }

    /// 타임라인에 되돌리기 가능한 실질 변경을 가하는지 여부 (단순 재생/이동은 false).
    public var mutatesProject: Bool {
        switch kind {
        case .play, .pause, .seek, .undo, .indexPeople, .findPeopleInfo:
            return false
        default:
            return true
        }
    }

    /// 대량 컷 등 사용자가 검토하는 것이 안전한 작업인지 여부.
    public var isDestructiveCut: Bool {
        switch kind {
        case .cutRange, .keepRange, .removeSilences, .randomCut:
            return true
        default:
            return false
        }
    }

    public static func defaultSummary(for kind: Kind) -> String {
        switch kind {
        case .setAspectRatio(let preset):
            return "화면 비율을 \(preset.title)(으)로 변경"
        case .runDynamicReframe:
            return "움직이는 인물 추적 동적 리프레임 실행"
        case .clearDynamicReframe:
            return "동적 리프레임 추적 해제"
        case .applyDesignTemplate(let tpl):
            return "디자인 템플릿 '\(tpl.title)' 적용"
        case .applyLUTPreset(let lut):
            return lut == .none ? "LUT 프리셋 해제" : "LUT '\(lut.title)' 색감 적용"
        case .adjustColor(let b, let c, let s, let w, let reset):
            if reset { return "색상 보정 초기화" }
            var parts: [String] = []
            if let b { parts.append(b >= 0 ? "밝기 올림" : "밝기 낮춤") }
            if let c { parts.append(c >= 0 ? "대비 강화" : "대비 완화") }
            if let s { parts.append(s >= 0 ? "채도 높임" : "채도 낮춤") }
            if let w { parts.append(w >= 0 ? "따뜻한 색온도" : "차가운 색온도") }
            return parts.isEmpty ? "색상 미세 조정" : "색상 조정 (\(parts.joined(separator: " · ")))"
        case .configureVoiceEnhancement(let nr, let vr, let dr, _, let reset):
            if reset { return "AI 음성 보정 전체 해제" }
            var parts: [String] = []
            if nr == true { parts.append("배경 잡음 제거") }
            if vr == true { parts.append("AI 대사 복원") }
            if dr == true { parts.append("잔향 제거") }
            if nr == false { parts.append("잡음 제거 끔") }
            if vr == false { parts.append("대사 복원 끔") }
            if dr == false { parts.append("잔향 제거 끔") }
            return parts.isEmpty ? "AI 음성 보정 설정" : "AI 음성: \(parts.joined(separator: " · "))"
        case .insertSFX(_, let title, let time):
            return "\(time.map(formatSec) ?? "현재 위치")에 효과음 '\(title)' 삽입"
        case .applyTransitionToAllClips(let type, let dur):
            return type == .none
                ? "모든 클립 전환 효과 제거"
                : "모든 클립에 '\(type.title)' 전환(\(String(format: "%.1f", dur))초) 적용"
        case .toggleReverseSelectedClip(let enable):
            if let enable { return enable ? "선택 클립 역재생 켜기" : "선택 클립 역재생 끄기" }
            return "선택 클립 역재생 전환"
        case .setStabilizationSelectedClip(let enabled, let strength):
            return enabled ? "선택 클립 흔들림 보정(\(strength.title)) 켜기" : "선택 클립 흔들림 보정 끄기"
        case .applySpeedCurvePreset(let preset):
            return "속도 곡선 '\(preset.title)' 적용"
        case .styleSubtitles(let style): return style.summary
        case .removeSubtitles(let start, let end):
            guard let start else { return "보이는 자막 모두 지우기 (영상은 그대로)" }
            guard let end, end - start >= 0.05 else { return "\(formatSec(start)) 자막 지우기 (영상은 그대로)" }
            return "\(formatSec(start)) ~ \(formatSec(end)) 자막 지우기 (영상은 그대로)"
        case .setVolume(let command): return command.summary
        case .timeSubtitle(let time, let shift, let extend):
            let what = shift != 0 ? String(format: "%.1f초 %@", abs(shift), shift > 0 ? "늦추기" : "당기기") : String(format: "%.1f초 %@", abs(extend), extend > 0 ? "더 보이기" : "짧게")
            return "\(time.map { formatSec($0) + " 자막" } ?? "모든 자막") \(what)"
        case .phraseSubtitles: return "긴 자막을 뜻에 맞게 나누기"
        case .rewriteSubtitles(let instruction, let lines): return "자막 \(lines.count)줄 다시 쓰기 (\(instruction.prefix(24)))"
        case .removeStickers(let id, let time):
            return [time.map(formatSec), id.flatMap { id in StickerLibrary.catalog.first { $0.id == id }?.title }].compactMap { $0 }.joined(separator: " ") + (id == nil && time == nil ? "모든 스티커 지우기" : " 스티커 지우기")
        case .moveClip(let from, let to, let swap): return swap ? "\(from)번과 \(to)번 클립 순서 바꾸기" : "\(from)번 클립을 \(to)번째로 옮기기"
        case .colorRange(let range): return range.summary
        case .insertFreezeFrame(let duration, let time):
            return "\(time.map(formatSec) ?? "현재 위치")에 \(String(format: "%.1f", duration))초 프리즈 프레임 삽입"
        case .setExportPreset(let res, let fps):
            var parts: [String] = []
            if let res { parts.append(res.title) }
            if let fps { parts.append(fps.title) }
            return "출력 설정 변경 (\(parts.joined(separator: " · ")))"
        case .cutRange(let start, let end):
            return "\(formatSec(start)) ~ \(formatSec(end)) 구간 삭제"
        case .keepRange(let start, let end):
            return "\(formatSec(start)) ~ \(formatSec(end)) 구간만 남기기"
        case .setSpeedRange(let start, let end, let rate):
            return "\(formatSec(start)) ~ \(formatSec(end)) 구간 \(String(format: "%.2g", rate))배속"
        case .splitAt(let time):
            return "\(formatSec(time)) 위치에서 클립 분할"
        case .addSubtitleAtPlayhead(let text):
            return "현재 위치에 자막 ‘\(text)’ 추가"
        case .randomCut(let cut):
            return cut.summary
        case .indexPeople:
            return "타임라인에 나오는 인물 색인"
        case .findPeopleInfo(let who):
            return "\(who.map { "‘\($0)’ " } ?? "인물 ")이름·정보 자동 찾기"
        case .removeSilences:
            return "무음 구간 자동 감지 및 제거"
        case .seek(let time):
            return "\(formatSec(time)) 위치로 이동"
        case .play:
            return "타임라인 재생"
        case .pause:
            return "타임라인 일시 정지"
        case .undo:
            return "직전 편집 실행 취소"
        case .addSubtitleAt(let time, let text):
            return "\(formatSec(time))에 자막 '\(text.prefix(20))' 추가"
        case .editSubtitle(let time, let text):
            return "\(formatSec(time)) 자막을 '\(text.prefix(20))'(으)로 수정"
        case .autoZoom(let style):
            let title = AutoZoomPlanner.Style(rawValue: style)?.title ?? style
            return "자막 강조 지점에 자동 줌(\(title))"
        case .graphic(let command): return command.summary
        case .addSticker(let id, let time, let duration, _):
            let title = StickerLibrary.catalog.first { $0.id == id }?.title ?? id
            return "\(time.map { formatSec($0) } ?? "재생 위치")에 스티커 '\(title)' \(String(format: "%.1f", duration))초"
        }
    }

    private static func formatSec(_ s: Double) -> String {
        let clamped = max(0, s)
        let mins = Int(clamped) / 60
        let secs = clamped - Double(mins * 60)
        return mins > 0 ? String(format: "%d:%04.1f", mins, secs) : String(format: "%.1f초", secs)
    }
}

public struct EditAgentResponse: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case localFastParser
        case llmAgent(String)
    }

    public let reply: String
    public var actions: [EditAgentAction]
    public let source: Source
    /// Set only by the app after every proposed operation passes the second review.
    public var reviewedSteps: [String]?
    /// 답을 만들기 전에 조회한 결과(채팅에 근거로 보여 줌).
    public var lookups: [String] = []
    /// 편집 대신 사용자에게 고르라고 묻는 질문.
    public var question: EditAgentQuestion?
    /// 모델 응답 원문(배운 예시로 남길 때 씀).
    public var rawJSON: String?
    /// 저절로 고친 내용(말 경계 맞춤, 응답 고치기).
    public var adjustments: [String] = []
    /// 총괄이 담당별로 구간 지정을 이미 확인했는지. 요청 전체를 한 덩어리로 보는 검사를 되풀이하지 않습니다.
    public var scopeChecked = false
    /// 말로 가리킨 클립의 순번(0부터). 없으면 지금 고른 클립입니다.
    public var clipIndex: Int?

    public init(reply: String, actions: [EditAgentAction], source: Source) {
        self.reply = reply
        self.actions = actions
        self.source = source
    }
}

/// 각 에이전트 도구 실행 결과 (채팅 실행 카드에 표시).
public struct EditAgentExecutionStep: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let summary: String
    public let succeeded: Bool
    public let detail: String?

    public init(id: UUID = UUID(), summary: String, succeeded: Bool, detail: String? = nil) {
        self.id = id
        self.summary = summary
        self.succeeded = succeeded
        self.detail = detail
    }
}

// MARK: - 1. 고속 한국어 로컬 자연어 파서 (복합 절 분할 지원)

public enum EditAgentLocalParser {
    /// Run before production, local and remote routing. Literal captions are data.
    public static func intercept(_ text: String) -> EditAgentResponse? {
        func answer(_ reply: String, _ actions: [EditAgentAction] = []) -> EditAgentResponse {
            .init(reply: reply, actions: actions, source: .localFastParser)
        }
        let compact = text.filter { !$0.isWhitespace }
        let negative = #"지(는)?(마|말|않)|하지마|금지|건드리지|제외|말고|빼고|안돼|안해|하지않|하지말|안(?:바꿔|넣어|지워|잘라|올려)|지말아"#
        if let match = text.firstMatch(of: /^(?:여기에\s*)?자막(?:에|으로)?\s*["“‘']?(.+?)["”’']?\s*(?:이?라고|라는\s*문구를)?\s*(?:써|적어|넣어|추가해|표시해)(?:줘|주세요)?[.!]?$/) {
            let literal = String(match.1).trimmingCharacters(in: .whitespaces)
            if !literal.isEmpty, !literal.contains("말고"), !literal.contains("하지 말"),
               (text.contains("라고") || text.contains("‘") || text.contains("\"") || text.contains("“")) {
                return answer("현재 위치에 자막을 추가합니다.", [.init(kind: .addSubtitleAtPlayhead(text: literal))])
            }
        }
        if compact.range(of: negative, options: .regularExpression) != nil {
            if compact.wholeMatch(of: /(?:잡음|노이즈)제거(?:하지)?말고밝기만(?:올려|높여)(?:줘|주세요)?/) != nil {
                return parse("밝게 해줘", duration: 0, playhead: 0)
            }
            // "효과음은 말고 전환만"처럼 할 일도 함께 말했으면 모델에게 맡깁니다(금지한 작업은 실행 전에 뺍니다).
            if EditAgentIntent.isMixed(text) { return nil }
            return answer("금지하거나 제외한 부분은 변경하지 않았습니다. 추가로 실행할 작업이 있다면 따로 알려 주세요.")
        }
        if PersonIndex.isRequest(text) {
            return answer("타임라인에 나오는 인물을 찾아 색인했습니다.", [.init(kind: .indexPeople)])
        }
        switch RandomTrackCut.read(text) {
        case .ready(let cut)? where !RandomTrackCut.asksForMore(text):
            return answer(cut.summary, [.init(kind: .randomCut(cut))])
        case .needsDuration? where !RandomTrackCut.asksForMore(text):
            var response = answer("몇 분짜리로 만들까요?")
            response.question = .init(question: "몇 분짜리로 만들까요?", options: ["30초", "1분", "3분", "5분"])
            return response
        default: break
        }
        // 여러 트랙에서 뽑아 새로 만드는 요청의 '장면'은 구간 지정이 아닙니다.
        // 구간만 밝게·흑백으로 하는 일은 따로 할 수 있으므로, 다른 말과 섞였으면 모델에게 맡깁니다.
        let parts = verbClauses(text)
        let whole = parts.count > 1 ? "잡음|노이즈|화면비|전환|LUT|루트" : "밝|색감|흑백|색보정|채도|대비|잡음|노이즈|화면비|전환|필터|LUT|루트|색상"
        if RandomTrackCut.read(text) == nil, parts.contains(where: { scoped($0) && $0.filter { !$0.isWhitespace }.range(of: whole, options: .regularExpression) != nil }) {
            return answer("이 도구는 영상 전체에 적용됩니다. 지정한 구간 밖을 보호하기 위해 적용하지 않았습니다.")
        }
        return nil
    }

    public static func scoped(_ text: String) -> Bool {
        // "클립 사이에 전환"은 구간을 가리킨 말이 아니라 모든 이음매입니다.
        let compact = text.filter { !$0.isWhitespace }.replacingOccurrences(of: "(?<!번째|첫|마지막)(?:클립|장면|컷)(?:과클립|과장면|들)?(?:사이사이|사이|간|마다)", with: "", options: .regularExpression)
        if ["모든클립", "전체클립", "영상전체", "전체적으로"].contains(where: compact.contains) { return false }
        return compact.range(of: #"장면|클립|구간|여기만|부분만|[데곳때]만|초부터|초까지|번째컷|첫컷|선택한|(?:앞|뒤|처음|끝|마지막|시작|오프닝|인트로|엔딩|아웃트로)(?:부분)?(?:의|에)?[0-9]+초|[0-9]+초(?:동안)?만|(?:앞|뒷|끝|첫|마지막)부분(?:은|만|을|에)"#, options: .regularExpression) != nil
    }

    public static func violatesScope(_ actions: [EditAgentAction], request: String) -> Bool {
        guard scoped(request) else { return false }
        if actions.contains(where: { if case .randomCut = $0.kind { return true }; return false }) { return false }
        // "5~9초를 지우고 세로로 바꿔줘"의 세로는 구간에 건 말이 아닙니다. 그 작업을 말한 절만 봅니다.
        let clauses = verbClauses(request)
        return actions.contains { action in
            if let tool = EditAgentRelevance.tool(of: action), let words = EditAgentRelevance.evidence[tool] {
                let about = clauses.filter { $0.lowercased().filter { !$0.isWhitespace }.range(of: words, options: .regularExpression) != nil }
                if !about.isEmpty, !about.contains(where: scoped) { return false }
            }
            switch action.kind {
            case .adjustColor, .applyLUTPreset, .configureVoiceEnhancement, .applyTransitionToAllClips,
                 .applyDesignTemplate, .setAspectRatio, .removeSilences, .setExportPreset, .autoZoom,
                 .runDynamicReframe, .clearDynamicReframe: return true
            default: return false
            }
        }
    }

    static func verbClauses(_ text: String) -> [String] {
        EditAgentIntent.unquoted(text).replacingOccurrences(of: #"(?<=[가-힣])고\s+(?!할|하는|한\s|한다|말|했|부르|얘기)|\s그리고\s|(?<!까)지만\s+"#, with: "⟂", options: .regularExpression)
            .components(separatedBy: "⟂")
    }

    /// 한국어 자연어 명령을 LLM 대기 없이 로컬에서 즉시 구조화 액션으로 변환합니다.
    /// 복합 명령("9:16으로 바꾸고 시네마 색감 넣고 잡음 제거해줘")도 모든 절이 인식되면 한 번에 반환합니다.
    /// 모호하거나 창의적 편집(요약·하이라이트·대사 기반 편집 등)이면 `nil`을 반환해 LLM 에이전트로 넘깁니다.
    public static func parse(
        _ rawText: String,
        duration: Double,
        playhead: Double,
        selection: Range<Double>? = nil,
        /// 말로 가리킨 곳을 이미 찾아 playhead로 넘겼는지.
        placed: Bool = false
    ) -> EditAgentResponse? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let result = intercept(trimmed) { return result }
        if EditAgentIntent.isMixed(trimmed) { return nil }

        // "맛있다고 할 때 제목 띄워줘"처럼 다른 곳을 가리키면 재생 위치에 바로 넣지 않고 모델이 시각을 찾게 합니다.
        let elsewhere = !placed && EditAgentIntent.pointsElsewhere(trimmed)
        // 스티커는 빠른 풀이가 못 넣으므로, 함께 말했으면 하나를 빠뜨리지 않게 모델에게 맡깁니다.
        let sticker = EditAgentIntent.unquoted(trimmed).contains("스티커")
        func usable(_ actions: [EditAgentAction]) -> Bool {
            // "자막 전부 없애고 새로 ‘끝’이라고 넣어줘"를 통째로 글로 넣지 않습니다.
            !sticker && !actions.contains {
                switch $0.kind {
                case .addSubtitleAtPlayhead(let text), .addSubtitleAt(_, let text): text.contains("‘") || text.contains("“")
                default: false
                }
            } && (!elsewhere || !actions.contains {
                switch $0.kind {
                case .addSubtitleAtPlayhead, .insertSFX, .insertFreezeFrame, .graphic: true
                case .editSubtitle(let time, _): abs(time - playhead) < 0.001
                default: false
                }
            })
        }

        // 1) 접속사/쉼표/"~고 "로 복합 절을 먼저 분할해 모든 절이 로컬 도구로 해석되면 일괄 반환
        let clauses = splitClauses(trimmed)
        if clauses.count >= 2 {
            var allActions: [EditAgentAction] = []
            var allMatched = true
            for clause in clauses {
                if let parsed = parseSingleClause(clause, duration: duration, playhead: playhead, selection: selection) {
                    // "10초에 딩동, 20초에 우쉬"는 절마다 적은 시각에 넣습니다.
                    allActions.append(contentsOf: EditAgentIntent.spokenTime(clause, total: duration).flatMap { EditAgentIntent.placing(parsed, at: $0) } ?? parsed)
                } else {
                    allMatched = false
                    break
                }
            }
            if allMatched && !allActions.isEmpty && usable(allActions) {
                let summaryText = allActions.map(\.summary).joined(separator: ", ")
                return EditAgentResponse(
                    reply: "\(allActions.count)개 편집 작업을 실행합니다: \(summaryText)",
                    actions: allActions,
                    source: .localFastParser
                )
            }
            // 복합 문장인데 일부 절을 로컬로 해석하지 못하면 LLM 에이전트로 넘김
            return nil
        }

        // 2) 단일 절 명령 처리
        if let single = parseSingleClause(trimmed, duration: duration, playhead: playhead, selection: selection), usable(single) {
            return EditAgentResponse(
                reply: single.count == 1 ? single[0].summary : "\(single.count)개 작업을 준비했습니다.",
                actions: single,
                source: .localFastParser
            )
        }
        return nil
    }

    private static func splitClauses(_ text: String) -> [String] {
        // 자막 추가 명령은 내부에 쉼표/접속사가 있을 수 있으므로 분할하지 않음
        let lower = text.lowercased()
        if lower.hasPrefix("자막") || lower.hasPrefix("여기에 자막") {
            return [text]
        }
        let separators = [" 그리고 ", " 하고 ", " 다음에 ", " 그다음 ", " 및 ", ", ", ","]
        var chunks = [text]
        for sep in separators {
            chunks = chunks.flatMap { $0.components(separatedBy: sep) }
        }
        // 한국어 어미 "~고 " 분할 (예: "바꾸고 시네마", "넣고 잡음")
        chunks = chunks.flatMap { chunk -> [String] in
            let pattern = #"(?<=[가-힣0-9])고\s+(?!할|하는|한\s|한다|말|했|부르|얘기)"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return [chunk] }
            let ns = chunk as NSString
            let matches = regex.matches(in: chunk, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return [chunk] }
            var out: [String] = []
            var start = 0
            for m in matches {
                let end = m.range.location
                if end > start {
                    out.append(ns.substring(with: NSRange(location: start, length: end - start)))
                }
                start = m.range.location + m.range.length
            }
            if start < ns.length {
                out.append(ns.substring(from: start))
            }
            return out
        }
        return chunks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func parseSingleClause(
        _ clause: String,
        duration: Double,
        playhead: Double,
        selection: Range<Double>?
    ) -> [EditAgentAction]? {
        let compact = clause
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ".?!。"))

        // "정사각형으로 만들어"는 사각형을 그리라는 말이 아니라 화면 비율입니다.
        if compact.range(of: "정사각(?:형)?(?:으로|비율|화면|영상)", options: .regularExpression) != nil, compact.range(of: "추가|넣|그려", options: .regularExpression) == nil {
            return [EditAgentAction(kind: .setAspectRatio(.square1x1))]
        }
        // "세로 화면에 60프레임으로"는 두 가지를 함께 말한 것입니다.
        func says(_ pattern: String) -> Bool { compact.range(of: pattern, options: .regularExpression) != nil }
        let shape: VideoEditAspectPreset? = says("9:16|9대16|세로(?!로자막|글)") ? .shortForm9x16 : says("16:9|16대9|가로(?:로|화면|영상|비율)") ? .landscape16x9 : says("1:1|1대1|정사각") ? .square1x1 : nil
        let rate: VideoEditFrameRatePreset? = says("60(?:fps|프레임)") ? .fps60 : says("30(?:fps|프레임)") ? .fps30 : says("24(?:fps|프레임)") ? .fps24 : nil
        let size: VideoEditResolutionPreset? = says("4k|2160") ? .p2160 : says("1080|fhd") ? .p1080 : says("720p?") ? .p720 : nil
        if let shape, rate != nil || size != nil, !says("자막|제목|넣어|추가") {
            return [.init(kind: .setAspectRatio(shape)), .init(kind: .setExportPreset(resolution: size, frameRate: rate))]
        }
        if let kind = GraphicCommand.parse(clause, playhead: playhead) { return [.init(kind: kind)] }
        // 1) 기존 EditUtterance 기본 명령 호환
        let basic = EditUtterance.parse(clause, duration: duration, playhead: playhead, selection: selection)
        switch basic {
        case .play: return [EditAgentAction(kind: .play)]
        case .pause: return [EditAgentAction(kind: .pause)]
        case .seek(let t): return [EditAgentAction(kind: .seek(time: t))]
        case .undo: return [EditAgentAction(kind: .undo)]
        case .split(let t): return [EditAgentAction(kind: .splitAt(time: t))]
        case .caption(let words): return [EditAgentAction(kind: .addSubtitleAtPlayhead(text: words))]
        case .silence: return [EditAgentAction(kind: .removeSilences)]
        case .plan(let opKind):
            switch opKind {
            case .cutRange(let s, let e): return [EditAgentAction(kind: .cutRange(start: s, end: e))]
            case .keepRanges(let rs):
                if let first = rs.first { return [EditAgentAction(kind: .keepRange(start: first.start, end: first.end))] }
            case .setSpeed(let s, let e, let r):
                return [EditAgentAction(kind: .setSpeedRange(start: s, end: e, rate: r))]
            default: break
            }
        case .help, .status, .review, .discard, .apply, .invalid, .planner:
            break
        }

        // 2) 영상 전체 디자인 템플릿 (6종)
        if compact.contains("템플릿") || compact.contains("스타일") {
            if compact.contains("쇼츠") || compact.contains("바이럴") || compact.contains("숏폼") {
                return [EditAgentAction(kind: .applyDesignTemplate(.shortsViral))]
            }
            if compact.contains("예능") || compact.contains("하이라이트") {
                return [EditAgentAction(kind: .applyDesignTemplate(.varietyPop))]
            }
            if compact.contains("브이로그") || compact.contains("vlog") {
                return [EditAgentAction(kind: .applyDesignTemplate(.cinematicVlog))]
            }
            if compact.contains("테크") || compact.contains("리뷰") {
                return [EditAgentAction(kind: .applyDesignTemplate(.techReview))]
            }
            if compact.contains("다큐") {
                return [EditAgentAction(kind: .applyDesignTemplate(.documentaryFilm))]
            }
            if compact.contains("레트로") || compact.contains("vhs") {
                return [EditAgentAction(kind: .applyDesignTemplate(.retroVHS))]
            }
        }

        // 3) 화면 비율 & 동적 리프레임
        if compact.contains("인물추적") || compact.contains("동적리프레임") || compact.contains("자동리프레임") || compact.contains("얼굴추적") {
            if compact.contains("해제") || compact.contains("끄") || compact.contains("꺼") {
                return [EditAgentAction(kind: .clearDynamicReframe)]
            }
            return [EditAgentAction(kind: .runDynamicReframe)]
        }
        if compact.contains("9:16") || compact.contains("9대16") || compact.contains("세로영상") || compact.contains("세로로") || compact.contains("숏폼비율") || compact.contains("숏폼으로") {
            return [EditAgentAction(kind: .setAspectRatio(.shortForm9x16))]
        }
        if compact.contains("16:9") || compact.contains("16대9") || compact.contains("가로영상") || compact.contains("가로로") {
            return [EditAgentAction(kind: .setAspectRatio(.landscape16x9))]
        }
        if compact.contains("1:1") || compact.contains("1대1") || compact.contains("정사각") {
            return [EditAgentAction(kind: .setAspectRatio(.square1x1))]
        }
        if compact.contains("원본비율") {
            return [EditAgentAction(kind: .setAspectRatio(.original))]
        }

        // "말소리가 울려서 잘 안 들려"는 색을 선명하게 하는 말이 아닙니다.
        if compact.range(of: "(?:말소리|목소리|음성|대사).*(?:또렷|선명|안들|울려|울리|웅웅|먹먹)", options: .regularExpression) != nil {
            let echo = compact.range(of: "울려|울리|웅웅", options: .regularExpression) != nil
            return [EditAgentAction(kind: .configureVoiceEnhancement(noiseReduction: nil, voiceRestoration: true, dereverb: echo ? true : nil, strength: nil, reset: false))]
        }

        // 4) LUT 프리셋 & 색상 보정
        if compact.contains("틸앤오렌지") || compact.contains("틸오렌지") || (compact.contains("시네마") && (compact.contains("색") || compact.contains("lut") || compact.contains("필터"))) {
            return [EditAgentAction(kind: .applyLUTPreset(.tealOrange))]
        }
        if compact.contains("코닥") || (compact.contains("필름") && (compact.contains("색") || compact.contains("lut") || compact.contains("톤"))) {
            return [EditAgentAction(kind: .applyLUTPreset(.kodakFilm))]
        }
        if compact.contains("흑백") || compact.contains("모노크롬") || compact.contains("느와르") {
            return [EditAgentAction(kind: .applyLUTPreset(.monoNoir))]
        }
        if compact.contains("비비드") || compact.contains("화사") {
            return [EditAgentAction(kind: .applyLUTPreset(.vividShorts))]
        }
        if compact.contains("파스텔") {
            return [EditAgentAction(kind: .applyLUTPreset(.pastelVlog))]
        }
        if compact.contains("색감초기화") || compact.contains("색상초기화") || compact.contains("lut해제") || compact.contains("색보정초기화") {
            return [EditAgentAction(kind: .adjustColor(brightnessDelta: nil, contrastDelta: nil, saturationDelta: nil, warmthDelta: nil, reset: true))]
        }
        if compact.contains("밝게") || compact.contains("밝기올") || compact.contains("밝기높") {
            return [EditAgentAction(kind: .adjustColor(brightnessDelta: 0.08, contrastDelta: nil, saturationDelta: nil, warmthDelta: nil, reset: false))]
        }
        if compact.contains("어둡게") || compact.contains("밝기낮") || compact.contains("밝기줄") {
            return [EditAgentAction(kind: .adjustColor(brightnessDelta: -0.08, contrastDelta: nil, saturationDelta: nil, warmthDelta: nil, reset: false))]
        }
        if compact.contains("채도높") || compact.contains("채도올") || compact.contains("선명하게") {
            return [EditAgentAction(kind: .adjustColor(brightnessDelta: nil, contrastDelta: 0.08, saturationDelta: 0.22, warmthDelta: nil, reset: false))]
        }
        if compact.contains("따뜻하게") || compact.contains("따뜻한색") {
            return [EditAgentAction(kind: .adjustColor(brightnessDelta: nil, contrastDelta: nil, saturationDelta: nil, warmthDelta: 0.28, reset: false))]
        }
        if compact.contains("차갑게") || compact.contains("시원하게") || compact.contains("차가운색") {
            return [EditAgentAction(kind: .adjustColor(brightnessDelta: nil, contrastDelta: nil, saturationDelta: nil, warmthDelta: -0.28, reset: false))]
        }

        // 5) AI 음성 복원 · 잡음 제거 · 잔향 제거
        let turnOff = compact.contains("끄") || compact.contains("꺼") || compact.contains("해제")
        if compact.contains("음성보정") || compact.contains("목소리정리") {
            return [EditAgentAction(kind: .configureVoiceEnhancement(
                noiseReduction: !turnOff, voiceRestoration: !turnOff, dereverb: !turnOff, strength: nil, reset: turnOff
            ))]
        }
        if compact.contains("잡음제거") || compact.contains("노이즈제거") || compact.contains("소음제거") {
            return [EditAgentAction(kind: .configureVoiceEnhancement(
                noiseReduction: !turnOff, voiceRestoration: nil, dereverb: nil, strength: nil, reset: false
            ))]
        }
        if compact.contains("대사복원") || compact.contains("목소리또렷") || compact.contains("음성복원") || compact.contains("목소리선명") {
            return [EditAgentAction(kind: .configureVoiceEnhancement(
                noiseReduction: nil, voiceRestoration: !turnOff, dereverb: nil, strength: nil, reset: false
            ))]
        }
        if compact.contains("잔향제거") || compact.contains("울림제거") || compact.contains("에코제거") {
            return [EditAgentAction(kind: .configureVoiceEnhancement(
                noiseReduction: nil, voiceRestoration: nil, dereverb: !turnOff, strength: nil, reset: false
            ))]
        }

        // 6) 내장 프로 효과음(SFX) 삽입
        if compact.contains("효과음") || compact.contains("소리넣") || compact.contains("사운드넣") || compact.contains("우쉬") || compact.contains("후쉬") || compact.contains("셔터") || compact.contains("딩동") || compact.contains("비프") {
            if compact.contains("우쉬") || compact.contains("후쉬") || compact.contains("whoosh") {
                return [EditAgentAction(kind: .insertSFX(sfxID: "sfx-whoosh", title: "시네마 우쉬 (Whoosh)"))]
            }
            if compact.contains("팝") || compact.contains("뿅") || compact.contains("버블") || compact.contains("pop") {
                return [EditAgentAction(kind: .insertSFX(sfxID: "sfx-pop", title: "팝 버블 (Pop)"))]
            }
            if compact.contains("딩") || compact.contains("벨") || compact.contains("ding") {
                return [EditAgentAction(kind: .insertSFX(sfxID: "sfx-ding", title: "맑은 딩동 (Ding)"))]
            }
            if compact.contains("붐") || compact.contains("임팩트") || compact.contains("boom") {
                return [EditAgentAction(kind: .insertSFX(sfxID: "sfx-boom", title: "임팩트 붐 (Cinema Boom)"))]
            }
            if compact.contains("셔터") || compact.contains("찰칵") || compact.contains("shutter") {
                return [EditAgentAction(kind: .insertSFX(sfxID: "sfx-shutter", title: "카메라 셔터 (Shutter)"))]
            }
            if compact.contains("글리치") || compact.contains("glitch") {
                return [EditAgentAction(kind: .insertSFX(sfxID: "sfx-glitch", title: "디지털 글리치 (Glitch)"))]
            }
            if compact.contains("비프") || compact.contains("삐") || compact.contains("beep") {
                return [EditAgentAction(kind: .insertSFX(sfxID: "sfx-beep", title: "카운트다운 비프 (Beep)"))]
            }
            if compact.contains("라이저") || compact.contains("긴장") || compact.contains("riser") {
                return [EditAgentAction(kind: .insertSFX(sfxID: "sfx-riser", title: "서스펜스 라이저 (Riser)"))]
            }
        }

        // 7) 전환 효과 일괄 적용/제거
        if compact.contains("전환") || compact.contains("디졸브") || compact.contains("페이드") || compact.contains("와이프") || compact.contains("줌인전환") {
            if compact.contains("제거") || compact.contains("없애") || compact.contains("삭제") || compact.contains("끄") {
                return [EditAgentAction(kind: .applyTransitionToAllClips(type: .none, duration: 0))]
            }
            if compact.contains("디졸브") || compact.contains("부드럽게전환") {
                return [EditAgentAction(kind: .applyTransitionToAllClips(type: .crossDissolve, duration: 0.45))]
            }
            if compact.contains("암전") || compact.contains("블랙") {
                return [EditAgentAction(kind: .applyTransitionToAllClips(type: .fadeToBlack, duration: 0.5))]
            }
            if compact.contains("화이트") || compact.contains("플래시") {
                return [EditAgentAction(kind: .applyTransitionToAllClips(type: .fadeToWhite, duration: 0.4))]
            }
            if compact.contains("줌인") || compact.contains("확대전환") {
                return [EditAgentAction(kind: .applyTransitionToAllClips(type: .zoomIn, duration: 0.4))]
            }
            if compact.contains("슬라이드") {
                return [EditAgentAction(kind: .applyTransitionToAllClips(type: .slideLeft, duration: 0.4))]
            }
            if compact.contains("와이프") {
                return [EditAgentAction(kind: .applyTransitionToAllClips(type: .wipeLeft, duration: 0.4))]
            }
        }

        // 8) 1단계 전문 편집 (역재생 · 흔들림 보정 · 프리즈 프레임 · 속도 곡선)
        if compact.contains("역재생") || compact.contains("거꾸로재생") {
            return [EditAgentAction(kind: .toggleReverseSelectedClip(enable: !turnOff))]
        }
        if compact.contains("흔들림보정") || compact.contains("손떨림보정") || compact.contains("안정화") {
            let strength: StabilizationStrength = compact.contains("강하") ? .strong : (compact.contains("약하") ? .subtle : .medium)
            return [EditAgentAction(kind: .setStabilizationSelectedClip(enabled: !turnOff, strength: strength))]
        }
        if compact.contains("프리즈프레임") || compact.contains("정지화면") || compact.contains("화면멈춤") {
            let dur = extractSeconds(from: compact) ?? 2.0
            return [EditAgentAction(kind: .insertFreezeFrame(duration: min(10.0, max(0.5, dur))))]
        }
        if compact.contains("속도곡선") || compact.contains("스피드램프") || compact.contains("히어로슬로우") || compact.contains("불릿타임") || compact.contains("몽타주속도") {
            if compact.contains("해제") || compact.contains("끄") {
                return [EditAgentAction(kind: .applySpeedCurvePreset(.none))]
            }
            if compact.contains("불릿") {
                return [EditAgentAction(kind: .applySpeedCurvePreset(.bulletTime))]
            }
            if compact.contains("몽타주") {
                return [EditAgentAction(kind: .applySpeedCurvePreset(.montage))]
            }
            if compact.contains("점프인") {
                return [EditAgentAction(kind: .applySpeedCurvePreset(.jumpIn))]
            }
            if compact.contains("점프아웃") {
                return [EditAgentAction(kind: .applySpeedCurvePreset(.jumpOut))]
            }
            return [EditAgentAction(kind: .applySpeedCurvePreset(.heroMoment))]
        }

        // 9) 출력 해상도 & 프레임레이트 설정
        var res: VideoEditResolutionPreset?
        var fps: VideoEditFrameRatePreset?
        if compact.contains("4k") || compact.contains("2160") { res = .p2160 }
        else if compact.contains("1080") || compact.contains("fhd") { res = .p1080 }
        else if compact.contains("720") { res = .p720 }
        if compact.contains("60fps") || compact.contains("60프레임") { fps = .fps60 }
        else if compact.contains("30fps") || compact.contains("30프레임") { fps = .fps30 }
        else if compact.contains("24fps") || compact.contains("24프레임") { fps = .fps24 }
        if res != nil || fps != nil {
            return [EditAgentAction(kind: .setExportPreset(resolution: res, frameRate: fps))]
        }

        return nil
    }

    private static func extractSeconds(from compact: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)초"#),
              let match = regex.firstMatch(in: compact, range: NSRange(compact.startIndex..., in: compact)),
              let range = Range(match.range(at: 1), in: compact) else {
            return nil
        }
        return Double(compact[range])
    }
}

// MARK: - 2. LLM 에이전트 프롬프트 빌더 & JSON Tool-Calling 파서

public enum EditAgentPromptBuilder {

    /// 도구 설명은 EditAgentCatalog 한곳에서 만듭니다.
    public static var systemPrompt: String { EditAgentCatalog.systemPrompt(allowReads: true) }

    public static func buildUserPrompt(
        userRequest: String,
        project: VideoEditProject,
        currentTime: Double,
        selectedClipIDs: Set<UUID>,
        recentHistory: [(user: Bool, text: String)] = [],
        /// 글자 수에 맞춰 미리 정리한 대화. 있으면 recentHistory 대신 씁니다.
        conversation: String? = nil,
        readResults: [String] = [],
        extraBlocks: [String] = [],
        videoEvidence: String = "",
        dialogue: String? = nil
    ) -> String {
        let adv = project.colorEffect.advanced
        let voice = project.exportOptions.voiceEnhancement
        let subtitleCount = project.subtitleTracks.reduce(0) { $0 + $1.cues.count }
        let selectedIndices = project.clips.enumerated().compactMap { selectedClipIDs.contains($0.element.id) ? $0.offset + 1 : nil }

        var lines: [String] = [
            "[현재 프로젝트 상태]",
            "- 전체 길이: \(String(format: "%.1f", project.totalDuration))초, 현재 플레이헤드: \(String(format: "%.1f", currentTime))초",
            "- 클립 수: \(project.clips.count)개 (선택 클립 번호: \(selectedIndices.isEmpty ? "없음" : selectedIndices.map(String.init).joined(separator: ",")))",
            "- 화면 비율: \(project.aspectPreset.rawValue) (\(project.aspectPreset.title)), 동적 리프레임: \(project.dynamicReframe?.isActive == true ? "활성" : "비활성")",
            "- 출력 설정: \(project.resolutionPreset.rawValue), \(project.exportOptions.frameRate.rawValue)",
            "- 색감: LUT=\(adv?.lutPreset.rawValue ?? "none"), 밝기=\(String(format: "%.2f", project.colorEffect.brightness)), 대비=\(String(format: "%.2f", project.colorEffect.contrast)), 채도=\(String(format: "%.2f", project.colorEffect.saturation))",
            "- AI 음성 보정: 잡음제거=\(voice.enableNoiseReduction), 대사복원=\(voice.enableVoiceRestoration), 잔향제거=\(voice.enableDereverb)",
            "- 영상 트랙: " + (["V1 클립 \(project.clips.count)개"] + project.videoLanes.enumerated().map { "V\($0.offset + 2) 클립 \($0.element.items.count)개" }).joined(separator: ", "),
            "- 자막 큐 수: \(subtitleCount)개, BGM/오디오 트랙: \(project.mixTracks.count)개"
        ]

        for layer in project.graphicLayers.reversed().filter({ $0.active(currentTime) }).prefix(8) {
            lines.append("- 화면 그래픽 \(layer.kind.rawValue) · \(layer.ink.rawValue) · \(layer.locked ? "잠김" : "편집 가능") · \(layer.text.prefix(48))")
        }
        if !videoEvidence.isEmpty { lines.append(videoEvidence) }
        if let dialogue {
            if !dialogue.isEmpty { lines.append(dialogue) }
        } else {
            lines.append(EditAgentGrounding.contextBlock(for: userRequest, project: project, playhead: currentTime))
        }
        lines.append(contentsOf: extraBlocks)
        if !readResults.isEmpty {
            lines.append("[조회 결과]")
            lines.append(contentsOf: readResults)
        }

        if let conversation, !conversation.isEmpty {
            lines.append("## 지금까지의 대화 (‘그거’, ‘아까처럼’은 여기서 찾으세요. ‘실행함’은 이미 끝난 일이니 다시 넣지 마세요)")
            lines.append(conversation)
        } else if !recentHistory.isEmpty {
            lines.append("[최근 대화]")
            for turn in recentHistory.suffix(6) {
                let role = turn.user ? "사용자" : "도우미"
                lines.append("- \(role): \(turn.text.prefix(160))")
            }
        }

        lines.append("[최신 사용자 요청]")
        lines.append(userRequest)
        return lines.joined(separator: "\n")
    }

    public static func parseLLMResponse(
        _ raw: String,
        engineLabel: String,
        duration: Double,
        playhead: Double
    ) -> EditAgentResponse? {
        guard let jsonString = extractJSONObject(from: raw),
              let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let reply = (obj["reply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawActions = obj["actions"] as? [[String: Any]] ?? []

        var actions: [EditAgentAction] = []
        var question: EditAgentQuestion?
        for item in rawActions {
            guard let tool = (item["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                continue
            }
            let args = item["args"] as? [String: Any] ?? [:]
            if tool == "ask_user" {
                question = question ?? EditAgentQuestion.decode(args)
                continue
            }
            // 작은 모델이 같은 도구를 되풀이하는 일이 있어 똑같은 작업은 한 번만 넣습니다.
            if let action = decodeAction(tool: tool, args: args, duration: duration, playhead: playhead),
               !actions.contains(where: { $0.kind == action.kind }) {
                actions.append(action)
            }
        }

        let finalReply = reply.isEmpty
            ? (actions.isEmpty ? "요청을 이해했지만 실행할 편집 도구를 찾지 못했습니다." : "\(actions.count)개의 편집 작업을 준비했습니다.")
            : reply
        // 묻기로 했으면 편집은 하지 않고 질문만 돌려줍니다(추측해서 고치지 않게).
        if let question {
            var asked = EditAgentResponse(reply: reply.isEmpty ? question.question : reply, actions: [], source: .llmAgent(engineLabel))
            asked.question = question
            asked.rawJSON = raw
            return asked
        }
        var response = EditAgentResponse(reply: finalReply, actions: actions, source: .llmAgent(engineLabel))
        response.rawJSON = raw
        return response
    }

    /// 응답에 들어 있는 조회 도구 호출(search_transcript 등)을 꺼냅니다.
    public static func parseReadCalls(_ raw: String) -> [(tool: String, args: [String: Any])] {
        guard let json = extractJSONObject(from: raw), let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["actions"] as? [[String: Any]] else { return [] }
        let reads = EditAgentCatalog.readToolNames
        return items.compactMap { item in
            guard let tool = (item["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), reads.contains(tool) else { return nil }
            return (tool, item["args"] as? [String: Any] ?? [:])
        }
    }

    /// 테스트용: 도구 하나를 해석합니다.
    public static func decodeForTesting(tool: String, args: [String: Any], duration: Double, playhead: Double) -> EditAgentAction? {
        decodeAction(tool: tool, args: args, duration: duration, playhead: playhead)
    }

    private static func decodeAction(
        tool: String,
        args: [String: Any],
        duration: Double,
        playhead: Double
    ) -> EditAgentAction? {
        func doubleVal(_ key: String) -> Double? {
            if let d = args[key] as? Double { return d }
            if let i = args[key] as? Int { return Double(i) }
            if let s = args[key] as? String { return Double(s) }
            return nil
        }
        func boolVal(_ key: String) -> Bool? {
            if let b = args[key] as? Bool { return b }
            if let i = args[key] as? Int { return i != 0 }
            return nil
        }
        func strVal(_ key: String) -> String? {
            (args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        switch tool {
        case "set_aspect_ratio":
            guard let raw = strVal("preset"), let preset = VideoEditAspectPreset(rawValue: raw) else { return nil }
            return EditAgentAction(kind: .setAspectRatio(preset))
        case "run_dynamic_reframe":
            return EditAgentAction(kind: .runDynamicReframe)
        case "clear_dynamic_reframe":
            return EditAgentAction(kind: .clearDynamicReframe)
        case "apply_design_template":
            guard let raw = strVal("template"), let tpl = VideoDesignTemplate(rawValue: raw) else { return nil }
            return EditAgentAction(kind: .applyDesignTemplate(tpl))
        case "apply_lut":
            guard let raw = strVal("preset"), let lut = BuiltInLUTPreset(rawValue: raw) else { return nil }
            return EditAgentAction(kind: .applyLUTPreset(lut))
        case "adjust_color":
            if let s = doubleVal("start"), let e = doubleVal("end") {
                let range = EditColorRange(start: max(0, s), end: min(duration, e), brightness: doubleVal("brightness"), contrast: doubleVal("contrast"),
                                           saturation: doubleVal("saturation"), warmth: doubleVal("warmth"))
                guard range.end - range.start >= 0.2, !range.isEmpty else { return nil }
                return EditAgentAction(kind: .colorRange(range))
            }
            return EditAgentAction(kind: .adjustColor(
                brightnessDelta: doubleVal("brightness"),
                contrastDelta: doubleVal("contrast"),
                saturationDelta: doubleVal("saturation"),
                warmthDelta: doubleVal("warmth"),
                reset: boolVal("reset") ?? false
            ))
        case "configure_voice":
            return EditAgentAction(kind: .configureVoiceEnhancement(
                noiseReduction: boolVal("noiseReduction"),
                voiceRestoration: boolVal("voiceRestoration"),
                dereverb: boolVal("dereverb"),
                strength: doubleVal("strength"),
                reset: boolVal("reset") ?? false
            ))
        case "insert_sfx":
            let id = strVal("sfxId") ?? "sfx-whoosh"
            let titleMap: [String: String] = [
                "sfx-whoosh": "시네마 우쉬 (Whoosh)",
                "sfx-pop": "팝 버블 (Pop)",
                "sfx-ding": "맑은 딩동 (Ding)",
                "sfx-boom": "임팩트 붐 (Cinema Boom)",
                "sfx-shutter": "카메라 셔터 (Shutter)",
                "sfx-glitch": "디지털 글리치 (Glitch)",
                "sfx-beep": "카운트다운 비프 (Beep)",
                "sfx-riser": "서스펜스 라이저 (Riser)"
            ]
            guard let title = titleMap[id] else { return nil }
            return EditAgentAction(kind: .insertSFX(sfxID: id, title: title, time: doubleVal("time").map { min(max(0, $0), max(0, duration - 0.05)) }))
        case "style_subtitle":
            let style = EditSubtitleStyle(size: doubleVal("size"), position: strVal("position").flatMap(EditSubtitleStyle.Position.init(rawValue:)),
                                          color: strVal("color").flatMap(GraphicInk.init(rawValue:)), bold: boolVal("bold"),
                                          background: boolVal("background"), visible: boolVal("visible"))
            return style.isEmpty ? nil : EditAgentAction(kind: .styleSubtitles(style))
        case "delete_subtitle":
            if let s = doubleVal("start") {
                guard s >= 0, s <= duration else { return nil }
                return EditAgentAction(kind: .removeSubtitles(start: s, end: doubleVal("end").map { min(duration, max(s, $0)) }))
            }
            return boolVal("all") == true ? EditAgentAction(kind: .removeSubtitles(start: nil, end: nil)) : nil
        case "time_subtitle":
            let shift = doubleVal("shift") ?? 0, extend = shift == 0 ? doubleVal("extend") ?? 0 : 0
            guard shift != 0 || extend != 0, doubleVal("time") != nil || boolVal("all") == true else { return nil }
            return EditAgentAction(kind: .timeSubtitle(time: doubleVal("time"), shift: shift, extend: extend))
        case "rewrite_subtitles":
            guard let instruction = strVal("instruction"), !instruction.isEmpty else { return nil }
            return EditAgentAction(kind: .rewriteSubtitles(instruction: instruction, lines: []))
        case "remove_sticker":
            let id = strVal("sticker").flatMap { id in StickerLibrary.catalog.contains { $0.id == id } ? id : nil }
            guard id != nil || doubleVal("time") != nil || boolVal("all") == true else { return nil }
            return EditAgentAction(kind: .removeStickers(id: id, time: doubleVal("time")))
        case "move_clip":
            guard let from = doubleVal("clip"), let to = doubleVal("to"), from >= 1, to >= 1, from <= 9999, to <= 9999, Int(from) != Int(to) else { return nil }
            return EditAgentAction(kind: .moveClip(from: Int(from), to: Int(to), swap: boolVal("swap") ?? false))
        case "fade_audio":
            guard let target = strVal("target").flatMap(EditSoundCommand.Target.init(rawValue:)), target != .effects else { return nil }
            let a = doubleVal("in").map { min(10, max(0, $0)) }, b = doubleVal("out").map { min(10, max(0, $0)) }
            return a == nil && b == nil ? nil : EditAgentAction(kind: .setVolume(.init(target, .fade(in: a, out: b))))
        case "set_volume":
            guard let target = strVal("target").flatMap(EditSoundCommand.Target.init(rawValue:)) else { return nil }
            if let mute = boolVal("mute") { return EditAgentAction(kind: .setVolume(.init(target, .mute(mute)))) }
            guard let percent = doubleVal("percent"), percent >= 0, percent <= 400 else { return nil }
            return EditAgentAction(kind: .setVolume(.init(target, percent < 1 ? .mute(true) : .scale(percent / 100))))
        case "apply_transitions":
            guard let raw = strVal("type"), let type = VideoTransitionType(rawValue: raw) else { return nil }
            let dur = min(2.0, max(0.15, doubleVal("duration") ?? 0.45))
            return EditAgentAction(kind: .applyTransitionToAllClips(type: type, duration: dur))
        case "toggle_reverse":
            return EditAgentAction(kind: .toggleReverseSelectedClip(enable: boolVal("enable")))
        case "set_stabilization":
            let enabled = boolVal("enabled") ?? true
            let strength = StabilizationStrength(rawValue: strVal("strength") ?? "medium") ?? .medium
            return EditAgentAction(kind: .setStabilizationSelectedClip(enabled: enabled, strength: strength))
        case "apply_speed_curve":
            guard let raw = strVal("preset"), let preset = SpeedCurvePreset(rawValue: raw) else { return nil }
            return EditAgentAction(kind: .applySpeedCurvePreset(preset))
        case "insert_freeze_frame":
            let dur = min(10.0, max(0.5, doubleVal("duration") ?? 2.0))
            return EditAgentAction(kind: .insertFreezeFrame(duration: dur, time: doubleVal("time").map { min(max(0, $0), max(0, duration - 0.05)) }))
        case "set_export_preset":
            let res = strVal("resolution").flatMap { VideoEditResolutionPreset(rawValue: $0) }
            let fps = strVal("frameRate").flatMap { VideoEditFrameRatePreset(rawValue: $0) }
            guard res != nil || fps != nil else { return nil }
            return EditAgentAction(kind: .setExportPreset(resolution: res, frameRate: fps))
        case "random_cut":
            guard let d = doubleVal("duration"), d >= 1 else { return nil }
            let numbers = (strVal("tracks") ?? "").compactMap(\.wholeNumberValue).filter { $0 >= 1 }
            return EditAgentAction(kind: .randomCut(RandomTrackCut(tracks: numbers, duration: d, clipLength: doubleVal("clipLength"))))
        case "cut_range":
            guard let s = doubleVal("start"), let e = doubleVal("end"), e - s >= 0.2, s >= 0, e <= max(duration, e) else { return nil }
            return EditAgentAction(kind: .cutRange(start: s, end: min(duration, e)))
        case "keep_range":
            guard let s = doubleVal("start"), let e = doubleVal("end"), e - s >= 0.2, s >= 0 else { return nil }
            return EditAgentAction(kind: .keepRange(start: s, end: min(duration, e)))
        case "set_speed_range":
            guard let s = doubleVal("start"), let e = doubleVal("end"), let r = doubleVal("rate"),
                  e - s >= 0.2, (0.25...3.0).contains(r) else { return nil }
            return EditAgentAction(kind: .setSpeedRange(start: max(0, s), end: min(duration, e), rate: r))
        case "split_at":
            let t = doubleVal("time") ?? playhead
            // 맨 앞이나 맨 끝은 나눌 곳이 아닙니다. 안쪽으로 옮기면 0.2초 조각만 생기므로 그대로 넘겨 적용 전 검증에서 막습니다.
            guard t > 0.05, t < duration - 0.05 else { return EditAgentAction(kind: .splitAt(time: t)) }
            return EditAgentAction(kind: .splitAt(time: min(max(0.2, t), max(0.2, duration - 0.2))))
        case "add_subtitle":
            guard let text = strVal("text"), !text.isEmpty else { return nil }
            if let t = doubleVal("time") {
                return EditAgentAction(kind: .addSubtitleAt(time: min(max(0, t), max(0, duration - 0.3)), text: text))
            }
            return EditAgentAction(kind: .addSubtitleAtPlayhead(text: text))
        case "edit_subtitle":
            guard let t = doubleVal("time"), let text = strVal("text"), !text.isEmpty else { return nil }
            return EditAgentAction(kind: .editSubtitle(time: min(max(0, t), duration), text: text))
        case "auto_zoom":
            let style = AutoZoomPlanner.Style(rawValue: strVal("style") ?? "punch") ?? .punch
            return EditAgentAction(kind: .autoZoom(style: style.rawValue))
        case "graphic":
            guard let mode = strVal("mode").flatMap(GraphicCommand.Mode.init(rawValue:)) else {return nil}
            var command = GraphicCommand(mode, kind: strVal("kind").flatMap(GraphicKind.init(rawValue:)))
            if mode == .add && command.kind == nil {return nil}
            command.ink = strVal("color").flatMap(GraphicInk.init(rawValue:))
            command.time = doubleVal("time")
            command.duration = doubleVal("duration")
            command.text = strVal("text")
            command.x = doubleVal("x")
            command.y = doubleVal("y")
            command.opacity = doubleVal("opacity")
            command.scale = doubleVal("scale")
            command.angle = doubleVal("angle")
            command.brightness = doubleVal("brightness")
            command.saturation = doubleVal("saturation")
            command.blur = doubleVal("blur")
            command.track = boolVal("track") ?? false
            return .init(kind: .graphic(command))
        case "add_sticker":
            guard let id = strVal("sticker"), StickerLibrary.catalog.contains(where: { $0.id == id }) else { return nil }
            let pos = strVal("position").flatMap { EditAgentCatalog.positions.contains($0) ? $0 : nil } ?? "topRight"
            let d = min(8, max(0.6, doubleVal("duration") ?? 2))
            return EditAgentAction(kind: .addSticker(id: id, time: doubleVal("time").map { min(max(0, $0), max(0, duration - 0.4)) },
                                                     duration: d, position: pos))
        case "remove_silences":
            return EditAgentAction(kind: .removeSilences)
        case "seek":
            guard let t = doubleVal("time") else { return nil }
            return EditAgentAction(kind: .seek(time: min(max(0, t), max(0, duration))))
        case "index_people":
            return EditAgentAction(kind: .indexPeople)
        case "find_people_info":
            let who = (args["who"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return EditAgentAction(kind: .findPeopleInfo(who: who?.isEmpty == false ? who : nil))
        case "play":
            return EditAgentAction(kind: .play)
        case "pause":
            return EditAgentAction(kind: .pause)
        case "undo":
            return EditAgentAction(kind: .undo)
        default:
            return nil
        }
    }

    static func extractJSONObject(from text: String) -> String? {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            if let firstNewline = cleaned.firstIndex(of: "\n") {
                cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
            }
            if let endFence = cleaned.range(of: "```", options: .backwards) {
                cleaned = String(cleaned[..<endFence.lowerBound])
            }
        }
        guard let start = cleaned.firstIndex(of: "{"),
              let end = cleaned.lastIndex(of: "}") else {
            return nil
        }
        return String(cleaned[start...end])
    }
}

/// Route a highlight deliverable before generic tool selection.
public enum ChatHighlight {
    public static func requested(_ text: String) -> Bool {
        let s = text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        guard s.range(of: "하이라이트|하일라이트|highlight", options: .regularExpression) != nil,
              s.range(of: "하지마|하지말|말고|만들지|취소|하지않|만드는법|만드는방법|자막|키워드|글자|텍스트|색상|밝기|효과|스티커|이름찾", options: .regularExpression) == nil else { return false }
        return s.range(of: "만들|만드러|만든다|편집|제작|뽑아|생성|모아|잘라|부탁|해줘|해주세요|^(?:하이라이트|하일라이트|highlights?)(?:영상|동영상|영상만)?$", options: .regularExpression) != nil
    }

    public static func seconds(_ text: String) -> Double? {
        let s = text.filter { !$0.isWhitespace }
        let minutes = s.firstMatch(of: /([0-9]+)분/).flatMap { Double($0.1) } ?? 0
        let seconds = s.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)초/).flatMap { Double($0.1) } ?? 0
        let total = minutes * 60 + seconds
        return total.isFinite && total > 0 ? total : nil
    }

    /// Use timeline coordinates so trimmed, repeated and retimed sources stay in sync.
    public static func ranges(_ project: VideoEditProject, request: String, focus: [PersonIndex.Span] = []) -> [AITimeRange] {
        guard let index = project.footageIndex, index.covers(project) else { return [] }
        let duration = project.totalDuration
        let budget = min(duration, seconds(request) ?? min(60, duration * 0.35))
        guard budget >= 0.5 else { return [] }
        let width = min(12, max(3, budget / 4))
        var options: [(range: AITimeRange, score: Double, group: Int)] = []
        let keywords = ["웃음","환호","박수","골","반전","감동","결정적","최고","대박","성공","결과"]
        for (card, start, end) in index.timelineCards(for: project) {
            guard !Task.isCancelled, card.quality != "black", end > start else { continue }
            let text = card.searchText
            var score = min(card.speechDensity, 6)
            if let cue = card.editCue, cue.priority > 0 { score += Double(cue.priority - 3) * 2 }
            if card.shot == "close" { score += 2 }
            if card.quality != "ok" { score -= 6 }
            let issues = (card.evidence ?? []).filter(\.isQualityWarning)
            if issues.contains(where: { $0.label == "검은 화면" && min($0.end, card.end) - max($0.start, card.start) >= card.duration * 0.8 }) { continue }
            if !issues.isEmpty { score -= 4 }
            if card.similarTo != nil { score -= 5 }
            for word in keywords where text.contains(word) { score += request.contains(word) ? 15 : 3 }
            if card.transcript.contains("!") || card.transcript.contains("?") { score += 2 }
            let windows = focus.isEmpty ? [PersonIndex.Span(track: 1, start: start, end: end)] : focus
            for window in windows {
                let a = max(start, window.start), b = min(duration, end, window.end)
                guard b - a >= 0.5 else { continue }
                let n = min(12, max(1, Int(ceil((b - a) / width))))
                for i in 0..<n {
                    let center = a + (Double(i) + 0.5) * (b - a) / Double(n)
                    let length = min(width, (b - a) / Double(n))
                    let range = AITimeRange(start: center - length / 2, end: center + length / 2)
                    options.append((range, score + min(2, length / 2), Int(center * 5 / duration)))
                }
            }
        }
        options.sort { $0.score == $1.score ? $0.range.start < $1.range.start : $0.score > $1.score }
        var kept: [AITimeRange] = [], used = Set<Int>(), remaining = budget
        for diverse in [true, false] {
            for option in options {
                if remaining < 0.5 || kept.count >= 120 { break }
                if diverse && used.contains(option.group) { continue }
                var r = option.range
                if kept.contains(where: { $0.start < r.end - 0.001 && $0.end > r.start + 0.001 }) { continue }
                r.end = min(r.end, r.start + remaining)
                kept.append(r)
                remaining -= r.duration
                used.insert(option.group)
            }
        }
        var merged: [AITimeRange] = []
        for r in kept.sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, r.start <= last.end + 0.001 {
                merged[merged.count - 1].end = r.end
            } else { merged.append(r) }
        }
        return merged
    }
}
