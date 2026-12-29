import OSLog
import AppKit
import CoreServices
import Synchronization
import Foundation
import Observation
import UniformTypeIdentifiers
import VideoLingoCore

struct MediaLibraryItem: Identifiable, Sendable, Codable, Equatable {
    let id: String
    let videoURL: URL
    let rootURL: URL
    let rootPath: String
    let title: String
    let directoryName: String
    let canonicalFilenameKey: String
    let size: Int64
    let modifiedAt: Date?
    /// 폴더에 추가된 날짜. exFAT처럼 지원하지 않는 디스크에서는 nil입니다.
    let addedAt: Date?
    let createdAt: Date?
    let resultSummary: MediaSidecarSummary

    var hasResults: Bool { resultSummary.hasTranscript || resultSummary.translationFileCount > 0 }

    init(
        videoURL: URL,
        rootURL: URL,
        size: Int64,
        modifiedAt: Date?,
        addedAt: Date? = nil,
        createdAt: Date? = nil,
        resultSummary: MediaSidecarSummary
    ) {
        // 화면이 수시로 읽는 값이라, 다시 물어도 디스크를 확인하지 않는 URL로 둡니다.
        let standardizedVideo = videoURL.diskFreeFileURL
        let standardizedRoot = rootURL.diskFreeFileURL
        self.videoURL = standardizedVideo
        self.rootURL = standardizedRoot
        self.id = standardizedVideo.path(percentEncoded: false)
        self.rootPath = standardizedRoot.path(percentEncoded: false)
        self.title = standardizedVideo.deletingPathExtension().lastPathComponent
        self.directoryName = standardizedVideo.deletingLastPathComponent().lastPathComponent
        self.canonicalFilenameKey = MediaFilenameDeduplicator.canonicalFilenameKey(for: standardizedVideo)
        self.size = size
        self.modifiedAt = modifiedAt
        self.addedAt = addedAt
        self.createdAt = createdAt
        self.resultSummary = resultSummary
    }
}

@MainActor
@Observable
final class MediaLibrary {
    static let shared = MediaLibrary()

    private static let foldersKey = "mediaLibraryFolderPaths"
    private static let disabledFoldersKey = "mediaLibraryDisabledFolderPaths"
    var folders: [URL] = []
    private(set) var disabledFolderPaths: Set<String> = []
    private(set) var items: [MediaLibraryItem] = []
    private var unavailable: Set<String> = []
    @ObservationIgnored private var feed = LibraryFeed()
    private let cacheURL: URL
    /// canonicalFilenameKey별 고유 경로 목록 캐시 (멀티뷰·목록의 O(1) 중복 수 조회용)
    @ObservationIgnored private(set) var filenamePathsByKey: [String: Set<String>] = [:]
    /// 같은 이름의 영상이 더 있는 수. 목록이 바뀔 때 한 번만 셉니다.
    @ObservationIgnored private(set) var duplicateFilenameCount = 0
    @ObservationIgnored private(set) var itemCountByRootPath: [String: Int] = [:]
    private(set) var itemsVersion: Int = 0
    private(set) var isScanning = false
    private(set) var movingVideoPaths: Set<String> = []
    private(set) var statusMessage = ""
    private(set) var lastScannedAt: Date?
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    private init() {
        cacheURL = URL.applicationSupportDirectory.appending(path: "VideoLingo/Library/catalog-v1.plist")
        folders = (UserDefaults.standard.stringArray(forKey: Self.foldersKey) ?? [])
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
        disabledFolderPaths = Set(UserDefaults.standard.stringArray(forKey: Self.disabledFoldersKey) ?? [])
        persistFolders()
        if !folders.isEmpty { startIndex(force: false) }
    }

    init(indexing roots: [URL], cacheFile: URL) {
        folders = roots
        cacheURL = cacheFile
        startIndex(force: false)
    }

