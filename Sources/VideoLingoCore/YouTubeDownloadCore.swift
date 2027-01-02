import Foundation

// MARK: - YouTube MP4 다운로드 코어 모델 · URL 검증 · 포맷 · 진행률 파서

public enum YouTubeDownloadQuality: String, Codable, Sendable, CaseIterable, Identifiable {
    case best
    case p2160
    case p1080
    case p720
    case p480
    case audioOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .best: "최고 화질 (MP4)"
        case .p2160: "4K · 2160p (MP4)"
        case .p1080: "Full HD · 1080p (MP4)"
        case .p720: "HD · 720p (MP4)"
        case .p480: "SD · 480p (MP4)"
        case .audioOnly: "오디오만 (M4A)"
        }
    }

    public var shortTitle: String {
        switch self {
        case .best: "최고"
        case .p2160: "4K"
        case .p1080: "1080p"
        case .p720: "720p"
        case .p480: "480p"
        case .audioOnly: "M4A"
        }
    }

    /// macOS AVPlayer 호환성이 높은 MP4(H.264/AAC) 우선 yt-dlp 포맷 선택 문자열입니다.
    public var ytdlpFormatSelector: String {
        switch self {
        case .best:
            return "bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b"
        case .p2160:
            return "bv*[height<=2160][ext=mp4]+ba[ext=m4a]/bv*[height<=2160]+ba/b[height<=2160]/b"
        case .p1080:
            return "bv*[height<=1080][ext=mp4]+ba[ext=m4a]/bv*[height<=1080]+ba/b[height<=1080]/b"
        case .p720:
            return "bv*[height<=720][ext=mp4]+ba[ext=m4a]/bv*[height<=720]+ba/b[height<=720]/b"
        case .p480:
            return "bv*[height<=480][ext=mp4]+ba[ext=m4a]/bv*[height<=480]+ba/b[height<=480]/b"
        case .audioOnly:
            return "ba[ext=m4a]/ba/b"
        }
    }
}

public enum YouTubeDownloadStatus: String, Codable, Sendable, Equatable {
    case queued
    case fetchingInfo
    case downloading
    case merging
    case completed
    case failed
    case cancelled

    public var isActive: Bool {
        switch self {
        case .queued, .fetchingInfo, .downloading, .merging: true
        case .completed, .failed, .cancelled: false
        }
    }

    public var label: String {
        switch self {
        case .queued: "대기 중"
        case .fetchingInfo: "영상 정보 확인 중…"
        case .downloading: "다운로드 중"
        case .merging: "MP4 병합 중…"
        case .completed: "완료"
        case .failed: "실패"
        case .cancelled: "취소됨"
        }
    }
}

public enum YouTubeDownloadFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case active
    case completed
    case pinned
    case failed
    case missing

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "전체"
        case .active: "진행 중"
        case .completed: "완료"
        case .pinned: "즐겨찾기"
        case .failed: "실패·취소"
        case .missing: "파일 없음"
        }
    }
}

public enum YouTubeDownloadSortOrder: String, CaseIterable, Identifiable, Sendable {
    case newest
    case oldest
    case titleAsc
    case sizeDesc

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .newest: "최신순"
        case .oldest: "오래된순"
        case .titleAsc: "이름순"
        case .sizeDesc: "용량 큰 순"
        }
    }
}

