import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 화자를 인물과 잇는 창이 저장된 자막의 이름을 한 번에 바꾸고 되돌리는지 봅니다. 임시 홈의 DB와 얼굴 뱅크만 씁니다.
/// SHOTS=폴더를 주면 창을 그림으로 남기고, REAL=영상|speakers.json을 주면 실제 영상에서 잰 숫자만 찍습니다.
@main struct SpeakerPeopleCheck {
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

    if let real = env["REAL"]?.split(separator: "|").map(String.init), real.count == 2 {
      let url = URL(filePath: real[0])
      let timeline = try WireCodec.decode(SpeakerTimeline.self, from: Data(contentsOf: URL(filePath: real[1])))
      let lines = timeline.turns.filter { $0.end - $0.start > 0.8 }.map { DubbingLine(start: $0.start, end: $0.end, text: "시각만 쓰는 문장입니다.", speaker: "화자 \($0.speaker + 1)") }
      // 서로 다른 대사로 두 번 추정해 같은 얼굴이 나오는지 봅니다. 정답은 아니지만 우연히 고른 얼굴은 어긋납니다.
      let start = Date.now
      var halves: [SpeakerPeopleFinder] = []
      for half in 0..<2 {
        let part = Dictionary(grouping: lines) { $0.speaker ?? "" }.values.flatMap { $0.enumerated().filter { $0.offset % 2 == half }.map(\.element) }
        let finder = SpeakerPeopleFinder(VoiceCast(lines: part, language: "ja", limit: 40) { (url, $0.start, $0.end) })
        await finder.load()
        halves.append(finder)
      }
      // 묶음이 한 사람인지: 묶음 안의 얼굴끼리, 그리고 함께 나온 다른 얼굴과의 거리입니다.
      for finder in halves {
        var groups: [Set<UUID>: [PersonRecognitionService.Reference]] = [:]
        for face in finder.faces.values.joined() { groups[Set(face.references.map(\.id))] = face.references }
        for group in groups.values.sorted(by: { $0.count > $1.count }).prefix(4) {
          let vectors = group.map { PersonStoryEngine.l2Normalize($0.sample.embedding) }
          let pairs = vectors.indices.flatMap { a in vectors.indices.filter { $0 > a }.map { PersonStoryEngine.cosineDistance(vectors[a], vectors[$0]) } }.sorted()
          print("   묶음", group.count, "장, 두 얼굴 거리(중앙, 90%, 최대)", pairs.isEmpty ? "-" : [0.5, 0.9, 1].map { String(format: "%.2f", pairs[min(pairs.count - 1, Int(Double(pairs.count) * $0))]) }.joined(separator: " "),
                "품질", String(format: "%.2f", group.map(\.sample.captureQuality).sorted()[group.count / 2]))
        }
      }
      for speaker in halves[0].cast.speakers {
        let centers = halves.map { $0.faces[speaker.name]?.first.flatMap { FaceBank.center($0.references.map(\.sample.embedding)) } }
        let distance = centers[0].flatMap { one in centers[1].map { PersonStoryEngine.cosineDistance(one, $0) } }
        print(speaker.name, "대사", speaker.lines * 2, "두 추정의 거리", distance.map { String(format: "%.2f", $0) } ?? "-")
        for finder in halves {
          guard let match = finder.matches[speaker.name] else { continue }
          print("   살펴봄", match.checked, "얼굴 보임", match.visible, "확신", match.confidence, "같은 사람", match.sameAs ?? "-",
                "높이", finder.tones[speaker.name].map { "\(Int($0.pitch))\($0.isMixed ? " 섞임" : "")" } ?? "-",
                match.candidates.prefix(3).map { String(format: "%d줄 점수%.2f 비율%.2f%@", $0.lines, $0.score, $0.share, $0.isTalking ? " 입" : "") })
        }
      }
      print(String(format: "걸린 시간 %.1f초", Date.now.timeIntervalSince(start)))
      finish(0)
    }

