import Foundation

// MARK: - 클립 뱅크: 편집에 쓸 장면(원본의 IN~OUT 구간)을 프로젝트와 상관없이 모아 두는 보관함

/// 클립에 붙이는 색 라벨. 이름은 편집자가 흔히 쓰는 뜻으로 붙였습니다.
public enum ClipBankLabel: String, Codable, Sendable, CaseIterable, Identifiable {
    case none, red, orange, yellow, green, blue, purple

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: "라벨 없음"
        case .red: "빨강 · 꼭 쓸 장면"
        case .orange: "주황 · 오프닝 후보"
        case .yellow: "노랑 · 보류"
        case .green: "초록 · 하이라이트"
        case .blue: "파랑 · B-Roll"
        case .purple: "보라 · 엔딩 후보"
        }
    }
}

public enum ClipBankSort: String, Codable, Sendable, CaseIterable, Identifiable {
    case manual, recent, rating, source, duration

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .manual: "직접 정한 순서"
        case .recent: "최근 담은 순"
        case .rating: "별점 높은 순"
        case .source: "원본·시간 순"
        case .duration: "짧은 길이 순"
        }
    }
}

/// 원본 영상의 한 구간. 원본 파일은 옮기지 않고 경로와 구간만 기억합니다.
public struct ClipBankEntry: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var sourcePath: String
    public var name: String
    public var start: TimeInterval
    public var end: TimeInterval
    public var sourceDuration: TimeInterval
    public var width: Int
    public var height: Int
    /// 0~5. 0은 별점 없음.
    public var rating: Int
    public var label: ClipBankLabel
    public var note: String
    public var tags: [String]
    /// 모음 이름. 빈 문자열은 '분류 안 됨'.
    public var collection: String
    public var useCount: Int
    public var addedAt: Date

    public init(
        id: UUID = UUID(),
        sourcePath: String,
        name: String? = nil,
        start: TimeInterval,
        end: TimeInterval,
        sourceDuration: TimeInterval,
        width: Int = 0,
        height: Int = 0,
        rating: Int = 0,
        label: ClipBankLabel = .none,
        note: String = "",
        tags: [String] = [],
        collection: String = "",
        useCount: Int = 0,
        addedAt: Date = .now
    ) {
        let total = max(0.1, sourceDuration.isFinite ? sourceDuration : 0.1)
        let s = min(max(0, start.isFinite ? start : 0), max(0, total - 0.1))
        let e = min(total, max(s + 0.1, end.isFinite ? end : total))
        self.id = id
        self.sourcePath = sourcePath
        self.start = s
        self.end = e
        self.sourceDuration = total
        self.name = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? ClipBankEngine.defaultName(sourcePath: sourcePath, start: s, end: e)
        self.width = max(0, width)
        self.height = max(0, height)
        self.rating = min(5, max(0, rating))
        self.label = label
        self.note = note
        self.tags = tags
        self.collection = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        self.useCount = max(0, useCount)
        self.addedAt = addedAt
    }

    public var duration: TimeInterval { end - start }
    public var sourceURL: URL { URL(fileURLWithPath: sourcePath) }
    public var sourceName: String { sourceURL.deletingPathExtension().lastPathComponent }
    public var isWholeFile: Bool { start < 0.05 && end > sourceDuration - 0.05 }

    /// 타임라인 V1에 올릴 클립.
    public func segment() -> VideoClipSegment {
        VideoClipSegment(sourcePath: sourcePath, displayName: name, sourceDuration: sourceDuration,
                         sourceStart: start, sourceEnd: end)
    }
}

public struct ClipBankSnapshot: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public var schemaVersion: Int
    public var entries: [ClipBankEntry]
    /// 비어 있어도 남겨 둘 모음 이름(새로 만든 모음).
    public var collections: [String]

    public init(entries: [ClipBankEntry] = [], collections: [String] = []) {
        self.schemaVersion = Self.currentSchemaVersion
        self.entries = entries
        self.collections = collections
    }
}

public struct ClipBankFilter: Sendable, Equatable {
    /// nil = 모든 모음, "" = 분류 안 됨.
    public var collection: String?
    public var minRating: Int
    public var label: ClipBankLabel?
    public var query: String
    public var sort: ClipBankSort

    public init(collection: String? = nil, minRating: Int = 0, label: ClipBankLabel? = nil, query: String = "", sort: ClipBankSort = .manual) {
        self.collection = collection
        self.minRating = minRating
        self.label = label
        self.query = query
        self.sort = sort
    }
}

public enum ClipBankEngine {
    /// 같은 원본에서 시작·끝이 이만큼 안쪽으로 같으면 같은 클립으로 봅니다.
    public static let sameRangeTolerance: TimeInterval = 0.05

