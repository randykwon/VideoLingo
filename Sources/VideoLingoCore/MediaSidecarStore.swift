import Foundation
import Synchronization

public struct DiscoveredMediaSidecar: Sendable {
    public let jobID: UUID
    public let sttModel: String
    public let sourceLanguage: String?
    public let transcripts: [TranscriptSegment]
    public let translations: [TranslationSegment]
    public let translationModel: String?
}

public struct MediaSidecarSummary: Sendable, Equatable, Codable {
    public let hasTranscript: Bool
    public let transcriptSegmentCount: Int
    public let translationLanguages: [String]
    public let translationFileCount: Int
    public let newestUpdate: Date?

    public init(hasTranscript: Bool, transcriptSegmentCount: Int, translationLanguages: [String], translationFileCount: Int, newestUpdate: Date?) {
        self.hasTranscript = hasTranscript
        self.transcriptSegmentCount = transcriptSegmentCount
        self.translationLanguages = translationLanguages
        self.translationFileCount = translationFileCount
        self.newestUpdate = newestUpdate
    }
}

public final class MediaSidecarStore: @unchecked Sendable {
    private struct TranscriptDocument: Codable {
        let version: Int
        let jobID: UUID
        let sttModel: String
        let sourceLanguage: String?
        /// 분산 워커가 했으면 실제로 일한 워커와 모델입니다.
        var workers: [String]?
        let updatedAt: Date
        let segments: [TranscriptSegment]
    }

    private struct TranslationDocument: Codable {
        let version: Int
        let jobID: UUID
        let language: String
        let modelID: String
        var workers: [String]?
        let updatedAt: Date
        let segments: [TranslationSegment]
    }

    public let directoryURL: URL
    /// 원본 옆에 저장하지 못해 앱 관리 폴더로 대체했는지 여부입니다.
    public private(set) var usesManagedFallback = false
    private let jobID: UUID
    private let sttModel: String
    private let sourceLanguage: String?
    private let lock = NSLock()

    /// 결과를 저장할 폴더를 정합니다. 원본 영상 옆(또는 지정한 대체 폴더)에 쓸 수 없으면
    /// 앱이 관리하는 폴더로 자동 대체합니다. 예전에는 여기서 실패하면 작업 전체가 중단됐습니다.
    public init(mediaURL: URL, jobID: UUID, sttModel: String, sourceLanguage: String?, alternateRootURL: URL? = nil) throws {
        self.jobID = jobID
        self.sttModel = sttModel
        self.sourceLanguage = sourceLanguage
        let preferred = alternateRootURL.map {
            Self.alternateDirectoryURL(for: mediaURL, jobID: jobID, rootURL: $0)
        } ?? Self.directoryURL(for: mediaURL)
        if let usable = Self.prepareWritableDirectory(preferred) {
            directoryURL = usable
            return
        }
        let fallback = Self.managedDirectoryURL(for: mediaURL, jobID: jobID)
        guard let usable = Self.prepareWritableDirectory(fallback) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        directoryURL = usable
        self.usesManagedFallback = true
    }

    /// 폴더를 만들고 실제로 쓸 수 있는지까지 확인합니다. 폴더가 이미 있어도 읽기 전용일 수 있습니다.
    private static func prepareWritableDirectory(_ url: URL) -> URL? {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        return fileManager.isWritableFile(atPath: url.path) ? url : nil
    }

    /// 원본 옆에 저장할 수 없을 때 사용하는 앱 관리 결과 폴더입니다.
    public static func managedResultsRootURL() -> URL {
        let support = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? URL.temporaryDirectory
        return support
            .appending(path: "VideoLingo", directoryHint: .isDirectory)
            .appending(path: "Results", directoryHint: .isDirectory)
    }

    public static func managedDirectoryURL(for mediaURL: URL, jobID: UUID) -> URL {
        alternateDirectoryURL(for: mediaURL, jobID: jobID, rootURL: managedResultsRootURL())
    }

