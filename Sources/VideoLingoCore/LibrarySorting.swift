import Foundation

/// 번역·감상 모드 파일 목록의 정렬 기준과 방향. `rawValue` 하나로 저장합니다(예: "downloaded:descending").
public struct LibrarySort: RawRepresentable, Hashable, Sendable {
    public enum Key: String, CaseIterable, Identifiable, Sendable {
        case downloaded, name, size, duration, modified
        public var id: Self { self }
        /// 기준을 새로 고를 때의 방향. 이름은 가나다순, 나머지는 최신·큰 것부터입니다.
        public var startsAscending: Bool { self == .name }
    }

    public var key: Key
    public var ascending: Bool

    public init(_ key: Key, ascending: Bool? = nil) {
        self.key = key
        self.ascending = ascending ?? key.startsAscending
    }

    public init?(rawValue: String) {
        let parts = rawValue.split(separator: ":")
        guard parts.count == 2, let key = Key(rawValue: String(parts[0])),
              parts[1] == "ascending" || parts[1] == "descending" else { return nil }
        self.init(key, ascending: parts[1] == "ascending")
    }

    public var rawValue: String { key.rawValue + (ascending ? ":ascending" : ":descending") }

    public struct Fields: Sendable {
        public let path: String
        public let name: String
        public let size: Int64
        public let downloadedAt: Date?
        public let modifiedAt: Date?
        public let duration: TimeInterval?

        public init(path: String, name: String, size: Int64 = 0, downloadedAt: Date? = nil, modifiedAt: Date? = nil,
                    duration: TimeInterval? = nil) {
            self.path = path
            self.name = name
            self.size = size
            self.downloadedAt = downloadedAt
            self.modifiedAt = modifiedAt
            self.duration = duration
        }
    }

    /// 값을 모르는 파일(날짜·길이 없음, 크기 0)은 방향과 관계없이 맨 뒤에 둡니다.
    /// 값이 같으면 방향과 관계없이 이름순, 이름도 같으면 경로순입니다.
    public func sorted<Item>(_ items: [Item], fields: (Item) -> Fields) -> [Item] {
        items.map { ($0, fields($0)) }
            .sorted { precedes($0.1, $1.1) }
            .map(\.0)
    }

    private func precedes(_ lhs: Fields, _ rhs: Fields) -> Bool {
        let primary = switch key {
        case .name: directed(lhs.name.localizedStandardCompare(rhs.name))
        case .size: compare(lhs.size > 0 ? lhs.size : nil, rhs.size > 0 ? rhs.size : nil)
        case .downloaded: compare(lhs.downloadedAt, rhs.downloadedAt)
        case .duration: compare(lhs.duration, rhs.duration)
        case .modified: compare(lhs.modifiedAt, rhs.modifiedAt)
        }
        if primary != .orderedSame { return primary == .orderedAscending }
        let byName = lhs.name.localizedStandardCompare(rhs.name)
        if byName != .orderedSame { return byName == .orderedAscending }
        let byPath = lhs.path.localizedStandardCompare(rhs.path)
        return byPath == .orderedSame ? lhs.path < rhs.path : byPath == .orderedAscending
    }

    private func compare<Value: Comparable>(_ lhs: Value?, _ rhs: Value?) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedDescending
        case (_, nil): .orderedAscending
        case let (lhs?, rhs?):
            lhs == rhs ? .orderedSame : directed(lhs < rhs ? .orderedAscending : .orderedDescending)
        }
    }

    private func directed(_ result: ComparisonResult) -> ComparisonResult {
        guard !ascending else { return result }
        return switch result {
        case .orderedAscending: .orderedDescending
        case .orderedDescending: .orderedAscending
        case .orderedSame: .orderedSame
        }
    }
}

/// 파일의 다운로드 시각을 정하는 규칙입니다.
public enum LibraryDownloadDate {
    /// 1. 앱의 다운로드 기록  2. macOS가 적어 둔 ‘추가된 날짜’  3. 파일 생성일(exFAT에는 2가 없음)
    /// 수정일은 원본 게시일이 들어 있는 경우가 많아 쓰지 않습니다. 모두 없으면 nil입니다.
    public static func resolve(recorded: Date?, added: Date?, created: Date?) -> Date? {
        recorded ?? plausible(added) ?? plausible(created)
    }

    /// 완료된 앱 다운로드의 경로별 시각. 폴더 스캔으로 만들어진 기록은 두 시각이 모두 파일 수정일이라 제외합니다.
    public static func recorded(in items: [YouTubeDownloadItem]) -> [String: Date] {
        var dates: [String: Date] = [:]
        for item in items where item.status == .completed {
            guard let path = item.outputFilePath, let completed = item.completedAt, completed != item.createdAt else { continue }
            let key = URL(fileURLWithPath: path).standardizedFileURL.path(percentEncoded: false)
            dates[key] = max(dates[key] ?? completed, completed)
        }
        return dates
    }

    /// 1970년·1980년처럼 파일 시스템의 빈 값에서 나온 날짜는 모르는 것으로 봅니다.
    private static func plausible(_ date: Date?) -> Date? {
        date.flatMap { $0.timeIntervalSince1970 > 631_152_000 ? $0 : nil } // 1990-01-01
    }
}

/// 폴더 목록에서 위로 이동할 때의 규칙. 빈 문자열은 ‘모든 폴더’입니다.
public enum LibraryFolderPath {
    public static func normalized(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// 등록한 폴더 안의 하위 폴더이면 그 등록 폴더 경로를 돌려줍니다(가장 가까운 것).
    public static func root(of path: String, in roots: [String]) -> String? {
        let path = normalized(path)
        return roots.filter { path == normalized($0) || path.hasPrefix(normalized($0) + "/") }
            .max { normalized($0).count < normalized($1).count }
    }

    public static func parent(of path: String, in roots: [String]) -> String {
        let current = normalized(path)
        guard let root = root(of: current, in: roots), normalized(root) != current else { return "" }
        let parent = (current as NSString).deletingLastPathComponent
        return parent == normalized(root) ? root : parent
    }
}
