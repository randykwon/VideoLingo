import SwiftUI
import VideoLingoCore

@testable import VAutoLang

@main struct Check {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let app = AppModel(autoloadLastVideo: false)
    let e = app.editor
    // 규칙이 놓친 말이 진짜 모델 서버를 켜면 다른 앱이 쓰는 서버를 끄게 되므로, 아무도 없는 주소로 묶습니다.
    e.aiEditPreference.mode = .customEndpoint
    e.aiEditPreference.customEndpoint = "http://127.0.0.1:9/v1"
    e.aiEditPreference.customModel = "none"
    defer { e.teardown() }
    let path = CommandLine.arguments[1]
    let clip = VideoClipSegment(sourcePath: path, sourceDuration: 12)
    var p = VideoEditProject(clips: [clip])
    p.mediaBin = [MediaBinAsset(sourcePath: path, duration: 12)]
    p.subtitleTracks = [
      EditableSubtitleTrack(cues: [.init(startTime: 2.5, endTime: 4, text: "대화 유지")])
    ]
    e.project = p
    e.duration = 12
    e.classifySceneSounds = true
    func build() async throws -> FootageIndex {
      let start = Date.now
      e.buildFootageIndex(appModel: app, localOnly: true)
      await e.aiEditTask?.value
      guard let output = e.footageIndex, e.aiEditErrorMessage == nil else {
        print(e.aiEditErrorMessage ?? "no index")
        exit(1)
      }
      print(
        "analysis", Date.now.timeIntervalSince(start), output.cards.map { $0.start },
        output.analysisWarnings ?? [])
      return output
    }
    let first = try await build()
    guard first.cards.count == 4, first.cards.prefix(2).allSatisfy({ $0.transcript == "대화 유지" })
    else { exit(2) }
    print("events", first.cards.compactMap { $0.evidence?.map { $0.label } })
    let next = try await build()
    guard first.cards == next.cards else { exit(3) }
    e.addEmptyVideoLane()
    e.addEmptyVideoLane()
    let v4 = e.displayedVideoLanes[2].id
    let entries = first.cards.prefix(2).map {
      ClipBankEntry(sourcePath: path, start: $0.start, end: $0.end, sourceDuration: 12)
    }
    e.placeScenes(entries, at: 1, lane: v4)
    guard e.displayedVideoLanes[2].items.map({ $0.timelineStart }) == [1, 4] else { exit(4) }
    let current = e.project
    e.placeScenes(entries, at: 2, lane: v4)
    guard e.project == current else { exit(5) }
    e.undo()
    guard e.project.overlayClips.isEmpty else { exit(6) }
    e.buildFootageIndex(appModel: app, binIDs: [p.mediaBin[0].id], localOnly: true)
    await e.aiEditTask?.value
    guard e.binAnalysis?.cards.count == 4 else { exit(7) }
    e.placeScenes(entries, at: 6, lane: nil)
    guard e.project.totalDuration == 18 else { exit(8) }
    e.undo()
    guard e.project.totalDuration == 12 else { exit(9) }
    guard first.cards.allSatisfy({ $0.evidence?.contains(where: { $0.label == "무음" }) == true })
    else { exit(10) }
    var withSound = first
    withSound.cards[0].evidence = [.init("박수", start: 2.5, end: 4)]
    e.project.footageIndex = withSound
    e.editChat.draft = "박수 2초 전부터 끝난 뒤 1초까지 모아 줘"
    e.editChat.submit(e, app: app)
    guard case .keepRanges(let ranges) = e.pendingAIPlan?.operations.first?.kind,
      ranges == [.init(start: 0.5, end: 5)], e.project.totalDuration == 12
    else { exit(11) }
    guard await FootageIndexService.isCurrent(e.project) else { exit(12) }
    e.project.footageIndex?.sourceVersions?[path] = "older"
    guard !(await FootageIndexService.isCurrent(e.project)) else { exit(13) }
    print("PASS SceneCheck")
  }
}
