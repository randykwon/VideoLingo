import AVFoundation
import Foundation
import Testing
@testable import VideoLingoCore

/// 진짜 ffmpeg로 문제가 된 두 가지 파일을 만들어 봅니다.
@Suite(.enabled(if: MediaToolLocator.executable(named: "ffmpeg") != nil)) struct AudioRescueTests {
    private let folder = URL.temporaryDirectory.appending(path: "audio-rescue-\(UUID())", directoryHint: .isDirectory)

    private func make(_ name: String, _ arguments: [String]) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appending(path: name), process = Process()
        process.executableURL = MediaToolLocator.executable(named: "ffmpeg")
        process.arguments = ["-v", "error", "-nostdin", "-y"] + arguments + [output.path]
        try process.run(); process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return output
    }

    @Test func readsMP3InsideMP4() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try make("mp3.mp4", ["-f", "lavfi", "-i", "color=black:s=64x36:r=5:d=20", "-f", "lavfi", "-i", "sine=d=20", "-c:a", "libmp3lame", "-shortest"])
        #expect(try await AudioRescue.hasAudio(movie))
        let audio = folder.appending(path: "part.m4a")
        try await AudioRescue.extract(from: movie, start: 5, duration: 8, to: audio)
        let file = try AVAudioFile(forReading: audio)
        #expect(file.processingFormat.sampleRate == 16_000 && file.processingFormat.channelCount == 1)
        #expect(abs(Double(file.length) / 16_000 - 8) < 0.2)
    }

    @Test func detectsAndRepairsBrokenAAC() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let clean = try make("clean.m4a", ["-f", "lavfi", "-i", "anoisesrc=d=20:a=0.3", "-c:a", "aac", "-b:a", "128k"])
        #expect(AudioRescue.isReadable(clean))
        // 가운데 조각들을 망가뜨립니다.
        var bytes = try Data(contentsOf: clean)
        let middle = bytes.count / 2
        for offset in middle..<(middle + 6_000) { bytes[offset] = UInt8(truncatingIfNeeded: offset &* 151) }
        let broken = folder.appending(path: "broken.m4a")
        try bytes.write(to: broken)
        #expect(!AudioRescue.isReadable(broken))
        let repaired = folder.appending(path: "repaired.m4a")
        try await AudioRescue.extract(from: broken, start: 0, duration: 20, to: repaired)
        #expect(AudioRescue.isReadable(repaired))
        #expect(abs(Double(try AVAudioFile(forReading: repaired).length) / 16_000 - 20) < 0.2)
    }

    @Test func fullyBrokenSectionBecomesSilence() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try make("half.m4a", ["-f", "lavfi", "-i", "anoisesrc=d=40:a=0.3", "-c:a", "aac", "-b:a", "128k"])
        // 뒤쪽 절반의 조각을 전부 같은 값으로 덮어 하나도 풀 수 없게 합니다.
        var bytes = try Data(contentsOf: movie)
        let range = (bytes.count / 2)..<(bytes.count * 95 / 100)
        bytes.replaceSubrange(range, with: Data(repeating: 0xFF, count: range.count))
        try bytes.write(to: movie)
        let audio = folder.appending(path: "silent.m4a")
        try await AudioRescue.extract(from: movie, start: 25, duration: 8, to: audio)
        #expect(AudioRescue.isReadable(audio))
        #expect(abs(Double(try AVAudioFile(forReading: audio).length) / 16_000 - 8) < 0.2)
    }

    @Test func silentMovieStillHasNoAudio() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = try make("silent.mp4", ["-f", "lavfi", "-i", "color=black:s=64x36:r=5:d=2"])
        #expect(try await !AudioRescue.hasAudio(movie))
        await #expect(throws: VideoLingoError.self) {
            try await AudioRescue.extract(from: movie, start: 0, duration: 1, to: folder.appending(path: "none.m4a"))
        }
    }
}
