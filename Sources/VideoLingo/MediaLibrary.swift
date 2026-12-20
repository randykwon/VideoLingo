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
    let resultSummary: MediaSidecarSummary

    var hasResults: Bool { resultSummary.hasTranscript || resultSummary.translationFileCount > 0 }

    init(
        videoURL: URL,
        rootURL: URL,
        size: Int64,
        modifiedAt: Date?,
        resultSummary: MediaSidecarSummary
    ) {
        let standardizedVideo = videoURL.standardizedFileURL
        let standardizedRoot = rootURL.standardizedFileURL
        self.videoURL = standardizedVideo
        self.rootURL = standardizedRoot
        self.id = standardizedVideo.path(percentEncoded: false)
        self.rootPath = standardizedRoot.path(percentEncoded: false)
        self.title = standardizedVideo.deletingPathExtension().lastPathComponent
        self.directoryName = standardizedVideo.deletingLastPathComponent().lastPathComponent
        self.canonicalFilenameKey = MediaFilenameDeduplicator.canonicalFilenameKey(for: standardizedVideo)
        self.size = size
        self.modifiedAt = modifiedAt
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
            .map { URL(filePath: $0, directoryHint: .isDirectory).standardizedFileURL }
        disabledFolderPaths = Set(UserDefaults.standard.stringArray(forKey: Self.disabledFoldersKey) ?? [])
        persistFolders()
        if !folders.isEmpty { startIndex(force: false) }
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
        !unavailable.contains(folderKey(url))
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
        movingVideoPaths.contains(url.standardizedFileURL.path(percentEncoded: false))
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
            let std = url.standardizedFileURL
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
        for url in deletableURLs {
            AppModel.releaseDeletedVideo(url)
        }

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

        if !result.removedPaths.isEmpty {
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
        url.standardizedFileURL.path(percentEncoded: false)
    }
}
