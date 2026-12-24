import Foundation
import Testing
@testable import VideoLingoCore

@Suite(.enabled(if: MediaToolLocator.executable(named: "ffmpeg") != nil)) struct MediaFileCheckTests {
    private let folder = URL.temporaryDirectory.appending(path: "file-check-\(UUID())", directoryHint: .isDirectory)

    private func movie(_ extra: [String]) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "\(UUID()).mp4"), process = Process()
        process.executableURL = MediaToolLocator.executable(named: "ffmpeg")
        process.arguments = ["-v", "error", "-nostdin", "-f", "lavfi", "-i", "nullsrc=s=640x360:r=24:d=12,geq=random(1)*255:128:128"]
            + extra + ["-c:v", "libx264", "-preset", "ultrafast", "-b:v", "8M", "-shortest", url.path]
        try process.run(); process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return url
    }

    private func blank(_ url: URL, _ part: Range<Double>) throws {
        let file = try FileHandle(forUpdating: url), size = Double(try file.seekToEnd())
        try file.seek(toOffset: UInt64(size * part.lowerBound))
        try file.write(contentsOf: Data(count: Int(size * (part.upperBound - part.lowerBound))))
        try file.close()
    }

    @Test func tellsApartGoodIncompleteAndUnusableFiles() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let sound = ["-f", "lavfi", "-i", "sine=d=12", "-c:a", "aac"]
        let good = try movie(sound)
        #expect(try Data(contentsOf: good).count > 6_600_000)
        #expect(try await MediaFileCheck.check(good) == .ready)

        // 가운데만 비면 열리지만 경고합니다.
        let before = MediaFileCheck.signature(of: good)
        try blank(good, 0.3..<0.6)
        #expect(MediaFileCheck.signature(of: good) != before)
        guard case let .incomplete(percent) = try await MediaFileCheck.check(good) else { Issue.record("경고 없음"); return }
        #expect((25...35).contains(percent))

        // 앞부분이 비면 열 수 없고, 이유가 다운로드라고 알립니다.
        try blank(good, 0..<0.1)
        guard case let .unusable(reason) = try await MediaFileCheck.check(good) else { Issue.record("열린 것으로 판단"); return }
        #expect(reason.contains("다운로드가 덜 된"))

        #expect(try await MediaFileCheck.check(movie([])) == .unusable("소리가 없는 영상이라 번역할 수 없습니다."))
        #expect(try await MediaFileCheck.check(folder.appending(path: "없음.mp4")) == .ready)
    }
}