public struct YouTubeDownloadItem: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var sourceURL: String
    public var videoID: String?
    public var title: String
    public var quality: YouTubeDownloadQuality
    public var downloadSubtitles: Bool
    public var outputDirectory: String
    public var outputFilePath: String?
    public var subtitleFilePaths: [String]
    public var status: YouTubeDownloadStatus
    public var progress: Double
    public var speedText: String
    public var etaText: String
    public var sizeText: String
    public var fileSizeBytes: Int64?
    public var errorMessage: String?
    public var isPinned: Bool
    public var note: String
    public var createdAt: Date
    public var completedAt: Date?

    public init(
        id: UUID = UUID(),
        sourceURL: String,
        videoID: String? = nil,
        title: String? = nil,
        quality: YouTubeDownloadQuality = .p1080,
        downloadSubtitles: Bool = false,
        outputDirectory: String,
        outputFilePath: String? = nil,
        subtitleFilePaths: [String] = [],
        status: YouTubeDownloadStatus = .queued,
        progress: Double = 0,
        speedText: String = "",
        etaText: String = "",
        sizeText: String = "",
        fileSizeBytes: Int64? = nil,
        errorMessage: String? = nil,
        isPinned: Bool = false,
        note: String = "",
        createdAt: Date = .now,
        completedAt: Date? = nil
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.videoID = videoID ?? YouTubeURLValidator.extractVideoID(sourceURL)
        self.title = title ?? sourceURL
        self.quality = quality
        self.downloadSubtitles = downloadSubtitles
        self.outputDirectory = outputDirectory
        self.outputFilePath = outputFilePath
        self.subtitleFilePaths = subtitleFilePaths
        self.status = status
        self.progress = min(1, max(0, progress.isFinite ? progress : 0))
        self.speedText = speedText
        self.etaText = etaText
        self.sizeText = sizeText
        self.fileSizeBytes = fileSizeBytes
        self.errorMessage = errorMessage
        self.isPinned = isPinned
        self.note = note
        self.createdAt = createdAt
        self.completedAt = completedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, sourceURL, videoID, title, quality, downloadSubtitles
        case outputDirectory, outputFilePath, subtitleFilePaths
        case status, progress, speedText, etaText, sizeText, fileSizeBytes
        case errorMessage, isPinned, note, createdAt, completedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        sourceURL = try c.decode(String.self, forKey: .sourceURL)
        videoID = try c.decodeIfPresent(String.self, forKey: .videoID) ?? YouTubeURLValidator.extractVideoID(sourceURL)
        title = try c.decode(String.self, forKey: .title)
        quality = try c.decodeIfPresent(YouTubeDownloadQuality.self, forKey: .quality) ?? .p1080
        downloadSubtitles = try c.decodeIfPresent(Bool.self, forKey: .downloadSubtitles) ?? false
        outputDirectory = try c.decode(String.self, forKey: .outputDirectory)
        outputFilePath = try c.decodeIfPresent(String.self, forKey: .outputFilePath)
        subtitleFilePaths = try c.decodeIfPresent([String].self, forKey: .subtitleFilePaths) ?? []
        status = try c.decodeIfPresent(YouTubeDownloadStatus.self, forKey: .status) ?? .completed
        progress = try c.decodeIfPresent(Double.self, forKey: .progress) ?? 0
        speedText = try c.decodeIfPresent(String.self, forKey: .speedText) ?? ""
        etaText = try c.decodeIfPresent(String.self, forKey: .etaText) ?? ""
        sizeText = try c.decodeIfPresent(String.self, forKey: .sizeText) ?? ""
        fileSizeBytes = try c.decodeIfPresent(Int64.self, forKey: .fileSizeBytes)
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
    }

    public var outputFileURL: URL? {
        outputFilePath.map { URL(fileURLWithPath: $0) }
    }

    public var formattedFileSize: String {
        if let bytes = fileSizeBytes, bytes > 0 {
            return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        return sizeText
    }
}

