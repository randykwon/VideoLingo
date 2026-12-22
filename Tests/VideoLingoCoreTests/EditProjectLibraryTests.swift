import Foundation
import Testing

@testable import VideoLingoCore

@Suite struct EditProjectLibraryTests {
  private func temporary() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "edit-projects-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func sample(_ title: String, end: Double = 10) -> VideoEditProject {
    VideoEditProject(title: title, clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: end)])
  }

  private func add(_ project: VideoEditProject, to store: EditProjectStore) throws -> EditProjectRecord {
    try EditProjectStore.write(project, to: store.file(for: project.id))
    let record = EditProjectRecord(project: project, file: store.file(for: project.id), sourcePath: project.clips.first?.sourcePath)
    try store.save(record)
    return record
  }

  @Test func sameVideoKeepsSeparateProjects() throws {
    let root = try temporary()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = EditProjectStore(directory: root)
    let a = try add(sample("하나"), to: store), b = try add(sample("둘", end: 4), to: store)
    let again = EditProjectStore(directory: root)
    #expect(Set(again.records().map(\.id)) == [a.id, b.id])
    #expect(try again.load(a).totalDuration == 10 && again.load(b).totalDuration == 4)
    #expect(a.sourcePath == b.sourcePath && a.file != b.file)
  }

  @Test func duplicateGetsItsOwnIdentityAndVariants() throws {
    let root = try temporary()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = EditProjectStore(directory: root)
    let project = sample("원본")
    var record = try add(project, to: store)
    record.playhead = 3
    let variants = record.fileURL.deletingLastPathComponent().appending(path: EditProjectStore.variantsFilename)
    try JSONEncoder().encode([VideoEditVariant(name: "짧게", project: project)]).write(to: variants)
    let copy = try store.duplicate(record, title: "원본 사본")
    #expect(copy.id != record.id && copy.title == "원본 사본" && copy.playhead == 3)
    #expect(try store.load(copy).clips == project.clips && store.load(record) == project)
    let moved = try JSONDecoder().decode(
      [VideoEditVariant].self, from: Data(contentsOf: copy.fileURL.deletingLastPathComponent().appending(path: EditProjectStore.variantsFilename)))
    #expect(moved.map(\.project.id) == [copy.id])
  }

  @Test func trashTakesOnlyProjectFiles() throws {
    let root = try temporary()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = EditProjectStore(directory: root.appending(path: "store"))
    let sidecar = root.appending(path: "a.videolingo")
    let project = sample("영상 옆")
    let file = sidecar.appending(path: EditProjectStore.projectFilename)
    try EditProjectStore.write(project, to: file)
    try Data("자막".utf8).write(to: sidecar.appending(path: "stt-a.json"))
    try Data("영상".utf8).write(to: root.appending(path: "a.mp4"))
    try FileManager.default.createDirectory(at: sidecar.appending(path: "EditHistory"), withIntermediateDirectories: true)
    let record = EditProjectRecord(project: project, file: file, sourcePath: root.appending(path: "a.mp4").path)
    try store.save(record)
    #expect(!store.manages(record))
    var taken: [String] = []
    try store.moveToTrash(record) { taken.append($0.lastPathComponent); try FileManager.default.removeItem(at: $0) }
    #expect(Set(taken) == [EditProjectStore.projectFilename, "EditHistory"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: sidecar.path) == ["stt-a.json"])
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "a.mp4").path) && store.records().isEmpty)
  }

  @Test func failedTrashKeepsTheRecord() throws {
    let root = try temporary()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = EditProjectStore(directory: root)
    let record = try add(sample("남음"), to: store)
    #expect(throws: CocoaError.self) { try store.moveToTrash(record) { _ in throw CocoaError(.fileWriteNoPermission) } }
    #expect(store.records().map(\.id) == [record.id])
    #expect(try store.load(record).title == "남음")
  }

  @Test func lostListIsRebuiltFromProjectFiles() throws {
    let root = try temporary()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = EditProjectStore(directory: root)
    let a = try add(sample("되찾기"), to: store), b = try add(sample("깨진 목록"), to: store)
    try FileManager.default.removeItem(at: root.appending(path: "Records/\(a.id.uuidString).json"))
    try Data("{".utf8).write(to: root.appending(path: "Records/\(b.id.uuidString).json"))
    #expect(Set(store.records().map(\.title)) == ["되찾기", "깨진 목록"])
  }

  @Test func missingAndDamagedFilesAreDifferentErrors() throws {
    let root = try temporary()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = EditProjectStore(directory: root)
    let record = try add(sample("문제"), to: store)
    let bad = Data("not json".utf8)
    try bad.write(to: record.fileURL)
    #expect(throws: EditProjectStore.Failure.damaged("문제")) { try store.load(record) }
    #expect(try Data(contentsOf: record.fileURL) == bad)
    try FileManager.default.removeItem(at: record.fileURL)
    #expect(throws: EditProjectStore.Failure.missing("문제")) { try store.load(record) }
  }

  @Test func sessionAndDeletionSurviveRestart() throws {
    let root = try temporary()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = EditProjectStore(directory: root)
    #expect(store.session() == nil)
    var record = try add(sample("지움"), to: store)
    record.deletedAt = .now
    try store.save(record)
    try store.save(EditProjectStore.Session(projectID: record.id, mediaPath: "/tmp/a.mp4"))
    let again = EditProjectStore(directory: root)
    #expect(again.records().first?.deletedAt != nil && again.session()?.projectID == record.id)
    #expect(try again.load(record).title == "지움")
  }

  @Test func titlesDoNotCollide() {
    #expect(EditProjectStore.uniqueTitle("새 프로젝트", among: []) == "새 프로젝트")
    #expect(EditProjectStore.uniqueTitle("새 프로젝트", among: ["새 프로젝트", "새 프로젝트 2"]) == "새 프로젝트 3")
  }
}
