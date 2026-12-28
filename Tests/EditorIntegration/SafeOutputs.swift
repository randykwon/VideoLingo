import Foundation
import VideoLingoCore

@testable import VAutoLang

/// 내보내기가 실패하거나 취소되면 저장할 자리에 있던 파일이 그대로 남는지, 오류를 쏟아 내는 FFmpeg에 멈추지 않는지 봅니다.
@main struct Check {
  static func main() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    let fm = FileManager.default
    let source = URL(filePath: CommandLine.arguments[1])
    let tmp = source.deletingLastPathComponent().appending(path: "safe-outputs", directoryHint: .isDirectory)
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    // SAFE_OUTPUT_DIR로 exFAT 같은 다른 디스크에서도 볼 수 있습니다.
    let dir = ProcessInfo.processInfo.environment["SAFE_OUTPUT_DIR"].map { URL(filePath: $0, directoryHint: .isDirectory) } ?? tmp
    let old = Data("이미 있던 파일".utf8)
    func fail(_ n: Int32, _ why: String) -> Never { print("FAIL", n, why); exit(n) }
    func hidden() -> [String] { ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(".") && $0.hasSuffix(".mp4") && !$0.hasPrefix("._") } }
    func project(_ url: URL, _ mode: VideoEditExportMode, length: Double = 2) -> VideoEditProject {
      var p = VideoEditProject(clips: [VideoClipSegment(sourcePath: url.path, displayName: "a", sourceDuration: 12, sourceStart: 0, sourceEnd: length)])
      p.exportOptions.mode = mode
      return p
    }
    let broken = tmp.appending(path: "broken.mp4")
    try Data(repeating: 7, count: 50_000).write(to: broken)
    var n: Int32 = 0
    for mode in [VideoEditExportMode.burnInMP4, .softSubtitleMP4, .losslessCopyMP4] {
      n += 10
      let out = dir.appending(path: "out-\(mode.rawValue).mp4")
      try old.write(to: out)
      do { _ = try await VideoEditExporter().export(project: project(broken, mode), to: out) { _, _ in }; fail(n, "손상된 영상이 성공함") } catch {}
      if try Data(contentsOf: out) != old { fail(n + 1, "\(mode) 실패 뒤 기존 파일이 바뀜") }
      let exporter = VideoEditExporter()
      let job = Task { try await exporter.export(project: project(source, mode, length: 12), to: out) { _, _ in } }
      try await Task.sleep(for: .milliseconds(20))
      job.cancel(); await exporter.cancel()
      if (try? await job.value) == nil, try Data(contentsOf: out) != old { fail(n + 2, "\(mode) 취소 뒤 기존 파일이 바뀜") }
      try old.write(to: out)
      let done = try await VideoEditExporter().export(project: project(source, mode), to: out) { _, _ in }
      let size = try fm.attributesOfItem(atPath: done.path)[.size] as! Int
      if done != out || size < 2000 { fail(n + 3, "\(mode) 결과가 이상함 \(size)") }
      if !hidden().isEmpty { fail(n + 4, "임시 파일이 남음 \(hidden())") }
      print("ok", mode, size)
    }
    let master = dir.appending(path: "master.mp4")
    try old.write(to: master)
    var delivery = project(broken, .burnInMP4)
    delivery.exportOptions.broadcast.isEnabled = true
    delivery.exportOptions.broadcast.format = .h264High
    do { _ = try await VideoEditExporter().export(project: delivery, to: master) { _, _ in }; fail(40, "손상된 영상이 성공함") } catch {}
    if try Data(contentsOf: master) != old { fail(41, "방송 납품 실패 뒤 기존 파일이 바뀜") }
    delivery.clips = project(source, .burnInMP4).clips
    _ = try await VideoEditExporter().export(project: delivery, to: master) { _, _ in }
    if try Data(contentsOf: master).count < 2000 || !hidden().isEmpty { fail(42, "방송 납품 결과가 이상함 \(hidden())") }
    print("ok 방송 납품")
    // 원본 위에는 저장하지 않습니다. 이름의 대소문자만 달라도 같은 파일입니다.
    let own = dir.appending(path: "own.mp4")
    try? fm.removeItem(at: own)
    try fm.copyItem(at: source, to: own)
    let before = try Data(contentsOf: own)
    for name in ["own.mp4", "OWN.mp4"] {
      do { _ = try await VideoEditExporter().export(project: project(own, .burnInMP4), to: dir.appending(path: name)) { _, _ in }; fail(50, "원본 위에 저장함") } catch {}
    }
    if try Data(contentsOf: own) != before { fail(51, "원본이 바뀜") }
    print("ok 원본 보호")
    let start = Date()
    let noisy = Task {
      try await EditorProxyManager.runFFmpegWithProgress(executable: URL(filePath: "/bin/sh"),
        arguments: ["-c", "head -c 400000 /dev/zero | tr '\\0' x >&2; echo last-line >&2; exit 3"], totalDuration: 1, onProgress: nil)
    }
    let watchdog = Task { try await Task.sleep(for: .seconds(15)); fail(60, "오류가 많은 FFmpeg에서 멈춤") }
    do { try await noisy.value; fail(61, "실패를 놓침") } catch {
      watchdog.cancel()
      if !error.localizedDescription.contains("last-line") { fail(62, "마지막 오류가 없음") }
    }
    print("ok 오류 출력", Date().timeIntervalSince(start))
  }
}