    let video = URL(filePath: CommandLine.arguments[1]).standardizedFileURL
    let paths = try AppPaths(), job = UUID(), store = try JobStore(url: paths.database)
    try store.createJob(id: job, mediaURL: video, options: ProcessingOptions(sourceLanguage: "en", speakerDiarization: true))
    let who = ["화자 1", "화자 2", "화자 3", "화자 1", "화자 2"]
    let segment = TranscriptSegment(
      jobID: job, chunkIndex: 0, startTime: 0, endTime: 12, text: who.map { "[\($0)] Good morning." }.joined(separator: "\n"), language: "en",
      cues: who.enumerated().map { TranscriptCue(startTime: Double($0) * 2.4, endTime: Double($0) * 2.4 + 2, text: "[\($1)] Good morning.") },
      qualityNotes: [SpeakerTimeline.note])
    let app = AppModel(autoloadLastVideo: false)
    let translations = [("ko", app.translationModel), ("ja", "other")].map { language, model in
      TranslationSegment(transcriptID: segment.id, jobID: job, targetLanguage: language, modelID: model, text: who.map { "[\($0)] 좋은 아침이에요." }.joined(separator: "\n"))
    }
    try store.saveSpeakerResolvedResults(transcripts: [segment], translations: translations, snapshot: JobSnapshot(id: job, status: .completed, progress: 1))
    try SpeakerTimeline(turns: who.enumerated().map { .init(speaker: Int($1.dropFirst(3))! - 1, start: Double($0) * 2.4, end: Double($0) * 2.4 + 2) }).save(to: paths.workspace(for: job))
    app.playLibraryVideo(video)
    for _ in 0..<200 where app.speakerLabels.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
    let cast = app.speakerCast(limit: 8)!
    check(cast.speakers.map(\.name) == ["화자 1", "화자 2", "화자 3"] && cast.speakers.map(\.samples.count) == [2, 2, 1], "화자마다 살펴볼 대사를 고름")

    let empty = SpeakerPeopleFinder(cast)
    await empty.load()
    check(empty.progress == nil && empty.matches.count == 3 && empty.matches.values.allSatisfy { $0.confidence == .none && $0.candidates.isEmpty && $0.checked > 0 }, "얼굴이 없는 영상이면 지어내지 않음")

    // 여러 이름을 한 번에
    func stored() throws -> [String] { try store.transcript(jobID: job).map(\.text) + store.allTranslations(jobID: job).sorted { $0.targetLanguage < $1.targetLanguage }.map(\.text) }
    func labels(_ text: String) -> [String] { text.split(separator: "\n").compactMap { SpeakerLines.leadingLabel(String($0)) } }
    let before = try stored(), undo = UndoManager()
    undo.groupsByEvent = false
    app.dubbingVoices = ["화자 1": .manLow, "화자 2": .womanBright]
    undo.beginUndoGrouping()
    check(app.renameSpeakers(["화자 1": "화자 2", "화자 2": " 지수 ", "화자 3": "지수"], undo: undo), "이름을 붙임")
    undo.endUndoGrouping()
    check(try stored().count == 3 && stored().allSatisfy { labels($0) == ["화자 2", "지수", "지수", "화자 2", "지수"] }, "원문과 두 언어 번역의 이름을 섞이지 않게 바꾸고 합침")
    check(SpeakerTimeline.load(from: paths.workspace(for: job)).map { t in (0..<3).map(t.label) } == ["화자 2", "지수", "지수"], "다시 받아써도 쓸 이름을 남김")
    for _ in 0..<100 where app.speakerLabels != ["화자 2", "지수"] { try await Task.sleep(for: .milliseconds(50)) }
    check(app.dubbingVoices == ["화자 2": .manLow, "지수": .womanBright], "고른 더빙 목소리가 사람을 따라감 \(app.dubbingVoices)")
    undo.undo()
    check(try stored() == before, "실행 취소 한 번으로 모두 되돌림")
    check(!app.renameSpeakers(["화자 1": "화자 1", "화자 2": "  "], undo: undo), "바꿀 것이 없으면 아무것도 하지 않음")

