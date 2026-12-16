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
