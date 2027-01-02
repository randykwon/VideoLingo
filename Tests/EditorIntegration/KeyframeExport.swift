import AppKit
import VideoLingoCore

@testable import VAutoLang

/// 키프레임이 아주 많은 클립을 통째로, 또 하이라이트로 잘라 실제로 내보내고 확대가 제때 보이는지 봅니다.
/// PROJECT=edit-project.json 을 주면 그 프로젝트(읽기만 함)의 두 구간도 내보냅니다.
@main struct KeyframeExport {
  @MainActor static func main() async {
    do { try await run() } catch { print("FAIL", error); exit(1) }
  }

  @MainActor static func run() async throws {
    var failed = false
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failed = true } }
    guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"].map(URL.applicationSupportDirectory.path.hasPrefix) == true
    else { print("FAIL 임시 홈이 필요합니다. run.sh로 실행하세요"); exit(1) }
    let source = URL(filePath: CommandLine.arguments[1]), folder = source.deletingLastPathComponent()
    let editor = VideoEditorModel()

    func export(_ project: VideoEditProject, _ name: String) async throws -> URL? {
      let file = folder.appending(path: name)
      editor.startExport(to: file, draft: project)
      while editor.isExporting { try await Task.sleep(for: .milliseconds(100)) }
      if let problem = editor.errorMessage { print("  오류:", problem.prefix(1500)) }
      return editor.lastExportedURL
    }
    /// 그 시각 화면의 평균 밝기입니다. 가운데 흰 상자가 두 배로 커지면 약 네 배가 됩니다.
    func light(_ file: URL, _ time: Double) throws -> Double {
      let process = Process(), pipe = Pipe()
      process.executableURL = URL(filePath: "/opt/homebrew/bin/ffmpeg")
      process.arguments = ["-v", "error", "-ss", "\(time)", "-i", file.path, "-frames:v", "1", "-vf", "scale=160:90,format=gray", "-f", "rawvideo", "-"]
      process.standardOutput = pipe
      try process.run()
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      return data.isEmpty ? -1 : Double(data.reduce(0) { $0 + max(0, Int($1) - 16) }) / Double(data.count)
    }

    // 1초마다 0.5초 동안 두 배로 커집니다(모두 240개).
    var clip = VideoClipSegment(sourcePath: source.path, sourceDuration: 60)
    clip.keyframes = (0..<60).flatMap { second in
      [(0.2, 1.0, KeyframeEasing.linear), (0.3, 2.0, .easeInOut), (0.8, 2.0, .linear), (0.9, 1.0, .easeInOut)]
        .map { .init(normalizedTime: (Double(second) + $0.0) / 60, scale: $0.1, easing: $0.2) }
    }
    let project = VideoEditProject(clips: [clip])
    for (name, draft, length) in [
      ("통째로", project, 60.0), ("하이라이트", HighlightReel.project([10..<20, 40..<48], of: project), 18.0),
    ] {
      guard let file = try await export(draft, "out-\(Int(length)).mp4") else { check(false, "\(name): 내보냄"); continue }
      let small = try [2.05, length - 2.95].map { try light(file, $0) }, big = try [2.55, length - 2.45].map { try light(file, $0) }
      check(small.allSatisfy { $0 > 1 } && zip(small, big).allSatisfy { $1 / $0 > 3 && $1 / $0 < 5 },
        "\(name): 키프레임 \(draft.clips.map(\.keyframes.count))개, 확대가 제때 보임 \(small.map { Int($0) }) → \(big.map { Int($0) })")
    }

    if let path = ProcessInfo.processInfo.environment["PROJECT"] {
      let data = try Data(contentsOf: URL(filePath: path))
      let real = try JSONDecoder().decode(VideoEditProject.self, from: data)
      let reel = HighlightReel.project([700..<712, 5000..<5012], of: real)
      let file = try await export(reel, "real.mp4")
      check(file != nil, "실제 프로젝트: 키프레임 \(real.clips.map(\.keyframes.count)) → \(reel.clips.map(\.keyframes.count))개, 내보냄")
    }
    exit(failed ? 1 : 0)
  }
}
