import Foundation

/// HTTP 단일 구간 요청. 상한은 포함하지 않습니다.
public enum PlaybackRange {
    public static func parse(_ header: String, length: UInt64) -> Range<UInt64>? {
        guard length > 0, header.lowercased().hasPrefix("bytes=") else { return nil }
        let fields = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 2, fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        if fields[0].isEmpty {
            guard let tail = UInt64(fields[1]), tail > 0 else { return nil }
            return (length - min(tail, length))..<length
        }
        guard let start = UInt64(fields[0]), start < length else { return nil }
        if fields[1].isEmpty { return start..<length }
        guard let end = UInt64(fields[1]), end >= start else { return nil }
        return start..<(min(end, length - 1) + 1)
    }
}

/// HTTP ETag / If-None-Match 비교 유틸리티입니다.
public enum PlaybackETag {
    public static func matches(ifNoneMatch: String?, etag: String) -> Bool {
        guard let ifNoneMatch, !ifNoneMatch.isEmpty else { return false }
        let normalizedTarget = stripWeakPrefix(etag)
        for raw in ifNoneMatch.split(separator: ",") {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if token == "*" { return true }
            if stripWeakPrefix(token) == normalizedTarget { return true }
        }
        return false
    }

    private static func stripWeakPrefix(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("W/") || trimmed.hasPrefix("w/") {
            return String(trimmed.dropFirst(2))
        }
        return trimmed
    }
}

/// 웹에서 파일로 내려받을 때 쓰는 헤더 값입니다.
public enum PlaybackDownload {
    /// 한글·일본어 이름이 브라우저마다 깨지지 않도록 ASCII 이름과 UTF-8 이름(RFC 6266)을 함께 보냅니다.
    public static func disposition(filename: String) -> String {
        // macOS 파일 이름은 자모가 풀려 있을 수 있어 Windows·Android에서 읽히도록 합칩니다.
        let scalars = filename.precomposedStringWithCanonicalMapping.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let name = String(String.UnicodeScalarView(scalars))
        let ascii = String(name.map { $0.isASCII && !"\"\\%/".contains($0) ? $0 : "_" })
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ascii
        return "attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)"
    }

    /// 이어받는 사이 파일이 바뀌었으면 구간 요청을 무시하고 처음부터 보내야 합니다.
    public static func honorsRange(ifRange: String?, etag: String) -> Bool {
        guard let ifRange, !ifRange.isEmpty else { return true }
        return ifRange.trimmingCharacters(in: .whitespaces) == etag
    }
}

/// 호환 MP4 변환 품질 프리셋입니다.
public enum PlaybackTranscodeQuality: String, Codable, Sendable, CaseIterable {
    case p720 = "720"
    case p1080 = "1080"

    public var maxWidth: Int {
        switch self {
        case .p720: 1280
        case .p1080: 1920
        }
    }

    public var videoBitrate: String {
        switch self {
        case .p720: "3500k"
        case .p1080: "6500k"
        }
    }
}

/// 기기 간 LAN 이어보기 동기화용 시청 진행 상태입니다.
public struct PlaybackWatchProgress: Codable, Sendable, Equatable {
    public var time: Double
    public var duration: Double
    public var updatedAt: Double

    public init(time: Double, duration: Double, updatedAt: Double = Date().timeIntervalSince1970 * 1000) {
        let safeDuration = max(0, duration.isFinite ? duration : 0)
        let safeTime = min(safeDuration > 0 ? safeDuration : .greatestFiniteMagnitude, max(0, time.isFinite ? time : 0))
        self.time = safeTime
        self.duration = safeDuration
        self.updatedAt = updatedAt.isFinite ? updatedAt : 0
    }
}

public struct PlaybackCaptions: Encodable, Sendable {
    public let original: [TranscriptCue]
    public let translations: [String: [TranscriptCue]]

    public init(transcript: [TranscriptSegment], translations: [TranslationSegment]) {
        let ordered = transcript.sorted { $0.startTime < $1.startTime }
        original = SubtitleExporter.displayCues(transcript: ordered, translations: [:])
        self.translations = Dictionary(grouping: translations, by: \.targetLanguage).mapValues { values in
            let mapped = Dictionary(values.map { ($0.transcriptID, $0) }, uniquingKeysWith: { _, new in new })
            return SubtitleExporter.displayCues(transcript: ordered, translations: mapped)
        }
    }

