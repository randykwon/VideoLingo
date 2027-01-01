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

/// 번역 모드에서 STT와 번역을 할 곳(원격·로컬)을 고르는 부분을 봅니다. 작업은 시작하지 않고 임시 홈의 DB만 씁니다.
/// SHOTS=폴더를 주면 화면 밖 창을 그림으로 남깁니다.
@main struct WorkPlace {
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
    let folder = URL(filePath: "/private/tmp/vr-place-" + UUID().uuidString, directoryHint: .isDirectory)
    let server = Process(), pipe = Pipe()
    func finish(_ code: Int32) -> Never {
      if server.isRunning { server.terminate() }
      try? fm.removeItem(at: folder)
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok, env["VERBOSE"] == nil { finish(1) } }
    func until(_ done: () -> Bool) async throws { for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(50)) } }
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try fm.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: folder.appending(path: "대화.mp4"))
    // 파일이 생긴 뒤라야 앱과 같은 경로(/private 없는)로 정리됩니다.
    let video = folder.appending(path: "대화.mp4").standardizedFileURL

    let model = AppModel(autoloadLastVideo: false), pool = RemoteWorkerPool.shared
    check(model.sttServer == .thisMac && model.translationServer == .thisMac, "처음에는 둘 다 로컬")
    model.playerMode = .translation
    model.isSimpleMode = false
    model.playLibraryVideo(video)
    try await until { model.mediaURL != nil }
    func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    func shot(_ name: String, _ root: some View, _ size: NSSize, scroll: CGFloat = 0) async throws {
      guard let shots = env["SHOTS"] else { return }
      let frame = NSRect(origin: NSPoint(x: -6000, y: -6000), size: size)
      let window = CheckWindow(contentRect: frame, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentViewController = NSHostingController(rootView: root.environment(model).environment(ThemeManager.shared).environment(LocalizationManager.shared).environment(BatchProcessor.shared).environment(ShortcutSettings()))
      window.setFrame(frame, display: true)
      window.orderBack(nil)
      try await Task.sleep(for: .seconds(2))
      if scroll > 0, let content = window.contentView {
        for case let view as NSScrollView in views(in: content) {
          view.contentView.scroll(to: NSPoint(x: 0, y: scroll))
          view.reflectScrolledClipView(view.contentView)
        }
        try await Task.sleep(for: .seconds(1))
      }
      if let content = window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
        content.cacheDisplay(in: content.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shots).appending(path: name + ".png"))
      }
      window.orderOut(nil)
    }
    try await shot("1-로컬", ContentView(), NSSize(width: 1500, height: 1000))
    model.sttServer = .remote
    check(model.sttReadinessWarning?.contains("워커") == true && model.translationReadinessWarning == nil, "워커가 없으면 까닭을 알리고, 번역은 그대로 로컬")
    check(model.localSTTReadinessWarning != model.sttReadinessWarning, "모델 관리에는 이 Mac의 준비 상태만 보임")
    try await shot("2-워커 없음", ContentView(), NSSize(width: 1500, height: 1000))
    model.startOrResume()
    try await until { model.errorMessage != nil }
    check(model.errorMessage?.contains("워커") == true && model.snapshot == nil, "워커가 없으면 시작하지 않음")
    model.errorMessage = nil

    server.executableURL = URL(filePath: "/usr/bin/python3")
    server.arguments = ["-c", """
      import http.server, json
      class H(http.server.BaseHTTPRequestHandler):
          def log_message(self, *a): pass
          def do_GET(self):
              data = json.dumps({"status": "ok", "version": "test", "accelerator": "metal", "defaults": {"stt_model": "large-v3-turbo", "llm_model": "Qwen3-8B"},
                                 "effective_performance": {"stt_concurrency": 2, "llm_concurrency": 3}, "runtime": {}}).encode()
              self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
      s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
      print(s.server_address[1], flush=True)
      s.serve_forever()
      """]
    server.standardOutput = pipe
    try server.run()
    let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    try pool.add(name: "거실", address: "http://127.0.0.1:\(port)", token: "", usesAuthentication: false)
    check(model.sttReadinessWarning == nil && pool.aiWorkers(for: .stt).isEmpty, "확인하는 동안에는 경고하지 않음")
    await WorkServer.prepare()
    let stt = pool.aiWorkers(for: .stt), llm = pool.aiWorkers(for: .translation)
    check(stt.map(\.slots) == [2] && stt.first?.model == "large-v3-turbo", "받아쓰기를 맡을 워커와 자리 수를 앎")
    check(llm.map(\.slots) == [3] && llm.first?.model == "Qwen3-8B" && llm.first?.chat != nil, "번역을 맡을 워커와 모델을 앎")
    pool.setTranslates(false, for: pool.workers[0].id)
    check(pool.aiWorkers(for: .translation).isEmpty && !pool.aiWorkers(for: .stt).isEmpty, "번역을 끈 워커에는 받아쓰기만 맡김")
    pool.setTranslates(true, for: pool.workers[0].id)
    model.translationServer = .remote
    check(model.sttReadinessWarning == nil && model.translationReadinessWarning == nil && model.advancedSettingsSummary.contains("분산 워커"), "둘 다 원격으로 고름")
    let again = AppModel(autoloadLastVideo: false)
    check(again.sttServer == .remote && again.translationServer == .remote, "고른 곳을 기억함")
    again.translationServer = .thisMac
    check(model.translationServer == .thisMac, "다른 창에도 바로 적용됨")
    model.translationServer = .remote
    try await shot("3-원격", ContentView(), NSSize(width: 1500, height: 1000))
    // 낮은 창에서 작업 중일 때도 카드가 아래 목록과 겹치지 않습니다.
    let busy = UUID()
    model.transcript = [TranscriptSegment(jobID: busy, chunkIndex: 0, startTime: 0, endTime: 5, text: "안녕하세요.")]
    model.snapshot = JobSnapshot(id: busy, status: .translating, progress: 0.5, message: "번역 1/3 · 분산 워커")
    try await shot("5-낮은 창", ContentView(), NSSize(width: 1100, height: 732))
    try await shot("6-낮은 창 아래", ContentView(), NSSize(width: 1100, height: 732), scroll: 400)
    UserDefaults.standard.set(true, forKey: "simpleSidebar")
    try await shot("7-낮은 창 심플", ContentView(), NSSize(width: 1100, height: 680))
    model.snapshot = nil
    model.transcript = []
    try await shot("4-심플", ContentView(), NSSize(width: 1500, height: 1000))
    print("PASS WorkPlace")
    finish(0)
  }
}
