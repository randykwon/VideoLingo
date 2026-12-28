import Foundation
import Testing
@testable import VideoLingoCore

private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "safe-" + UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func unreadableStoreKeepsOneCopy() throws {
    let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appending(path: "Bank.json")
    #expect(SafeFile.load([Int].self, from: file) == nil)
    try Data("[1,2".utf8).write(to: file)
    #expect(SafeFile.load([Int].self, from: file) == nil)
    #expect(SafeFile.load([Int].self, from: file) == nil)
    try Data("[3]".utf8).write(to: file)
    #expect(SafeFile.load([Int].self, from: file) == [3])
    let copies = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.contains("unreadable") }
    #expect(copies.count == 1)
    #expect(try Data(contentsOf: #require(copies.first)) == Data("[1,2".utf8))
}

@Test func safeFileReplacesOnlyOnCommitAndKnowsTheSameFile() throws {
    let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
    let old = dir.appending(path: "Movie.mp4"), staged = SafeFile.staging(for: old)
    #expect(staged.pathExtension == "mp4" && staged.deletingLastPathComponent().path == dir.path)
    try Data("old".utf8).write(to: old)
    try Data("new".utf8).write(to: staged)
    #expect(try Data(contentsOf: old) == Data("old".utf8))
    try SafeFile.commit(staged, to: old)
    #expect(try Data(contentsOf: old) == Data("new".utf8))
    #expect(!FileManager.default.fileExists(atPath: staged.path))
    let link = dir.appending(path: "link.mp4"), other = dir.appending(path: "other.mp4")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
    try Data("new".utf8).write(to: other)
    #expect(SafeFile.isSame(link, old))
    #expect(!SafeFile.isSame(other, old))
    #expect(!SafeFile.isSame(dir.appending(path: "none.mp4"), old))
}

@Test func resultSummaryFollowsEveryChange() throws {
    let dir = try folder(); defer { try? FileManager.default.removeItem(at: dir) }
    let media = dir.appending(path: "clip.mp4"), job = UUID()
    let store = try MediaSidecarStore(mediaURL: media, jobID: job, sttModel: "small", sourceLanguage: "en")
    func save(_ count: Int) throws {
        try store.saveTranscripts((0..<count).map { TranscriptSegment(jobID: job, chunkIndex: $0, startTime: Double($0), endTime: Double($0) + 1, text: "Hello") })
    }
    func age(_ seconds: Double) throws {
        for file in try FileManager.default.contentsOfDirectory(at: store.directoryURL, includingPropertiesForKeys: nil) {
            try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-seconds)], ofItemAtPath: file.path)
        }
    }
    try save(2); try age(100)
    let first = MediaSidecarStore.resultSummary(for: media)
    #expect(first.transcriptSegmentCount == 2)
    #expect(MediaSidecarStore.resultSummary(for: media) == first)
    try save(3)
    #expect(MediaSidecarStore.resultSummary(for: media).transcriptSegmentCount == 3)
    try save(4)
    #expect(MediaSidecarStore.resultSummary(for: media).transcriptSegmentCount == 4)
    try FileManager.default.removeItem(at: store.directoryURL)
    #expect(!MediaSidecarStore.resultSummary(for: media).hasTranscript)
}
