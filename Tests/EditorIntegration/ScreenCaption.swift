import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

private final class CheckApp: NSApplication {
  override var isActive: Bool { true }
}

private final class CheckWindow: NSWindow {
  override var isKeyWindow: Bool { true }
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// 글자가 나오는 영상을 만들어, 화면 글자가 보이는 동안만 번역 자막이 붙는지와 편집 화면이 기존 자막을 보여 주는지 봅니다.
/// 번역은 가짜 서버가 "KO:원문"으로 답합니다. SHOTS=폴더를 주면 화면 밖 창을 그림으로 남깁니다.
@main struct ScreenCaption {
  static let server = """
  import http.server, json
  class H(http.server.BaseHTTPRequestHandler):
      def log_message(self, *a): pass
      def reply(self, body):
          data = json.dumps(body).encode()
          self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
      def do_GET(self): self.reply({"data": [{"id": "fake"}]})
      def do_POST(self):
          body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
          rows = [l.split(": ", 1) for l in body["messages"][-1]["content"].splitlines() if l.split(": ", 1)[0].isdigit()]
          text = json.dumps({"translations": [{"i": int(i), "t": "KO:" + t} for i, t in rows]}, ensure_ascii=False)
          self.reply({"choices": [{"message": {"role": "assistant", "content": text}, "finish_reason": "stop"}]})
  s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
  print(s.server_address[1], flush=True)
  s.serve_forever()
  """

  @MainActor static func main() {
    setvbuf(stdout, nil, _IONBF, 0)
    let app = CheckApp.shared
    app.setActivationPolicy(.accessory)
    Task { do { try await run() } catch { print("FAIL", error); exit(1) } }
    app.run()
  }

  @MainActor static func run() async throws {
    let env = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home) else {
      print("FAIL 임시 홈(CFFIXED_USER_HOME)이 필요합니다. run.sh로 실행하세요"); exit(1)
    }
    let fm = FileManager.default, domain = ProcessInfo.processInfo.processName
    let folder = URL(filePath: "/private/tmp/vr-screen-" + UUID().uuidString, directoryHint: .isDirectory)
    let fake = Process(), pipe = Pipe()
    func finish(_ code: Int32) -> Never {
      if fake.isRunning { fake.terminate() }
      try? fm.removeItem(at: folder)
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    func until(_ seconds: Double = 10, _ done: () -> Bool) async throws { for _ in 0..<Int(seconds * 20) where !done() { try await Task.sleep(for: .milliseconds(50)) } }
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)