    // 얼굴을 알아보고 기억하는 흐름은 만든 특징값으로 봅니다.
    let backend = await PersonRecognitionService.shared.activeBackendName()
    func picture(_ color: NSColor) -> Data {
      let image = NSImage(size: NSSize(width: 160, height: 160), flipped: false) { rect in
        color.setFill(); rect.fill()
        NSColor.white.withAlphaComponent(0.8).setFill()
        NSBezierPath(ovalIn: NSRect(x: 50, y: 75, width: 60, height: 60)).fill()
        NSBezierPath(ovalIn: NSRect(x: 25, y: -50, width: 110, height: 115)).fill()
        return true
      }
      return NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .jpeg, properties: [:])!
    }
    let pictures = [picture(.systemTeal), picture(.systemPink), picture(.systemIndigo)]
    func reference(_ person: Int) -> PersonRecognitionService.Reference {
      var vector = [Float](repeating: 0, count: 8)
      vector[person] = 1
      return .init(sample: FaceSample(sourcePath: "", sourceDuration: 1, timestamp: 0, captureQuality: 0.8, embedding: vector, thumbnailJPEGData: pictures[person]), backend: backend)
    }
    let bank = FaceBankManager.shared
    await bank.remember([reference(0)], name: "하늘", video: video.path)
    let known = await bank.person(like: [reference(0)]), stranger = await bank.person(like: [reference(1)])
    check(known?.name == "하늘" && stranger == nil, "이름을 붙인 얼굴만 다음에 알아봄")
    await bank.remember([reference(0)], name: "다른 사람", video: video.path)
    check(bank.bank.people.first { $0.name == "하늘" }?.faces.count == 1, "다른 이름을 붙인 얼굴을 섞지 않음")
    if let extra = bank.bank.people.first(where: { $0.name == "다른 사람" }) { bank.remove([extra.id]) }

    var sightings: [SpeakerPeople.Sighting] = [], references: [PersonRecognitionService.Reference] = []
    func see(_ speaker: String, _ frame: Int, _ person: Int) {
      let found = reference(person)
      sightings.append(.init(face: .init(speaker: speaker, frame: frame, embedding: found.sample.embedding, quality: 0.8), lips: 0.05))
      references.append(found)
    }
    for n in 0..<6 { see("화자 1", n, 0); see("화자 2", 10 + n, 1) }
    see("화자 1", 7, 2)
    for n in 0..<5 { see("화자 3", 20 + n, 1) }
    let finder = SpeakerPeopleFinder(cast)
    await finder.show(sightings, references: references, checked: ["화자 1": 7, "화자 2": 6, "화자 3": 6],
                      tones: ["화자 1": VoiceTone(pitch: 118), "화자 2": VoiceTone(pitch: 226), "화자 3": VoiceTone(pitch: 231)])
    check(finder.faces["화자 1"]?.first?.known?.name == "하늘" && finder.matches["화자 1"]?.confidence == .high, "아는 얼굴이면 이름을 권함")
    check(finder.matches["화자 3"]?.sameAs == "화자 2", "둘로 나뉜 한 사람을 알려 줌")

    if let shots = env["SHOTS"] {
      func shot(_ name: String, _ finder: SpeakerPeopleFinder, dark: Bool, language: String = "ko") async throws {
        let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 640, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: SpeakerPeopleView(finder: finder) { _ in true }.background(Color(nsColor: .windowBackgroundColor)).environment(\.locale, Locale(identifier: language)))
        window.orderBack(nil)
        try await Task.sleep(for: .seconds(2))
        let content = window.contentView!
        if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
          content.cacheDisplay(in: content.bounds, to: rep)
          try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shots).appending(path: name + ".png"))
        }
        window.close()
      }
      try await shot("people-light", finder, dark: false)
      try await shot("people-dark", finder, dark: true)
      try await shot("people-empty", empty, dark: false)
    }
    print("PASS SpeakerPeople")
    finish(0)
  }
}
