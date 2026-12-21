import Foundation

/// 인물 정보를 스스로 찾을 때 모델에게 묻는 말과 답 읽기.
/// 얼굴로 신원을 알아내지 않습니다. 이름은 화면 글자·영상 제목·대화에 실제로 나온 것 중에서만 고릅니다.
public enum PersonAutoLookup {
    public static let nameInstructions = """
    /no_think
    영상에서 한 사람이 나올 때 화면에 뜬 글자들입니다. 이 가운데 그 사람의 이름일 만한 것을 가능성이 큰 순서로 고릅니다.
    규칙:
    1) 후보에 있는 글자 그대로만 고르고, 사람 이름이 아닌 낱말(동사·인사말·상표·프로그램 이름)은 고르지 마세요.
    2) 자막의 이름은 말하는 사람 이름이라, 그 사람 화면에서 유독 자주 뜬 것이 더 믿을 만합니다.
    3) 이미 다른 인물로 확인된 이름은 마지막에 두세요.
    4) 사람 이름이 없으면 names를 []로 두세요.
    JSON으로만 답하세요: {"names":["홍길동"]}
    """

    public static func namePrompt(title: String, hints: [PersonLookup.NameHint], taken: [String], notes: [String]) -> String {
        var lines = ["영상 제목: \(title)"]
        if !notes.isEmpty { lines.append("사용자가 대화에서 한 말: " + notes.map { String($0.prefix(120)) }.joined(separator: " / ")) }
        if !taken.isEmpty { lines.append("이미 다른 인물로 확인된 이름: " + taken.prefix(20).joined(separator: ", ")) }
        lines.append("후보:")
        lines += hints.map { "- \($0.name) (\($0.isLikely ? "이 사람 화면에서 유독 자주" : "가끔"))" }
        return lines.joined(separator: "\n")
    }

    static func quoted(_ s: String) -> String {
        (try? JSONEncoder().encode(s)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    /// 후보에 있는 이름만 답할 수 있게 하는 형식.
    public static func nameSchema(_ names: [String]) -> LLMResponseSchema {
        LLMResponseSchema(name: "person_names", schemaJSON: #"{"type":"object","additionalProperties":false,"required":["names"],"properties":{"names":{"type":"array","maxItems":3,"items":{"type":"string","enum":[\#(names.map(quoted).joined(separator: ","))]}}}}"#)
    }

    private static func object(_ raw: String) -> [String: Any]? {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(raw[start...end].utf8)) as? [String: Any]
    }

    /// 답을 못 읽으면 nil. 후보에 없는 이름은 버립니다.
    public static func names(from raw: String, among hints: [PersonLookup.NameHint]) -> [String]? {
        guard let list = object(raw)?["names"] as? [String] else { return nil }
        var out: [String] = []
        for name in list where hints.contains(where: { $0.name == name }) && !out.contains(name) { out.append(name) }
        return out
    }

    public static let pickInstructions = """
    /no_think
    이름이 같은 사람이 여럿일 때, 영상에 나올 만한 사람을 고릅니다. 영상 제목과 분야가 맞는 사람의 번호를 고르고, 알 수 없으면 0입니다. 역사 인물이나 옛날에 세상을 떠난 사람은 고르지 마세요.
    JSON으로만 답하세요: {"pick":1}
    """
    public static let pickSchema = LLMResponseSchema(name: "person_pick", schemaJSON: #"{"type":"object","additionalProperties":false,"required":["pick"],"properties":{"pick":{"type":"integer"}}}"#)

    public static func pickPrompt(title: String, name: String, matches: [PersonLookup.Match]) -> String {
        "영상 제목: \(title)\n찾는 이름: \(name)\n" + matches.enumerated().map { n, m in
            "\(n + 1). \(m.name) — " + [m.profile.occupation, m.profile.birth, String(m.profile.summary.prefix(120))].filter { !$0.isEmpty }.joined(separator: " · ")
        }.joined(separator: "\n")
    }

    public static func pick(from raw: String, count: Int) -> Int? {
        guard let n = (object(raw)?["pick"] as? NSNumber)?.intValue, (1...max(1, count)).contains(n), count > 0 else { return nil }
        return n - 1
    }

    /// 찾은 결과 가운데 이름이 똑같은 사람만.
    public static func exact(_ matches: [PersonLookup.Match], name: String) -> [PersonLookup.Match] {
        let want = name.lowercased().filter { !$0.isWhitespace }
        return matches.filter { m in
            let plain = m.name.replacing(/\s*\([^)]*\)/, with: "")
            return m.exactAlias == name || plain.lowercased().filter { !$0.isWhitespace } == want
        }
    }
}