    public static func defaultName(sourcePath: String, start: TimeInterval, end: TimeInterval) -> String {
        let base = URL(fileURLWithPath: sourcePath).deletingPathExtension().lastPathComponent
        return "\(base) \(clock(start))–\(clock(end))"
    }

    /// 0:07, 1:02:03 같은 짧은 시각 표기.
    public static func clock(_ t: TimeInterval) -> String {
        let total = Int(max(0, t).rounded(.down))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    public static func isSameRange(_ a: ClipBankEntry, _ b: ClipBankEntry) -> Bool {
        a.sourcePath == b.sourcePath
            && abs(a.start - b.start) < sameRangeTolerance
            && abs(a.end - b.end) < sameRangeTolerance
    }

    /// 새 클립을 뒤에 붙이되, 이미 있는 같은 구간은 건너뜁니다. 추가된 것과 건너뛴 개수를 돌려줍니다.
    public static func merge(existing: [ClipBankEntry], incoming: [ClipBankEntry]) -> (entries: [ClipBankEntry], added: [ClipBankEntry], skipped: Int) {
        var result = existing
        var added: [ClipBankEntry] = []
        var skipped = 0
        for entry in incoming {
            if result.contains(where: { isSameRange($0, entry) }) {
                skipped += 1
            } else {
                result.append(entry)
                added.append(entry)
            }
        }
        return (result, added, skipped)
    }

    /// 실제로 쓰인 모음 이름과 직접 만든 모음 이름을 합쳐 가나다순으로.
    public static func collections(in entries: [ClipBankEntry], extra: [String] = []) -> [String] {
        let names = Set(entries.map(\.collection).filter { !$0.isEmpty } + extra.filter { !$0.isEmpty })
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public static func filter(_ entries: [ClipBankEntry], _ f: ClipBankFilter) -> [ClipBankEntry] {
        let words = f.query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let kept = entries.filter { entry in
            if let c = f.collection, entry.collection != c { return false }
            if entry.rating < f.minRating { return false }
            if let label = f.label, entry.label != label { return false }
            if !words.isEmpty {
                let hay = ([entry.name, entry.sourceName, entry.note, entry.collection] + entry.tags.map { "#" + $0 })
                    .joined(separator: " ").lowercased()
                if !words.allSatisfy({ hay.contains($0) }) { return false }
            }
            return true
        }
        switch f.sort {
        case .manual:
            return kept
        case .recent:
            return kept.sorted { $0.addedAt > $1.addedAt }
        case .rating:
            return kept.enumerated().sorted { a, b in
                a.element.rating != b.element.rating ? a.element.rating > b.element.rating : a.offset < b.offset
            }.map(\.element)
        case .source:
            return kept.sorted { a, b in
                a.sourcePath != b.sourcePath
                    ? a.sourceName.localizedStandardCompare(b.sourceName) == .orderedAscending
                    : a.start < b.start
            }
        case .duration:
            return kept.sorted { $0.duration < $1.duration }
        }
    }

    /// 선택한 클립들을 보이는 순서대로 이어 붙인 V1 클립들.
    public static func segments(for entries: [ClipBankEntry]) -> [VideoClipSegment] {
        entries.map { $0.segment() }
    }

    public static func totalDuration(_ entries: [ClipBankEntry]) -> TimeInterval {
        entries.reduce(0) { $0 + $1.duration }
    }

    /// 이 클립 구간이 현재 프로젝트 타임라인에 이미 쓰였는지(절반 이상 겹치면 사용됨).
    public static func isUsed(_ entry: ClipBankEntry, in project: VideoEditProject) -> Bool {
        let used = MultiViewPicking.usedRanges(source: entry.sourcePath, in: project)
        let overlap = used.reduce(0.0) { sum, r in
            sum + max(0, min(r.upperBound, entry.end) - max(r.lowerBound, entry.start))
        }
        return overlap >= entry.duration * 0.5
    }

    /// 수동 순서 바꾸기: `ids`를 `target` 앞으로(없으면 맨 뒤로) 옮깁니다.
    public static func move(_ ids: Set<UUID>, before target: UUID?, in entries: [ClipBankEntry]) -> [ClipBankEntry] {
        let moving = entries.filter { ids.contains($0.id) }
        var rest = entries.filter { !ids.contains($0.id) }
        let index = target.flatMap { t in rest.firstIndex { $0.id == t } } ?? rest.count
        rest.insert(contentsOf: moving, at: index)
        return rest
    }

    /// 쉼표·공백으로 적은 태그를 정리합니다("#인터뷰, 야외" → ["인터뷰", "야외"]).
    public static func parseTags(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