/// 사이트별 지원 여부는 설치된 yt-dlp 추출기가 결정합니다.
public enum StreamingMediaURL {
    public static func normalize(_ raw: String) -> URL? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.contains(where: \.isNewline),
              !input.contains("\\"), !input.hasPrefix("-") else { return nil }
        if YouTubeURLValidator.isValidVideoID(input) { return YouTubeURLValidator.normalize(input) }
        let candidate = input.contains("://") ? input : "https://" + input
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased(), !host.isEmpty,
              host.contains(".") || host == "localhost" || host.contains(":"),
              !host.contains(where: \.isWhitespace), !host.hasPrefix("."), !host.contains(".."),
              !host.contains("%"), !host.contains("/"),
              (1...65535).contains(components.port ?? 443),
              let url = components.url else { return nil }
        return url
    }

    public static func site(_ raw: String) -> String? {
        guard let url = normalize(raw), let host = url.host?.lowercased() else { return nil }
        if YouTubeURLValidator.normalize(url.absoluteString) != nil { return "YouTube" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// 다시 받아 봐도 달라지지 않을 실패입니다.
    public static func isLasting(_ message: String) -> Bool {
        let lower = message.lowercased()
        return ["drm", "로그인", "영상을 찾지 못했습니다", "yt-dlp", "주소가 올바르지", "unavailable", "not available", "removed", "no space left"].contains { lower.contains($0) }
    }

    public static func failureMessage(_ error: String) -> String {
        let lower = error.lowercased()
        if lower.contains("drm") { return "DRM으로 보호된 영상은 다운로드할 수 없습니다." }
        if lower.contains("unsupported url") || lower.contains("no video formats") || lower.contains("no video could be found") {
            return "이 주소에서 다운로드 가능한 영상을 찾지 못했습니다. 영상 개별 페이지나 직접 재생 주소를 확인해 주세요."
        }
        if lower.contains("login required") || lower.contains("sign in") || lower.contains("private video") {
            return "로그인 또는 별도의 시청 권한이 필요한 영상입니다."
        }
        if lower.contains("403: forbidden") || lower.contains("410: gone") {
            return "사이트에서 접근을 거부했거나 링크가 만료되었습니다. 원본 영상 페이지 주소로 다시 시도해 주세요."
        }
        return error
    }
}

public enum YouTubeURLValidator {
    private static let allowedHosts: Set<String> = [
        "youtube.com",
        "www.youtube.com",
        "m.youtube.com",
        "music.youtube.com",
        "youtu.be",
        "www.youtu.be",
        "youtube-nocookie.com",
        "www.youtube-nocookie.com"
    ]

    /// 입력 문자열을 정규화된 YouTube URL로 변환합니다. 유효한 YouTube 주소가 아니면 `nil`을 반환합니다.
    public static func normalize(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 11자리 순수 YouTube 영상 ID 입력도 허용
        if trimmed.count == 11,
           trimmed.unicodeScalars.allSatisfy({
               ($0.value >= 48 && $0.value <= 57) ||
               ($0.value >= 65 && $0.value <= 90) ||
               ($0.value >= 97 && $0.value <= 122) ||
               $0 == "-" || $0 == "_"
           }) {
            return URL(string: "https://www.youtube.com/watch?v=\(trimmed)")
        }

        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              allowedHosts.contains(host)
        else { return nil }

        return url
    }

    /// URL, 순수 11자리 ID, 또는 `제목 [videoID].mp4` 형식 문자열에서 11자리 YouTube 영상 ID를 추출합니다.
    public static func extractVideoID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if isValidVideoID(trimmed) {
            return trimmed
        }

        if let url = normalize(trimmed) {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let v = components.queryItems?.first(where: { $0.name == "v" })?.value,
               isValidVideoID(v) {
                return v
            }
            let host = url.host?.lowercased() ?? ""
            let pathParts = url.pathComponents.filter { $0 != "/" }
            if host.contains("youtu.be"), let first = pathParts.first, isValidVideoID(first) {
                return first
            }
            if pathParts.count >= 2,
               ["shorts", "embed", "live", "v"].contains(pathParts[0].lowercased()),
               isValidVideoID(pathParts[1]) {
                return pathParts[1]
            }
        }

        if trimmed.contains("://") { return nil }

        // 파일명 끝의 `[11자리ID]` 패턴 탐색
        if let open = trimmed.lastIndex(of: "["),
           let close = trimmed[open...].firstIndex(of: "]") {
            let inside = String(trimmed[trimmed.index(after: open)..<close])
            if isValidVideoID(inside) {
                return inside
            }
        }
        return nil
    }

    public static func isValidVideoID(_ s: String) -> Bool {
        guard s.count == 11 else { return false }
        return s.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) ||
            ($0.value >= 65 && $0.value <= 90) ||
            ($0.value >= 97 && $0.value <= 122) ||
            $0 == "-" || $0 == "_"
        }
    }
}

// MARK: - YouTube 다운로드 히스토리 영구 저장 · 폴더 스캔 · 필터/정렬

public enum YouTubeDownloadHistoryStore {
    public static let supportedMediaExtensions: Set<String> = ["mp4", "m4a", "mov", "mkv", "webm"]
    public static let supportedSubtitleExtensions: Set<String> = ["srt", "vtt", "ass"]

    public static func defaultHistoryFileURL(fileManager: FileManager = .default) -> URL? {
        guard let paths = try? AppPaths(fileManager: fileManager) else { return nil }
        return paths.root.appending(path: "youtube-downloads.json")
    }

    public static func load(from fileURL: URL, fileManager: FileManager = .default) -> [YouTubeDownloadItem] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var decoded = SafeFile.load([YouTubeDownloadItem].self, from: fileURL, decoder: decoder) else {
            return []
        }