    // 0~3초 글자 없음, 3~7초와 7~12초에 서로 다른 글자
    var list = ""
    for (i, scene) in [("", 3), ("本日休業", 4), ("出口はこちら", 5)].enumerated() {
      let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 360, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
      NSColor(calibratedRed: 0.1, green: 0.2, blue: 0.35, alpha: 1).setFill()
      NSRect(x: 0, y: 0, width: 640, height: 360).fill()
      (scene.0 as NSString).draw(at: NSPoint(x: 150, y: 150), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 48), .foregroundColor: NSColor.white])
      NSGraphicsContext.restoreGraphicsState()
      try rep.representation(using: .png, properties: [:])!.write(to: folder.appending(path: "\(i).png"))
      list += "file '\(i).png'\nduration \(scene.1)\n"
    }
    try (list + "file '2.png'\n").write(to: folder.appending(path: "list.txt"), atomically: true, encoding: .utf8)
    let maker = Process()
    maker.executableURL = URL(filePath: "/usr/bin/env")
    maker.arguments = ["ffmpeg", "-v", "error", "-f", "concat", "-i", folder.appending(path: "list.txt").path, "-vf", "fps=24,tpad=stop_mode=clone:stop_duration=5", "-t", "12", "-pix_fmt", "yuv420p", folder.appending(path: "간판.mp4").path]
    try maker.run(); maker.waitUntilExit()
    let video = folder.appending(path: "간판.mp4").standardizedFileURL
    check(maker.terminationStatus == 0, "글자가 나오는 영상 준비")
    try "1\n00:00:01,000 --> 00:00:02,500\n먼저 뽑은 자막\n".write(to: folder.appending(path: "간판.srt"), atomically: true, encoding: .utf8)

    fake.executableURL = URL(filePath: "/usr/bin/python3")
    fake.arguments = ["-c", server]
    fake.standardOutput = pipe
    try fake.run()
    let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    UserDefaults.standard.set("customEndpoint", forKey: "aiEdit.llmMode")
    UserDefaults.standard.set("http://127.0.0.1:\(port)/v1", forKey: "aiEdit.customEndpoint")
    UserDefaults.standard.set("fake", forKey: "aiEdit.customModel")
    check(EditingLLMSettings.shared.preference.mode == .customEndpoint, "가짜 번역 서버만 씀")

    let model = AppModel(autoloadLastVideo: false), e = model.editor, job = e.screenCaptions
    let clip = VideoClipSegment(sourcePath: video.path, sourceDuration: 12, sourceStart: 2, sourceEnd: 12)
    e.project = VideoEditProject(clips: [clip])
    e.duration = 10

    // 이미 뽑아 둔 자막
    check(e.showsSubtitles, "재생 화면 자막은 처음부터 켜져 있음")
    e.didEnterScreen()
    try await until { e.project.totalCueCount > 0 }
    check(e.project.subtitleTracks.flatMap(\.cues).map(\.text) == ["먼저 뽑은 자막"], "자막이 없는 프로젝트는 뽑아 둔 자막을 찾아 넣음")
    e.currentTime = 0.2
    check(e.activeCuesAtPlayhead.map(\.cue.text) == ["먼저 뽑은 자막"], "재생 위치의 자막이 보임")
    e.showsSubtitles = false
    check(e.activeCuesAtPlayhead.isEmpty && e.project.subtitleTracks[0].isVisible, "끄면 화면에서만 사라지고 내보내기 설정은 그대로")
    e.showsSubtitles = true
    e.didEnterScreen()
    let speech = e.project.subtitleTracks[0]
    e.mutateProject { $0.subtitleTracks[0].cues = [] }
    e.didEnterScreen()
    try await Task.sleep(for: .seconds(1))
    check(e.project.totalCueCount == 0, "직접 지운 자막은 다시 넣지 않음")
    e.undo()
    check(e.project.subtitleTracks[0] == speech, "되돌리면 자막이 돌아옴")

    // 화면 글자
    func captions(_ name: String) -> [EditableSubtitleCue] { e.project.subtitleTracks.first { $0.name == name }?.cues ?? [] }
    func near(_ cue: EditableSubtitleCue?, _ start: Double, _ end: Double) -> Bool {
      cue.map { abs($0.startTime - start) <= 0.35 && abs($0.endTime - end) <= 0.35 } ?? false
    }
    job.sourceLanguage = "ja"
    job.scope = .allClips
    job.start(e, appModel: model)
    check(job.running && EditorJob.screenText.state(e).running, "작업 목록에 나타남")
    try await until(60) { !job.running }
    print("  ", job.status, job.error ?? "", captions("KO 화면 글자 번역").map { "\($0.startTime)-\($0.endTime) \($0.text)" })
    let made = captions("KO 화면 글자 번역")
    check(made.map(\.text) == ["KO:本日休業", "KO:出口はこちら"], "화면 글자를 읽고 번역함")
    check(near(made.first, 1, 5) && near(made.last, 5, 10), "글자가 보이는 동안만 자막이 뜸 (앞을 자른 클립)")
    check(e.project.subtitleTracks[0] == speech, "말 자막은 그대로")
    check(e.project.subtitleTracks.first { $0.name == "화면 글자 원문" }?.isVisible == false, "읽은 원문은 숨긴 트랙에 남김")

    // 지금 화면만 다시
    e.currentTime = 7
    job.scope = .current
    job.start(e, appModel: model)
    try await until(60) { !job.running }
    check(job.error == nil && captions("KO 화면 글자 번역").count == 2, "지금 화면만 다시 해도 겹쳐 쌓이지 않음")
    e.currentTime = 0.2
    job.start(e, appModel: model)
    try await until(60) { !job.running }
    check(job.error != nil && captions("KO 화면 글자 번역").count == 2, "글자가 없는 화면이면 알리고 자막은 그대로")

    job.scope = .allClips
    job.start(e, appModel: model)
    job.cancel()
    try await Task.sleep(for: .seconds(1))
    check(!job.running && captions("KO 화면 글자 번역").count == 2, "중지하면 바뀌지 않음")

    if let shots = env["SHOTS"] {
      func shot(_ name: String, _ root: some View, _ size: NSSize) async throws {
        let frame = NSRect(origin: NSPoint(x: -6000, y: -6000), size: size)
        let window = CheckWindow(contentRect: frame, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: root.environment(model).environment(ThemeManager.shared).environment(LocalizationManager.shared).environment(BatchProcessor.shared).environment(ShortcutSettings()))
        window.setFrame(frame, display: true)
        window.orderBack(nil)
        try await Task.sleep(for: .seconds(2))
        e.currentTime = 3
        try await Task.sleep(for: .seconds(1))
        if let content = window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
          content.cacheDisplay(in: content.bounds, to: rep)
          try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shots).appending(path: name + ".png"))
        }
        window.orderOut(nil)
      }
      job.sourceLanguage = "auto"
      try await shot("글자-설정", ScreenCaptionSheet().background(Color(nsColor: .windowBackgroundColor)), NSSize(width: 480, height: 460))
      model.playerMode = .editing
      try await shot("글자-편집", VideoEditorWorkspaceView(), NSSize(width: 1440, height: 900))
    }
    print("PASS ScreenCaption")
    finish(0)
  }
}
