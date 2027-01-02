import Foundation

/// 여러 영상에서 모은 사람들의 얼굴을 기억해 두는 인물 뱅크. 새 얼굴이 이미 저장한 사람인지 견줍니다.
/// 얼굴 사진은 `Face.id` 이름의 파일로 따로 두고, 여기에는 특징값만 둡니다.
public struct FaceBank: Codable, Sendable, Equatable {
    public struct Face: Codable, Sendable, Equatable, Identifiable {
        public var id: UUID
        /// 특징값을 만든 얼굴 모델. 모델이 다르면 서로 견줄 수 없습니다.
        public var backend: String
        public var quality: Double
        public var embedding: [Float]

        public init(id: UUID = UUID(), backend: String, quality: Double, embedding: [Float]) {
            self.id = id
            self.backend = backend
            self.quality = quality
            self.embedding = PersonStoryEngine.l2Normalize(embedding)
        }

        private enum CodingKeys: String, CodingKey { case id, backend, quality, vector }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            backend = try c.decode(String.self, forKey: .backend)
            quality = try c.decodeIfPresent(Double.self, forKey: .quality) ?? 0.5
            let data = try c.decode(Data.self, forKey: .vector)
            guard data.count % 4 == 0 else {
                throw DecodingError.dataCorruptedError(forKey: .vector, in: c, debugDescription: "vector length")
            }
            embedding = stride(from: 0, to: data.count, by: 4).map { i in
                Float(bitPattern: (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[data.startIndex + i + $1]) << (8 * UInt32($1)) })
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(backend, forKey: .backend)
            try c.encode(quality, forKey: .quality)
            var data = Data(capacity: embedding.count * 4)
            for value in embedding { for i in 0..<4 { data.append(UInt8(truncatingIfNeeded: value.bitPattern >> (8 * UInt32(i)))) } }
            try c.encode(data, forKey: .vector)
        }
    }

    /// 화자와 맞춰 확인한 이 사람의 목소리입니다.
    public struct Voice: Codable, Sendable, Equatable {
        /// 원본에서 들은 목소리입니다.
        public var tone: VoiceTone?
        /// 더빙할 때 쓸 목소리입니다.
        public var dubbing: SpeechVoice?
        /// 이 사람의 성문입니다. 모델마다 값이 달라 모델 이름이 열쇠이고, 다른 모델의 성문과는 견주지 않습니다.
        public var prints: [String: [Float]]?

        public init(tone: VoiceTone? = nil, dubbing: SpeechVoice? = nil, prints: [String: [Float]]? = nil) {
            self.tone = tone
            self.dubbing = dubbing
            self.prints = prints
        }
    }

    public struct Person: Codable, Sendable, Equatable, Identifiable {
        public var id: UUID
        /// 아직 이름을 모르면 빈 글자입니다.
        public var name: String
        public var profile: PersonProfile?
        public var faces: [Face]
        /// 이 사람이 나온 영상 파일 경로.
        public var videos: [String]
        public var voice: Voice?
        public var addedAt: Date
        public var updatedAt: Date

        public init(id: UUID = UUID(), name: String = "", profile: PersonProfile? = nil, faces: [Face] = [], videos: [String] = [],
                    addedAt: Date = .now) {
            self.id = id
            self.name = name
            self.profile = profile
            self.faces = faces
            self.videos = videos
            self.addedAt = addedAt
            updatedAt = addedAt
        }

        public var isNamed: Bool { !name.isEmpty }
        public var title: String { name.isEmpty ? "이름 없는 사람" : name }
        /// 목록에 보여 줄 가장 또렷한 얼굴.
        public var cover: Face? { faces.max { $0.quality < $1.quality } }

        func center(_ backend: String) -> [Float]? { FaceBank.center(faces.filter { $0.backend == backend }.map(\.embedding)) }
    }

    public enum Match: Sendable, Equatable {
        case person(UUID, distance: Float)
        /// 닮은 사람이 둘 이상이라 고를 수 없습니다.
        case unsure
        case none
    }

    public static let currentVersion = 1
    /// 한 사람에 두는 얼굴 수. 넘으면 서로 가장 비슷한 것부터 뺍니다.
    public static let maxFaces = 12

    public var version = FaceBank.currentVersion
    public var people: [Person]

    public init(people: [Person] = []) { self.people = people }

    /// 얼굴 모델마다 다른 "같은 사람" 기준. CoreML 0.40은 `Tests/FaceIndexScore`의 개선용 영상에서
    /// 다른 사람을 잘못 고른 적이 없던 가장 넉넉한 값입니다. Vision 특징은 서로 가까워 아주 엄격하게 봅니다.
    public static func threshold(_ backend: String) -> Float { backend.hasPrefix("CoreML") ? 0.40 : 0.05 }
    /// 한 영상에서 말할 때 나온 얼굴들을 묶는 기준입니다. 얼굴끼리 하나씩 잰 거리의 평균이라, 여러 장을 모은 얼굴과 견주는 `threshold`보다 넉넉합니다.
    public static func grouping(_ backend: String) -> Float { backend.hasPrefix("CoreML") ? 0.50 : 0.06 }
    static func margin(_ backend: String) -> Float { backend.hasPrefix("CoreML") ? 0.05 : 0.01 }

    public static func center(_ vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first, !first.isEmpty else { return nil }
        var sum = [Float](repeating: 0, count: first.count)
        for v in vectors where v.count == sum.count { for i in sum.indices { sum[i] += v[i] } }
        return PersonStoryEngine.l2Normalize(sum)
    }

    // MARK: 찾기

    public func match(_ faces: [[Float]], backend: String) -> Match {
        guard let query = Self.center(faces) else { return .none }
        let ranked = people.compactMap { p in p.center(backend).map { (p.id, PersonStoryEngine.cosineDistance(query, $0)) } }
            .sorted { $0.1 < $1.1 }
        guard let best = ranked.first, best.1 <= Self.threshold(backend) else { return .none }
        if ranked.count > 1, ranked[1].1 - best.1 < Self.margin(backend) { return .unsure }
        return .person(best.0, distance: best.1)
    }

    public enum Destination: Sendable, Equatable {
        case existing(UUID)
        case new
        /// 다른 사람과 섞일 수 있어 저장하지 않습니다.
        case skip
    }

    /// 얼굴을 누구에게 저장할지. `asked`는 사용자가 직접 저장한 경우로, 애매하면 새 사람으로 둡니다.
    public func destination(for faces: [[Float]], backend: String, name raw: String = "", asked: Bool) -> Destination {
        let name = Self.cleanName(raw), unclear: Destination = asked ? .new : .skip
        switch match(faces, backend: backend) {
        case .person(let id, _):
            // 사용자가 다른 이름을 붙인 사람의 얼굴은 닮았어도 섞지 않습니다.
            guard let known = self[id]?.name, !known.isEmpty, !name.isEmpty, known != name else { return .existing(id) }
            return unclear
        case let other:
            // 이름이 같으면 조금 덜 닮았어도 같은 사람입니다.
            if !name.isEmpty, let query = Self.center(faces) {
                let same = people.filter { $0.name == name }.compactMap { p in
                    p.center(backend).map { (p.id, PersonStoryEngine.cosineDistance(query, $0)) }
                }.min { $0.1 < $1.1 }
                if let same, same.1 <= Self.threshold(backend) * 1.6 { return .existing(same.0) }
                // 화면에 나오지 않아 목소리만 등록했던 사람의 얼굴을 처음 본 것입니다.
                if let heard = person(named: name), heard.faces.isEmpty { return .existing(heard.id) }
            }
            return other == .unsure ? unclear : .new
        }
    }

    /// 같은 사람일 수 있어 합칠지 물어볼 사람들.
    public func similar(to id: UUID, backend: String, limit: Int = 3) -> [Person] {
        guard let center = self[id]?.center(backend) else { return [] }
        let far = Self.threshold(backend) * 1.4
        return people.compactMap { p -> (Person, Float)? in
            guard p.id != id, let other = p.center(backend) else { return nil }
            let d = PersonStoryEngine.cosineDistance(center, other)
            return d <= far ? (p, d) : nil
        }.sorted { $0.1 < $1.1 }.prefix(limit).map(\.0)
    }

    public subscript(id: UUID) -> Person? { people.first { $0.id == id } }

    /// 이름 있는 사람부터 가나다순, 이름 없는 사람은 최근 순.
    public func sorted(matching text: String = "") -> [Person] {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return people.filter { p in
            key.isEmpty || [p.title, p.profile?.headline ?? "", p.profile?.note ?? ""].contains { $0.localizedCaseInsensitiveContains(key) }
        }.sorted { a, b in
            if a.isNamed != b.isNamed { return a.isNamed }
            if !a.isNamed { return a.updatedAt > b.updatedAt }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// 이 이름의 사람입니다. 같은 이름이 둘 이상이면 누구인지 몰라 고르지 않습니다.
    public func person(named raw: String) -> Person? {
        let name = Self.cleanName(raw), same = people.filter { $0.isNamed && $0.name == name }
        return same.count == 1 ? same[0] : nil
    }

    /// 등록해 둔 더빙 목소리입니다. 화자 이름이 열쇠입니다.
    public func dubbingVoices(for speakers: [String]) -> [String: SpeechVoice] {
        Dictionary(speakers.compactMap { name in person(named: name)?.voice?.dubbing.map { (name, $0) } }) { first, _ in first }
    }

    /// 이 성문과 같은 목소리로 등록한 사람입니다. 뚜렷하게 닮은 한 사람이 있을 때만 돌려줍니다.
    /// 여러 대목을 모은 성문은 영상이 달라도 같은 사람이면 0.99였고, 다른 사람은 0.67까지 올라갔습니다(예능 영상 10편, 11명).
    public func person(soundingLike prints: [String: [Float]]) -> Person? {
        for (model, print) in prints.sorted(by: { $0.key < $1.key }) {
            let near = people.compactMap { person in
                person.isNamed ? person.voice?.prints?[model].flatMap { Self.alike($0, print) }.map { (person, $0) } : nil
            }.sorted { $0.1 > $1.1 }
            if let best = near.first, best.1 >= Self.sameVoice, near.count < 2 || best.1 - near[1].1 >= 0.1 { return best.0 }
        }
        return nil
    }

    static let sameVoice: Float = 0.72

    public static func alike(_ a: [Float], _ b: [Float]) -> Float? {
        guard a.count == b.count, !a.isEmpty else { return nil }
        var dot: Float = 0, x: Float = 0, y: Float = 0
        for i in a.indices { dot += a[i] * b[i]; x += a[i] * a[i]; y += b[i] * b[i] }
        return x > 0 && y > 0 ? dot / (x * y).squareRoot() : nil
    }

    // MARK: 바꾸기

    /// 새로 확인한 목소리로 바꿉니다. 이번에 모르는 값은 전에 등록한 것을 남깁니다.
    /// 두 사람이 섞인 것 같은 소리는 이 사람의 목소리로 남기지 않습니다.
    public mutating func setVoice(tone: VoiceTone? = nil, dubbing: SpeechVoice? = nil, prints: [String: [Float]] = [:], for id: UUID, now: Date = .now) {
        guard let i = people.firstIndex(where: { $0.id == id }) else { return }
        var voice = people[i].voice ?? Voice()
        if let tone, !tone.isMixed { voice.tone = tone }
        if let dubbing { voice.dubbing = dubbing }
        if tone?.isMixed != true {
            for (model, print) in prints where print.contains(where: { $0 != 0 }) {
                // 전에 들은 목소리와 닮았으면 평균을 남기고, 다르면 이번에 확인한 것으로 바꿉니다.
                let old = voice.prints?[model]
                let mixed = old.flatMap { old in Self.alike(old, print).flatMap { $0 >= Self.sameVoice ? Self.center([old, print]) : nil } }
                voice.prints = (voice.prints ?? [:]).merging([model: mixed ?? print]) { $1 }
            }
        }
        guard voice != people[i].voice ?? Voice() else { return }
        people[i].voice = voice
        people[i].updatedAt = now
    }

    public mutating func removeVoice(of id: UUID, now: Date = .now) {
        guard let i = people.firstIndex(where: { $0.id == id }), people[i].voice != nil else { return }
        people[i].voice = nil
        people[i].updatedAt = now
    }

    /// 새 사람을 넣거나 이미 있는 사람에게 얼굴을 더합니다. 이름과 정보는 비어 있을 때만 채웁니다.
    /// 뱅크에 새로 남은 얼굴 번호를 돌려주므로, 그 얼굴의 사진만 저장하면 됩니다.
    @discardableResult
    public mutating func add(_ faces: [Face], to id: UUID, name: String = "", profile: PersonProfile? = nil, videos: [String] = [],
                             now: Date = .now) -> Set<UUID> {
        let i: Int
        if let found = people.firstIndex(where: { $0.id == id }) { i = found } else {
            people.append(Person(id: id, addedAt: now))
            i = people.count - 1
        }
        let before = people[i]
        if people[i].name.isEmpty { people[i].name = Self.cleanName(name) }
        if people[i].profile == nil, profile?.isEmpty == false { people[i].profile = profile }
        for path in videos where !path.isEmpty && !people[i].videos.contains(path) { people[i].videos.append(path) }
        people[i].faces = Self.trimmed(people[i].faces + faces)
        if people[i] != before { people[i].updatedAt = now }
        let old = Set(before.faces.map(\.id))
        return Set(people[i].faces.map(\.id)).subtracting(old)
    }

    /// 거의 같은 얼굴은 하나만 두고, 많으면 서로 가장 비슷한 쌍에서 덜 또렷한 쪽을 뺍니다. 여러 각도가 남습니다.
    static func trimmed(_ faces: [Face]) -> [Face] {
        var out = faces
        while out.count > 1 {
            var closest: (drop: Int, d: Float)?
            for i in out.indices {
                for j in out.indices where j > i && out[i].backend == out[j].backend {
                    let d = PersonStoryEngine.cosineDistance(out[i].embedding, out[j].embedding)
                    if d < closest?.d ?? .infinity { closest = (out[j].quality > out[i].quality ? i : j, d) }
                }
            }
            let same: Float = 0.1 * threshold(out[0].backend)
            if let closest, out.count > maxFaces || closest.d < same { out.remove(at: closest.drop) }
            else if out.count > maxFaces { out.removeFirst() }
            else { break }
        }
        return out
    }

    /// "인물 3"처럼 스캔이 붙인 이름은 이름으로 치지 않습니다.
    public static func cleanName(_ raw: String) -> String {
        let name = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return PersonIndex.isAutomaticName(name) ? "" : name
    }

    public mutating func rename(_ id: UUID, to raw: String, now: Date = .now) {
        guard let i = people.firstIndex(where: { $0.id == id }) else { return }
        let name = Self.cleanName(raw)
        guard people[i].name != name else { return }
        people[i].name = name
        people[i].updatedAt = now
    }

    /// 여러 명을 한 사람으로 합칩니다. 이름 있는 사람이 남습니다.
    @discardableResult
    public mutating func merge(_ ids: Set<UUID>, now: Date = .now) -> UUID? {
        let group = people.filter { ids.contains($0.id) }
        guard group.count > 1 else { return nil }
        let keep = group.min { a, b in a.isNamed != b.isNamed ? a.isNamed : a.addedAt < b.addedAt }!
        people.removeAll { ids.contains($0.id) && $0.id != keep.id }
        for other in group where other.id != keep.id {
            add(other.faces, to: keep.id, name: other.name, profile: other.profile, videos: other.videos, now: now)
            if let i = people.firstIndex(where: { $0.id == keep.id }), let voice = other.voice {
                people[i].voice = Voice(tone: people[i].voice?.tone ?? voice.tone, dubbing: people[i].voice?.dubbing ?? voice.dubbing,
                                        prints: people[i].voice?.prints.map { $0.merging(voice.prints ?? [:]) { old, _ in old } } ?? voice.prints)
            }
        }
        return keep.id
    }

    /// 얼굴 하나를 뺍니다. 마지막 얼굴은 사람을 지울 때만 없어집니다.
    public mutating func removeFace(_ face: UUID, from id: UUID, now: Date = .now) {
        guard let i = people.firstIndex(where: { $0.id == id }), people[i].faces.count > 1 else { return }
        people[i].faces.removeAll { $0.id == face }
        people[i].updatedAt = now
    }
}
