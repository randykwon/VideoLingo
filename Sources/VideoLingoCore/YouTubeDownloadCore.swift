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

public struct YouTubeDownloadItem: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var sourceURL: String
    public var title: String
    public var quality: YouTubeDownloadQuality
    public var downloadSubtitles: Bool
    public var outputDirectory: String
    public var outputFilePath: String?
    public var status: YouTubeDownloadStatus
    public var progress: Double
    public var speedText: String
    public var etaText: String
    public var sizeText: String
    public var errorMessage: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        sourceURL: String,
        title: String? = nil,
        quality: YouTubeDownloadQuality = .p1080,
        downloadSubtitles: Bool = false,
        outputDirectory: String,
        outputFilePath: String? = nil,
        status: YouTubeDownloadStatus = .queued,
        progress: Double = 0,
        speedText: String = "",
        etaText: String = "",
        sizeText: String = "",
        errorMessage: String? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.title = title ?? sourceURL
        self.quality = quality
        self.downloadSubtitles = downloadSubtitles
        self.outputDirectory = outputDirectory
        self.outputFilePath = outputFilePath
        self.status = status
        self.progress = min(1, max(0, progress.isFinite ? progress : 0))
        self.speedText = speedText
        self.etaText = etaText
        self.sizeText = sizeText
        self.errorMessage = errorMessage
        self.createdAt = createdAt
    }

    public var outputFileURL: URL? {
        outputFilePath.map { URL(fileURLWithPath: $0) }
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
