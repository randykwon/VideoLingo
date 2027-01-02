import Foundation

/// 인물 뱅크의 사람마다 쓰는 위키입니다. 얼굴과 성문은 `FaceBank`에 있고, 여기에는 사람이 읽고 쓰는 정보와 짧은 영상·목소리의 출처를 둡니다.
/// 두 곳은 인물 번호로 이어집니다. 영상과 소리 파일은 `Clip.id` 이름으로 따로 둡니다.
public struct PeopleWiki: Codable, Sendable, Equatable {
    /// 모은 영상 한 편입니다. 유튜브 영상은 영상 번호, 파일은 경로가 `id`입니다.
    public struct Source: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var url: String
        public var title: String
        public var channel: String
        /// "20270101" 꼴입니다.
        public var date: String?
        public var duration: Double?
        public var collectedAt: Date

        public init(id: String, url: String, title: String, channel: String = "", date: String? = nil, duration: Double? = nil, collectedAt: Date = .now) {
            self.id = id; self.url = url; self.title = title; self.channel = channel; self.date = date; self.duration = duration; self.collectedAt = collectedAt
        }

        public init(_ video: WebVideoCandidate, now: Date = .now) {
            self.init(id: video.id, url: video.url.absoluteString, title: video.title, channel: video.channel, date: video.date, duration: video.duration, collectedAt: now)
        }

        public var day: String {
            guard let date, date.count == 8 else { return "" }
            return "\(date.prefix(4))-\(date.dropFirst(4).prefix(2))-\(date.suffix(2))"
        }

