import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers
import VideoLingoCore

// MARK: - 영상 포맷 변환 작업 항목 & 상태

struct VideoFormatConvertJobItem: Identifiable, Equatable {
    enum State: Equatable {
        case pending
        case converting(progress: Double, speedLabel: String)
        case completed(outputURL: URL, inputBytes: Int64, outputBytes: Int64)
        case failed(String)
        case cancelled
    }

    let id: UUID
    let inputURL: URL
    var duration: TimeInterval
    var videoCodec: String
    var audioCodec: String
    var videoTag: String
    var inputBytes: Int64
    var state: State

    init(
        id: UUID = UUID(),
        inputURL: URL,
        duration: TimeInterval = 0,
        videoCodec: String = "",
        audioCodec: String = "",
        videoTag: String = "",
        inputBytes: Int64 = 0,
        state: State = .pending
    ) {
        self.id = id
        self.inputURL = inputURL
        self.duration = duration
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.videoTag = videoTag
        self.inputBytes = inputBytes
        self.state = state
    }
}

// MARK: - FFmpeg 포맷 변환 실행기 & 뷰모델

@MainActor
@Observable
final class VideoFormatConverterModel {
    /// 시트를 닫아도 백그라운드에서 계속 변환을 진행할 수 있도록 앱 전역 싱글톤으로 유지합니다.
    static let shared = VideoFormatConverterModel()

    var items: [VideoFormatConvertJobItem] = []
    var options = VideoFormatConversionOptions()
    var outputDirectoryURL: URL?
    var isConverting = false
    var overallProgress: Double = 0
    var statusMessage = ""
    var errorMessage: String?

    @ObservationIgnored private var conversionTask: Task<Void, Never>?
    @ObservationIgnored private var activeProcessBox: ProcessBox?

    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?

        func set(_ proc: Process?) {
            lock.withLock { process = proc }
        }

