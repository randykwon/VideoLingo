import Foundation

/// 얼굴 검색이 여러 묶음으로 나눈 같은 사람의 얼굴을 합칩니다. 특징 거리로 애매한 두 묶음만 그림 읽는 모델에 묻고,
/// 한 화면에 함께 나온 두 얼굴은 모델이 뭐라고 답하든 합치지 않습니다.
public enum FaceMerge {
    public struct Pair: Sendable, Equatable {
        public let a, b: Int
        public let distance: Float
        public init(a: Int, b: Int, distance: Float) { self.a = a; self.b = b; self.distance = distance }
    }

    /// 물어볼 두 묶음입니다. 가까운 것부터이고, 함께 나온 적이 있거나 아주 먼 얼굴은 묻지 않습니다.
    public static func pairs(_ centers: [[Float]], within limit: Float, count: Int = 24, together: (Int, Int) -> Bool) -> [Pair] {
        var found: [Pair] = []
        for a in centers.indices where !centers[a].isEmpty {
            for b in centers.indices.dropFirst(a + 1) where centers[b].count == centers[a].count && !together(a, b) {
                let distance = PersonStoryEngine.cosineDistance(centers[a], centers[b])
                if distance <= limit { found.append(.init(a: a, b: b, distance: distance)) }
            }
        }
        return Array(found.sorted { ($0.distance, $0.a, $0.b) < ($1.distance, $1.a, $1.b) }.prefix(count))
    }

    /// 같은 사람이라고 답한 묶음을 합칩니다. A=B, B=C여도 A와 C가 함께 나왔거나 다른 사람이라고 답했으면 셋을 합치지 않습니다.
    /// `answers`는 `pairs`와 같은 순서이고, 답을 얻지 못했으면 nil입니다.
    public static func merged(_ count: Int, pairs: [Pair], answers: [Bool?], together: (Int, Int) -> Bool) -> [[Int]] {
        var groups = (0..<count).map { [$0] }
        let different = zip(pairs, answers).filter { $1 == false }.map(\.0)
        for (pair, answer) in zip(pairs, answers) where answer == true {
            guard let x = groups.firstIndex(where: { $0.contains(pair.a) }), let y = groups.firstIndex(where: { $0.contains(pair.b) }), x != y else { continue }
            let conflict = groups[x].contains { i in
                groups[y].contains { j in together(i, j) || different.contains { ($0.a == i && $0.b == j) || ($0.a == j && $0.b == i) } }
            }
            guard !conflict else { continue }
            groups[min(x, y)] = (groups[x] + groups[y]).sorted()
            groups.remove(at: max(x, y))
        }
        return groups
    }

    /// 인물 스캔이 둘로 나눈 같은 사람을 합치는 차례입니다. 사용자가 서로 다른 이름을 붙인 두 사람은 합치지 않고, 이름이 있거나 오래 나온 쪽을 남깁니다.
    public static func joins(_ people: [RecognizedPerson], groups: [[Int]]) -> [Join] {
        groups.flatMap { group -> [Join] in
            let all = group.map { people[$0] }
            guard all.count > 1, Set(all.map(\.name).filter { !PersonIndex.isAutomaticName($0) }).count <= 1,
                  let keep = all.max(by: { (PersonIndex.isAutomaticName($0.name) ? 0 : 1, $0.totalScreenTime) < (PersonIndex.isAutomaticName($1.name) ? 0 : 1, $1.totalScreenTime) })
            else { return [] }
            return all.filter { $0.id != keep.id }.map { Join(source: $0.id, target: keep.id) }
        }
    }

    public struct Join: Sendable, Equatable {
        public let source, target: UUID
        public init(source: UUID, target: UUID) { self.source = source; self.target = target }
    }

    public static func apply(_ joins: [Join], to people: [RecognizedPerson]) -> [RecognizedPerson] {
        joins.reduce(people) { PersonStoryEngine.mergePeople(sourceID: $1.source, into: $1.target, in: $0) }
    }