    /// 지정된 언어 키(`"original"`, `"t:ko"`, `"dual:ko"`)를 표준 WebVTT 문자열로 직렬화합니다.
    public func webVTT(for mode: String) -> String {
        var lines: [String] = ["WEBVTT", ""]
        for cue in cues(for: mode) {
            lines.append("\(Self.formatTime(cue.start, separator: ".")) --> \(Self.formatTime(cue.end, separator: "."))")
            lines.append(cue.text.replacingOccurrences(of: "-->", with: "→"))
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// 내려받은 영상 옆에 두면 대부분의 플레이어가 읽는 SRT입니다.
    public func srt(for mode: String) -> String {
        cues(for: mode).enumerated().map { index, cue in
            "\(index + 1)\n\(Self.formatTime(cue.start, separator: ",")) --> \(Self.formatTime(cue.end, separator: ","))\n\(cue.text.replacingOccurrences(of: "-->", with: "→"))\n"
        }.joined(separator: "\n")
    }

    /// 빈 줄은 자막 형식에서 항목의 끝을 뜻하므로 문장 안의 빈 줄을 없앱니다.
    private func cues(for mode: String) -> [(start: TimeInterval, end: TimeInterval, text: String)] {
        let cues: [(start: TimeInterval, end: TimeInterval, text: String)]

        if mode == "original" {
            cues = original.map { ($0.startTime, $0.endTime, $0.text) }
        } else if mode.hasPrefix("t:") {
            let lang = String(mode.dropFirst(2))
            cues = (translations[lang] ?? []).map { ($0.startTime, $0.endTime, $0.text) }
        } else if mode.hasPrefix("dual:") {
            let lang = String(mode.dropFirst(5))
            let translated = translations[lang] ?? []
            if translated.count == original.count, !translated.isEmpty {
                cues = zip(translated, original).map { tr, orig in
                    let combined = tr.text == orig.text ? tr.text : "\(tr.text)\n\(orig.text)"
                    return (tr.startTime, tr.endTime, combined)
                }
            } else {
                cues = translated.map { ($0.startTime, $0.endTime, $0.text) }
            }
        } else {
            cues = []
        }

        return cues.compactMap { cue in
            guard cue.end > cue.start else { return nil }
            let text = cue.text.components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : (cue.start, cue.end, text)
        }
    }

    private static func formatTime(_ seconds: TimeInterval, separator: String) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let totalMillis = Int((clamped * 1000).rounded())
        let ms = totalMillis % 1000
        let totalSec = totalMillis / 1000
        let s = totalSec % 60
        let m = (totalSec / 60) % 60
        let h = totalSec / 3600
        return String(format: "%02d:%02d:%02d%@%03d", h, m, s, separator, ms)
    }
}

/// 공유한 루트부터의 표시 이름만 제공합니다. 미등록 파일은 바로 위 폴더만 표시합니다.
public enum PlaybackFolders {
    public static func labels(for url: URL, root: URL?) -> [String] {
        let parent = url.standardizedFileURL.deletingLastPathComponent()
        let components = parent.pathComponents
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let base = root?.standardizedFileURL ?? parent
        let start = components.starts(with: base.pathComponents) ? base : parent
        let safeName = start == home || start.path == home.path ? "홈" :
            (start.path == "/" ? "Mac" : start.lastPathComponent)
        return [safeName] + components.dropFirst(start.pathComponents.count).enumerated().map { index, value in
            let depth = start.pathComponents.count + index + 1
            return components.prefix(depth).elementsEqual(home.pathComponents) ? "홈" : value
        }
    }
}

// MARK: - 백그라운드 스트리밍 데몬 설정 · 상태 · LaunchAgent Plist 생성기

/// 백그라운드 스트리밍 데몬(`--streaming-daemon`)이 시작 시 읽는 공유 설정입니다.
public struct StreamingDaemonConfig: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable {
        case library
        case selected
    }

    public var mode: Mode
    public var selectedPaths: [String]
    public var preferredNetworkName: String?

    public init(mode: Mode = .library, selectedPaths: [String] = [], preferredNetworkName: String? = nil) {
        self.mode = mode
        self.selectedPaths = selectedPaths
        self.preferredNetworkName = preferredNetworkName
    }
}

/// 백그라운드 스트리밍 데몬이 GUI 앱과 공유하는 실시간 실행 상태입니다.
public struct StreamingDaemonStatus: Codable, Sendable, Equatable {
    public var pid: Int32
    public var link: String?
    public var ipLinks: [String]
    public var movieCount: Int
    public var moviePaths: [String]
    public var nameUnavailable: Bool
    public var failure: String?
    public var updatedAt: Date

    public init(
        pid: Int32,
        link: String?,
        ipLinks: [String],
        movieCount: Int,
        moviePaths: [String],
        nameUnavailable: Bool = false,
        failure: String? = nil,
        updatedAt: Date = .now
    ) {
        self.pid = pid
        self.link = link
        self.ipLinks = ipLinks
        self.movieCount = movieCount
        self.moviePaths = moviePaths
        self.nameUnavailable = nameUnavailable
        self.failure = failure
        self.updatedAt = updatedAt
    }
}

/// macOS `~/Library/LaunchAgents`에 등록할 스트리밍 데몬 plist XML 생성기입니다.
public enum StreamingLaunchAgentPlist {
    public static let defaultLabel = "com.vvv.VideoLingo.streaming"
    public static let daemonArgument = "--streaming-daemon"

    public static func render(
        label: String = defaultLabel,
        executablePath: String,
        logPath: String,
        throttleInterval: Int = 3
    ) -> String {
        let escapedLabel = xmlEscape(label)
        let escapedExec = xmlEscape(executablePath)
        let escapedLog = xmlEscape(logPath)
        let interval = max(1, throttleInterval)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(escapedLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(escapedExec)</string>
                <string>\(daemonArgument)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>ThrottleInterval</key>
            <integer>\(interval)</integer>
            <key>ProcessType</key>
            <string>Background</string>
            <key>StandardOutPath</key>
            <string>\(escapedLog)</string>
            <key>StandardErrorPath</key>
            <string>\(escapedLog)</string>
        </dict>
        </plist>
        """
    }

    private static func xmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
