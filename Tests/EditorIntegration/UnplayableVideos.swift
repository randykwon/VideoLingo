import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 고장 난 영상만 찾고, 고른 것만 지우는지 봅니다. 영상은 임시 폴더에 새로 만듭니다.
@main struct UnplayableVideos {
  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home)
    else { print("FAIL run.sh로 실행하세요"); exit(1) }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { exit(1) } }
    let folder = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory).standardizedFileURL
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    func at(_ name: String) -> URL { folder.appending(path: name) }
    func make(_ name: String, _ arguments: [String]) throws {
      let p = Process()
      p.executableURL = FFmpegToolLocator.executable(named: "ffmpeg")
      p.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=duration=60:size=320x180:rate=15",
                     "-f", "lavfi", "-i", "sine=duration=60"] + arguments + [at(name).path]
      try p.run(); p.waitUntilExit()
    }
    func cut(_ from: String, _ to: String, _ part: Double) throws {
      let data = try Data(contentsOf: at(from))
      try data.prefix(Int(Double(data.count) * part)).write(to: at(to))
    }
    try make("good.mp4", ["-c:v", "libx264", "-c:a", "aac", "-movflags", "+faststart"])
    try make("late-index.mp4", ["-c:v", "libx264", "-c:a", "aac"])
    try make("good-vp9.webm", ["-c:v", "libvpx", "-c:a", "libopus", "-deadline", "realtime"])
    try make("good-old.avi", ["-c:v", "mpeg4", "-c:a", "libmp3lame"])
    try make("sound-only.mp4", ["-map", "1:a", "-c:a", "aac"])
    try cut("late-index.mp4", "no-index.mp4", 0.6)
    try cut("good.mp4", "cut.mp4", 0.5)
    try make("whole.mkv", ["-c:v", "libx264", "-c:a", "aac"])
    try cut("whole.mkv", "cut.mkv", 0.5)
    try Data().write(to: at("empty.mp4"))
    try Data("영상이 아닙니다".utf8).write(to: at("text.mp4"))
    try Data(contentsOf: at("no-index.mp4")).write(to: at("downloading.mp4"))
    try Data(contentsOf: at("no-index.mp4")).write(to: at("locked.mp4"))
    let old = Date.now.addingTimeInterval(-3600)
    for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name != "downloading.mp4" {
      try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: at(name).path)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: at("locked.mp4").path)
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path) + ["missing.mp4"]

    let finder = UnplayableVideoFinder.shared
    func scan() async throws -> Double {
      let start = Date.now
      finder.start(names.map(at))
      while finder.isScanning { try await Task.sleep(for: .milliseconds(20)) }
      return Date.now.timeIntervalSince(start)
    }
    let first = try await scan()
    let got = Dictionary(uniqueKeysWithValues: finder.found.map { ($0.url.lastPathComponent, $0.defect) })
    print("찾음", got.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.rawValue)" })
    print("건너뜀", finder.skipped.map { "\($0.url.lastPathComponent): \($0.reason)" })
    check(got == ["empty.mp4": .empty, "text.mp4": .unreadable, "no-index.mp4": .unreadable, "cut.mp4": .partial, "cut.mkv": .partial], "고장 난 영상만 찾음")
    check(Set(finder.skipped.map(\.url.lastPathComponent)) == ["downloading.mp4", "missing.mp4", "locked.mp4"], "받는 중·없는 파일·못 읽는 파일은 고장으로 보지 않음")
    check(finder.selection.isEmpty, "처음에는 아무것도 고르지 않음")
    let second = try await scan()
    check(finder.found.count == 5 && second < first / 3, String(format: "다시 검사하면 바뀌지 않은 영상은 바로 넘어감 (%.1f초 → %.2f초)", first, second))

    if let shots = env["SHOT"] {
      finder.selection = Set(finder.found.prefix(2).map(\.id))
      let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 760, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.appearance = NSAppearance(named: .darkAqua)
      window.contentView = NSHostingView(rootView: UnplayableVideosView().environment(\.locale, Locale(identifier: "ko")))
      window.orderBack(nil)
      try await Task.sleep(for: .seconds(1))
      let view = window.contentView!
      if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shots).appending(path: "unplayable.png"))
      }
      window.close()
    }

    // 확인한 뒤 바뀐 파일은 지우지 않습니다.
    let changed = finder.found.first { $0.url == at("text.mp4") }!, gone = finder.found.first { $0.url == at("empty.mp4") }!
    try Data("새로 받은 내용".utf8).write(to: changed.url)
    await finder.trash([changed, gone])
    print("결과:", finder.message)
    check(FileManager.default.fileExists(atPath: changed.url.path), "바뀐 파일은 그대로 둠")
    check(!FileManager.default.fileExists(atPath: gone.url.path) && !finder.found.contains { $0.id == gone.id }, "고른 영상만 휴지통으로 옮김")
    check(names.filter { FileManager.default.fileExists(atPath: at($0).path) }.count == names.count - 2, "나머지 파일은 모두 그대로")

    finder.start(names.map(at))
    finder.stop()
    while finder.isScanning { try await Task.sleep(for: .milliseconds(20)) }
    check(!finder.message.isEmpty, "검사를 멈출 수 있음: \(finder.message)")
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: at("locked.mp4").path)
    print("PASS UnplayableVideos")
    exit(0)
  }
}
