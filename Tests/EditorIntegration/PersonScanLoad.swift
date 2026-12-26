import AppKit
import VideoLingoCore

@testable import VAutoLang

/// 큰 인물 스캔 기록이 있어도 프로젝트 열기가 화면을 막지 않고, 읽는 동안 기록이 지워지지 않는지 확인합니다.
@main struct PersonScanLoadCheck {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    let folder = FileManager.default.temporaryDirectory.appending(path: "personscan-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let big = folder.appending(path: "big.mp4"), small = folder.appending(path: "small.mp4"), none = folder.appending(path: "none.mp4")
    let bigFile = try write(people: 400, versions: 6, thumbnail: 40_000, for: big)
    _ = try write(people: 2, versions: 1, thumbnail: 100, for: small)
    let original = try Data(contentsOf: bigFile)

    let editor = VideoEditorModel()
    editor.primarySourceURL = big
    let clock = ContinuousClock()
    let decode = try clock.measure { _ = try PersonScanVersionArchive.decode(Data(contentsOf: bigFile)) }
    let blocked = clock.measure { editor.loadSavedPersonScanVersions(for: big) }
    print("기록 \(original.count / 1_048_576)MB, 읽기 \(decode), 화면을 막은 시간 \(blocked)")
    check(1, editor.isLoadingPersonScans && blocked < .milliseconds(50) && blocked < decode)

    // 읽는 동안에는 저장도 스캔도 하지 않습니다.
    editor.recognizedPeople = [RecognizedPerson(name: "끼어든 사람", colorHex: "#CCCCCC", appearances: [])]
    check(2, editor.savePersonScanVersion() == nil && editor.personScanVersionSaveTask == nil)
    editor.scanPeopleInProject()
    check(3, !editor.isScanningPeople && editor.personScanError != nil)

    await editor.waitForPersonScans()
    check(4, !editor.isLoadingPersonScans && editor.personScanVersions.count == 6 && editor.recognizedPeople.count == 400)
    check(5, editor.activePersonScanVersion?.versionNumber == 6 && editor.personScanNextVersionNumber == 7)
    check(6, try Data(contentsOf: bigFile) == original)

    // 읽는 도중 다른 영상을 열면 늦게 끝난 기록은 버립니다.
    editor.loadSavedPersonScanVersions(for: big)
    let stale = editor.personScanLoadTask
    editor.loadSavedPersonScanVersions(for: small)
    await editor.waitForPersonScans()
    await stale?.value
    check(7, editor.recognizedPeople.count == 2 && editor.personScanVersions.count == 1)
    editor.loadSavedPersonScanVersions(for: big)
    let dropped = editor.personScanLoadTask
    editor.loadSavedPersonScanVersions(for: none)
    await dropped?.value
    check(8, !editor.isLoadingPersonScans && editor.personScanVersions.isEmpty && editor.recognizedPeople.isEmpty)

    // 다 읽은 뒤 저장하면 이전 기록 뒤에 이어집니다.
    editor.loadSavedPersonScanVersions(for: big)
    await editor.waitForPersonScans()
    check(9, editor.savePersonScanVersion()?.versionNumber == 7)
    // 저장이 끝나기 전에 다시 열어도 새 버전이 보여야 합니다.
    editor.loadSavedPersonScanVersions(for: big)
    await editor.waitForPersonScans()
    check(10, editor.personScanVersions.count == 7 && editor.recognizedPeople.count == 400)
    print("person scan load ok")
  }

  static func write(people: Int, versions: Int, thumbnail: Int, for media: URL) throws -> URL {
    var archive = PersonScanVersionArchive()
    for _ in 0..<versions {
      let found = (0..<people).map {
        RecognizedPerson(name: "인물 \($0)", colorHex: "#CCCCCC", thumbnailJPEGData: Data(count: thumbnail), appearances: [])
      }
      archive.appendVersion(
        recognitionMode: .face, sensitivity: 0.24, capturePadSeconds: 0.4, captureMinDuration: 0.8,
        captureBoundaryMode: .fixedTime, people: found)
    }
    let folder = MediaSidecarStore.directoryURL(for: media)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "person-scan-versions.json")
    try PersonScanVersionArchive.encode(archive).write(to: file)
    return file
  }

  static func check(_ code: Int32, _ ok: Bool) {
    if !ok { print("실패", code); exit(code) }
  }
}
