import AppKit
import Foundation
import Observation
import VideoLingoCore

/// `yt-dlp` + `ffmpeg`을 사용해 스트리밍 영상 주소를 MP4(또는 M4A)로 백그라운드 다운로드하는 매니저입니다.
@MainActor
@Observable
final class YouTubeDownloadManager {
    static let shared = YouTubeDownloadManager()

    static let outputDirKey = "youtubeDownloadOutputDirectory"
    static var defaultOutputDirectory: URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads", directoryHint: .isDirectory)
        return downloads.appending(path: "VAutoLang YouTube", directoryHint: .isDirectory)
    }
    private static let qualityKey = "youtubeDownloadQuality"
    private static let subtitlesKey = "youtubeDownloadSubtitles"

    var urlInput: String = ""
    var selectedQuality: YouTubeDownloadQuality {
        didSet { UserDefaults.standard.set(selectedQuality.rawValue, forKey: Self.qualityKey) }
    }
    var downloadSubtitles: Bool {
        didSet { UserDefaults.standard.set(downloadSubtitles, forKey: Self.subtitlesKey) }
    }
    private(set) var outputDirectory: URL {
        didSet { UserDefaults.standard.set(outputDirectory.path, forKey: Self.outputDirKey) }
    }

    private(set) var items: [YouTubeDownloadItem] = []
    private(set) var fileExistsByID: [UUID: Bool] = [:]
    private(set) var ytdlpPath: URL?
    private(set) var ffmpegPath: URL?
    var inputError: String?
    var statusBannerMessage: String?

    var selectedFilter: YouTubeDownloadFilter = .all
    var sortOrder: YouTubeDownloadSortOrder = .newest
    var searchText: String = ""

    @ObservationIgnored private var runningProcesses: [UUID: Process] = [:]
    @ObservationIgnored private var runningTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let historyFileURL: URL?

    var isYtdlpAvailable: Bool { ytdlpPath != nil }
    var activeCount: Int { items.filter(\.status.isActive).count }
    var completedCount: Int { items.filter { $0.status == .completed }.count }
    var missingCount: Int { items.filter { $0.status == .completed && !fileExists(for: $0) }.count }
    var pinnedCount: Int { items.filter(\.isPinned).count }
    var failedCount: Int { items.filter { $0.status == .failed || $0.status == .cancelled }.count }

    var totalDiskBytes: Int64 {
        items.reduce(Int64(0)) { partial, item in
            guard item.status == .completed, fileExists(for: item) else { return partial }
            return partial + (item.fileSizeBytes ?? 0)
        }
    }

    var formattedTotalDiskUsage: String {
        ByteCountFormatter.string(fromByteCount: totalDiskBytes, countStyle: .file)
    }

    var filteredItems: [YouTubeDownloadItem] {
        YouTubeDownloadHistoryStore.filteredAndSorted(
            items: items,
            filter: selectedFilter,
            sort: sortOrder,
            searchText: searchText,
            fileExists: { [weak self] item in
                self?.fileExists(for: item) ?? false
            }
        )
    }

    func fileExists(for item: YouTubeDownloadItem) -> Bool {
        if let cached = fileExistsByID[item.id] {
            return cached
        }
        guard let path = item.outputFilePath, !path.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    func count(for filter: YouTubeDownloadFilter) -> Int {
        switch filter {
        case .all: items.count
        case .active: activeCount
        case .completed: completedCount
        case .pinned: pinnedCount
        case .failed: failedCount
        case .missing: missingCount
        }
    }

    init(historyFileURL: URL? = YouTubeDownloadHistoryStore.defaultHistoryFileURL(), directory: URL? = nil) {
        self.historyFileURL = historyFileURL

        let savedQuality = UserDefaults.standard.string(forKey: Self.qualityKey)
            .flatMap(YouTubeDownloadQuality.init(rawValue:)) ?? .p1080
        self.selectedQuality = savedQuality
        self.downloadSubtitles = UserDefaults.standard.bool(forKey: Self.subtitlesKey)

        if let directory {
            self.outputDirectory = directory
        } else if let savedDir = UserDefaults.standard.string(forKey: Self.outputDirKey),
           !savedDir.isEmpty {
            self.outputDirectory = URL(fileURLWithPath: savedDir, isDirectory: true)
        } else {
            self.outputDirectory = Self.defaultOutputDirectory
        }

        if let historyFileURL {
            self.items = YouTubeDownloadHistoryStore.load(from: historyFileURL)
        }
        refreshTools()
        syncLibraryWithDisk(scanOutputFolder: true)
    }

    #if DEBUG
    /// 검사에서 인터넷 없이 돌리려고 yt-dlp 대신 쓰는 도구입니다.
    var testTool: URL?
    #endif

    func refreshTools() {
        #if DEBUG
        defer { if let testTool { ytdlpPath = testTool } }
        #endif
        ytdlpPath = Self.locateExecutable(named: "yt-dlp")
        ffmpegPath = FFmpegToolLocator.executable(named: "ffmpeg") ?? Self.locateExecutable(named: "ffmpeg")
    }

    func chooseOutputDirectory() throws {
        let panel = NSOpenPanel()
        panel.title = "스트리밍 영상 저장 폴더 선택"
        panel.prompt = "이 폴더에 저장"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.fileExists(atPath: outputDirectory.path)
            ? outputDirectory : FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK, let picked = panel.url {
            try setOutputDirectory(picked)
        }
    }

    func setOutputDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        guard directory.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let folder = directory.standardizedFileURL
        if folder.path == Self.defaultOutputDirectory.standardizedFileURL.path {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CocoaError(.fileNoSuchFile)
        }
        guard fm.isWritableFile(atPath: folder.path) else { throw CocoaError(.fileWriteNoPermission) }
        outputDirectory = folder
        syncLibraryWithDisk(scanOutputFolder: true)
    }

    func openOutputFolderInFinder() {
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(outputDirectory)
    }

    /// 기록된 항목들의 실제 파일 존재 여부·크기·자막 파일을 갱신하고, 저장 폴더에 새로 있는 파일도 자동으로 기억합니다.
    @discardableResult
    func syncLibraryWithDisk(scanOutputFolder: Bool = true) -> Int {
        let fm = FileManager.default
        var changed = false
        var addedCount = 0

        // 합치지 못하고 남은 조각을 받은 영상으로 적어 둔 적이 있으면 지웁니다. 파일은 이어받을 때 쓰므로 둡니다.
        let listed = items.count
        items.removeAll { $0.status == .completed && $0.outputFileURL.map(YouTubeDownloadHistoryStore.isFragment) == true }
        if items.count != listed { changed = true }

        if scanOutputFolder {
            let discovered = YouTubeDownloadHistoryStore.discoverUntrackedFiles(
                in: outputDirectory,
                existingItems: items,
                fileManager: fm
            )
            if !discovered.isEmpty {
                items.insert(contentsOf: discovered, at: 0)
                addedCount = discovered.count
                changed = true
            }
        }

        var nextExists: [UUID: Bool] = [:]
        for idx in items.indices {
            let item = items[idx]
            guard let path = item.outputFilePath, !path.isEmpty else {
                nextExists[item.id] = false
                continue
            }
            let exists = fm.fileExists(atPath: path)
            nextExists[item.id] = exists
            if exists {
                let url = URL(fileURLWithPath: path)
                if let attrs = try? fm.attributesOfItem(atPath: path),
                   let size = (attrs[.size] as? NSNumber)?.int64Value,
                   items[idx].fileSizeBytes != size {
                    items[idx].fileSizeBytes = size
                    items[idx].sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                    changed = true
                }
                let subs = YouTubeDownloadHistoryStore.findCompanionSubtitles(for: url, fileManager: fm)
                if items[idx].subtitleFilePaths != subs {
                    items[idx].subtitleFilePaths = subs
                    changed = true
                }
            }
        }
        fileExistsByID = nextExists

        if changed {
            persistHistory()
        }
        return addedCount
    }

    func persistHistory() {
        guard let historyFileURL else { return }
        try? YouTubeDownloadHistoryStore.save(items, to: historyFileURL)
    }

    func pasteFromClipboard() {
        if let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            urlInput = text
            inputError = nil
        }
    }

    func startDownloadFromInput() {
        inputError = nil
        statusBannerMessage = nil
        refreshTools()

        guard isYtdlpAvailable else {
            inputError = "yt-dlp가 설치되어 있지 않습니다. 터미널에서 `brew install yt-dlp ffmpeg`을 실행해 주세요."
            return
        }
        guard let normalized = StreamingMediaURL.normalize(urlInput) else {
            inputError = "영상 페이지의 HTTP·HTTPS 주소 또는 11자리 YouTube 영상 ID를 입력해 주세요."
            return
        }

        let item = YouTubeDownloadItem(
            sourceURL: normalized.absoluteString,
            videoID: YouTubeURLValidator.extractVideoID(normalized.absoluteString),
            title: normalized.absoluteString,
            quality: selectedQuality,
            downloadSubtitles: downloadSubtitles,
            outputDirectory: outputDirectory.path,
            status: .fetchingInfo
        )
        items.insert(item, at: 0)
        fileExistsByID[item.id] = false
        urlInput = ""
        persistHistory()
        launchDownload(for: item)
    }

    struct FetchProblem: LocalizedError { let errorDescription: String? }

    /// 영상 하나를 받아 파일을 돌려줍니다. 전에 받은 영상이 남아 있으면 다시 받지 않습니다.
    func fetch(_ url: URL, onChange: (YouTubeDownloadItem) -> Void) async throws -> URL {
        refreshTools()
        guard isYtdlpAvailable else {
            throw FetchProblem(errorDescription: "영상을 받는 도구(yt-dlp)가 없습니다. 터미널에서 `brew install yt-dlp ffmpeg`을 실행해 주세요.")
        }
        guard let normalized = StreamingMediaURL.normalize(url.absoluteString) else { throw FetchProblem(errorDescription: "영상 주소가 올바르지 않습니다.") }
        let video = YouTubeURLValidator.extractVideoID(normalized.absoluteString)
        func same(_ item: YouTubeDownloadItem) -> Bool { video.map { item.videoID == $0 } ?? (item.sourceURL == normalized.absoluteString) }
        syncLibraryWithDisk(scanOutputFolder: true)
        if let done = items.first(where: { $0.status == .completed && $0.quality != .audioOnly && same($0) && fileExists(for: $0) }),
           let file = done.outputFileURL, file.pathExtension.lowercased() != "m4a" { return file }
        let id: UUID
        if let running = items.first(where: { $0.status.isActive && $0.quality != .audioOnly && same($0) }) {
            id = running.id
        } else {
            // 소리만 받도록 골라 두었어도 편집할 영상은 화면이 있어야 합니다.
            let item = YouTubeDownloadItem(
                sourceURL: normalized.absoluteString, videoID: video, title: normalized.absoluteString,
                quality: selectedQuality == .audioOnly ? .p1080 : selectedQuality, downloadSubtitles: false,
                outputDirectory: outputDirectory.path, status: .fetchingInfo)
            items.insert(item, at: 0)
            fileExistsByID[item.id] = false
            persistHistory()
            launchDownload(for: item)
            id = item.id
        }
        while true {
            guard let item = items.first(where: { $0.id == id }) else { throw CancellationError() }
            onChange(item)
            switch item.status {
            case .completed:
                guard let file = item.outputFileURL else { throw FetchProblem(errorDescription: "저장된 파일이 없습니다.") }
                return file
            case .failed: throw FetchProblem(errorDescription: item.errorMessage ?? "다운로드에 실패했습니다.")
            case .cancelled: throw FetchProblem(errorDescription: "다운로드가 취소되었습니다.")
            default: break
            }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { cancel(id: id); throw CancellationError() }
        }
    }

    func retry(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }), !items[idx].status.isActive else { return }
        refreshTools()
        guard isYtdlpAvailable else {
            items[idx].errorMessage = "yt-dlp를 찾을 수 없습니다."
            return
        }
        guard let normalized = StreamingMediaURL.normalize(items[idx].sourceURL) else {
            items[idx].errorMessage = "원본 영상 URL 정보가 없어 다시 다운로드할 수 없습니다."
            return
        }
        items[idx].outputDirectory = outputDirectory.path
        items[idx].sourceURL = normalized.absoluteString
        items[idx].status = .fetchingInfo
        items[idx].progress = 0
        items[idx].speedText = ""
        items[idx].etaText = ""
        items[idx].errorMessage = nil
        items[idx].outputFilePath = nil
        items[idx].completedAt = nil
        fileExistsByID[id] = false
        persistHistory()
        launchDownload(for: items[idx])
    }

    func cancel(id: UUID) {
        runningTasks[id]?.cancel()
        runningTasks[id] = nil
        if let proc = runningProcesses.removeValue(forKey: id), proc.isRunning {
            proc.terminate()
        }
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].status = .cancelled
            items[idx].speedText = ""
            items[idx].etaText = ""
            persistHistory()
        }
    }

    func remove(id: UUID) {
        cancel(id: id)
        items.removeAll { $0.id == id }
        fileExistsByID.removeValue(forKey: id)
        persistHistory()
    }

    /// 실패·취소된 기록만 비웁니다. 완료된 다운로드 기록은 유지합니다.
    func clearFailedAndCancelled() {
        let removedIDs = items.filter { $0.status == .failed || $0.status == .cancelled }.map(\.id)
        items.removeAll { $0.status == .failed || $0.status == .cancelled }
        for id in removedIDs { fileExistsByID.removeValue(forKey: id) }
        persistHistory()
        if !removedIDs.isEmpty {
            statusBannerMessage = "실패·취소 기록 \(removedIDs.count)개를 정리했습니다."
        }
    }

    /// 디스크에서 사라진 완료 항목의 기록을 일괄 정리합니다.
    func removeMissingItems() {
        syncLibraryWithDisk(scanOutputFolder: false)
        let missingIDs = items.filter { $0.status == .completed && !fileExists(for: $0) }.map(\.id)
        items.removeAll { missingIDs.contains($0.id) }
        for id in missingIDs { fileExistsByID.removeValue(forKey: id) }
        persistHistory()
        if !missingIDs.isEmpty {
            statusBannerMessage = "파일이 없는 기록 \(missingIDs.count)개를 정리했습니다."
        }
    }

    func togglePin(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isPinned.toggle()
        persistHistory()
    }

    /// 표시 제목·메모를 업데이트하고, 요청 시 디스크의 실제 미디어 및 동반 자막 파일명도 안전하게 변경합니다.
    @discardableResult
    func updateMetadata(id: UUID, newTitle: String, newNote: String, renameDiskFile: Bool) -> String? {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return "항목을 찾을 수 없습니다." }
        let trimmedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNote = newNote.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedTitle.isEmpty {
            items[idx].title = trimmedTitle
        }
        items[idx].note = trimmedNote

        if renameDiskFile,
           !trimmedTitle.isEmpty,
           let oldPath = items[idx].outputFilePath,
           FileManager.default.fileExists(atPath: oldPath) {
            let fm = FileManager.default
            let oldURL = URL(fileURLWithPath: oldPath)
            let dir = oldURL.deletingLastPathComponent()
            let ext = oldURL.pathExtension
            let sanitized = YouTubeDownloadHistoryStore.sanitizedFilenameStem(trimmedTitle)
            if sanitized.isEmpty {
                persistHistory()
                return "유효한 파일명이 아니어서 표시 제목만 변경했습니다."
            }

            let targetStem: String
            if let vid = items[idx].videoID, !sanitized.contains("[\(vid)]") {
                targetStem = "\(sanitized) [\(vid)]"
            } else {
                targetStem = sanitized
            }

            var targetURL = dir.appending(path: "\(targetStem).\(ext)")
            if targetURL.standardizedFileURL.path != oldURL.standardizedFileURL.path {
                var counter = 2
                while fm.fileExists(atPath: targetURL.path) {
                    targetURL = dir.appending(path: "\(targetStem) (\(counter)).\(ext)")
                    counter += 1
                }
                do {
                    try fm.moveItem(at: oldURL, to: targetURL)
                    let oldBase = oldURL.deletingPathExtension().lastPathComponent
                    let newBase = targetURL.deletingPathExtension().lastPathComponent

                    // 동반 자막 파일도 같은 접두사로 이동
                    var movedSubs: [String] = []
                    for subPath in items[idx].subtitleFilePaths where fm.fileExists(atPath: subPath) {
                        let subURL = URL(fileURLWithPath: subPath)
                        let subFileName = subURL.lastPathComponent
                        if subFileName.hasPrefix(oldBase) {
                            let suffix = String(subFileName.dropFirst(oldBase.count))
                            let newSubURL = dir.appending(path: newBase + suffix)
                            if !fm.fileExists(atPath: newSubURL.path) {
                                try? fm.moveItem(at: subURL, to: newSubURL)
                                movedSubs.append(newSubURL.standardizedFileURL.path)
                                continue
                            }
                        }
                        movedSubs.append(subPath)
                    }

                    items[idx].outputFilePath = targetURL.standardizedFileURL.path
                    items[idx].subtitleFilePaths = movedSubs
                    fileExistsByID[id] = true
                } catch {
                    persistHistory()
                    return "파일 이름 변경 실패: \(error.localizedDescription)"
                }
            }
        }

        persistHistory()
        return nil
    }

    /// 실제 다운로드된 미디어 파일(및 동반 자막 파일)을 휴지통으로 이동합니다.
    @discardableResult
    func trashDownloadedFile(id: UUID, alsoRemoveFromHistory: Bool = true) -> String? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        let fm = FileManager.default

        if let path = item.outputFilePath, fm.fileExists(atPath: path) {
            do {
                try fm.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            } catch {
                return "파일을 휴지통으로 옮기지 못했습니다: \(error.localizedDescription)"
            }
        }
        for subPath in item.subtitleFilePaths where fm.fileExists(atPath: subPath) {
            try? fm.trashItem(at: URL(fileURLWithPath: subPath), resultingItemURL: nil)
        }

        if alsoRemoveFromHistory {
            items.removeAll { $0.id == id }
            fileExistsByID.removeValue(forKey: id)
        } else {
            fileExistsByID[id] = false
        }
        persistHistory()
        statusBannerMessage = "'\(item.title)' 파일을 휴지통으로 이동했습니다."
        return nil
    }

    func copySourceURL(id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.sourceURL, forType: .string)
        statusBannerMessage = "영상 URL을 클립보드에 복사했습니다."
    }

    func copyFilePath(id: UUID) {
        guard let path = items.first(where: { $0.id == id })?.outputFilePath else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        statusBannerMessage = "파일 경로를 클립보드에 복사했습니다."
    }

    func revealInFinder(id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        if let fileURL = item.outputFileURL, FileManager.default.fileExists(atPath: fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: item.outputDirectory))
        }
    }

    // MARK: - yt-dlp 실행 파이프라인

    private func launchDownload(for item: YouTubeDownloadItem, skipSubtitlesFallback: Bool = false) {
        guard let ytdlp = ytdlpPath else { return }
        let ffmpegDir = ffmpegPath?.deletingLastPathComponent().path
        let itemID = item.id
        let wantsSubtitles = item.downloadSubtitles && !skipSubtitlesFallback

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: item.outputDirectory, isDirectory: true),
                    withIntermediateDirectories: true
                )
            } catch {
                self.updateItem(itemID) {
                    $0.status = .failed
                    $0.errorMessage = "저장 폴더 생성 실패: \(error.localizedDescription)"
                }
                return
            }

            let isYouTube = YouTubeURLValidator.normalize(item.sourceURL) != nil
            let filename = isYouTube ? "%(title).120B [%(id)s].%(ext)s"
                : "%(title).110B [%(webpage_url_domain).45B-%(id).50B].%(ext)s"
            let outputTemplate = item.outputDirectory.replacingOccurrences(of: "%", with: "%%") + "/" + filename

            var args: [String] = [
                "--no-playlist", "--playlist-items", "1", "--no-simulate", "--progress",
                "--newline",
                "--no-color",
                "--retries", "3",
                "-f", item.quality.ytdlpFormatSelector,
                "-o", outputTemplate,
                "--progress-template", "download:\(YouTubeProgressParser.progressPrefix)%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(progress._total_bytes_estimate_str)s",
                "--print", "before_dl:\(YouTubeProgressParser.titlePrefix)%(title)s",
                "--print", "after_move:\(YouTubeProgressParser.filePrefix)%(filepath)s"
            ]

            if item.quality == .audioOnly {
                args.append(contentsOf: ["-x", "--audio-format", "m4a"])
            } else {
                args.append(contentsOf: ["--merge-output-format", "mp4", "--remux-video", "mp4"])
            }

            if wantsSubtitles {
                args.append(contentsOf: [
                    "--write-subs", "--write-auto-subs",
                    "--sub-langs", "ko,en",
                    "--sleep-subtitles", "2",
                    "--convert-subs", "srt"
                ])
            }

            if let ffmpegDir {
                args.append(contentsOf: ["--ffmpeg-location", ffmpegDir])
            }

            args.append(contentsOf: ["--", item.sourceURL])

            let process = Process()
            process.executableURL = ytdlp
            process.arguments = args

            // Finder 실행 시에도 Homebrew 바이너리(deno/node/ffmpeg 등)를 찾을 수 있도록 PATH 보강
            var env = ProcessInfo.processInfo.environment
            let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            env["PATH"] = extraPaths + (env["PATH"].map { ":\($0)" } ?? "")
            process.environment = env

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            self.runningProcesses[itemID] = process

            let result: (exitCode: Int32, lastErrorLine: String?, capturedFile: String?) = await Task.detached(priority: .userInitiated) {
                do {
                    try process.run()
                } catch {
                    return (-1, error.localizedDescription, nil)
                }

                let handle = pipe.fileHandleForReading
                var buffer = Data()
                var lastErr: String?
                var finalPath: String?

                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)

                    while let newlineIdx = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                        let lineData = buffer.subdata(in: 0..<newlineIdx)
                        buffer.removeSubrange(0...newlineIdx)
                        guard !lineData.isEmpty else { continue }
                        let line = String(decoding: lineData, as: UTF8.self)

                        if let title = YouTubeProgressParser.parseTaggedValue(line, prefix: YouTubeProgressParser.titlePrefix) {
                            await MainActor.run {
                                self.updateItem(itemID) { $0.title = title }
                                self.persistHistory()
                            }
                        } else if let path = YouTubeProgressParser.parseTaggedValue(line, prefix: YouTubeProgressParser.filePrefix) {
                            finalPath = path
                        } else if let prog = YouTubeProgressParser.parseProgressLine(line) {
                            await MainActor.run {
                                self.updateItem(itemID) {
                                    $0.status = .downloading
                                    // 화면과 소리를 따로 받아 두 번 차오릅니다. 처음 어림한 크기가 틀려 100%로 시작하기도 하므로 지금 값을 그대로 씁니다.
                                    $0.progress = prog.fraction
                                    if !prog.speedText.isEmpty { $0.speedText = prog.speedText }
                                    if !prog.etaText.isEmpty { $0.etaText = prog.etaText }
                                    if !prog.sizeText.isEmpty { $0.sizeText = prog.sizeText }
                                }
                            }
                        } else if YouTubeProgressParser.isMergingLine(line) {
                            await MainActor.run {
                                self.updateItem(itemID) {
                                    $0.status = .merging
                                    $0.progress = max($0.progress, 0.96)
                                }
                            }
                        } else if line.lowercased().contains("error:") {
                            lastErr = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                }

                process.waitUntilExit()
                return (process.terminationStatus, lastErr, finalPath)
            }.value

            self.runningProcesses.removeValue(forKey: itemID)
            self.runningTasks.removeValue(forKey: itemID)

            if Task.isCancelled || self.items.first(where: { $0.id == itemID })?.status == .cancelled {
                return
            }

            if result.exitCode == 0 {
                guard let path = result.capturedFile, FileManager.default.fileExists(atPath: path) else {
                    self.updateItem(itemID) {
                        $0.status = .failed
                        $0.errorMessage = "저장된 파일이 없습니다. 개별 영상 주소를 확인해 주세요."
                    }
                    self.persistHistory()
                    return
                }
                let capturedPath = result.capturedFile
                let fm = FileManager.default
                let fileExists = capturedPath.map { fm.fileExists(atPath: $0) } ?? false
                let sizeBytes: Int64? = capturedPath.flatMap {
                    (try? fm.attributesOfItem(atPath: $0)[.size] as? NSNumber)?.int64Value
                }
                let companionSubs: [String] = capturedPath.map {
                    YouTubeDownloadHistoryStore.findCompanionSubtitles(for: URL(fileURLWithPath: $0), fileManager: fm)
                } ?? []

                self.updateItem(itemID) {
                    $0.status = .completed
                    $0.progress = 1.0
                    $0.speedText = ""
                    $0.etaText = ""
                    $0.outputFilePath = capturedPath
                    $0.subtitleFilePaths = companionSubs
                    $0.fileSizeBytes = sizeBytes
                    if let sizeBytes {
                        $0.sizeText = ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
                    }
                    $0.completedAt = .now
                    if skipSubtitlesFallback {
                        $0.errorMessage = "자막을 가져오지 못해 미디어 파일만 저장했습니다."
                    } else {
                        $0.errorMessage = nil
                    }
                }
                self.fileExistsByID[itemID] = fileExists
                self.persistHistory()
            } else if wantsSubtitles,
                      let err = result.lastErrorLine?.lowercased(),
                      err.contains("subtitle") || err.contains("caption") || err.contains("429") {
                // YouTube가 자막 요청에 429(Too Many Requests)를 반환한 경우 자막을 제외하고 MP4 영상만 즉시 자동 재시도합니다.
                if let current = self.items.first(where: { $0.id == itemID }) {
                    self.updateItem(itemID) {
                        $0.status = .fetchingInfo
                        $0.progress = 0
                        $0.errorMessage = "자막 요청 실패 · 자막 없이 다시 받습니다…"
                    }
                    self.launchDownload(for: current, skipSubtitlesFallback: true)
                }
            } else {
                self.updateItem(itemID) {
                    $0.status = .failed
                    $0.speedText = ""
                    $0.etaText = ""
                    $0.errorMessage = result.lastErrorLine.map(StreamingMediaURL.failureMessage) ?? "다운로드에 실패했습니다 (종료 코드 \(result.exitCode))."
                }
                self.persistHistory()
            }
        }
        runningTasks[itemID] = task
    }

    private func updateItem(_ id: UUID, _ mutate: (inout YouTubeDownloadItem) -> Void) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[idx])
    }

    private static func locateExecutable(named name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
            "\(home)/.local/bin/\(name)"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/\(name)"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }
}
