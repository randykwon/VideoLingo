import Foundation

// MARK: - 총괄 에이전트와 하위 에이전트
// 도구마다 맡는 담당이 하나씩 있고, 담당은 편집안(작업 목록)만 냅니다. 타임라인을 바꾸는 곳은 실행기 하나뿐입니다.
// 여기 있는 것은 모두 계산이라 모델을 부르지 않습니다. 설계는 docs/edit-agent-orchestration-ko.md에 있습니다.

public enum EditAgentRole: String, Sendable, CaseIterable, Codable {
    case lead, research, cut, caption, look, sound

    public var title: String {
        switch self {
        case .lead: "총괄"
        case .research: "자료 조사"
        case .cut: "컷·구성"
        case .caption: "자막·번역"
        case .look: "화면·그래픽"
        case .sound: "소리"
        }
    }

    public var tools: Set<String> {
        switch self {
        case .lead: ["ask_user", "seek", "play", "pause", "undo", "set_export_preset"]
        case .research: ["search_transcript", "find_shots", "find_moments", "list_clips", "review_edit", "index_people", "find_people_info"]
        case .cut: ["random_cut", "cut_range", "keep_range", "split_at", "move_clip", "remove_silences", "set_speed_range",
                    "apply_speed_curve", "toggle_reverse", "insert_freeze_frame"]
        case .caption: ["add_subtitle", "edit_subtitle", "style_subtitle", "delete_subtitle", "time_subtitle", "rewrite_subtitles"]
        case .look: ["adjust_color", "apply_lut", "set_aspect_ratio", "run_dynamic_reframe", "clear_dynamic_reframe", "set_stabilization",
                     "auto_zoom", "apply_transitions", "graphic", "add_sticker", "remove_sticker", "apply_design_template"]
        case .sound: ["set_volume", "fade_audio", "configure_voice", "insert_sfx"]
        }
    }

    /// 담당에게 보여 줄 도구. 모르면 물을 수 있게 되묻기를 더합니다.
    public var offered: Set<String> { tools.union(["ask_user"]) }

    public static func owner(ofTool name: String) -> EditAgentRole? { allCases.first { $0.tools.contains(name) } }
    public static func owner(of action: EditAgentAction) -> EditAgentRole? { owner(ofTool: toolName(of: action)) }

    /// 작업을 만든 도구 이름. 새 작업 종류를 더하면 여기서 컴파일 오류가 나서 담당을 빠뜨리지 않습니다.
    public static func toolName(of action: EditAgentAction) -> String {
        switch action.kind {
        case .setAspectRatio: "set_aspect_ratio"
        case .runDynamicReframe: "run_dynamic_reframe"
        case .clearDynamicReframe: "clear_dynamic_reframe"
        case .applyDesignTemplate: "apply_design_template"
        case .applyLUTPreset: "apply_lut"
        case .adjustColor, .colorRange: "adjust_color"
        case .configureVoiceEnhancement: "configure_voice"
        case .insertSFX: "insert_sfx"
        case .applyTransitionToAllClips: "apply_transitions"
        case .toggleReverseSelectedClip: "toggle_reverse"
        case .setStabilizationSelectedClip: "set_stabilization"
        case .applySpeedCurvePreset: "apply_speed_curve"
        case .insertFreezeFrame: "insert_freeze_frame"
        case .setExportPreset: "set_export_preset"
        case .cutRange: "cut_range"
        case .keepRange: "keep_range"
        case .setSpeedRange: "set_speed_range"
        case .splitAt: "split_at"
        case .addSubtitleAtPlayhead, .addSubtitleAt: "add_subtitle"
        case .editSubtitle: "edit_subtitle"
        case .styleSubtitles: "style_subtitle"
        case .removeSubtitles: "delete_subtitle"
        case .timeSubtitle: "time_subtitle"
        case .rewriteSubtitles: "rewrite_subtitles"
        case .setVolume: "set_volume"
        case .removeStickers: "remove_sticker"
        case .moveClip: "move_clip"
        case .randomCut: "random_cut"
        case .removeSilences: "remove_silences"
        case .autoZoom: "auto_zoom"
        case .graphic: "graphic"
        case .addSticker: "add_sticker"
        case .seek: "seek"
        case .play: "play"
        case .pause: "pause"
        case .undo: "undo"
        case .indexPeople: "index_people"
        case .findPeopleInfo: "find_people_info"
        }
    }
}

