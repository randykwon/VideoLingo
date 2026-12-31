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

/// 저장된 자막을 열어 화자 이름 바꾸기, 줄 고치기, 실행 취소가 모든 번역과 옆 파일까지 남는지 봅니다. 임시 홈의 DB만 씁니다.
/// SHOTS=폴더를 주면 화면 밖 창을 그림으로 남깁니다.
@main struct SpeakerEdit {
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
    let folder = URL(filePath: "/private/tmp/vr-speaker-" + UUID().uuidString, directoryHint: .isDirectory)
    func finish(_ code: Int32) -> Never {
      try? fm.removeItem(at: folder)
      UserDefaults.standard.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    func until(_ done: () -> Bool) async throws { for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(50)) } }
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try fm.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: folder.appending(path: "대화.mp4"))
    // 파일이 생긴 뒤라야 앱과 같은 경로(/private 없는)로 정리됩니다.
    let video = folder.appending(path: "대화.mp4").standardizedFileURL

    // 화자가 붙은 저장 결과(번역 두 언어)
    let paths = try AppPaths(), job = UUID(), store = try JobStore(url: paths.database)
    try store.createJob(id: job, mediaURL: video, options: ProcessingOptions(sourceLanguage: "en", speakerDiarization: true))
    let lines = [("화자 1", "Hello.", "안녕하세요.", "こんにちは。"), ("화자 2", "Nice to meet you.", "반갑습니다.", "はじめまして。"), ("화자 1", "Shall we start?", "시작할까요?", "始めましょうか？")]
    let segment = TranscriptSegment(
      jobID: job, chunkIndex: 0, startTime: 0, endTime: 12, text: lines.map { "[\($0.0)] \($0.1)" }.joined(separator: "\n"), language: "en",
      cues: lines.enumerated().map { TranscriptCue(startTime: Double($0) * 4, endTime: Double($0) * 4 + 3.5, text: "[\($1.0)] \($1.1)") },
      qualityNotes: [SpeakerTimeline.note])
    let model = AppModel(autoloadLastVideo: false)
    let ko = TranslationSegment(transcriptID: segment.id, jobID: job, targetLanguage: "ko", modelID: model.translationModel, text: lines.map { "[\($0.0)] \($0.2)" }.joined(separator: "\n"))
    let ja = TranslationSegment(transcriptID: segment.id, jobID: job, targetLanguage: "ja", modelID: "other", text: lines.map { "[\($0.0)] \($0.3)" }.joined(separator: "\n"))
    try store.saveSpeakerResolvedResults(transcripts: [segment], translations: [ko, ja], snapshot: JobSnapshot(id: job, status: .completed, progress: 1))
    try SpeakerTimeline(turns: [.init(speaker: 0, start: 0, end: 3.5), .init(speaker: 1, start: 4, end: 7.5), .init(speaker: 0, start: 8, end: 11.5)]).save(to: paths.workspace(for: job))

    model.playerMode = .translation
    model.isSimpleMode = false
    model.speakerDiarization = true
    model.playLibraryVideo(video)
    try await until { !model.transcript.isEmpty }
    check(model.transcript.count == 1, "저장된 자막을 엶")
    check(model.speakerLabels == ["화자 1", "화자 2"], "화자 목록 \(model.speakerLabels)")
    check(model.canEditSpeakers, "쉬는 영상은 고칠 수 있음")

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
    try await shot("1-열기", ContentView(), NSSize(width: 1500, height: 1000))

    let undo = UndoManager()
    undo.groupsByEvent = false
    func edit(_ body: () -> Void) { undo.beginUndoGrouping(); body(); undo.endUndoGrouping() }
    func stored() throws -> [String] { try store.transcript(jobID: job).map(\.text) + store.allTranslations(jobID: job).sorted { $0.targetLanguage < $1.targetLanguage }.map(\.text) }
    let before = try stored()

    edit { model.renameSpeaker("화자 2", to: " 민수 ", undo: undo) }
    try await until { model.speakerLabels == ["화자 1", "민수"] }
    check(model.speakerLabels == ["화자 1", "민수"], "이름을 바꾸면 목록에 바로 보임")
    check(try stored().allSatisfy { $0.contains("[민수]") && !$0.contains("화자 2") }, "원문과 두 언어 번역에 모두 저장됨")
    check(SpeakerTimeline.load(from: paths.workspace(for: job))?.label(1) == "민수", "다시 받아써도 쓸 이름을 남김")

    let third = model.alignedSentences.last!
    edit { model.assignSpeaker("민수", to: third, undo: undo) }
    try await until { model.transcript.first?.cues?.last?.text.hasPrefix("[민수]") == true }
    check(try stored().allSatisfy { $0.split(separator: "\n").map { $0.hasPrefix("[민수]") } == [false, true, true] }, "한 줄만 화자를 고치고 번역도 따라감")
    let sidecar = (fm.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "srt" }
    check(try !sidecar.isEmpty && sidecar.contains { try String(contentsOf: $0, encoding: .utf8).contains("[민수]") }, "영상 옆 자막도 바뀜 (\(sidecar.count)개)")
    try await shot("2-고친 뒤", ContentView(), NSSize(width: 1500, height: 1000))
    for (n, y) in [500, 1000, 1500].enumerated() { try await shot("3-설정\(n + 1)", SettingsView(), NSSize(width: 900, height: 900), scroll: CGFloat(y)) }

    undo.undo(); undo.undo()
    check(try stored() == before, "실행 취소 두 번이면 처음과 같음")
    undo.redo()
    check(try stored().allSatisfy { $0.contains("[민수]") }, "다시 실행도 됨")

    // 받아쓰기 다듬기 설정은 창끼리 같고, 작업 설정에 담깁니다.
    check(model.voiceRefinement && model.currentProcessingOptions().refinesByVoice, "화자를 나누면 받아쓰기도 다듬음(기본값)")
    model.voiceRefinement = false
    check(!model.currentProcessingOptions().refinesByVoice, "끄면 다듬지 않음")
    check(!AppModel(autoloadLastVideo: false).voiceRefinement, "끈 것을 기억함")
    model.voiceRefinement = true
    model.speakerDiarization = false
    check(!model.currentProcessingOptions().refinesByVoice, "화자를 나누지 않으면 다듬지 않음")
    model.speakerDiarization = true

    // 껐다 켠 것처럼 새 모델로 다시 엽니다.
    let again = AppModel(autoloadLastVideo: false)
    again.playLibraryVideo(video)
    try await until { !again.transcript.isEmpty }
    check(again.speakerLabels == ["화자 1", "민수"], "다시 열어도 화자가 남음")
    print("PASS SpeakerEdit")
    finish(0)
  }
}
