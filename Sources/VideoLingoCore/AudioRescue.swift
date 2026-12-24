import AVFoundation
import Foundation

/// ffmpeg·ffprobe 실행 파일을 찾습니다. 앱과 AI 서비스가 같은 순서로 찾습니다.
public enum MediaToolLocator {
    public static func executable(named tool: String) -> URL? {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support", directoryHint: .isDirectory)
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appending(path: "ManagedRuntime/\(tool)"))
        }
        // XPC 서비스는 앱 안(Contents/XPCServices)에 들어 있어 앱의 리소스도 봅니다.
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Resources/ManagedRuntime/\(tool)"))
        candidates.append(appSupport.appending(path: "VideoLingo/ManagedRuntime/\(tool)"))
        candidates += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].map { URL(fileURLWithPath: "\($0)/\(tool)") }
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { URL(fileURLWithPath: String($0)).appending(path: tool) }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }
}

/// macOS가 읽지 못하는 소리(MP4 안의 MP3, 깨진 AAC 조각)를 ffmpeg로 꺼냅니다.
public enum AudioRescue {
    /// macOS가 소리를 못 찾은 영상에 실제로 소리가 있는지 봅니다.
    public static func hasAudio(_ url: URL) async throws -> Bool {
        try await run(["-i", url.path, "-map", "0:a:0", "-t", "1", "-f", "null", "-"])
    }

    /// 한 구간을 16kHz 모노로 꺼냅니다. 깨진 조각은 무음으로 채워 시간이 밀리지 않습니다.
    public static func extract(from url: URL, start: TimeInterval, duration: TimeInterval, to output: URL) async throws {
        try? FileManager.default.removeItem(at: output)
        let done = try await run([
            "-ss", String(start), "-i", url.path, "-map", "0:a:0", "-vn",
            "-af", "aresample=16000:async=1:first_pts=0,apad", "-t", String(duration),
            "-ac", "1", "-c:a", "aac", "-b:a", "48k", "-f", "ipod", output.path
        ])
        if done, isReadable(output) { return }
        try? FileManager.default.removeItem(at: output)
        // 구간의 조각이 전부 깨졌으면 나올 소리가 없습니다. 영상에 소리가 있다면 이 구간만 무음으로 넘어갑니다.
        guard try await hasAudio(url), try await run([
            "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono", "-t", String(duration),
            "-c:a", "aac", "-b:a", "48k", "-f", "ipod", output.path
        ]) else { throw VideoLingoError.mediaHasNoAudio }
    }

    /// 끝까지 풀어 봅니다. 꺼낼 때는 성공해도 안에 깨진 조각이 들어 있을 수 있습니다.
    public static func isReadable(_ audio: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: audio), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return false }
        while file.framePosition < file.length {
            let before = file.framePosition
            guard (try? file.read(into: buffer)) != nil, file.framePosition > before else { return false }
        }
        return true
    }

    private static func run(_ arguments: [String]) async throws -> Bool {
        guard let ffmpeg = MediaToolLocator.executable(named: "ffmpeg") else { return false }
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-v", "error", "-nostdin", "-y"] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let success = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
                do {
                    try process.run()
                    if Task.isCancelled { process.terminate() }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        return success
    }
}