    /// 이 영상의 결과가 있을 수 있는 모든 폴더입니다. 원본 옆을 먼저 보고, 없으면 앱 관리 폴더를 찾습니다.
    public static func resultDirectoryCandidates(for mediaURL: URL) -> [URL] {
        let fileManager = FileManager.default
        var candidates: [URL] = []
        let beside = directoryURL(for: mediaURL)
        if fileManager.fileExists(atPath: beside.path) { candidates.append(beside) }
        let root = managedResultsRootURL()
        let prefix = mediaURL.deletingPathExtension().lastPathComponent + "-"
        if let entries = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            candidates.append(contentsOf: entries.filter {
                $0.pathExtension == "videolingo" && $0.lastPathComponent.hasPrefix(prefix)
            })
        }
        return candidates
    }

    /// 실제로 결과가 저장된 폴더입니다. 결과 폴더 열기 같은 UI에서 사용합니다.
    public static func existingResultsDirectoryURL(for mediaURL: URL) -> URL? {
        resultDirectoryCandidates(for: mediaURL).first {
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: $0.path) else { return false }
            return files.contains { $0.hasPrefix("stt-") || $0.hasPrefix("translation-") }
        }
    }

    public static func directoryURL(for mediaURL: URL) -> URL {
        mediaURL.deletingPathExtension().appendingPathExtension("videolingo")
    }

    public static func alternateDirectoryURL(for mediaURL: URL, jobID: UUID, rootURL: URL) -> URL {
        let filename = mediaURL.deletingPathExtension().lastPathComponent
        let suffix = String(jobID.uuidString.prefix(8)).lowercased()
        return rootURL.appending(
            path: "\(filename)-\(suffix).videolingo",
            directoryHint: .isDirectory
        )
    }

    /// A copied result folder can retain the time-coded exports without its STT JSON.
    public static func exportedCues(for mediaURL: URL, language: String?, model: String) -> [TranscriptCue] {
        exportedCues(in: resultDirectoryCandidates(for: mediaURL), language: language, model: model)
    }

    /// Explicit import is restricted to the chosen folder, even for same-name videos.
    public static func subtitleCues(from url: URL, language: String, model: String) -> [TranscriptCue] {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return SubtitleParser.parse(content)
        }
        guard ["videolingo", "videllingo"].contains(url.pathExtension.lowercased()) else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        let translations = files.filter { $0.lastPathComponent.hasPrefix("translation-") && $0.pathExtension == "json" }
            .compactMap { try? WireCodec.decode(TranslationDocument.self, from: Data(contentsOf: $0)) }
            .filter { !$0.segments.isEmpty }.sorted { $0.updatedAt > $1.updatedAt }
        let transcripts = files.filter { $0.lastPathComponent.hasPrefix("stt-") && $0.pathExtension == "json" }
            .compactMap { try? WireCodec.decode(TranscriptDocument.self, from: Data(contentsOf: $0)) }
            .filter { !$0.segments.isEmpty }.sorted { $0.updatedAt > $1.updatedAt }
        let wanted = language.isEmpty ? "ko" : language
        let matching = translations.filter { $0.language == wanted }
        func aligned(_ doc: TranslationDocument?) -> [TranscriptCue] {
            guard let doc, let original = transcripts.first(where: { $0.jobID == doc.jobID }) else { return [] }
            let map = Dictionary(doc.segments.map { ($0.transcriptID, $0) }, uniquingKeysWith: { _, last in last })
            guard original.segments.contains(where: { map[$0.id] != nil }) else { return [] }
            return SubtitleExporter.displayCues(transcript: original.segments.sorted { $0.startTime < $1.startTime }, translations: map)
        }
        let cues = aligned(matching.first { $0.modelID == model } ?? matching.first)
        if !cues.isEmpty { return cues }
        let exported = exportedCues(in: [url], language: wanted, model: model)
        if !exported.isEmpty { return exported }
        for doc in translations where doc.language != wanted {
            let alternate = aligned(doc)
            if !alternate.isEmpty { return alternate }
        }
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where file.lastPathComponent.hasPrefix("translation-") && file.pathExtension == "srt" {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let cues = SubtitleParser.parse(text)
            if !cues.isEmpty { return cues }
        }
        if let original = transcripts.first {
            return SubtitleExporter.displayCues(transcript: original.segments.sorted { $0.startTime < $1.startTime }, translations: [:])
        }
        return exportedCues(in: [url], language: nil, model: model)
    }

    private static func exportedCues(in directories: [URL], language: String?, model: String) -> [TranscriptCue] {
        let prefix = language.map { "translation-\(slug($0))-" } ?? "stt-"
        let preferred = prefix + slug(model)
        let files = directories.flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        }.filter { $0.pathExtension == "srt" && $0.lastPathComponent.hasPrefix(prefix) }
        let ordered = files.sorted { lhs, rhs in
            let a = lhs.deletingPathExtension().lastPathComponent == preferred
            let b = rhs.deletingPathExtension().lastPathComponent == preferred
            if a != b { return a }
            func date(_ file: URL) -> Date {
                (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            }
            return date(lhs) > date(rhs)
        }
        for file in ordered {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let cues = SubtitleParser.parse(text)
            if !cues.isEmpty { return cues }
        }
        return []
    }

    public static func discoverResults(
        for mediaURL: URL,
        preferredLanguage: String,
        preferredTranslationModel: String
    ) throws -> DiscoveredMediaSidecar? {
        // 원본 옆과 앱 관리 폴더를 모두 살펴, 가장 최근에 저장된 결과를 사용합니다.
        let files = resultDirectoryCandidates(for: mediaURL).flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
        }
        guard !files.isEmpty else { return nil }
        let transcriptDocuments = files
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("stt-") }
            .compactMap { try? WireCodec.decode(TranscriptDocument.self, from: Data(contentsOf: $0)) }
        guard let transcriptDocument = transcriptDocuments.max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }

        let translationDocuments = files
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("translation-") }
            .compactMap { try? WireCodec.decode(TranslationDocument.self, from: Data(contentsOf: $0)) }
            .filter { $0.jobID == transcriptDocument.jobID && $0.language == preferredLanguage }
        let translationDocument = translationDocuments.filter { $0.modelID == preferredTranslationModel }.max(by: { $0.updatedAt < $1.updatedAt })
            ?? translationDocuments.max(by: { $0.updatedAt < $1.updatedAt })

        return DiscoveredMediaSidecar(
            jobID: transcriptDocument.jobID,
            sttModel: transcriptDocument.sttModel,
            sourceLanguage: transcriptDocument.sourceLanguage,
            transcripts: transcriptDocument.segments.sorted { $0.chunkIndex < $1.chunkIndex },
            translations: translationDocument?.segments ?? [],
            translationModel: translationDocument?.modelID
        )
    }

    /// 웹 플레이어는 최신 전사와 같은 작업에 속하는 언어별 최신 번역만 제공합니다.
    public static func playbackCaptions(for url: URL, live: [TranscriptSegment] = [],
                                        translated: [TranslationSegment] = []) -> PlaybackCaptions {
        let files = resultDirectoryCandidates(for: url).flatMap { directory in
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        }.filter { $0.pathExtension == "json" }
        let latest = files.filter { $0.lastPathComponent.hasPrefix("stt-") }
            .compactMap { try? WireCodec.decode(TranscriptDocument.self, from: Data(contentsOf: $0)) }
            .max { $0.updatedAt < $1.updatedAt }
        let transcript = live.isEmpty ? latest?.segments ?? [] : live
        guard let job = transcript.first?.jobID else { return PlaybackCaptions(transcript: [], translations: []) }
        var byLanguage: [String: TranslationDocument] = [:]
        for file in files where file.lastPathComponent.hasPrefix("translation-") {
            guard let doc = try? WireCodec.decode(TranslationDocument.self, from: Data(contentsOf: file)),
                  doc.jobID == job, doc.updatedAt > (byLanguage[doc.language]?.updatedAt ?? .distantPast) else { continue }
            byLanguage[doc.language] = doc
        }
        return PlaybackCaptions(transcript: transcript, translations: byLanguage.values.flatMap(\.segments)
            + translated.filter { $0.jobID == job })
    }

    /// 영상 라이브러리에서 전체 번역 결과 유무를 빠르게 표시하기 위한 요약입니다.
    public static func resultSummary(for mediaURL: URL) -> MediaSidecarSummary {
        resultSummary(in: resultDirectoryCandidates(for: mediaURL))
    }

    /// 호출자가 앱 관리 결과 폴더를 한 번만 열어 캐시한 경우 사용하는 대량 인덱싱용 진입점입니다.
    public static func resultSummary(for mediaURL: URL, cachedManagedDirectories: [URL]) -> MediaSidecarSummary {
        let manager = FileManager.default
        var directories: [URL] = []
        let beside = directoryURL(for: mediaURL)
        if manager.fileExists(atPath: beside.path) { directories.append(beside) }
        let prefix = mediaURL.deletingPathExtension().lastPathComponent + "-"
        directories.append(contentsOf: cachedManagedDirectories.filter { $0.lastPathComponent.hasPrefix(prefix) })
        return resultSummary(in: directories)
    }

    /// 결과 파일에서 요약에 쓰는 부분입니다.
    private struct Digest: Sendable {
        var jobID: UUID
        var updatedAt: Date
        var language: String?
        var segments: Int
    }
    /// 바뀌지 않은 파일은 다시 읽지 않습니다. 라이브러리를 살필 때마다 느린 외장 디스크에서 모든 자막을 읽지 않게 합니다.
    private static let digests = Mutex<[String: (size: Int, modified: Date, digest: Digest?)]>([:])

    private static func digest(of file: URL) -> Digest? {
        let transcript = file.lastPathComponent.hasPrefix("stt-")
        guard file.pathExtension == "json", transcript || file.lastPathComponent.hasPrefix("translation-"),
              let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        let known = digests.withLock { $0[file.path] }
        if let known, known.size == size, known.modified == modified { return known.digest }
        guard let data = try? Data(contentsOf: file) else { return nil }
        let digest = transcript
            ? (try? WireCodec.decode(TranscriptDocument.self, from: data)).map { Digest(jobID: $0.jobID, updatedAt: $0.updatedAt, language: nil, segments: $0.segments.count) }
            : (try? WireCodec.decode(TranslationDocument.self, from: data)).map { Digest(jobID: $0.jobID, updatedAt: $0.updatedAt, language: $0.language, segments: $0.segments.count) }
        // 외장 디스크는 시각을 2초 단위로 적기도 해, 방금 쓴 파일은 다음에 다시 읽습니다.
        if Date.now.timeIntervalSince(modified) > 5 {
            digests.withLock {
                if $0.count > 20_000 { $0.removeAll() }
                $0[file.path] = (size, modified, digest)
            }
        }
        return digest
    }

    private static func resultSummary(in directories: [URL]) -> MediaSidecarSummary {
        let found = directories.flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        }.compactMap(digest(of:))
        let transcripts = found.filter { $0.language == nil }, translations = found.filter { $0.language != nil }
        let newestTranscript = transcripts.max(by: { $0.updatedAt < $1.updatedAt })
        let matchingTranslations = newestTranscript.map { transcript in
            translations.filter { $0.jobID == transcript.jobID }
        } ?? translations
        let newestDates = transcripts.map(\.updatedAt) + matchingTranslations.map(\.updatedAt)
        return MediaSidecarSummary(
            hasTranscript: newestTranscript != nil,
            transcriptSegmentCount: newestTranscript?.segments ?? 0,
            translationLanguages: Array(Set(matchingTranslations.compactMap(\.language))).sorted(),
            translationFileCount: matchingTranslations.count,
            newestUpdate: newestDates.max()
        )
    }

    public func loadTranscripts() throws -> [TranscriptSegment] {
        try lock.withLock {
            guard let url = transcriptFile() else { return [] }
            let document = try WireCodec.decode(TranscriptDocument.self, from: Data(contentsOf: url))
            guard document.jobID == jobID else { return [] }
            return document.segments.map { segment in
                TranscriptSegment(
                    id: segment.id,
                    jobID: jobID,
                    chunkIndex: segment.chunkIndex,
                    startTime: segment.startTime,
                    endTime: segment.endTime,
                    text: SpeakerLabelRewriter.removingInferenceMarkers(from: segment.text),
                    language: segment.language,
                    confidence: segment.confidence,
                    cues: (segment.cues ?? []).map {
                        TranscriptCue(
                            startTime: $0.startTime,
                            endTime: $0.endTime,
                            text: SpeakerLabelRewriter.removingInferenceMarkers(from: $0.text),
                        words: $0.words
                        )
                    },
                    qualityStatus: segment.qualityStatus,
                    retryCount: segment.retryCount,
                    qualityNotes: segment.qualityNotes
                )
            }.sorted { $0.chunkIndex < $1.chunkIndex }
        }
    }

    public func loadTranslations(language: String, modelID: String) throws -> [TranslationSegment] {
        try lock.withLock {
            guard let url = translationFile(language: language, modelID: modelID) else { return [] }
            let document = try WireCodec.decode(TranslationDocument.self, from: Data(contentsOf: url))
            guard document.jobID == jobID,
                  document.language == language,
                  document.modelID == modelID else { return [] }
            return document.segments.map { translation in
                TranslationSegment(
                    id: translation.id,
                    transcriptID: translation.transcriptID,
                    jobID: jobID,
                    targetLanguage: translation.targetLanguage,
                    modelID: translation.modelID,
                    text: SpeakerLabelRewriter.removingInferenceMarkers(from: translation.text),
                    qualityStatus: translation.qualityStatus,
                    qualityNotes: translation.qualityNotes
                )
            }
        }
    }

    public func saveTranscripts(_ segments: [TranscriptSegment]) throws {
        try lock.withLock {
            let sorted = segments.sorted { $0.chunkIndex < $1.chunkIndex }
            let document = TranscriptDocument(
                version: 1,
                jobID: jobID,
                sttModel: sttModel,
                sourceLanguage: sourceLanguage,
                workers: Self.workers(sorted.map { ($0.text, $0.qualityNotes) }),
                updatedAt: .now,
                segments: sorted
            )
            let model = Self.workerSlug(sorted.map { ($0.text, $0.qualityNotes) }) ?? slug(sttModel)
            let url = directoryURL.appending(path: "stt-\(model)-\(slug(sourceLanguage ?? "auto")).json")
            let old = transcriptFiles().filter { $0.lastPathComponent != url.lastPathComponent }
            try WireCodec.encode(document).write(to: url, options: .atomic)
            try plainText(transcripts: sorted).write(to: url.sibling("txt"), atomically: true, encoding: .utf8)
            try SubtitleExporter.srt(transcript: sorted, translations: [:])
                .write(to: url.sibling("srt"), atomically: true, encoding: .utf8)
            old.forEach(Self.removeResult)
        }
    }

    public func saveTranslations(
        _ values: [TranslationSegment],
        language: String,
        modelID: String,
        transcripts: [TranscriptSegment]
    ) throws {
        try lock.withLock {
            let transcriptOrder = Dictionary(uniqueKeysWithValues: transcripts.map { ($0.id, $0.chunkIndex) })
            let sorted = values.sorted {
                transcriptOrder[$0.transcriptID, default: .max] < transcriptOrder[$1.transcriptID, default: .max]
            }
            let document = TranslationDocument(
                version: 1,
                jobID: jobID,
                language: language,
                modelID: modelID,
                workers: Self.workers(sorted.map { ($0.text, $0.qualityNotes) }),
                updatedAt: .now,
                segments: sorted
            )
            let model = Self.workerSlug(sorted.map { ($0.text, $0.qualityNotes) }) ?? slug(modelID)
            let url = directoryURL.appending(path: "translation-\(slug(language))-\(model).json")
            let old = translationFiles(language: language, modelID: modelID).filter { $0.lastPathComponent != url.lastPathComponent }
            try WireCodec.encode(document).write(to: url, options: .atomic)
            let mapped = Dictionary(uniqueKeysWithValues: sorted.map { ($0.transcriptID, $0) })
            try plainText(transcripts: transcripts, translations: mapped)
                .write(to: url.sibling("txt"), atomically: true, encoding: .utf8)
            try SubtitleExporter.srt(transcript: transcripts, translations: mapped)
                .write(to: url.sibling("srt"), atomically: true, encoding: .utf8)
            old.forEach(Self.removeResult)
        }
    }

    public func deleteTranslationResults(language: String, modelID: String) throws {
        try lock.withLock {
            let plain = directoryURL.appending(path: "translation-\(slug(language))-\(slug(modelID)).json")
            for url in Set(translationFiles(language: language, modelID: modelID) + [plain]) {
                for file in [url, url.sibling("txt"), url.sibling("srt")] where FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    public static func deleteAllGeneratedResults(for mediaURL: URL) throws {
        for directoryURL in resultDirectoryCandidates(for: mediaURL) {
            let files = (try? FileManager.default.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil)) ?? []
            for url in files where url.lastPathComponent.hasPrefix("stt-") || url.lastPathComponent.hasPrefix("translation-") {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // 분산 워커가 한 결과는 이 Mac에서 고른 모델이 아니라 실제로 일한 모델로 이름을 짓습니다(stt-worker-…, translation-ko-worker-…).
    // 어느 작업의 결과인지는 파일 안의 모델 이름으로 찾습니다.

    private static func workers(_ lines: [(text: String, notes: [String]?)]) -> [String]? {
        let found = Set(lines.compactMap { WorkerNote.worker(in: $0.notes) })
        return found.isEmpty ? nil : found.sorted()
    }

    /// 말이 있는 구간을 모두 워커가 했을 때의 이름입니다. 이 Mac에서 한 구간이 섞였으면 nil입니다.
    private static func workerSlug(_ lines: [(text: String, notes: [String]?)]) -> String? {
        let spoken = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let models = spoken.compactMap { WorkerNote.model(in: $0.notes) }
        guard !models.isEmpty, models.count == spoken.count else { return nil }
        return "worker-" + String(Set(models.map(slug)).sorted().joined(separator: "-").prefix(120))
    }

    /// 이름이 정해진 파일과, 워커 이름으로 지은 파일 가운데 이 작업 설정의 것입니다. 새것이 먼저입니다.
    private func files<Document: Decodable>(named plain: String, workers prefix: String, as type: Document.Type, updated: (Document) -> Date, matches: (Document) -> Bool) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directoryURL.path)) ?? []
        return names.filter { $0 == plain || ($0.hasPrefix(prefix) && $0.hasSuffix(".json")) }.compactMap { name -> (URL, Date)? in
            let url = directoryURL.appending(path: name)
            guard let document = try? WireCodec.decode(type, from: Data(contentsOf: url)), matches(document) else {
                // 읽지 못하는 파일은 예전처럼 부른 쪽이 오류로 알립니다.
                return name == plain ? (url, .distantPast) : nil
            }
            return (url, updated(document))
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    private func transcriptFiles() -> [URL] {
        files(named: "stt-\(slug(sttModel))-\(slug(sourceLanguage ?? "auto")).json", workers: "stt-worker-", as: TranscriptDocument.self, updated: \.updatedAt) {
            $0.jobID == jobID && $0.sttModel == sttModel && $0.sourceLanguage == sourceLanguage
        }
    }

    private func translationFiles(language: String, modelID: String) -> [URL] {
        files(named: "translation-\(slug(language))-\(slug(modelID)).json", workers: "translation-\(slug(language))-worker-", as: TranslationDocument.self, updated: \.updatedAt) {
            $0.jobID == jobID && $0.language == language && $0.modelID == modelID
        }
    }

    private func transcriptFile() -> URL? { transcriptFiles().first }
    private func translationFile(language: String, modelID: String) -> URL? { translationFiles(language: language, modelID: modelID).first }

    private static func removeResult(_ url: URL) {
        for file in [url, url.sibling("txt"), url.sibling("srt")] { try? FileManager.default.removeItem(at: file) }
    }

    private func slug(_ value: String) -> String { Self.slug(value) }

    private static func slug(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = value.lowercased().unicodeScalars.map { allowed.contains($0) ? Character(String($0)) : "-" }
        return String(scalars).replacingOccurrences(of: "--", with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private func plainText(
        transcripts: [TranscriptSegment],
        translations: [UUID: TranslationSegment] = [:]
    ) -> String {
        transcripts.map { segment in
            let text = translations[segment.id]?.text ?? segment.text
            return "[\(timestamp(segment.startTime)) - \(timestamp(segment.endTime))]\n\(text)"
        }.joined(separator: "\n\n") + "\n"
    }

    private func timestamp(_ seconds: TimeInterval) -> String {
        let milliseconds = max(0, Int((seconds * 1_000).rounded()))
        let hours = milliseconds / 3_600_000
        let minutes = (milliseconds % 3_600_000) / 60_000
        let secs = (milliseconds % 60_000) / 1_000
        let millis = milliseconds % 1_000
        return String(format: "%02d:%02d:%02d.%03d", hours, minutes, secs, millis)
    }
}

private extension URL {
    func sibling(_ kind: String) -> URL { deletingPathExtension().appendingPathExtension(kind) }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
