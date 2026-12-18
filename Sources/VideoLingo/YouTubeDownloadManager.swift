import AppKit
import Foundation
import Observation
import VideoLingoCore

/// `yt-dlp` + `ffmpeg`을 사용해 YouTube URI를 MP4(또는 M4A)로 백그라운드 다운로드하는 매니저입니다.
@MainActor
@Observable
final class YouTubeDownloadManager {
    static let shared = YouTubeDownloadManager()

    private static let outputDirKey = "youtubeDownloadOutputDirectory"
    private static let qualityKey = "youtubeDownloadQuality"
    private static let subtitlesKey = "youtubeDownloadSubtitles"

    var urlInput: String = ""
    var selectedQuality: YouTubeDownloadQuality {
        didSet { UserDefaults.standard.set(selectedQuality.rawValue, forKey: Self.qualityKey) }
    }
    var downloadSubtitles: Bool {
        didSet { UserDefaults.standard.set(downloadSubtitles, forKey: Self.subtitlesKey) }
    }
    var outputDirectory: URL {
        didSet { UserDefaults.standard.set(outputDirectory.path, forKey: Self.outputDirKey) }
    }

    private(set) var items: [YouTubeDownloadItem] = []
    private(set) var ytdlpPath: URL?
    private(set) var ffmpegPath: URL?
    var inputError: String?

    @ObservationIgnored private var runningProcesses: [UUID: Process] = [:]
    @ObservationIgnored private var runningTasks: [UUID: Task<Void, Never>] = [:]

    var isYtdlpAvailable: Bool { ytdlpPath != nil }
    var activeCount: Int { items.filter(\.status.isActive).count }

    private init() {
        let savedQuality = UserDefaults.standard.string(forKey: Self.qualityKey)
            .flatMap(YouTubeDownloadQuality.init(rawValue:)) ?? .p1080
        self.selectedQuality = savedQuality
        self.downloadSubtitles = UserDefaults.standard.bool(forKey: Self.subtitlesKey)

        if let savedDir = UserDefaults.standard.string(forKey: Self.outputDirKey),
           !savedDir.isEmpty {
            self.outputDirectory = URL(fileURLWithPath: savedDir, isDirectory: true)
        } else {
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads", directoryHint: .isDirectory)
            self.outputDirectory = downloads.appending(path: "VAutoLang YouTube", directoryHint: .isDirectory)
        }
        refreshTools()
    }

    func refreshTools() {
        ytdlpPath = Self.locateExecutable(named: "yt-dlp")
        ffmpegPath = FFmpegToolLocator.executable(named: "ffmpeg") ?? Self.locateExecutable(named: "ffmpeg")
    }

    func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.title = "YouTube MP4 저장 폴더 선택"
        panel.prompt = "이 폴더에 저장"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = outputDirectory
        if panel.runModal() == .OK, let picked = panel.url {
            outputDirectory = picked
        }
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
        refreshTools()

        guard isYtdlpAvailable else {
            inputError = "yt-dlp가 설치되어 있지 않습니다. 터미널에서 `brew install yt-dlp ffmpeg`을 실행해 주세요."
            return
        }
        guard let normalized = YouTubeURLValidator.normalize(urlInput) else {
            inputError = "유효한 YouTube 주소(youtube.com / youtu.be) 또는 11자리 영상 ID를 입력해 주세요."
            return
        }

        let item = YouTubeDownloadItem(
            sourceURL: normalized.absoluteString,
            title: normalized.absoluteString,
            quality: selectedQuality,
            downloadSubtitles: downloadSubtitles,
            outputDirectory: outputDirectory.path,
            status: .fetchingInfo
        )
        items.insert(item, at: 0)
        urlInput = ""
        launchDownload(for: item)
    }

    func retry(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }), !items[idx].status.isActive else { return }
        refreshTools()
        guard isYtdlpAvailable else {
            items[idx].errorMessage = "yt-dlp를 찾을 수 없습니다."
            return
        }
        items[idx].status = .fetchingInfo
        items[idx].progress = 0
        items[idx].speedText = ""
        items[idx].etaText = ""
        items[idx].errorMessage = nil
        items[idx].outputFilePath = nil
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
        }
    }

    func remove(id: UUID) {
        cancel(id: id)
        items.removeAll { $0.id == id }
    }

    func clearFinished() {
        items.removeAll { !$0.status.isActive }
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

            let outputTemplate = URL(fileURLWithPath: item.outputDirectory, isDirectory: true)
                .appending(path: "%(title).120B [%(id)s].%(ext)s").path

            var args: [String] = [
                "--no-playlist",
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

            args.append(item.sourceURL)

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
                            }
                        } else if let path = YouTubeProgressParser.parseTaggedValue(line, prefix: YouTubeProgressParser.filePrefix) {
                            finalPath = path
                        } else if let prog = YouTubeProgressParser.parseProgressLine(line) {
                            await MainActor.run {
                                self.updateItem(itemID) {
                                    $0.status = .downloading
                                    $0.progress = max($0.progress, prog.fraction)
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
                self.updateItem(itemID) {
                    $0.status = .completed
                    $0.progress = 1.0
                    $0.speedText = ""
                    $0.etaText = ""
                    $0.outputFilePath = result.capturedFile
                    if skipSubtitlesFallback {
                        $0.errorMessage = "YouTube 자막 요청 제한(429)으로 자막은 건너뛰고 MP4 영상만 저장했습니다."
                    }
                }
            } else if wantsSubtitles,
                      let err = result.lastErrorLine?.lowercased(),
                      err.contains("subtitle") || err.contains("429") {
                // YouTube가 자막 요청에 429(Too Many Requests)를 반환한 경우 자막을 제외하고 MP4 영상만 즉시 자동 재시도합니다.
                if let current = self.items.first(where: { $0.id == itemID }) {
                    self.updateItem(itemID) {
                        $0.status = .fetchingInfo
                        $0.progress = 0
                        $0.errorMessage = "YouTube 자막 요청 제한(429) 감지 · 영상(MP4)만 자동으로 다시 받습니다…"
                    }
                    self.launchDownload(for: current, skipSubtitlesFallback: true)
                }
            } else {
                self.updateItem(itemID) {
                    $0.status = .failed
                    $0.speedText = ""
                    $0.etaText = ""
                    $0.errorMessage = result.lastErrorLine ?? "다운로드에 실패했습니다 (종료 코드 \(result.exitCode))."
                }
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
