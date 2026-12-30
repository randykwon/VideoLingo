import Foundation
import Testing
@testable import VideoLingoCore

struct DubbedFileTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "dubbed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appending(path: "work"), withIntermediateDirectories: true)
        return url
    }

    @Test func namesAreRecognizedAndFitTheLimit() {
        let video = URL(filePath: "/영상/여행 1.mkv")
        #expect(DubbedFile.name(for: video, language: "ko") == "여행 1.dubbed-ko.mp4")
        #expect(DubbedFile.isDubbed(URL(filePath: "/a/여행 1.dubbed-ko.mp4")))
        #expect(DubbedFile.isDubbed(URL(filePath: "/a/여행 1.dubbed-zh-Hans 2.mp4")))
        #expect(!DubbedFile.isDubbed(video) && !DubbedFile.isDubbed(URL(filePath: "/a/dubbed-ko.mp4")))
        let long = DubbedFile.name(for: URL(filePath: "/a/" + String(repeating: "가", count: 84) + ".mp4"), language: "ko")
        #expect(long.utf8.count <= 250 && long.hasSuffix(".dubbed-ko.mp4"))
    }

    @Test func deliversNextToTheVideoWithoutOverwriting() throws {
        let root = try folder(), work = root.appending(path: "work"), video = root.appending(path: "a.mp4")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(DubbedFile.latest(language: "ko", workspace: work) == nil)
        for (text, name) in [("하나", "a.dubbed-ko.mp4"), ("둘", "a.dubbed-ko 2.mp4")] {
            try Data(text.utf8).write(to: work.appending(path: "dubbed-ko.mp4"))
            let saved = try #require(try DubbedFile.deliver(language: "ko", video: video, workspace: work, to: root))
            #expect(saved.lastPathComponent == name)
            #expect(try String(contentsOf: saved, encoding: .utf8) == text)
            #expect(DubbedFile.latest(language: "ko", workspace: work)?.path == saved.path)
        }
        #expect(try String(contentsOf: root.appending(path: "a.dubbed-ko.mp4"), encoding: .utf8) == "하나")
        #expect(!FileManager.default.fileExists(atPath: work.appending(path: "dubbed-ko.mp4").path))
        #expect(try DubbedFile.deliver(language: "en", video: video, workspace: work, to: root) == nil)
    }

    @Test func failedDeliveryKeepsTheMadeFile() throws {
        let root = try folder(), work = root.appending(path: "work"), made = work.appending(path: "dubbed-ko.mp4")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("하나".utf8).write(to: made)
        #expect(throws: (any Error).self) {
            try DubbedFile.deliver(language: "ko", video: root.appending(path: "a.mp4"), workspace: work, to: root.appending(path: "없는 폴더"))
        }
        #expect(DubbedFile.latest(language: "ko", workspace: work)?.path == made.path)
    }

    @Test func copyKeepsTheSourceAndReplacesOnlyWhenAsked() throws {
        let root = try folder(), source = root.appending(path: "a"), target = root.appending(path: "b")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("새것".utf8).write(to: source)
        try Data("옛것".utf8).write(to: target)
        #expect(throws: (any Error).self) { try DubbedFile.place(source, at: target, moving: false) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "옛것")
        try DubbedFile.place(source, at: target, moving: false, replacing: true)
        #expect(try String(contentsOf: target, encoding: .utf8) == "새것")
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["a", "b", "work"])
    }
}
