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

/// 더빙 버튼을 쓸 수 있는 때, 만들 곳 선택, 만든 영상 찾기를 봅니다. 음성은 만들지 않고 임시 홈의 DB만 씁니다.
/// SHOTS=폴더를 주면 화면 밖 창을 그림으로 남깁니다.
@main struct Dubbing {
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
    let folder = URL(filePath: "/private/tmp/vr-dub-" + UUID().uuidString, directoryHint: .isDirectory)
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

    let paths = try AppPaths(), job = UUID(), store = try JobStore(url: paths.database)
    try store.createJob(id: job, mediaURL: video, options: ProcessingOptions(sourceLanguage: "en"))
    let segment = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 0, endTime: 4, text: "Hello.", language: "en")
    let model = AppModel(autoloadLastVideo: false)
    check(model.dubbingServer == .remote && !model.canDub, "처음에는 원격이고, 영상이 없으면 못 누름")
    let ko = TranslationSegment(transcriptID: segment.id, jobID: job, targetLanguage: "ko", modelID: model.translationModel, text: "안녕하세요.")
    try store.saveSpeakerResolvedResults(transcripts: [segment], translations: [ko], snapshot: JobSnapshot(id: job, status: .completed, progress: 1))
    model.playerMode = .translation
    model.isSimpleMode = false
    model.playLibraryVideo(video)
    try await until { !model.translations.isEmpty }
    check(model.canDub && !model.isDubbing, "번역이 있으면 누를 수 있음")
    check(!model.synthesizeSpeech, "더빙해도 '번역 음성 MP4 생성' 설정은 그대로")

    check(model.dubbedVideoURL == nil, "만들기 전에는 볼 영상이 없음")
    let made = paths.workspace(for: job).appending(path: "dubbed-ko.mp4")
    try fm.createDirectory(at: made.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.copyItem(at: video, to: made)
    check(model.dubbedVideoURL?.path == made.path, "만든 영상을 찾음")
    model.snapshot = JobSnapshot(id: job, status: .synthesizing, message: "")
    check(!model.canDub && model.dubbedVideoURL == nil, "만드는 중에는 다시 누를 수 없음")
    model.snapshot = JobSnapshot(id: job, status: .completed, progress: 1)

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
    // 저장된 서버만 있고 아직 확인하지 않은 상태(앱을 막 켠 때)입니다. 가짜 서버라 음성은 만들지 않습니다.
    server.executableURL = URL(filePath: "/usr/bin/python3")
    server.arguments = ["-c", """
      import http.server, json
      class H(http.server.BaseHTTPRequestHandler):
          def log_message(self, *a): pass
          def do_GET(self):
              data = json.dumps({"status": "ok", "version": "test", "effective_performance": {"stt_concurrency": 1, "llm_concurrency": 1}, "runtime": {"tts": {}}}).encode()
              self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
      s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
      print(s.server_address[1], flush=True)
      s.serve_forever()
      """]
    server.standardOutput = pipe
    try server.run()
    let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let pool = RemoteWorkerPool.shared
    check(!pool.isCheckingServers, "서버가 없으면 확인 중이 아님")
    try pool.add(name: "거실", address: "http://127.0.0.1:\(port)", token: "", usesAuthentication: false)
    check(pool.isCheckingServers && DubbingServer.workers().isEmpty, "막 켰을 때는 아직 모름")
    let panel = NSWindow(contentViewController: NSHostingController(rootView: DubbingControls().environment(model)))
    panel.isReleasedWhenClosed = false
    panel.setFrameOrigin(NSPoint(x: -6000, y: -6000))
    panel.orderBack(nil)
    try await until { !DubbingServer.workers().isEmpty }
    panel.orderOut(nil)
    let ready = DubbingServer.workers().map(\.name) == ["거실"] && !pool.isCheckingServers
    check(ready, "더빙 버튼이 보이면 서버를 스스로 확인함")
    try await shot("1-원격", ContentView(), NSSize(width: 1500, height: 1000))
    model.dubbingServer = .thisMac
    check(DubbingServer.chosen == .thisMac && DubbingServer.workers().isEmpty, "로컬을 고르면 서버에 맡기지 않음")
    check(AppModel(autoloadLastVideo: false).dubbingServer == .thisMac, "고른 곳을 기억함")
    try await shot("2-로컬", ContentView(), NSSize(width: 1500, height: 1000))
    UserDefaults.standard.set(true, forKey: "simpleSidebar")
    try await shot("3-심플", ContentView(), NSSize(width: 1500, height: 1000))
    // 번역 중에는 진행률·내보내기 줄이 늘어납니다. 창이 낮아도 위쪽 탭이 창 밖으로 밀리면 안 됩니다.
    model.snapshot = JobSnapshot(id: job, status: .refining, progress: 1, message: "기존 STT 유지 · 1/43 개선 후보 비교 중")
    UserDefaults.standard.set("remote", forKey: "dubbingServer")
    for (simple, mpv) in [(false, false), (true, false), (false, true)] {
      if mpv {
        guard MPVLibrary.isAvailable else { continue }
        model.setMPVEngineEnabled(true)
        try await until { model.isUsingMPVEngine }
        check(model.isUsingMPVEngine, "리얼 코덱(mpv)으로 바꿈")
      }
      for (height, sidebar) in [(949.0, 560.0), (949, 300), (680, 300)] {
        UserDefaults.standard.set(simple, forKey: "simpleSidebar")
        let frame = NSRect(x: -6000, y: -6000, width: sidebar > 500 ? 2092 : 1440, height: height)
        let window = CheckWindow(contentRect: frame, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: ContentView().environment(model).environment(ThemeManager.shared).environment(LocalizationManager.shared).environment(BatchProcessor.shared).environment(ShortcutSettings()))
        host.sizingOptions = []
        window.contentViewController = host
        window.setFrame(frame, display: true)
        window.orderBack(nil)
        try await Task.sleep(for: .seconds(1))
        let splits = window.contentView.map { views(in: $0) }?.compactMap { $0 as? NSSplitView } ?? []
        splits.first { $0.isVertical }?.setPosition(sidebar, ofDividerAt: 0)
        if mpv {
          // 편집 화면은 다녀온 뒤에도 뒤에 숨겨 둡니다. 그 높이가 번역 화면을 밀면 안 됩니다.
          model.playerMode = .editing
          try await Task.sleep(for: .seconds(1.5))
          model.playerMode = .translation
        }
        try await Task.sleep(for: .seconds(1))
        if env["VERBOSE"] != nil { splits.forEach { print("  ", $0.isVertical ? "좌우" : "위아래", $0.frame.size, $0.arrangedSubviews.map(\.frame.size)) } }
        // 왼쪽 사이드바에서 맨 위에 있는 세 칸짜리 버튼이 모드 탭입니다.
        let places = window.contentView.map { views(in: $0) }?.compactMap { $0 as? NSSegmentedControl }.filter { $0.segmentCount == 3 }.map { $0.convert($0.bounds, to: nil) } ?? []
        let top = places.filter { $0.minX < 60 }.map { window.frame.height - $0.maxY }.min() ?? -999
        window.orderOut(nil)
        check(window.frame.height == height && top >= 30 && top < 120, "높이 \(Int(height))\(simple ? " 심플" : "")\(mpv ? " mpv·편집 다녀온 뒤" : "")·사이드바 \(Int(sidebar))에서 탭이 창 안에 있음 (위에서 \(Int(top)))")
      }
    }
    check(!model.canChangeSettings, "번역 작업 중에는 받아쓰기·번역 설정을 잠금")
    // 모델 파일은 뒤에서만 확인해야 합니다. 화면이 디스크를 직접 보면 느린 드라이브에서 앱이 멈춥니다.
    let installer = CohereSTTInstaller.shared
    model.sttEngine = .cohere
    installer.refresh()
    try await until { installer.isInstalled != nil }
    check(installer.isInstalled == false && model.sttReadinessWarning != nil, "모델이 없으면 알림")
    let weights = installer.folder!
    try fm.createDirectory(at: weights, withIntermediateDirectories: true)
    for name in CohereSTTModel.files { fm.createFile(atPath: weights.appending(path: name).path, contents: Data()) }
    let handle = try FileHandle(forWritingTo: weights.appending(path: CohereSTTModel.weightsFile))
    try handle.truncate(atOffset: UInt64(CohereSTTModel.weightsBytes))
    try handle.close()
    check(CohereSTTModel.isInstalled(at: weights) && model.sttReadinessWarning != nil, "화면은 디스크를 직접 보지 않음")
    installer.refresh()
    try await until { installer.isInstalled == true }
    check(model.sttReadinessWarning == nil && installer.state == .installed, "뒤에서 확인하면 화면에 반영")

    model.setMPVEngineEnabled(false)
    UserDefaults.standard.set(false, forKey: "simpleSidebar")
    // 더빙하는 척만 합니다. 실제 음성은 만들지 않습니다.
    func bar() async throws -> CGFloat {
      let host = NSHostingView(rootView: DubbingStatusBar().environment(model).frame(width: 900))
      try await Task.sleep(for: .milliseconds(200))
      return host.fittingSize.height
    }
    var height = try await bar()
    check(!model.isDubbing && height == 0, "번역 작업 중에는 더빙 막대가 없음")
    model.pretendDubbing(JobSnapshot(id: job, status: .synthesizing, progress: 0.42, message: "ko 번역 음성 18/38 · 거실"))
    height = try await bar()
    check(model.canChangeSettings && !model.canMutateStorage, "더빙 중에는 설정을 바꿀 수 있고, 삭제·재생성은 막음")
    check(model.isDubbing && !model.isStoppingDubbing && height > 30, "더빙 중에는 막대가 나옴 (높이 \(Int(height)))")
    for (name, mode) in [("4-막대-번역", PlayerWorkspaceMode.translation), ("5-막대-감상", .viewing), ("6-막대-편집", .editing)] {
      model.playerMode = mode
      try await shot(name, ContentView(), NSSize(width: 1500, height: 900))
    }
    model.playerMode = .translation
    model.snapshot = JobSnapshot(id: job, status: .completed, progress: 1)
    height = try await bar()
    check(height == 0, "끝나면 막대가 사라짐")
    print("PASS Dubbing")
    finish(0)
  }
}