    /// 같은 때 화면에 함께 나온 두 사람인지입니다.
    public static func appearTogether(_ a: RecognizedPerson, _ b: RecognizedPerson) -> Bool { VLMVideoSearchEngine.coOccurInSameFrame(a, b) }

    // MARK: 묻기

    public static let instructions = """
        You compare face crops taken from one video and decide whether two images show the same person. \
        Compare the shape of the eyes, eyebrows, nose, mouth, jaw, ears and hairline. Expression, head angle, lighting, blur and glasses may differ for the same person. \
        Similar hair or clothes alone do not prove it. Never name or describe the person. Output JSON only.
        """
    public static let prompt = """
        Each image is a strip of one or more crops of one face. Is the person in the first image the same person as in the second image?
        Answer {"same": true} or {"same": false}.
        """
    public static let schema = LLMResponseSchema(name: "same_face", schemaJSON: """
        {"type":"object","properties":{"same":{"type":"boolean"}},"required":["same"],"additionalProperties":false}
        """)

    public static func answer(_ reply: String) -> Bool? {
        struct Reply: Decodable { let same: Bool }
        guard let from = reply.firstIndex(of: "{"), let to = reply.lastIndex(of: "}"), from < to else { return nil }
        return (try? JSONDecoder().decode(Reply.self, from: Data(reply[from...to].utf8)))?.same
    }

    // MARK: 모델 비교

    public struct Exam: Sendable, Equatable {
        public let a, b: Int
        public let same: Bool
    }

    /// 답을 아는 문제입니다. 한 화면에 함께 나온 두 사람은 다른 사람이고, 한 묶음에서 서로 다른 대사에 나온 얼굴은 같은 사람입니다.
    /// 쉬운 문제만 나오지 않게 같은 사람은 꽤 달라 보이는 것, 다른 사람은 꽤 닮아 보이는 것을 고릅니다.
    public static func exam(_ faces: [CastEngine.Face], groups: [[Int]], each: Int = 10) -> [Exam] {
        let big = groups.filter { $0.count >= 4 }
        func distance(_ x: Int, _ y: Int) -> Float { PersonStoryEngine.cosineDistance(faces[x].embedding, faces[y].embedding) }
        /// 같은 얼굴이 되풀이되지 않게 하나씩 고릅니다.
        func pick(_ options: [(Int, Int, Float)], _ count: Int) -> [(Int, Int)] {
            var used: [Int: Int] = [:], out: [(Int, Int)] = []
            for (x, y, _) in options where out.count < count && used[x, default: 0] < 2 && used[y, default: 0] < 2 {
                used[x, default: 0] += 1
                used[y, default: 0] += 1
                out.append((x, y))
            }
            return out
        }
        var same: [[(Int, Int)]] = [], different: [[(Int, Int)]] = []
        for (number, group) in big.enumerated() {
            var options: [(Int, Int, Float)] = []
            for (i, x) in group.enumerated() { for y in group.dropFirst(i + 1) where faces[x].line != faces[y].line { options.append((x, y, distance(x, y))) } }
            options.sort { ($0.2, $0.0, $0.1) > ($1.2, $1.0, $1.1) }
            // 가장 먼 몇 쌍은 잘못 묶인 얼굴일 수 있어 뺍니다.
            same.append(pick(Array(options.dropFirst(options.count / 10)), each))
            for other in big.dropFirst(number + 1) where !Set(group.map { faces[$0].line }).isDisjoint(with: other.map { faces[$0].line }) {
                let across = group.flatMap { x in other.map { (x, $0, distance(x, $0)) } }.sorted { ($0.2, $0.0, $0.1) < ($1.2, $1.0, $1.1) }
                different.append(pick(across, each))
            }
        }
        /// 사람마다 돌아가며 뽑습니다.
        func deal(_ rows: [[(Int, Int)]], same: Bool) -> [Exam] {
            (0..<each).flatMap { turn in rows.compactMap { turn < $0.count ? Exam(a: $0[turn].0, b: $0[turn].1, same: same) : nil } }.prefix(each).map { $0 }
        }
        return deal(same, same: true) + deal(different, same: false)
    }
}
