import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 번역에 알려 줄 화자 정보: 알아낸 값, 직접 고친 값, 이름을 바꿨을 때와 되돌리기를 봅니다.
/// SHOTS=폴더를 주면 창을 그림으로 남깁니다.
@main struct SpeakerCardsCheck {
  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    let env = ProcessInfo.processInfo.environment
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home)
    else { print("FAIL run.sh로 실행하세요"); exit(1) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let domain = ProcessInfo.processInfo.processName
    func finish(_ code: Int32) -> Never { UserDefaults.standard.removePersistentDomain(forName: domain); exit(code) }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }

    let video = URL(filePath: CommandLine.arguments[1]), paths = try AppPaths(), job = UUID(), store = try JobStore(url: paths.database)
    try store.createJob(id: job, mediaURL: video, options: ProcessingOptions(sourceLanguage: "ja", speakerDiarization: true))
    let lines = [("화자 1", "おはようございます。"), ("화자 2", "早く行くぞ、急げ"), ("화자 1", "今日は寒いですね"), ("화자 2", "それはいいね"), ("화자 1", "すぐ行きます"), ("화자 2", "もう始まってるよ"), ("화자 3", "はい")]
    let cues = lines.enumerated().map { TranscriptCue(startTime: Double($0) * 1.7, endTime: Double($0) * 1.7 + 1.5, text: "[\($1.0)] \($1.1)") }
    let segment = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 0, endTime: 12, text: cues.map(\.text).joined(separator: "\n"), language: "ja",
                                    cues: cues, qualityNotes: [SpeakerTimeline.note])
    let app = AppModel(autoloadLastVideo: false)
    let translation = TranslationSegment(transcriptID: segment.id, jobID: job, targetLanguage: "ko", modelID: app.translationModel, text: lines.map { "[\($0.0)] 좋아요." }.joined(separator: "\n"))
    try store.saveSpeakerResolvedResults(transcripts: [segment], translations: [translation], snapshot: JobSnapshot(id: job, status: .completed, progress: 1))
    var timeline = SpeakerTimeline(turns: lines.enumerated().map { .init(speaker: Int($1.0.dropFirst(3))! - 1, start: Double($0) * 1.7, end: Double($0) * 1.7 + 1.5) })
    timeline.hear(["화자 1": .init(pitch: 215, isMixed: false), "화자 2": .init(pitch: 118, isMixed: false), "화자 3": .init(pitch: 165, isMixed: false)])
    try timeline.save(to: paths.workspace(for: job))
    app.playLibraryVideo(video)
    for _ in 0..<200 where app.speakerLabels.isEmpty { try await Task.sleep(for: .milliseconds(50)) }

    let heard = await app.heardCards()
    check(heard == ["화자 1": .init(gender: .female, level: .polite), "화자 2": .init(gender: .male, level: .casual)], "목소리와 말끝으로 알아내고 모르는 사람은 비워 둠 \(heard)")
    check(app.speakerCards.isEmpty && app.currentProcessingOptions().speakerCards == nil, "고치기 전에는 정한 것이 없음")
    app.speakerCards["화자 2"] = .init(gender: .female, note: "팀장")
    check(app.currentProcessingOptions().speakerCards == ["화자 2": .init(gender: .female, note: "팀장")], "직접 고친 정보를 번역에 보냄")
    check(app.currentProcessingOptions(forNewVideos: true).speakerCards == nil && app.currentProcessingOptions().fitsDubbing == true, "다른 영상에는 보내지 않음")

    let undo = UndoManager()
    undo.groupsByEvent = false
    undo.beginUndoGrouping()
    app.renameSpeaker("화자 2", to: "지수", undo: undo)
    undo.endUndoGrouping()
    for _ in 0..<100 where !app.speakerLabels.contains("지수") { try await Task.sleep(for: .milliseconds(50)) }
    check(app.speakerCards == ["지수": .init(gender: .female, note: "팀장")], "이름을 바꾸면 정보가 따라감 \(app.speakerCards)")
    check(await app.heardCards()["지수"] == .init(gender: .male, level: .casual), "알아낸 값도 따라감")
    undo.undo()
    for _ in 0..<100 where !app.speakerLabels.contains("화자 2") { try await Task.sleep(for: .milliseconds(50)) }
    check(app.speakerCards == ["화자 2": .init(gender: .female, note: "팀장")], "실행 취소로 함께 돌아옴 \(app.speakerCards)")
    app.speakerCards["화자 2"] = .init()
    check(app.speakerCards.isEmpty, "자동으로 돌리면 지움")

    if let shots = env["SHOTS"] {
      app.speakerCards["화자 3"] = .init(note: "손님")
      for (name, dark, language) in [("cards-light", false, "ko"), ("cards-dark", true, "ko"), ("cards-en", false, "en")] {
        let host = NSHostingView(rootView: SpeakerCardsView().background(Color(nsColor: .windowBackgroundColor)).environment(app).environment(\.locale, Locale(identifier: language)))
        let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 480, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.orderBack(nil)
        try await Task.sleep(for: .seconds(1))
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(to: URL(filePath: shots).appending(path: name + ".png"))
        window.close()
      }
    }
    finish(0)
  }
}