/// 총괄이 담당에게 주는 작업표.
public struct EditAgentTicket: Sendable, Equatable, Identifiable {
    public var id: Int
    /// 규칙으로 정하지 못했으면 nil. 이때는 총괄이 모델에게 묻습니다.
    public var role: EditAgentRole?
    /// 사용자가 한 말 그대로.
    public var text: String
    /// 앱이 근거로 계산한 구간. 요청을 받은 순간의 타임라인 시각입니다.
    public var ranges: [Range<Double>]
    /// 요청 전체에 걸린 금지. 모든 담당이 받습니다.
    public var forbids: [String]
    /// 먼저 끝나야 하는 작업표 번호.
    public var needs: [Int]

    public init(id: Int, role: EditAgentRole?, text: String, ranges: [Range<Double>] = [], forbids: [String] = [], needs: [Int] = []) {
        self.id = id
        self.role = role
        self.text = text
        self.ranges = ranges
        self.forbids = forbids
        self.needs = needs
    }
}

/// 담당이 돌려주는 편집안. 타임라인은 건드리지 않습니다.
public struct EditAgentProposal: Sendable, Equatable {
    public var ticket: Int
    public var actions: [EditAgentAction]
    /// 하지 못한 이유.
    public var unable: String?
    public var question: EditAgentQuestion?

    public init(ticket: Int, actions: [EditAgentAction], unable: String? = nil, question: EditAgentQuestion? = nil) {
        self.ticket = ticket
        self.actions = actions
        self.unable = unable
        self.question = question
    }
}

public enum EditAgentCrew {
    // MARK: 나누기

