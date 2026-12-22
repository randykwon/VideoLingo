import Foundation
import Testing
@testable import VideoLingoCore

private func folder(_ name: String) throws -> URL {
    let url = URL.temporaryDirectory.appending(path: "modelmove-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url.appending(path: "custom"), withIntermediateDirectories: true)
    return url
}
private func has(_ root: URL, _ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appending(path: path).path) }

@Test func modelFolderMovesEverythingAndLeavesALink() throws {
    let old = try folder("old"), new = try folder("new")
    defer { for url in [old, new] { try? FileManager.default.removeItem(at: url) } }
    let big = Data((0..<20_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    try big.write(to: old.appending(path: "a.gguf"))
    try Data("abc".utf8).write(to: old.appending(path: "a.verified"))
    try Data("bin".utf8).write(to: old.appending(path: "custom/b.bin"))
    try Data().write(to: old.appending(path: ".DS_Store"))
    let items = ModelFolderMove.items(in: old)
    #expect(items.map(\.path) == ["a.gguf", "custom/b.bin", "a.verified"])
    #expect(ModelFolderMove.problem(from: old, to: new) == nil)
    var last = 0.0
    try ModelFolderMove.copy(items, from: old, to: new) { #expect($0 >= last); last = $0 }
    #expect(last > 0.99 && has(old, "a.gguf"))
    #expect(try Data(contentsOf: new.appending(path: "a.gguf")) == big)
    ModelFolderMove.removeOriginals(items, from: old, copiedTo: new)
    #expect(!has(old, "a.gguf") && ModelFolderMove.link(old, to: new) && ModelFolderMove.isLink(old))
    // 옛 위치를 보는 앱도 같은 파일을 찾습니다.
    #expect(has(old, "a.gguf") && ModelFolderMove.items(in: old) == items)
    #expect(ModelFolderMove.problem(from: new, to: old) != nil)
}

@Test func failedModelMoveKeepsOriginals() throws {
    let old = try folder("old"), new = try folder("new")
    defer { for url in [old, new] { try? FileManager.default.removeItem(at: url) } }
    try Data(repeating: 7, count: 9_000_000).write(to: old.appending(path: "a.gguf"))
    try Data(repeating: 1, count: 100).write(to: old.appending(path: "z.gguf"))
    try Data(repeating: 2, count: 100).write(to: new.appending(path: "z.gguf"))
    let items = ModelFolderMove.items(in: old)
    #expect(throws: (any Error).self) { try ModelFolderMove.copy(items, from: old, to: new) }
    // 다른 내용의 파일은 덮어쓰지 않고, 이번에 만든 것만 거둡니다.
    #expect(try Data(contentsOf: new.appending(path: "z.gguf")) == Data(repeating: 2, count: 100))
    #expect(!has(new, "a.gguf") && !has(new, "a.gguf.moving") && has(old, "a.gguf"))
    #expect(throws: CancellationError.self) { try ModelFolderMove.copy(Array(items.prefix(1)), from: old, to: new, cancelled: { true }) }
    #expect(!has(new, "a.gguf") && !has(new, "a.gguf.moving"))
    #expect(ModelFolderMove.problem(from: old, to: old.appending(path: "custom")) != nil)
    #expect(ModelFolderMove.problem(from: old, to: URL(filePath: "/Volumes/없는드라이브/models")) != nil)
    try Data("메모".utf8).write(to: old.appending(path: "읽어보기.txt"))
    #expect(!ModelFolderMove.link(old, to: new) && has(old, "읽어보기.txt"))
}