        // 앱 재시작 시 이전에 진행 중이던 항목은 안전하게 중단 상태로 정규화
        for idx in decoded.indices where decoded[idx].status.isActive {
            decoded[idx].status = .cancelled
            decoded[idx].speedText = ""
            decoded[idx].etaText = ""
            if decoded[idx].errorMessage == nil {
                decoded[idx].errorMessage = "앱 종료로 다운로드가 중단되었습니다. 재시도할 수 있습니다."
            }
        }
        return decoded
    }

    public static func save(_ items: [YouTubeDownloadItem], to fileURL: URL, fileManager: FileManager = .default) throws {
        let dir = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(items)
        try data.write(to: fileURL, options: .atomic)
    }

    /// 지정 폴더에서 기존 다운로드된 미디어 파일을 스캔해 기록에 없는 항목을 새로 생성해 반환합니다.
    /// 화면과 소리를 합치기 전의 조각(`제목 [아이디].f616.mp4`)입니다. 받다가 실패하면 남습니다.
    public static func isFragment(_ file: URL) -> Bool {
        file.deletingPathExtension().lastPathComponent.range(of: #"\.(f\d+(-\w+)?|temp)$"#, options: .regularExpression) != nil
    }

    public static func discoverUntrackedFiles(
        in directoryURL: URL,
        existingItems: [YouTubeDownloadItem],
        fileManager: FileManager = .default
    ) -> [YouTubeDownloadItem] {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let trackedPaths = Set(existingItems.compactMap { $0.outputFilePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path } })
        var discovered: [YouTubeDownloadItem] = []

        for fileURL in entries {
            let ext = fileURL.pathExtension.lowercased()
            guard supportedMediaExtensions.contains(ext), !isFragment(fileURL) else { continue }
            let stdPath = fileURL.standardizedFileURL.path
            guard !trackedPaths.contains(stdPath) else { continue }

            let resource = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey])
            guard resource?.isRegularFile != false else { continue }

            let rawBaseName = fileURL.deletingPathExtension().lastPathComponent
            let videoID = YouTubeURLValidator.extractVideoID(rawBaseName)
            let cleanedTitle: String
            if let vid = videoID {
                cleanedTitle = rawBaseName
                    .replacingOccurrences(of: " [\(vid)]", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                cleanedTitle = rawBaseName
            }
            let title = cleanedTitle.isEmpty ? rawBaseName : cleanedTitle
            let sourceURL = videoID.map { "https://www.youtube.com/watch?v=\($0)" } ?? fileURL.absoluteString
            let sizeBytes = resource?.fileSize.map(Int64.init)
            let date = resource?.contentModificationDate ?? resource?.creationDate ?? .now
            let subtitles = findCompanionSubtitles(for: fileURL, fileManager: fileManager)
            let quality: YouTubeDownloadQuality = (ext == "m4a") ? .audioOnly : .best

            let item = YouTubeDownloadItem(
                sourceURL: sourceURL,
                videoID: videoID,
                title: title,
                quality: quality,
                downloadSubtitles: !subtitles.isEmpty,
                outputDirectory: directoryURL.path,
                outputFilePath: stdPath,
                subtitleFilePaths: subtitles,
                status: .completed,
                progress: 1.0,
                sizeText: sizeBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "",
                fileSizeBytes: sizeBytes,
                createdAt: date,
                completedAt: date
            )
            discovered.append(item)
        }

        return discovered.sorted { $0.createdAt > $1.createdAt }
    }

    /// 미디어 파일과 같은 폴더·접두사를 공유하는 동반 자막 파일(`.srt`, `.vtt`, `.ass`)을 탐색합니다.
    public static func findCompanionSubtitles(for mediaURL: URL, fileManager: FileManager = .default) -> [String] {
        let dir = mediaURL.deletingLastPathComponent()
        let baseName = mediaURL.deletingPathExtension().lastPathComponent
        guard let entries = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        return entries
            .filter { url in
                let ext = url.pathExtension.lowercased()
                guard supportedSubtitleExtensions.contains(ext) else { return false }
                let stem = url.deletingPathExtension().lastPathComponent
                return stem == baseName || stem.hasPrefix(baseName + ".")
            }
            .map { $0.standardizedFileURL.path }
            .sorted()
    }

    /// 안전한 파일명(확장자 제외)으로 정리합니다.
    public static func sanitizedFilenameStem(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\*?\"<>|\n\r\t")
        let cleaned = raw
            .components(separatedBy: forbidden)
            .joined(separator: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 필터, 검색어, 정렬 기준에 맞춰 다운로드 목록을 반환합니다. (즐겨찾기 항목은 항상 상단 우선)
    public static func filteredAndSorted(
        items: [YouTubeDownloadItem],
        filter: YouTubeDownloadFilter,
        sort: YouTubeDownloadSortOrder,
        searchText: String,
        fileExists: (YouTubeDownloadItem) -> Bool
    ) -> [YouTubeDownloadItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = items.filter { item in
            let matchesFilter: Bool
            switch filter {
            case .all:
                matchesFilter = true
            case .active:
                matchesFilter = item.status.isActive
            case .completed:
                matchesFilter = item.status == .completed
            case .pinned:
                matchesFilter = item.isPinned
            case .failed:
                matchesFilter = item.status == .failed || item.status == .cancelled
            case .missing:
                matchesFilter = item.status == .completed && !fileExists(item)
            }
            guard matchesFilter else { return false }

            if query.isEmpty { return true }
            return item.title.lowercased().contains(query)
                || item.sourceURL.lowercased().contains(query)
                || item.note.lowercased().contains(query)
                || (item.videoID?.lowercased().contains(query) ?? false)
        }

        return filtered.sorted { lhs, rhs in
            // 진행 중 항목 최상단, 그 다음 즐겨찾기 우선
            if lhs.status.isActive != rhs.status.isActive {
                return lhs.status.isActive && !rhs.status.isActive
            }
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned && !rhs.isPinned
            }
            switch sort {
            case .newest:
                return (lhs.completedAt ?? lhs.createdAt) > (rhs.completedAt ?? rhs.createdAt)
            case .oldest:
                return (lhs.completedAt ?? lhs.createdAt) < (rhs.completedAt ?? rhs.createdAt)
            case .titleAsc:
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            case .sizeDesc:
                let ls = lhs.fileSizeBytes ?? 0
                let rs = rhs.fileSizeBytes ?? 0
                if ls != rs { return ls > rs }
                return lhs.createdAt > rhs.createdAt
            }
        }
    }
}