    /// 할 일 한 절을 맡을 담당. 바뀌는 대상을 먼저 보고, 갈리면 nil입니다.
    static func role(for item: EditRequestPlan.Item) -> EditAgentRole? {
        let words = EditAgentIntent.compact(EditAgentIntent.unquoted(item.text))
        // "자막 나올 때 어둡게"의 자막은 때를 가리킬 뿐 바뀌는 대상이 아닙니다.
        let target = words.replacingOccurrences(of: #"^.*(?:때|동안|순간에?|장면(?:에서|에|만|은|을)?|부분(?:에서|에|만|은|을)?)"#, with: "", options: .regularExpression)
        let said = target.isEmpty ? words : target
        // 화면 속 물체 지우기는 어느 담당도 못 하는 일이라 자르기로 때우지 않습니다.
        if item.removes, EditAgentIntent.has(words, "화면에서(?:지워|지우|없애|빼)") { return nil }
        let named: [(EditAgentRole, String)] = [
            (.look, "스티커|이모지|이모티콘|제목|화살표|말풍선|이름표|글자.*띄워|흑백|전환|디졸브|세로|가로|정사각"),
            (.sound, "음악|브금|bgm|효과음|소리|볼륨|음량|잡음|노이즈|잔향|우쉬|딩동|셔터음|목소리"),
            (.caption, "자막|캡션|글씨"),
            (.cut, "순서"),
            (.lead, "프레임으로|fps|해상도|4k|내보내"),
        ]
        let subjects = named.filter { EditAgentIntent.has(said, $0.1) }.map(\.0)
        if subjects.count == 1 { return subjects[0] }
        if subjects.count > 1 { return nil }
        if item.onlyThese || item.removes, item.found != nil || item.range != nil { return .cut }
        let roles = Set(EditAgentRelevance.evidence.filter { EditAgentIntent.has(said, $0.value) }.compactMap { EditAgentRole.owner(ofTool: $0.key) })
        return roles.count == 1 ? roles.first : nil
    }

    /// "15초에 ‘점심시간’이라고 자막 넣고"의 ‘…이라고’는 한 절이므로 갈라진 것을 다시 붙입니다.
    private static func whole(_ items: [EditRequestPlan.Item]) -> [EditRequestPlan.Item] {
        var out: [EditRequestPlan.Item] = []
        for item in items {
            guard let last = out.last, last.text.range(of: "[’”\"']\\s*(?:이)?라$", options: .regularExpression) != nil else { out.append(item); continue }
            var joined = item
            joined.text = last.text + "고 " + item.text
            joined.range = item.range ?? last.range
            joined.tools = Set(last.tools + item.tools).sorted()
            out[out.count - 1] = joined
        }
        return out
    }

    /// 요청을 작업표로 나눕니다. 모델 없이 정할 수 없는 담당은 비워 둡니다.
    public static func tickets(for plan: EditRequestPlan) -> [EditAgentTicket] {
        // "음악은 그대로 두고"·"전환은 필요 없고"는 할 일이 아니라 건드리지 말라는 말입니다.
        func leaves(_ item: EditRequestPlan.Item) -> Bool {
            EditAgentIntent.has(EditAgentIntent.compact(EditAgentIntent.unquoted(item.text)), "그대로(?:두|둔|둬|놔|유지|남)|필요없")
        }
        let tasks = whole(plan.tasks.filter { !leaves($0) })
        let forbids = (plan.forbids + plan.tasks.filter(leaves)).map(\.text)
        var out: [EditAgentTicket] = []
        // 근거가 아직 없는 조건(인물 색인 전 등)은 자료 조사가 먼저 채웁니다.
        var research: Int?
        let unknown = tasks.flatMap { $0.found?.unknown.map(\.title) ?? [] }
        if !unknown.isEmpty {
            research = 1
            var seen = Set<String>()
            out.append(.init(id: 1, role: .research, text: unknown.filter { seen.insert($0).inserted }.joined(separator: ", ") + " 찾기", forbids: forbids))
        }
        var remakes: Int?
        let first = out.count
        for (i, item) in tasks.enumerated() {
            let id = first + i + 1
            let made = item.tools.contains("random_cut")
            var needs: [Int] = []
            if let research, item.found?.isComplete == false { needs.append(research) }
            var owner = made ? .cut : role(for: item)
            // "자막 크게 하고 노란색으로 해줘"의 뒤 절은 앞에서 말한 자막의 일입니다.
            let c = EditAgentIntent.compact(EditAgentIntent.unquoted(item.text))
            let inks = owner == .look && EditSubtitleStyle.ink(c) != nil && !EditAgentIntent.has(c, "화면|영상|장면|전체|클립|배경|톤|필터|스티커|제목|글자|도형|화살표")
            if owner == nil || inks, out.last?.role == .caption, EditSubtitleStyle.parse("자막 " + item.text) != nil { owner = .caption }
            out.append(.init(id: id, role: owner, text: item.text, ranges: item.area ?? [], forbids: forbids, needs: needs))
            if made, remakes == nil { remakes = id }
        }
        // 새로 만든 영상은 다른 편집의 바탕이므로 나머지가 모두 기다립니다.
        if let remakes {
            for i in out.indices where out[i].id != remakes && out[i].role != .research { out[i].needs.append(remakes) }
        }
        return out
    }

    /// 함께 해도 되는 것끼리 묶은 순서. 서로 기다리거나 없는 번호를 기다리면 nil입니다.
    public static func waves(_ tickets: [EditAgentTicket]) -> [[EditAgentTicket]]? {
        guard Set(tickets.map(\.id)).count == tickets.count else { return nil }
        var left = tickets, done = Set<Int>(), out: [[EditAgentTicket]] = []
        while !left.isEmpty {
            let ready = left.filter { done.isSuperset(of: $0.needs) }
            guard !ready.isEmpty else { return nil }
            out.append(ready)
            done.formUnion(ready.map(\.id))
            left.removeAll { done.contains($0.id) }
        }
        return out
    }

    // MARK: 합치기

    public struct Merged: Sendable, Equatable {
        /// 함께 실행해도 되는 작업. 작업표 순서대로입니다.
        public var actions: [EditAgentAction] = []
        /// 작업표 번호마다 다시 시켜야 하는 이유.
        public var failed: [Int: String] = [:]
        /// 앞 작업이 실패해 함께 미룬 작업표.
        public var held: [Int] = []
        public var questions: [EditAgentQuestion] = []
        public var isComplete: Bool { failed.isEmpty && held.isEmpty && questions.isEmpty }
    }

    /// 담당들의 편집안을 하나로 합칩니다. 하나씩 얹어 가상 타임라인에서 돌려 보므로 어느 담당 때문에 어긋났는지 압니다.
    /// 일부가 실패했을 때 나머지만 실행할지는 부르는 쪽이 사용자에게 묻고 정합니다.
    public static func merge(_ proposals: [EditAgentProposal], tickets: [EditAgentTicket], project: VideoEditProject) -> Merged {
        var out = Merged()
        guard let order = waves(tickets) else {
            for ticket in tickets { out.failed[ticket.id] = "작업 순서가 서로 맞물려 정할 수 없습니다." }
            return out
        }
        var stopped = Set<Int>()
        var accepted: [Int: [EditAgentAction]] = [:]
        func fail(_ ticket: EditAgentTicket, _ why: String) { out.failed[ticket.id] = why; stopped.insert(ticket.id) }
        func joined() -> [EditAgentAction] { tickets.flatMap { accepted[$0.id] ?? [] } }

        for ticket in order.joined() {
            if !stopped.isDisjoint(with: ticket.needs) {
                out.held.append(ticket.id)
                stopped.insert(ticket.id)
                continue
            }
            let mine = proposals.filter { $0.ticket == ticket.id }
            guard !mine.isEmpty else { fail(ticket, "편집안이 없습니다."); continue }
            if let question = mine.lazy.compactMap(\.question).first {
                out.questions.append(question)
                stopped.insert(ticket.id)
                continue
            }
            if let why = mine.lazy.compactMap(\.unable).first { fail(ticket, why); continue }
            let actions = mine.flatMap(\.actions).filter(\.isEnabled)
            if let stray = actions.first(where: { ticket.role == nil || EditAgentRole.owner(of: $0) != ticket.role }) {
                fail(ticket, "\(ticket.role?.title ?? "담당 없는 작업")이 맡지 않은 일입니다: \(stray.summary)")
                continue
            }
            // 자료 조사는 편집 없이 끝나도 됩니다.
            if actions.isEmpty {
                if ticket.role != .research { fail(ticket, "편집안이 비어 있습니다.") }
                continue
            }
            let before = joined()
            // 두 담당이 같은 일을 냈으면 한 번만 합니다.
            let fresh = actions.filter { action in !before.contains { $0.kind == action.kind } }
            accepted[ticket.id] = fresh
            let all = joined()
            if let lost = lost(in: all, total: project.totalDuration) {
                accepted[ticket.id] = nil
                fail(ticket, lost)
            } else if let problem = EditAgentVerifier.preview(all, project: project).problems.first {
                accepted[ticket.id] = nil
                fail(ticket, problem)
            }
        }
        out.actions = joined()
        out.held.sort()
        return out
    }

    /// 다른 작업이 지우는 구간 안에 무언가를 넣는지. 넣어도 보이지 않으므로 어긋난 것입니다.
    private static func lost(in actions: [EditAgentAction], total: Double) -> String? {
        // 새로 만든 영상에는 원래 시각이 남아 있지 않아 따질 수 없습니다.
        guard !actions.contains(where: { if case .randomCut = $0.kind { true } else { false } }) else { return nil }
        let gone = EditRequestPlan.removed(actions, total: total)
        guard !gone.isEmpty else { return nil }
        for action in actions {
            let time: Double? = switch action.kind {
            case .insertSFX(_, _, let time), .insertFreezeFrame(_, let time), .addSticker(_, let time, _, _): time
            case .addSubtitleAt(let time, _), .editSubtitle(let time, _): time
            default: nil
            }
            if let time, gone.contains(where: { time > $0.lowerBound + 0.05 && time < $0.upperBound - 0.05 }) {
                return "지워지는 구간에 넣는 작업입니다: \(action.summary)"
            }
        }
        return nil
    }
}
