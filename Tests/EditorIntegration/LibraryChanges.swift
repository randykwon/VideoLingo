import SwiftUI
import VideoLingoCore

@testable import VAutoLang

@main struct Check {
  @MainActor static func main() async throws {
    let fm = FileManager.default
    let tmp = URL(
      filePath: "/private/tmp/vr-library-" + UUID().uuidString, directoryHint: .isDirectory)
    let root = tmp.appending(path: "videos", directoryHint: .isDirectory)
    let sub = root.appending(path: "sub", directoryHint: .isDirectory)
    let file = tmp.appending(path: "cache.plist")
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    let a = root.appending(path: "첫 영상.mp4")
    let b = sub.appending(path: "two.mov")
    let c = sub.appending(path: "three.mkv")
    try Data([1]).write(to: a)
    try Data([1, 2]).write(to: b)
    func wait(_ l: MediaLibrary, _ n: Int, _ test: () -> Bool) async throws {
      for _ in 0..<95 where !test() { try await Task.sleep(for: .milliseconds(90)) }
      print("check", n, l.statusMessage, l.items.map { $0.id + " " + String($0.size) })
      if !test() { exit(Int32(n)) }
    }
    let first = MediaLibrary(indexing: [root], cacheFile: file)
    try await wait(first, 1) { !first.isScanning && first.items.count == 2 }
    first.cancelScan()
    try fm.removeItem(at: a)
    try Data([1, 2, 3]).write(to: c)
    let l = MediaLibrary(indexing: [root], cacheFile: file)
    defer { l.cancelScan() }
    try await wait(l, 2) { !l.isScanning && l.items.contains { $0.size == 1 } }
    try await wait(l, 3) { l.items.count == 2 && l.items.contains { $0.size == 3 } }
    try Data([1, 2, 3, 4]).write(to: b)
    try await wait(l, 4) { l.items.contains { $0.size == 4 } }
    try fm.moveItem(at: c, to: a)
    try await wait(l, 5) { l.items.count == 2 && l.items.contains { $0.title == "첫 영상" } }
    try fm.removeItem(at: sub)
    try await wait(l, 6) { l.items.count == 1 && l.items[0].title == "첫 영상" }
    let sidecar = try MediaSidecarStore(
      mediaURL: a, jobID: UUID(), sttModel: "test", sourceLanguage: "ko")
    try sidecar.saveTranscripts([])
    try await wait(l, 8) { l.items.first?.hasResults == true }
    try fm.removeItem(at: sidecar.directoryURL)
    try await wait(l, 9) { l.items.first?.hasResults == false }
    l.cancelScan()
    try Data([0]).write(to: file)
    let repaired = MediaLibrary(indexing: [root], cacheFile: file)
    try await wait(repaired, 7) { !repaired.isScanning && repaired.items.count == 1 }
    repaired.cancelScan()
    // 예전 앱이 저장한 목록에는 날짜와 버전이 없습니다. 먼저 보여준 뒤 다시 읽어 채웁니다.
    var saved = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as! [String: Any]
    saved["fields"] = nil
    saved["items"] = (saved["items"] as! [[String: Any]]).map { $0.filter { $0.key != "addedAt" && $0.key != "createdAt" } }
    try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0).write(to: file)
    let upgraded = MediaLibrary(indexing: [root], cacheFile: file)
    try await wait(upgraded, 10) { upgraded.items.count == 1 && upgraded.items[0].createdAt == nil }
    try await wait(upgraded, 11) { upgraded.items.first?.createdAt != nil }
    upgraded.cancelScan()
  }
}