public struct YouTubeParsedProgress: Sendable, Equatable {
    public let fraction: Double
    public let speedText: String
    public let etaText: String
    public let sizeText: String

    public init(fraction: Double, speedText: String = "", etaText: String = "", sizeText: String = "") {
        self.fraction = min(1, max(0, fraction.isFinite ? fraction : 0))
        self.speedText = speedText
        self.etaText = etaText
        self.sizeText = sizeText
    }
}

public enum YouTubeProgressParser {
    public static let progressPrefix = "VAUTOLANG_PROG|"
    public static let titlePrefix = "VAUTOLANG_TITLE|"
    public static let filePrefix = "VAUTOLANG_FILE|"

    /// 커스텀 yt-dlp `--progress-template` 또는 표준 `[download]` 라인에서 진행률을 파싱합니다.
    public static func parseProgressLine(_ line: String) -> YouTubeParsedProgress? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(progressPrefix) {
            let parts = trimmed.dropFirst(progressPrefix.count).split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count >= 1 else { return nil }
            let pctString = parts[0].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: "")
            guard let pct = Double(pctString) else { return nil }
            let speed = parts.count > 1 ? cleanMetric(String(parts[1])) : ""
            let eta = parts.count > 2 ? cleanMetric(String(parts[2])) : ""
            let size = parts.count > 3 ? cleanMetric(String(parts[3])) : ""
            return YouTubeParsedProgress(fraction: pct / 100.0, speedText: speed, etaText: eta, sizeText: size)
        }

        // 표준 yt-dlp 출력 폴백: "[download]  42.3% of   15.20MiB at    3.45MiB/s ETA 00:03"
        if trimmed.hasPrefix("[download]"), let pctIndex = trimmed.firstIndex(of: "%") {
            let prefix = trimmed[..<pctIndex]
            let token = prefix.split(separator: " ").last.map(String.init) ?? ""
            if let pct = Double(token) {
                return YouTubeParsedProgress(fraction: pct / 100.0)
            }
        }
        return nil
    }

    public static func parseTaggedValue(_ line: String, prefix: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return nil }
        let value = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == "NA" ? nil : value
    }

    public static func isMergingLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        return lower.contains("[merger]") || lower.contains("[videoremuxer]") || lower.contains("[extractaudio]") || lower.contains("merging formats")
    }

    private static func cleanMetric(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t == "NA" || t == "N/A" || t == "Unknown" { return "" }
        return t
    }
}