        /// 그 대목부터 여는 주소입니다.
        public func link(at seconds: Double) -> String { url.contains("youtube.com/watch") ? "\(url)&t=\(Int(max(0, seconds)))s" : url }
    }

    /// 혼자 말하는 짧은 대목입니다. 영상과 목소리 파일이 한 벌입니다.
    public struct Clip: Codable, Sendable, Equatable, Identifiable {
        public var id: UUID
        public var source: String
        public var start: Double
        public var end: Double
        /// 그때 한 말입니다. 모르면 비어 있습니다.
        public var text: String
        public var addedAt: Date

        public init(id: UUID = UUID(), source: String, start: Double, end: Double, text: String = "", addedAt: Date = .now) {
            self.id = id; self.source = source; self.start = start; self.end = end; self.text = text; self.addedAt = addedAt
        }
    }

    public struct Relation: Codable, Sendable, Equatable, Hashable {
        public var person: UUID
        /// "동료", "소속사 대표"처럼 그 사람이 누구인지 적습니다.
        public var kind: String
        public init(person: UUID, kind: String) { self.person = person; self.kind = kind }
    }

    public struct Change: Codable, Sendable, Equatable {
        public var at: Date
        public var what: String
        public init(at: Date = .now, what: String) { self.at = at; self.what = what }
    }

    public struct Page: Codable, Sendable, Equatable {
        public var aliases: [String] = []
        public var affiliation = ""
        public var tags: [String] = []
        /// 마크다운 본문입니다. `[[이름]]`은 다른 인물 문서로 이어집니다.
        public var body = ""
        public var clips: [Clip] = []
        /// 이 사람을 본 영상입니다. 클립을 지워도 남습니다.
        public var sources: [String] = []
        public var relations: [Relation] = []
        public var changes: [Change] = []

        public init() {}
    }

    public static let currentVersion = 1
    /// 한 사람에 두는 클립 수입니다. 여러 영상의 것이 고루 남습니다.
    public static let maxClips = 12
    static let maxChanges = 50

    public var version = PeopleWiki.currentVersion
    public var pages: [UUID: Page] = [:]
    public var sources: [String: Source] = [:]

    public init() {}

    public subscript(id: UUID) -> Page { pages[id] ?? Page() }

    // MARK: 바꾸기

    /// 바뀐 것이 있을 때만 기록을 남깁니다. 같은 일을 잇달아 하면 한 줄로 둡니다.
    public mutating func edit(_ id: UUID, _ what: String, now: Date = .now, _ change: (inout Page) -> Void) {
        let old = self[id]
        var page = old
        change(&page)
        guard page != old else { return }
        if let last = page.changes.last, last.what == what, now.timeIntervalSince(last.at) < 600 { page.changes[page.changes.count - 1].at = now }
        else { page.changes.append(.init(at: now, what: what)) }
        page.changes = Array(page.changes.suffix(Self.maxChanges))
        pages[id] = page
    }

    /// 모은 클립을 넣습니다. 같은 영상의 같은 대목은 다시 넣지 않습니다. 더는 쓰지 않아 파일을 지울 클립을 돌려줍니다.
    @discardableResult
    public mutating func add(_ clips: [Clip], from source: Source, to id: UUID, now: Date = .now) -> [UUID] {
        sources[source.id] = source
        var dropped: [UUID] = []
        edit(id, "‘\(source.title)’에서 수집", now: now) { page in
            if !page.sources.contains(source.id) { page.sources.append(source.id) }
            for clip in clips {
                if page.clips.contains(where: { $0.source == clip.source && $0.start < clip.end && clip.start < $0.end }) { dropped.append(clip.id) }
                else { page.clips.append(clip) }
            }
            while page.clips.count > Self.maxClips {
                // 가장 많은 클립을 차지한 영상에서 짧은 것부터 뺍니다.
                let crowd = Dictionary(grouping: page.clips, by: \.source).max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }!.value
                let out = crowd.min { $0.end - $0.start < $1.end - $1.start }!
                page.clips.removeAll { $0.id == out.id }
                dropped.append(out.id)
            }
        }
        return dropped
    }

    public mutating func removeClip(_ clip: UUID, from id: UUID, now: Date = .now) {
        edit(id, "클립 삭제", now: now) { $0.clips.removeAll { $0.id == clip } }
    }

    /// 사람을 지웁니다. 함께 지울 클립을 돌려줍니다. 다른 사람의 관계와 아무도 쓰지 않는 출처도 정리합니다.
    public mutating func remove(_ ids: Set<UUID>) -> [UUID] {
        let clips = ids.flatMap { self[$0].clips.map(\.id) }
        for id in ids { pages[id] = nil }
        for id in pages.keys { pages[id]!.relations.removeAll { ids.contains($0.person) } }
        let used = Set(pages.values.flatMap { $0.sources + $0.clips.map(\.source) })
        sources = sources.filter { used.contains($0.key) }
        return clips
    }

    /// 여러 명을 한 사람으로 합칩니다. 글은 남는 사람의 것 뒤에 이어 붙입니다.
    public mutating func merge(_ ids: Set<UUID>, into keep: UUID, now: Date = .now) -> [UUID] {
        let others = ids.subtracting([keep]).filter { pages[$0] != nil }.sorted { $0.uuidString < $1.uuidString }
        guard !others.isEmpty else { return [] }
        var dropped: [UUID] = []
        for other in others {
            let page = self[other]
            for (source, clips) in Dictionary(grouping: page.clips, by: \.source) {
                if let source = sources[source] { dropped += add(clips, from: source, to: keep, now: now) }
            }
            edit(keep, "같은 사람 합침", now: now) { mine in
                mine.aliases = Self.list(mine.aliases + page.aliases)
                mine.tags = Self.list(mine.tags + page.tags)
                if mine.affiliation.isEmpty { mine.affiliation = page.affiliation }
                if !page.body.isEmpty { mine.body += (mine.body.isEmpty ? "" : "\n\n") + page.body }
                for source in page.sources where !mine.sources.contains(source) { mine.sources.append(source) }
                for relation in page.relations where relation.person != keep && !mine.relations.contains(relation) { mine.relations.append(relation) }
            }
            pages[other] = nil
        }
        for id in pages.keys {
            var seen = Set<Relation>()
            pages[id]!.relations = pages[id]!.relations.map { ids.contains($0.person) ? .init(person: keep, kind: $0.kind) : $0 }
                .filter { $0.person != id && seen.insert($0).inserted }
        }
        return dropped
    }

    // MARK: 찾기

    /// 같은 영상에 나온 사람들입니다. 함께 나온 영상이 많은 순서입니다.
    public func together(with id: UUID) -> [(person: UUID, videos: Int)] {
        let own = Set(self[id].sources)
        guard !own.isEmpty else { return [] }
        return pages.compactMap { other, page in
            let shared = own.intersection(page.sources).count
            return other != id && shared > 0 ? (other, shared) : nil
        }.sorted { ($1.1, $0.0.uuidString) < ($0.1, $1.0.uuidString) }
    }

    /// 이름, 별칭, 소속, 태그, 본문, 한 말에서 찾습니다. 낱말이 여럿이면 모두 든 사람만 나옵니다.
    public func search(_ text: String, in bank: FaceBank) -> [FaceBank.Person] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return bank.sorted() }
        return bank.sorted().filter { person in
            let page = self[person.id], profile = person.profile
            let all = [person.title, page.affiliation, page.body, profile?.occupation ?? "", profile?.summary ?? "", profile?.note ?? ""]
                + page.aliases + page.tags + page.clips.map(\.text) + page.sources.compactMap { sources[$0]?.title }
            return words.allSatisfy { word in
                let tag = word.hasPrefix("#") ? String(word.dropFirst()) : nil
                return tag.map { tag in page.tags.contains { $0.localizedCaseInsensitiveContains(tag) } } ?? all.contains { $0.localizedCaseInsensitiveContains(word) }
            }
        }
    }

    /// 이름이나 별칭이 똑같은 한 사람입니다. 둘 이상이면 고르지 않습니다.
    public func person(called raw: String, in bank: FaceBank) -> FaceBank.Person? {
        if let person = bank.person(named: raw) { return person }
        let name = FaceBank.cleanName(raw)
        guard !name.isEmpty, !bank.people.contains(where: { $0.name == name }) else { return nil }
        let found = bank.people.filter { self[$0.id].aliases.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame } }
        return found.count == 1 ? found[0] : nil
    }

    /// 이 사람을 `[[이름]]`으로 적은 문서들입니다.
    public func backlinks(to id: UUID, in bank: FaceBank) -> [UUID] {
        bank.sorted().map(\.id).filter { other in
            other != id && Self.links(in: self[other].body).contains { person(called: $0, in: bank)?.id == id }
        }
    }

    public static func links(in body: String) -> [String] {
        body.matches(of: /\[\[([^\[\]\n]{1,40})\]\]/).map { $0.1.trimmingCharacters(in: .whitespaces) }
    }

    /// 쉼표로 적은 목록입니다. 빈 것과 겹치는 것은 뺍니다.
    public static func list(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).replacing(/^#+/, with: "") }.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    // MARK: 문서로 쓰기

    /// 인물마다의 문서 이름입니다. 이름이 같거나 없으면 번호 앞자리를 붙입니다.
    public static func fileNames(_ bank: FaceBank) -> [UUID: String] {
        func clean(_ name: String) -> String {
            let text = name.precomposedStringWithCanonicalMapping.replacing(/[\/\\:*?"<>|#^\[\]]/, with: " ").split(separator: " ").joined(separator: " ")
            return String(text.prefix(60)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        }
        // 대소문자만 다른 이름은 같은 파일이 됩니다. 목록 문서와도 겹치면 안 됩니다.
        let count = Dictionary(bank.people.map { (clean($0.name).lowercased(), 1) }, uniquingKeysWith: +)
        return Dictionary(uniqueKeysWithValues: bank.people.map { person in
            let name = clean(person.name), isOne = !name.isEmpty && count[name.lowercased()] == 1 && name != Self.index
            return (person.id, isOne ? name : "\(name.isEmpty ? "이름 없음" : name) \(person.id.uuidString.prefix(8))")
        })
    }

    public static let index = "인물 목록"

    /// 모든 문서입니다. 열쇠는 파일 이름이고, 옵시디언 같은 마크다운 앱에서 그대로 열립니다.
    public func documents(_ bank: FaceBank) -> [String: String] {
        let names = Self.fileNames(bank)
        var files: [String: String] = [:]
        for person in bank.people { files[names[person.id]! + ".md"] = document(person, in: bank, names: names) }
        var text = "# \(Self.index)\n\n"
        for person in bank.sorted() {
            let page = self[person.id], about = [person.profile?.occupation ?? "", page.affiliation].filter { !$0.isEmpty }.joined(separator: " · ")
            text += "- [[\(names[person.id]!)]]" + (about.isEmpty ? "" : " — \(Self.line(about))") + (page.clips.isEmpty ? "" : " (클립 \(page.clips.count)개)") + "\n"
        }
        files[Self.index + ".md"] = text
        return files
    }

    private static func line(_ text: String) -> String { text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
    private static func quoted(_ text: String) -> String { "\"" + line(text).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }

    func document(_ person: FaceBank.Person, in bank: FaceBank, names: [UUID: String]) -> String {
        let page = self[person.id], profile = person.profile
        var out = "---\nid: \(person.id.uuidString)\nname: \(Self.quoted(person.title))\n"
        func field(_ key: String, _ value: String?) { if let value, !value.isEmpty { out += "\(key): \(Self.quoted(value))\n" } }
        func list(_ key: String, _ values: [String]) { if !values.isEmpty { out += "\(key): [\(values.map(Self.quoted).joined(separator: ", "))]\n" } }
        list("aliases", page.aliases)
        list("tags", page.tags.map { $0.replacingOccurrences(of: " ", with: "-") })
        field("occupation", profile?.occupation)
        field("affiliation", page.affiliation)
        field("birth", profile?.birth)
        field("nationality", profile?.nationality)
        field("link", profile?.url?.absoluteString)
        field("profile_source", profile?.source)
        if let tone = person.voice?.tone { out += "voice_pitch_hz: \(Int(tone.pitch.rounded()))\n" }
        field("dubbing_voice", person.voice?.dubbing?.rawValue)
        out += "updated: \(person.updatedAt.formatted(.iso8601.year().month().day()))\n---\n\n# \(Self.line(person.title))\n\n"
        if let cover = person.cover { out += "![얼굴](../\(cover.id.uuidString).jpg)\n\n" }
        if let summary = profile?.summary, !summary.isEmpty { out += summary + "\n\n" }
        if let note = profile?.note, !note.isEmpty { out += note + "\n\n" }
        if !page.body.isEmpty { out += page.body.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" }
        let people = page.relations.compactMap { relation in names[relation.person].map { "- [[\($0)]]" + (relation.kind.isEmpty ? "" : " — \(Self.line(relation.kind))") } }
        if !people.isEmpty { out += "## 관계\n\n" + people.joined(separator: "\n") + "\n\n" }
        let met = together(with: person.id).compactMap { item in names[item.person].map { "- [[\($0)]] — 영상 \(item.videos)편" } }
        if !met.isEmpty { out += "## 함께 나온 사람\n\n" + met.joined(separator: "\n") + "\n\n" }
        if !page.clips.isEmpty {
            out += "## 영상과 목소리\n\n"
            for clip in page.clips {
                out += "- [영상](../clips/\(clip.id.uuidString).mp4) · [목소리](../voices/\(clip.id.uuidString).m4a)"
                if let source = sources[clip.source] { out += " · [\(Self.clock(clip.start))](\(source.link(at: clip.start)))" }
                out += (clip.text.isEmpty ? "" : " “\(Self.line(clip.text))”") + "\n"
            }
            out += "\n"
        }
        let seen = page.sources.compactMap { sources[$0] }.sorted { ($0.date ?? "") > ($1.date ?? "") }
        if !seen.isEmpty {
            out += "## 출처\n\n" + seen.map { "- [\(Self.line($0.title).replacing(/[\[\]]/, with: " "))](\($0.url))" + ([$0.channel, $0.day].filter { !$0.isEmpty }.map { " · \($0)" }.joined()) }.joined(separator: "\n") + "\n\n"
        }
        if !page.changes.isEmpty {
            out += "## 바뀐 기록\n\n" + page.changes.reversed().map { "- \($0.at.formatted(.iso8601.year().month().day())) \(Self.line($0.what))" }.joined(separator: "\n") + "\n"
        }
        return out
    }

    public static func clock(_ time: Double) -> String {
        let t = Int(max(0, time))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}