    func chooseFolders() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "영상 라이브러리에 추가할 폴더를 선택하세요")
        panel.prompt = String(localized: "라이브러리에 추가")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        PanelLocationMemory.restore(into: panel, purpose: .batchFolders)
        guard panel.runModal() == .OK else { return }
        PanelLocationMemory.remember(first: panel.urls, purpose: .batchFolders)
        addFolders(panel.urls)
    }

    func addFolders(_ urls: [URL]) {
        let additions = urls
            .map(\.standardizedFileURL)
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        for url in additions where !folders.contains(url) { folders.append(url) }
        additions.forEach { disabledFolderPaths.remove(folderKey($0)) }
        folders.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        persistFolders()
        refresh()
    }

    func removeFolder(_ url: URL) {
        removeFolders([url])
    }

    func removeFolders(_ urls: [URL]) {
        let keys = Set(urls.map(folderKey))
        folders.removeAll { keys.contains(folderKey($0)) }
        disabledFolderPaths.subtract(keys)
        persistFolders()
        refresh()
    }

    func removeUnavailableFolders() {
        removeFolders(folders.filter { !isFolderAvailable($0) })
    }

    func isFolderEnabled(_ url: URL) -> Bool {
        !disabledFolderPaths.contains(folderKey(url))
    }

    func isFolderAvailable(_ url: URL) -> Bool {
        !unavailable.contains(url.path)
    }

    func setFolder(_ url: URL, enabled: Bool) {
        let key = folderKey(url)
        if enabled {
            disabledFolderPaths.remove(key)
        } else {
            disabledFolderPaths.insert(key)
        }
        persistFolders()
        refresh()
    }

    var enabledFolders: [URL] {
        folders.filter { isFolderEnabled($0) && isFolderAvailable($0) }
    }

    var unavailableFolderCount: Int {
        folders.lazy.filter { !self.isFolderAvailable($0) }.count
    }

    func videoCount(in folder: URL) -> Int {
        itemCountByRootPath[folderKey(folder)] ?? 0
    }

    func refresh() { startIndex(force: true) }

    private func startIndex(force: Bool) {
        scanTask?.cancel()
        let changes = LibraryFeed()
        feed = changes
        let registered = folders
        let roots = folders.filter(isFolderEnabled)
        let file = cacheURL
        isScanning = !registered.isEmpty
        statusMessage = registered.isEmpty ? "관리할 폴더를 추가하세요." :
            (force ? "영상과 번역 파일을 확인하는 중…" : "저장된 라이브러리 여는 중…")
        if roots.isEmpty || force {
            let active = Set(roots.map(folderKey))
            if items.contains(where: { !active.contains($0.rootPath) }) {
                install(LibraryListing(items.filter { active.contains($0.rootPath) }))
            }
        }
        scanTask = Task.detached(priority: .utility) { [weak self] in
            do {
                try await LibraryCatalog.run(roots: roots, registered: registered, file: file, force: force, changes: changes) {
                    [weak self] listing, missing, date, status in
                    guard !Task.isCancelled else { return }
                    await self?.publish(listing, missing: missing, date: date, status: status, source: changes)
                }
            } catch is CancellationError {
                return
            } catch {
                await self?.publish(nil, missing: nil, date: nil, status: "라이브러리 갱신 실패 · \(error.localizedDescription)", source: changes)
            }
        }
    }

    private func install(_ listing: LibraryListing) {
        filenamePathsByKey = listing.byName
        duplicateFilenameCount = listing.byName.values.reduce(0) { $0 + $1.count - 1 }
        itemCountByRootPath = listing.byRoot
        items = listing.items
        itemsVersion &+= 1
    }

    private func publish(_ listing: LibraryListing?, missing: Set<String>?, date: Date?, status: String, source: LibraryFeed) {
        guard source === feed, !Task.isCancelled else { return }
        if let listing { install(listing) }
        if let missing { unavailable = missing }
        if let date { lastScannedAt = date }
        statusMessage = status
        isScanning = false
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        statusMessage = String(localized: "라이브러리 검색을 취소했습니다.")
    }

    func revealVideo(_ item: MediaLibraryItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.videoURL])
    }

    /// 단일 영상의 STT·번역 사이드카 요약만 즉시 갱신합니다 (전체 폴더 재검색 없음).
    func refreshResultSummary(for url: URL) {
        if scanTask == nil { startIndex(force: false) }
        feed.enqueue(paths: [url.standardizedFileURL.path(percentEncoded: false)])
    }

    func revealVideos(_ items: [MediaLibraryItem]) {
        let urls = items.map(\.videoURL)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    enum VideoDeleteMode: Sendable, Equatable {
        case moveToTrash
        case permanentlyDelete

        var actionTitle: String {
            switch self {
            case .moveToTrash: "휴지통으로 이동"
            case .permanentlyDelete: "영구 삭제"
            }
        }
    }

    struct VideoDeletionOutcome: Sendable {
        let deletedURLs: [URL]
        let failed: [String]
        let mode: VideoDeleteMode

        var deletedCount: Int { deletedURLs.count }

        var summaryMessage: String {
            let verb = mode == .permanentlyDelete ? "디스크에서 영구 삭제했습니다" : "휴지통으로 이동했습니다"
            if failed.isEmpty {
                return "영상 \(deletedCount)개를 \(verb)."
            }
            let prefix = deletedCount > 0 ? "영상 \(deletedCount)개 처리 · " : ""
            return "\(prefix)실패 \(failed.count)개: \(failed.prefix(3).joined(separator: ", "))"
        }
    }

    func isMovingVideo(_ url: URL) -> Bool {
        movingVideoPaths.contains(url.diskFreeFileURL.path(percentEncoded: false))
    }

    func trashVideos(_ items: [MediaLibraryItem]) async -> String {
        let outcome = await deleteVideos(urls: items.map(\.videoURL), mode: .moveToTrash)
        return outcome.summaryMessage
    }

    /// 영상 파일을 휴지통으로 이동하거나 디스크에서 즉시 영구 삭제합니다.
    /// 삭제 전 열려 있는 플레이어·멀티뷰·호환 스트림 세션을 먼저 해제해 외장 디스크(ExFAT 등)에서도 안전하게 정리합니다.
    func deleteVideos(urls rawURLs: [URL], mode: VideoDeleteMode) async -> VideoDeletionOutcome {
        var uniqueByPath: [String: URL] = [:]
        for url in rawURLs {
            let std = url.diskFreeFileURL
            uniqueByPath[std.path(percentEncoded: false)] = std
        }
        let uniqueURLs = Array(uniqueByPath.values)
        guard !uniqueURLs.isEmpty else {
            return VideoDeletionOutcome(deletedURLs: [], failed: ["삭제할 영상이 없습니다."], mode: mode)
        }

        let paths = Set(uniqueByPath.keys)
        guard movingVideoPaths.isDisjoint(with: paths) else {
            return VideoDeletionOutcome(deletedURLs: [], failed: ["이미 삭제 작업이 진행 중인 영상이 포함되어 있습니다."], mode: mode)
        }

        var deletableURLs: [URL] = []
        var preFailed: [String] = []
        for url in uniqueURLs {
            if AppModel.videoIsBeingProcessed(url) {
                preFailed.append("\(url.lastPathComponent): 번역 처리 중")
            } else {
                deletableURLs.append(url)
            }
        }
        guard !deletableURLs.isEmpty else {
            return VideoDeletionOutcome(deletedURLs: [], failed: preFailed, mode: mode)
        }

        movingVideoPaths.formUnion(paths)
        defer { movingVideoPaths.subtract(paths) }

        // 파일 디스크립터 및 FFmpeg 호환 프록시 세션을 삭제 전에 먼저 해제합니다.
        let released = AppModel.releaseDeletedVideos(deletableURLs)

        let targetURLs = deletableURLs
        let result = await Task.detached(priority: .userInitiated) {
            var deletedURLs: [URL] = []
            var removedPaths: Set<String> = []
            var failed: [String] = []
            let fm = FileManager.default
            for url in targetURLs {
                do {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    switch mode {
                    case .moveToTrash:
                        try fm.trashItem(at: url, resultingItemURL: nil)
                    case .permanentlyDelete:
                        try fm.removeItem(at: url)
                    }
                    deletedURLs.append(url)
                    removedPaths.insert(url.standardizedFileURL.path(percentEncoded: false))
                } catch {
                    failed.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            return (deletedURLs: deletedURLs, failed: failed, removedPaths: removedPaths)
        }.value
        AppModel.restoreUndeleted(released, deleted: result.deletedURLs)

        if !result.removedPaths.isEmpty {
            if scanTask == nil { startIndex(force: false) }
            feed.enqueue(paths: result.removedPaths)
        }
        return VideoDeletionOutcome(
            deletedURLs: result.deletedURLs,
            failed: preFailed + result.failed,
            mode: mode
        )
    }

    func revealResults(_ item: MediaLibraryItem) {
        guard let directory = MediaSidecarStore.existingResultsDirectoryURL(for: item.videoURL) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }

    nonisolated fileprivate static func isVideo(_ url: URL, contentType: UTType?) -> Bool {
        if let contentType, contentType.conforms(to: .movie) || contentType.conforms(to: .audiovisualContent) { return true }
        return ["mp4", "mov", "m4v", "mkv", "avi", "webm"].contains(url.pathExtension.lowercased())
    }

    private func persistFolders() {
        disabledFolderPaths.formIntersection(Set(folders.map(folderKey)))
        UserDefaults.standard.set(folders.map { $0.path(percentEncoded: false) }, forKey: Self.foldersKey)
        UserDefaults.standard.set(Array(disabledFolderPaths).sorted(), forKey: Self.disabledFoldersKey)
    }

    private func folderKey(_ url: URL) -> String {
        url.path(percentEncoded: false)
    }
}


private struct LibraryListing: Sendable {
    let items: [MediaLibraryItem]
    var byName: [String:Set<String>] = [:]
    var byRoot: [String:Int] = [:]
    var translated = 0
    init(_ items: [MediaLibraryItem]) {
        self.items = items
        for item in items {
            byName[item.canonicalFilenameKey, default: []].insert(item.id)
            byRoot[item.rootPath, default: 0] += 1
            if item.hasResults { translated += 1 }
        }
    }
    var summary: String { "영상 \(items.count)개 · STT/번역 결과 있음 \(translated)개" }
}

// The callback never touches the UI. Coalesce bursts without dropping any paths.
private final class LibraryFeed: Sendable {
    struct Batch {
        var paths = Set<String>()
        var rescan = false
        var cursor: UInt64 = 0
    }
    private let pending = Mutex(Batch())
    let channel = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func enqueue(paths: Set<String>, rescan: Bool = false, cursor: UInt64 = 0) {
        pending.withLock {
            $0.paths.formUnion(paths)
            $0.rescan = $0.rescan || rescan
            $0.cursor = max($0.cursor, cursor)
        }
        channel.continuation.yield()
    }

    func drain() -> Batch {
        pending.withLock { batch in
            defer { batch = Batch() }
            return batch
        }
    }

    func watch(_ paths: [String], since: UInt64) -> FSEventStreamRef? {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { ptr in _ = Unmanaged<LibraryFeed>.fromOpaque(ptr!).retain(); return ptr },
            release: { ptr in Unmanaged<LibraryFeed>.fromOpaque(ptr!).release() }, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(nil, { _, info, count, raw, flags, ids in
            guard let info else { return }
            let feed = Unmanaged<LibraryFeed>.fromOpaque(info).takeUnretainedValue()
            let strings = raw.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            var batch = Batch()
            let lost = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped |
                kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
            for i in 0..<count {
                if flags[i] & lost != 0 { batch.rescan = true }
                if flags[i] & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { continue }
                batch.cursor = max(batch.cursor, ids[i])
                batch.paths.insert(String(cString: strings[i]))
            }
            if batch.rescan || !batch.paths.isEmpty {
                feed.enqueue(paths: batch.paths, rescan: batch.rescan, cursor: batch.cursor)
            }
        }, &context, paths as CFArray, since, 0.7, flags) else { return nil }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return stream
    }
}

private struct LibraryCatalog: Codable, Sendable {
    var roots: [String]
    var cursor: UInt64
    var items: [MediaLibraryItem]
    var date = Date.now
    var identities: [String:String] = [:]
    /// 항목에 읽어 두는 정보의 버전. 예전 앱이 저장한 목록에는 없으므로 보여준 뒤 다시 읽습니다.
    var fields: Int?
    private static let currentFields = 2
    private static let writeLock = Mutex(())
    private static let log = Logger(subsystem: "com.vvv.VideoLingo", category: "library")
    private static let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey,
        .isPackageKey, .isHiddenKey, .contentTypeKey, .fileSizeKey, .contentModificationDateKey,
        .addedToDirectoryDateKey, .creationDateKey]

    private static func path(_ url: URL) -> String { url.standardizedFileURL.path }
    private static func inside(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    private func save(_ file: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(self)
        try Self.writeLock.withLock { _ in
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
    }

    static func run(roots: [URL], registered: [URL], file: URL, force: Bool, changes: LibraryFeed,
                    publish: @Sendable (LibraryListing?, Set<String>?, Date?, String) async -> Void) async throws {
        let paths = roots.map(path)
        let fm = FileManager.default
        let now = FSEventsGetCurrentEventId()
        let saved = try? PropertyListDecoder().decode(Self.self, from: Data(contentsOf: file))
        let canRestore = saved?.roots == paths && !force
        var catalog = Self(roots: paths, cursor: now, items: [])
        if canRestore, let saved { catalog = saved }
        if canRestore {
            let listing = LibraryListing(catalog.items)
            await publish(listing, nil, catalog.date, "저장된 목록 · " + listing.summary)
            try await Task.sleep(for: .milliseconds(650))
        }
        try Task.checkCancellation()
        let managed = MediaSidecarStore.managedResultsRootURL()
        let invalid = catalog.cursor > now || catalog.cursor == 0
        let stream = paths.isEmpty ? nil : changes.watch(paths + [path(managed)], since: invalid ? now : catalog.cursor)
        defer {
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
        }
        var aliases: [(physical: String, root: String)] = []
        var aliasedRoots: [URL]?
        var first = true
        var iterator = changes.channel.stream.makeAsyncIterator()
        while !Task.isCancelled {
            var batch = LibraryFeed.Batch()
            if !first {
                guard await iterator.next() != nil else { break }
                try await Task.sleep(for: .milliseconds(400))
                batch = changes.drain()
                if batch.paths.isEmpty && !batch.rescan { continue }
            }
            try Task.checkCancellation()
            var missing = Set<String>()
            var identities: [String:String] = [:]
            var needsScan = first && (!canRestore || invalid || stream == nil) || catalog.fields != currentFields
            for root in registered {
                let key = path(root)
                guard let values = try? root.resourceValues(forKeys: [.isDirectoryKey, .volumeUUIDStringKey, .volumeIsLocalKey]),
                      values.isDirectory == true else { missing.insert(key); continue }
                guard paths.contains(key) else { continue }
                let number = (try? fm.attributesOfItem(atPath: key)[.systemFileNumber] as? NSNumber)?.stringValue ?? ""
                identities[key] = (values.volumeUUIDString ?? "") + ":" + number
                if first && values.volumeIsLocal != true { needsScan = true }
            }
            needsScan = needsScan || batch.rescan || catalog.identities != identities
            if needsScan {
                log.info("full scan: first \(first), restored \(canRestore), lost events \(batch.rescan), folders changed \(catalog.identities != identities)")
            }
            let active = roots.filter { !missing.contains(path($0)) }
            var changed = false
            // 느린 외장 디스크에서는 실제 경로를 묻는 데만 몇 초씩 걸려, 폴더가 그대로면 다시 묻지 않습니다.
            if needsScan || aliasedRoots != active {
                aliases = Self.aliases(of: active + [managed])
                aliasedRoots = active
            }
            if needsScan || !batch.paths.isEmpty {
                let base = needsScan ? FSEventsGetCurrentEventId() : batch.cursor
                let updated = try reconcile(catalog.items, roots: active, managed: managed, aliases: aliases,
                                            changes: needsScan ? nil : batch.paths)
                changed = updated != catalog.items
                catalog.items = updated
                catalog.identities = identities
                if needsScan { catalog.fields = currentFields }
                catalog.cursor = needsScan ? base : max(catalog.cursor, base)
            }
            if first || changed || needsScan {
                let listing = LibraryListing(catalog.items)
                var message = registered.isEmpty ? "관리할 폴더를 추가하세요." : listing.summary
                if needsScan || changed {
                    catalog.date = .now
                    do { try catalog.save(file) }
                    catch is CancellationError { return }
                    catch { message += " · 목록 저장 실패" }
                }
                await publish(changed || !canRestore && first ? listing : nil, missing, catalog.date, message)
            }
            first = false
        }
    }

    // FSEvents reports physical paths even after a file has vanished. Resolve the
    // registered ancestor, not the deleted child (e.g. /private/tmp vs /tmp).
    private static func aliases(of roots: [URL]) -> [(physical: String, root: String)] {
        roots.compactMap { root in
            guard let physical = realpath(root.path, nil) else { return nil }
            defer { free(physical) }
            return (String(cString: physical), path(root))
        }
    }

    private static func reconcile(_ previous: [MediaLibraryItem], roots: [URL], managed: URL,
                                  aliases: [(physical: String, root: String)],
                                  changes: Set<String>?) throws -> [MediaLibraryItem] {
        let fm = FileManager.default
        var result: [String:MediaLibraryItem] = [:]
        var targets = Set<String>()
        let managedPath = path(managed)
        var resultNames = Set<String>()
        var nearby = Set<String>()
        if let changes {
            for event in changes {
                var name = event
                if let alias = aliases.first(where: { inside(event, $0.physical) }) {
                    name = alias.root + event.dropFirst(alias.physical.count)
                }
                let url = URL(filePath: name, directoryHint: .notDirectory)
                let parts = url.pathComponents
                if let index = parts.firstIndex(where: { $0.hasSuffix(".videolingo") }) {
                    let stem = String(parts[index].dropLast(".videolingo".count))
                    if inside(path(url), managedPath) {
                        resultNames.insert(String(stem.split(separator: "-").dropLast().joined(separator: "-")))
                    } else {
                        nearby.insert(NSString.path(withComponents: Array(parts.prefix(index)) + [stem]))
                    }
                } else if roots.contains(where: { inside(path(url), path($0)) }) {
                    targets.insert(path(url))
                }
            }
            for item in previous {
                if nearby.contains(item.videoURL.deletingPathExtension().path(percentEncoded: false)) || resultNames.contains(item.title) {
                    targets.insert(item.id)
                }
                result[item.id] = item
            }
            if targets.isEmpty { return previous }
        } else { targets = Set(roots.map(path)) }
        let directories = ((try? fm.contentsOfDirectory(at: managed, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])) ?? []).filter { $0.pathExtension == "videolingo" }
        func index(_ url: URL, _ values: URLResourceValues) {
            guard values.isRegularFile == true, values.isSymbolicLink != true, values.isHidden != true,
                  MediaLibrary.isVideo(url, contentType: values.contentType),
                  let root = roots.last(where: { inside(path(url), path($0)) }) else { return }
            let item = MediaLibraryItem(videoURL: url, rootURL: root, size: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate,
                addedAt: values.addedToDirectoryDate, createdAt: values.creationDate,
                resultSummary: MediaSidecarStore.resultSummary(for: url, cachedManagedDirectories: directories))
            result[item.id] = item
        }
        for target in targets.sorted() {
            try Task.checkCancellation()
            guard let root = roots.last(where: { inside(target, path($0)) }) else { continue }
            let url = URL(filePath: target, directoryHint: .notDirectory)
            if changes != nil {
                let relative = target.dropFirst(path(root).count).split(separator: "/")
                guard !relative.contains(where: { $0.hasPrefix(".") }) else { continue }
            }
            let existing = result.removeValue(forKey: target)
            let values = try? url.resourceValues(forKeys: keys)
            if values?.isDirectory != true || values?.isSymbolicLink == true {
                if let values { index(url, values) }
                if existing == nil && (values == nil || values?.isSymbolicLink == true) {
                    result = result.filter { !inside($0.key, target) }
                }
                continue
            }
            let folder = URL(filePath: target, directoryHint: .isDirectory)
            guard let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _,_ in true }) else { continue }
            if changes != nil { result = result.filter { !inside($0.key, target) } }
            for case let child as URL in enumerator {
                try Task.checkCancellation()
                guard let info = try? child.resourceValues(forKeys: keys) else { continue }
                if info.isSymbolicLink == true || child.pathExtension == "videolingo" {
                    if info.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                index(child, info)
            }
        }
        return result.values.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }
}
