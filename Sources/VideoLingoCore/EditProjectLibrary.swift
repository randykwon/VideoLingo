import Foundation

/// 편집 프로젝트 목록의 한 줄입니다. 편집 내용은 `file`이 가리키는 프로젝트 파일에 있습니다.
public struct EditProjectRecord: Codable, Sendable, Equatable, Identifiable {
    /// `VideoEditProject.id`와 같습니다.
    public var id: UUID
    public var title: String
    /// 프로젝트 파일의 경로입니다. 영상 옆 결과 폴더의 파일이거나 앱이 관리하는 폴더의 파일입니다.
    public var file: String
    /// 프로젝트를 시작한 원본 영상입니다. 빈 프로젝트에는 없습니다.
    public var sourcePath: String?
    public var createdAt: Date
    public var openedAt: Date
    public var modifiedAt: Date
    /// 마지막으로 보던 재생 위치(초)입니다.
    public var playhead: Double = 0
    public var clipCount = 0
    public var duration: Double = 0
    /// 목록에서 지운 시각입니다. 지워도 파일은 그대로라 되살릴 수 있습니다.
    public var deletedAt: Date?

    public init(project: VideoEditProject, file: URL, sourcePath: String?, date: Date = .now) {
        id = project.id
        title = project.title
        self.file = file.path(percentEncoded: false)
        self.sourcePath = sourcePath
        createdAt = date
        openedAt = date
        modifiedAt = date
        describe(project)
    }

    public var fileURL: URL { URL(filePath: file) }

    public mutating func describe(_ project: VideoEditProject) {
        title = project.title
        clipCount = project.clips.count
        duration = project.totalDuration
    }
}

/// 여러 편집 프로젝트의 목록과 새 프로젝트의 저장 위치를 관리합니다. 원본 미디어는 읽지도 쓰지도 않습니다.
///
/// 영상별 첫 프로젝트는 예전처럼 영상 옆 `edit-project.json`을 그대로 쓰므로 이전 버전의 앱도 계속 읽습니다.
/// 목록은 프로젝트마다 파일 하나라, 두 앱이 함께 써도 서로의 항목을 덮어쓰지 않습니다.
public struct EditProjectStore: Sendable {
    public enum Failure: LocalizedError, Equatable {
        case unknown
        case missing(String)
        case damaged(String)

        public var errorDescription: String? {
            switch self {
            case .unknown: String(localized: "프로젝트를 목록에서 찾을 수 없습니다.")
            case .missing(let title): String(localized: "‘\(title)’ 프로젝트 파일을 찾을 수 없습니다. 외장 드라이브가 연결되어 있는지 확인하세요.")
            case .damaged(let title): String(localized: "‘\(title)’ 프로젝트 파일이 손상되어 열 수 없습니다. 파일은 그대로 두었습니다.")
            }
        }
    }

    /// 앱을 다시 켤 때 이어서 열 프로젝트와, 그때 플레이어에 열려 있던 영상입니다.
    public struct Session: Codable, Sendable, Equatable {
        public var projectID: UUID?
        public var mediaPath: String?
        public init(projectID: UUID? = nil, mediaPath: String? = nil) {
            self.projectID = projectID
            self.mediaPath = mediaPath
        }
    }

    public static let projectFilename = "edit-project.json"
    public static let variantsFilename = "edit-variants.json"

    public let directory: URL
    private var recordsFolder: URL { directory.appending(path: "Records", directoryHint: .isDirectory) }
    private var projectsFolder: URL { directory.appending(path: "Projects", directoryHint: .isDirectory) }
    private var sessionURL: URL { directory.appending(path: "session.json") }

    public init(directory: URL) { self.directory = directory }

    // MARK: 목록

