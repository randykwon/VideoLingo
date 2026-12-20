import Foundation

// MARK: - 더 똑똑한 편집 에이전트
// 1) 고치기: 모델이 잘못 부른 도구를 이유와 함께 돌려줘 한 번 더 고치게 합니다(호출 단위 수리).
// 2) 말 경계 맞춤: 내용으로 가리킨 자르기 경계가 문장 중간이면 가까운 문장 경계로 옮깁니다.
// 3) 되묻기: 가리키는 곳이 여러 군데면 고르게 묻습니다(ask_user).
// 4) 배운 예시: 사용자가 실행하고 되돌리지 않은 요청을 비슷한 요청의 예시로 다시 보여 줍니다.

/// 에이전트가 사용자에게 고르라고 묻는 질문.
public struct EditAgentQuestion: Sendable, Equatable {
    public var question: String
    public var options: [String]

    public init(question: String, options: [String]) {
        self.question = question
        self.options = options
    }

    /// ask_user 도구 인자를 질문으로 바꿉니다. 선택지는 '|'로 나눕니다.
    public static func decode(_ args: [String: Any]) -> EditAgentQuestion? {
        guard let q = (args["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else { return nil }
        let raw = (args["options"] as? String) ?? ""
        var options: [String] = []
        for part in raw.split(separator: "|") {
            let item = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !item.isEmpty, !options.contains(item) { options.append(String(item.prefix(60))) }
        }
        return EditAgentQuestion(question: q, options: Array(options.prefix(5)))
    }
}

public enum EditAgentRepair {

    /// 응답 JSON에서 해석하지 못한 도구 호출을 이유와 함께 돌려줍니다. JSON이 아니면 그 사실을 알려 줍니다.
    public static func problems(in raw: String, duration: Double, playhead: Double, allowReads: Bool, request: String = "") -> [String] {
        guard let json = EditAgentPromptBuilder.extractJSONObject(from: raw), let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["응답이 JSON 객체가 아닙니다. {\"reply\":...,\"actions\":[...]} 하나로만 답하세요."]
        }
        let items = obj["actions"] as? [[String: Any]] ?? []
        var notes: [String] = []
        for item in items {
            let tool = ((item["tool"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let args = item["args"] as? [String: Any] ?? [:]
            guard let spec = EditAgentCatalog.spec(tool) else {
                notes.append("'\(tool)'는 없는 도구입니다. 목록에 있는 도구만 쓰세요.")
                continue
            }
            switch spec.group {
            case .read:
                if !allowReads { notes.append("'\(tool)'는 지금 쓸 수 없습니다. 조회 결과로 바로 편집 도구를 고르세요.") }
            case .ask:
                if EditAgentQuestion.decode(args) == nil { notes.append("ask_user에는 question이 꼭 있어야 합니다.") }
            case .edit, .control:
                if EditAgentPromptBuilder.decodeForTesting(tool: tool, args: args, duration: duration, playhead: playhead) == nil {
                    let missing = spec.args.filter { $0.required && args[$0.name] == nil }.map(\.name)
                    let why = missing.isEmpty ? "인자 값이 허용 범위를 벗어났습니다" : "필수 인자 \(missing.joined(separator: ", "))가 없습니다"
                    notes.append("\(tool): \(why). 형식은 \(spec.promptLine.dropFirst(2))")
                }
                for key in args.keys where !spec.args.contains(where: { $0.name == key }) {
                    notes.append("\(tool): '\(key)'라는 인자는 없습니다.")
                }
                if tool == "set_speed_range", let rate = (args["rate"] as? NSNumber)?.doubleValue, abs(rate - 1) < 0.01 {
                    notes.append("set_speed_range rate 1은 아무것도 바꾸지 않습니다. 자르려면 cut_range를 쓰세요.")
                }
            }
        }
        // 자르라고 했는데 자르는 도구가 하나도 없으면(묻기·조회도 아니면) 알려 줍니다.
        let compact = request.replacingOccurrences(of: " ", with: "")
        let wantsCut = ["잘라", "자르", "삭제", "빼줘", "없애"].contains { compact.contains($0) }
        let tools = items.compactMap { ($0["tool"] as? String)?.lowercased() }
        let cutTools: Set<String> = ["cut_range", "keep_range", "remove_silences", "split_at", "ask_user"]
        if wantsCut, !tools.isEmpty, !tools.contains(where: { cutTools.contains($0) || EditAgentCatalog.readToolNames.contains($0) }) {
            notes.append("요청은 자르기인데 자르는 도구가 없습니다. 구간을 자르려면 cut_range, 어느 곳인지 모르면 ask_user를 쓰세요.")
        }
        return notes
    }

    /// 고치기 요청에 붙일 글.
    public static func repairBlock(problems: [String], previous: String) -> String {
        (["[이전 답의 문제 — 고쳐서 JSON 전체를 다시 보내세요]"] + problems.prefix(6).map { "- \($0)" }
            + ["[이전 답]", String(previous.prefix(1200))]).joined(separator: "\n")
    }

    /// 자르기·남기기 경계가 말 중간이면 가까운 문장 경계로 옮깁니다(maxShift초 이내일 때만).
    public static func snapToSpeech(_ actions: [EditAgentAction], project: VideoEditProject, maxShift: Double = 1.2) -> (actions: [EditAgentAction], notes: [String]) {
        let lines = EditAgentGrounding.transcript(of: project)
        guard !lines.isEmpty else { return (actions, []) }
        var notes: [String] = []

        func snap(_ t: Double) -> Double {
            guard t > 0.05, t < project.totalDuration - 0.05,
                  let line = lines.first(where: { $0.start + 0.3 < t && t < $0.end - 0.3 }) else { return t }
            let target = (t - line.start) <= (line.end - t) ? line.start : line.end
            return abs(target - t) <= maxShift ? target : t
        }

        let out = actions.map { action -> EditAgentAction in
            guard action.isEnabled else { return action }
            let (s, e, keep): (Double, Double, Bool)
            switch action.kind {
            case .cutRange(let a, let b): (s, e, keep) = (a, b, false)
            case .keepRange(let a, let b): (s, e, keep) = (a, b, true)
            default: return action
            }
            let ns = snap(s), ne = snap(e)
            guard (ns != s || ne != e), ne - ns > 0.2 else { return action }
            notes.append("말이 끊기지 않게 \(sec(s))~\(sec(e))초를 \(sec(ns))~\(sec(ne))초로 맞췄어요.")
            var copy = action
            copy.kind = keep ? .keepRange(start: ns, end: ne) : .cutRange(start: ns, end: ne)
            copy.summary = EditAgentAction.defaultSummary(for: copy.kind)
            return copy
        }
        return (out, notes)
    }

    static func sec(_ t: Double) -> String { String(format: "%.1f", max(0, t)) }
}

// MARK: - 배운 예시

public struct EditAgentExample: Codable, Sendable, Equatable {
    public var request: String
    public var actionsJSON: String
    public var date: Date

    public init(request: String, actionsJSON: String, date: Date = Date()) {
        self.request = request
        self.actionsJSON = actionsJSON
        self.date = date
    }
}

public enum EditAgentExampleBank {
    public static let storageKey = "editAgent.examples.v1"
    public static let capacity = 40

    /// 새 예시를 넣습니다. 같은 요청은 새것으로 바꾸고, 넘치면 오래된 것부터 뺍니다.
    public static func adding(_ example: EditAgentExample, to bank: [EditAgentExample]) -> [EditAgentExample] {
        let key = normalized(example.request)
        guard !key.isEmpty, example.actionsJSON.count <= 1500 else { return bank }
        var out = bank.filter { normalized($0.request) != key }
        out.append(example)
        return Array(out.suffix(capacity))
    }

    public static func removing(request: String, from bank: [EditAgentExample]) -> [EditAgentExample] {
        let key = normalized(request)
        return bank.filter { normalized($0.request) != key }
    }

    /// 요청과 낱말이 많이 겹치는 예시를 고릅니다(최근 것 우선).
    public static func relevant(to request: String, in bank: [EditAgentExample], limit: Int = 3) -> [EditAgentExample] {
        let query = EditAgentGrounding.tokens(request)
        guard !query.isEmpty else { return [] }
        return bank.enumerated()
            .map { (score: EditAgentGrounding.score($0.element.request, query), order: $0.offset, item: $0.element) }
            .filter { $0.score >= 2 }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order > $1.order }
            .prefix(limit).map(\.item)
    }

    public static func promptBlock(_ examples: [EditAgentExample]) -> String? {
        guard !examples.isEmpty else { return nil }
        return (["[이 사용자가 전에 실행하고 유지한 비슷한 요청 — 시각은 지금 프로젝트에 맞게 다시 정하세요]"]
            + examples.map { "- \"\($0.request.prefix(80))\" → \($0.actionsJSON.prefix(400))" }).joined(separator: "\n")
    }

    /// LLM 응답에서 실행된 편집 도구 호출만 JSON 배열 글로 꺼냅니다(조회·되묻기 제외).
    public static func actionsJSON(fromRaw raw: String) -> String? {
        guard let json = EditAgentPromptBuilder.extractJSONObject(from: raw), let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["actions"] as? [[String: Any]] else { return nil }
        let kept = items.filter {
            guard let tool = ($0["tool"] as? String)?.lowercased(), let spec = EditAgentCatalog.spec(tool) else { return false }
            return spec.group == .edit
        }
        guard !kept.isEmpty, let out = try? JSONSerialization.data(withJSONObject: kept, options: [.sortedKeys]) else { return nil }
        return String(data: out, encoding: .utf8)
    }

    static func normalized(_ s: String) -> String {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }
}