        func terminate() {
            let p = lock.withLock { process }
            if let p, p.isRunning { p.terminate() }
        }
    }

    func seed(with initialURL: URL?) {
        guard let initialURL else { return }
        let std = initialURL.standardizedFileURL
        if !items.contains(where: { $0.inputURL.standardizedFileURL == std }) {
            addFiles([std])
        }
    }

    func addFilesWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "포맷을 변환할 영상 파일을 선택하세요"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audio]
        guard panel.runModal() == .OK else { return }
        addFiles(panel.urls)
    }

    func addFiles(_ urls: [URL]) {
        let existing = Set(items.map { $0.inputURL.standardizedFileURL })
        let fresh = urls.map(\.standardizedFileURL).filter { !existing.contains($0) }
        guard !fresh.isEmpty else { return }

        var newItems: [VideoFormatConvertJobItem] = []
        for url in fresh {
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            newItems.append(VideoFormatConvertJobItem(inputURL: url, inputBytes: bytes))
        }
        items.append(contentsOf: newItems)
        errorMessage = nil

        // 비동기 ffprobe로 원본 코덱·길이 정보 채우기
        for item in newItems {
            let itemID = item.id
            let targetURL = item.inputURL
            Task { [weak self] in
                let probed = await Self.probeMediaMetadata(url: targetURL)
                guard let self, let idx = self.items.firstIndex(where: { $0.id == itemID }) else { return }
                self.items[idx].duration = probed.duration
                self.items[idx].videoCodec = probed.videoCodec
                self.items[idx].audioCodec = probed.audioCodec
                self.items[idx].videoTag = probed.videoTag
            }
        }
    }

    func removeItem(id: UUID) {
        guard !isConverting else { return }
        items.removeAll { $0.id == id }
    }

    func clearItems() {
        guard !isConverting else { return }
        items.removeAll()
        statusMessage = ""
        errorMessage = nil
    }

    func applyQuickPreset(_ preset: VideoFormatQuickPreset) {
        options = preset.options
        options.normalizeForContainer()
    }

    func chooseOutputDirectoryWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "변환 파일을 저장할 폴더를 선택하세요"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        outputDirectoryURL = url.standardizedFileURL
    }

    func startConversion() {
        guard !isConverting, !items.isEmpty else { return }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            errorMessage = "영상 포맷 변환에 FFmpeg가 필요합니다 (`brew install ffmpeg`)."
            return
        }

        // 단일 파일일 때는 저장 경로를 직접 지정할 수 있도록 Save Panel을 띄우고, 다중 파일은 지정 폴더(또는 원본 폴더)에 자동 저장합니다.
        var explicitSingleDestination: URL?
        if items.count == 1 && outputDirectoryURL == nil {
            let panel = NSSavePanel()
            panel.title = "변환된 파일 저장"
            let suggested = VideoFormatCommandBuilder.suggestedOutputURL(for: items[0].inputURL, options: options)
            panel.directoryURL = suggested.deletingLastPathComponent()
            panel.nameFieldStringValue = suggested.lastPathComponent
            panel.allowedContentTypes = [UTType(filenameExtension: options.container.fileExtension) ?? .data]
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            guard !SafeFile.isSame(chosen, items[0].inputURL) else {
                errorMessage = "원본 파일 위에는 저장할 수 없습니다. 다른 이름을 고르세요."
                return
            }
            explicitSingleDestination = chosen.standardizedFileURL
        }

        isConverting = true
        overallProgress = 0
        errorMessage = nil
        statusMessage = "변환 준비 중…"
        let snapshotOptions = options
        let chosenDir = outputDirectoryURL
        let totalCount = items.count

        // 대기 상태로 초기화
        for idx in items.indices {
            if case .completed = items[idx].state {
                // 이미 완료된 파일도 사용자가 재실행 시 다시 변환 가능하게 대기 처리
            }
            items[idx].state = .pending
        }

        conversionTask = Task { [weak self] in
            guard let self else { return }
            var completedCount = 0

            for idx in self.items.indices {
                if Task.isCancelled { break }
                let item = self.items[idx]
                let destinationURL: URL = {
                    if let explicit = explicitSingleDestination, totalCount == 1 {
                        return explicit
                    }
                    let baseSuggested = VideoFormatCommandBuilder.suggestedOutputURL(for: item.inputURL, options: snapshotOptions)
                    let targetDir = chosenDir ?? baseSuggested.deletingLastPathComponent()
                    return Self.uniqueFileURL(in: targetDir, filename: baseSuggested.lastPathComponent)
                }()

                // 아직 프로브가 끝나지 않았으면 먼저 빠르게 확인
                var duration = item.duration
                var vCodec = item.videoCodec
                var aCodec = item.audioCodec
                if duration <= 0 || vCodec.isEmpty {
                    let probed = await Self.probeMediaMetadata(url: item.inputURL)
                    duration = probed.duration
                    vCodec = probed.videoCodec
                    aCodec = probed.audioCodec
                    self.items[idx].duration = duration
                    self.items[idx].videoCodec = vCodec
                    self.items[idx].audioCodec = aCodec
                    self.items[idx].videoTag = probed.videoTag
                }

                let staged = SafeFile.staging(for: destinationURL)
                let args = VideoFormatCommandBuilder.buildArguments(
                    inputPath: item.inputURL.path(percentEncoded: false),
                    outputPath: staged.path(percentEncoded: false),
                    options: snapshotOptions,
                    sourceVideoCodec: vCodec,
                    sourceAudioCodec: aCodec
                )

                self.items[idx].state = .converting(progress: 0.01, speedLabel: "")
                self.statusMessage = totalCount > 1
                    ? "변환 중 (\(idx + 1)/\(totalCount)): \(item.inputURL.lastPathComponent)"
                    : "변환 중: \(item.inputURL.lastPathComponent)"

                let processBox = ProcessBox()
                self.activeProcessBox = processBox

                do {
                    try await Self.runFFmpegWithProgress(
                        executable: ffmpeg,
                        arguments: args,
                        totalDuration: duration,
                        processBox: processBox
                    ) { [weak self] snapshot in
                        Task { @MainActor [weak self] in
                            guard let self, self.items.indices.contains(idx) else { return }
                            let speedStr = snapshot.speedMultiplier.map { String(format: "%.1f×", $0) } ?? ""
                            self.items[idx].state = .converting(progress: snapshot.fraction, speedLabel: speedStr)
                            self.overallProgress = (Double(idx) + snapshot.fraction) / Double(max(1, totalCount))
                        }
                    }

                    try SafeFile.commit(staged, to: destinationURL)
                    let outBytes = (try? destinationURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    self.items[idx].state = .completed(outputURL: destinationURL, inputBytes: item.inputBytes, outputBytes: outBytes)
                    completedCount += 1
                    self.overallProgress = Double(idx + 1) / Double(max(1, totalCount))
                } catch is CancellationError {
                    try? FileManager.default.removeItem(at: staged)
                    self.items[idx].state = .cancelled
                    break
                } catch {
                    try? FileManager.default.removeItem(at: staged)
                    self.items[idx].state = .failed(error.localizedDescription)
                }
                self.activeProcessBox = nil
            }

            self.isConverting = false
            if Task.isCancelled {
                self.statusMessage = "변환을 취소했습니다."
            } else if completedCount == totalCount {
                self.overallProgress = 1.0
                self.statusMessage = totalCount == 1 ? "포맷 변환이 완료되었습니다." : "\(completedCount)개 파일 변환 완료"
            } else {
                self.statusMessage = "\(completedCount)/\(totalCount)개 파일 변환 완료"
            }
        }
    }

    func cancelConversion() {
        activeProcessBox?.terminate()
        conversionTask?.cancel()
        conversionTask = nil
    }

    // MARK: - FFmpeg 실행 및 프로브 헬퍼

    private static func uniqueFileURL(in directory: URL, filename: String) -> URL {
        let base = directory.appending(path: filename)
        if !FileManager.default.fileExists(atPath: base.path) { return base }
        let stem = base.deletingPathExtension().lastPathComponent
        let ext = base.pathExtension
        for index in 2...99 {
            let candidate = directory.appending(path: "\(stem)-\(index).\(ext)")
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return directory.appending(path: "\(stem)-\(UUID().uuidString.prefix(6)).\(ext)")
    }

    private struct MediaProbeResult: Sendable {
        let duration: TimeInterval
        let videoCodec: String
        let audioCodec: String
        let videoTag: String
    }

    private static func probeMediaMetadata(url: URL) async -> MediaProbeResult {
        guard let ffprobe = FFmpegToolLocator.executable(named: "ffprobe") else {
            return MediaProbeResult(duration: 0, videoCodec: "", audioCodec: "", videoTag: "")
        }
        return await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = ffprobe
            proc.arguments = [
                "-v", "error",
                "-show_entries", "format=duration:stream=codec_type,codec_name,codec_tag_string",
                "-of", "json",
                url.path(percentEncoded: false)
            ]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return MediaProbeResult(duration: 0, videoCodec: "", audioCodec: "", videoTag: "")
                }
                let format = root["format"] as? [String: Any]
                let durStr = format?["duration"] as? String ?? "0"
                let duration = Double(durStr) ?? 0
                let streams = root["streams"] as? [[String: Any]] ?? []
                let vStream = streams.first { ($0["codec_type"] as? String) == "video" }
                let aStream = streams.first { ($0["codec_type"] as? String) == "audio" }
                return MediaProbeResult(
                    duration: duration.isFinite ? max(0, duration) : 0,
                    videoCodec: (vStream?["codec_name"] as? String) ?? "",
                    audioCodec: (aStream?["codec_name"] as? String) ?? "",
                    videoTag: (vStream?["codec_tag_string"] as? String) ?? ""
                )
            } catch {
                return MediaProbeResult(duration: 0, videoCodec: "", audioCodec: "", videoTag: "")
            }
        }.value
    }

    private final class TextBufferBox: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""

        func append(_ data: Data) -> String {
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return "" }
            lock.withLock { text += chunk }
            return chunk
        }

        func finish(tail: Data) -> String {
            let tailStr = String(data: tail, encoding: .utf8) ?? ""
            return lock.withLock {
                text += tailStr
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    private static func runFFmpegWithProgress(
        executable: URL,
        arguments: [String],
        totalDuration: TimeInterval,
        processBox: ProcessBox,
        onProgress: @escaping @Sendable (VideoFormatProgressSnapshot) -> Void
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                processBox.set(process)

                let errBuffer = TextBufferBox()
                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    _ = errBuffer.append(handle.availableData)
                }

                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty, let chunkStr = String(data: chunk, encoding: .utf8) else { return }
                    if let snapshot = VideoFormatProgressParser.parse(lines: chunkStr, totalDuration: totalDuration) {
                        onProgress(snapshot)
                    }
                }

                process.terminationHandler = { finished in
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    let stderr = errBuffer.finish(tail: errPipe.fileHandleForReading.readDataToEndOfFile())
                    if finished.terminationStatus == 0 {
                        continuation.resume()
                    } else if finished.terminationReason == .uncaughtSignal || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        let msg = stderr.isEmpty ? "FFmpeg 오류 코드 \(finished.terminationStatus)" : FFmpegErrorText.brief(stderr)
                        continuation.resume(throwing: VideoLingoError.modelUnavailable("포맷 변환 실패: \(msg)"))
                    }
                }

                do {
                    try process.run()
                } catch {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            processBox.terminate()
        }
    }
}