    /// 지운 것까지 모두, 최근에 연 순서입니다. 목록 파일을 잃은 프로젝트도 프로젝트 파일에서 되살립니다.
    public func records() -> [EditProjectRecord] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: recordsFolder, includingPropertiesForKeys: nil)) ?? []
        var found = files.filter { $0.pathExtension == "json" }.compactMap { url -> EditProjectRecord? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(EditProjectRecord.self, from: data)
        }
        let known = Set(found.map(\.id))
        for folder in (try? fm.contentsOfDirectory(at: projectsFolder, includingPropertiesForKeys: nil)) ?? [] {
            guard let id = UUID(uuidString: folder.lastPathComponent), !known.contains(id) else { continue }
            let file = folder.appending(path: Self.projectFilename)
            guard let project = try? Self.read(file), project.id == id else { continue }
            let record = EditProjectRecord(project: project, file: file, sourcePath: project.clips.first?.sourcePath, date: project.updatedAt)
            try? save(record)
            found.append(record)
        }
        return found.sorted { $0.openedAt > $1.openedAt }
    }

    public func save(_ record: EditProjectRecord) throws {
        try FileManager.default.createDirectory(at: recordsFolder, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: recordURL(record.id), options: .atomic)
    }

    /// 목록에서만 뺍니다. 프로젝트 파일은 건드리지 않습니다.
    public func forget(_ id: UUID) { try? FileManager.default.removeItem(at: recordURL(id)) }

    public func session() -> Session? {
        guard let data = try? Data(contentsOf: sessionURL) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    public func save(_ session: Session) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(session).write(to: sessionURL, options: .atomic)
    }

    // MARK: 프로젝트 파일

    /// 앱이 관리하는 폴더에서 이 프로젝트가 쓸 파일입니다.
    public func file(for id: UUID) -> URL {
        projectsFolder.appending(path: id.uuidString, directoryHint: .isDirectory).appending(path: Self.projectFilename)
    }

    /// 영상 옆이 아니라 앱이 관리하는 폴더에 있는 프로젝트인지.
    public func manages(_ record: EditProjectRecord) -> Bool {
        record.fileURL.standardizedFileURL == file(for: record.id).standardizedFileURL
    }

    public func load(_ record: EditProjectRecord) throws -> VideoEditProject {
        guard FileManager.default.fileExists(atPath: record.file) else { throw Failure.missing(record.title) }
        guard var project = try? Self.read(record.fileURL) else { throw Failure.damaged(record.title) }
        // 아주 오래된 파일에는 ID가 없어 읽을 때마다 달라집니다. 목록의 ID로 고정해 채팅·기록이 이어지게 합니다.
        project.id = record.id
        return project
    }

    /// 프로젝트를 새 ID로 복제합니다. 편집 기록과 채팅은 새로 시작하고, 저장해 둔 편집 변형은 함께 가져갑니다.
    public func duplicate(_ record: EditProjectRecord, title: String, date: Date = .now) throws -> EditProjectRecord {
        var project = try load(record)
        project.id = UUID()
        project.title = title
        project.updatedAt = date
        let target = file(for: project.id)
        try Self.write(project, to: target)
        let variants = record.fileURL.deletingLastPathComponent().appending(path: Self.variantsFilename)
        if let data = try? Data(contentsOf: variants), var list = try? JSONDecoder().decode([VideoEditVariant].self, from: data) {
            for i in list.indices { list[i].project.id = project.id }
            try JSONEncoder().encode(list).write(to: target.deletingLastPathComponent().appending(path: Self.variantsFilename), options: .atomic)
        }
        var copy = EditProjectRecord(project: project, file: target, sourcePath: record.sourcePath, date: date)
        copy.playhead = record.playhead
        try save(copy)
        return copy
    }

    /// 프로젝트 파일과 편집 기록만 휴지통으로 옮깁니다. 원본 영상과 자막 결과, 다른 파일은 건드리지 않습니다.
    public func moveToTrash(_ record: EditProjectRecord, trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        let fm = FileManager.default
        let folder = record.fileURL.deletingLastPathComponent()
        let items = manages(record)
            ? [folder]
            : [record.fileURL, folder.appending(path: Self.variantsFilename), folder.appending(path: "EditHistory")]
        for item in items where fm.fileExists(atPath: item.path(percentEncoded: false)) { try trash(item) }
        forget(record.id)
    }

    public static func read(_ file: URL) throws -> VideoEditProject {
        try JSONDecoder().decode(VideoEditProject.self, from: Data(contentsOf: file))
    }

    public static func write(_ project: VideoEditProject, to file: URL) throws {
        let data = try JSONEncoder().encode(project)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    /// 겹치지 않는 이름을 만듭니다: "제목", "제목 2", "제목 3"…
    public static func uniqueTitle(_ base: String, among titles: [String]) -> String {
        let used = Set(titles)
        guard used.contains(base) else { return base }
        var number = 2
        while used.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }

    private func recordURL(_ id: UUID) -> URL { recordsFolder.appending(path: "\(id.uuidString).json") }
}
