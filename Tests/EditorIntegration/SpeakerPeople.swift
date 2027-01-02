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

    // 실제 영상의 앞 몇 분을 편집 화면처럼 스캔하고, 화자마다 말할 때 본 얼굴이 스캔한 인물과 이어지는지 셉니다.
    if let real = env["REALEDIT"]?.split(separator: "|").map(String.init), real.count == 4, let from = Double(real[2]), let length = Double(real[3]) {
      let timeline = try WireCodec.decode(SpeakerTimeline.self, from: Data(contentsOf: URL(filePath: real[1])))
      let app = AppModel(autoloadLastVideo: false), e = app.editor
      var clip = VideoClipSegment(sourcePath: real[0], sourceDuration: from + length)
      clip.sourceStart = from
      clip.sourceEnd = from + length
      let cues = timeline.turns.filter { $0.end - $0.start > 0.8 && $0.start >= from && $0.end <= from + length }
        .map { EditableSubtitleCue(startTime: $0.start - from, endTime: $0.end - from, text: "시각만 쓰는 문장입니다.", speaker: "화자 \($0.speaker + 1)") }
      e.project = VideoEditProject(clips: [clip], subtitleTracks: [EditableSubtitleTrack(cues: cues)])
      var start = Date.now
      e.scanPeopleInProject(timelineOnly: true, faceOnly: true)
      while e.isScanningPeople { try await Task.sleep(for: .milliseconds(200)) }
      print("스캔한 인물", e.recognizedPeople.count, e.personScanError ?? "", String(format: "%.0f초", Date.now.timeIntervalSince(start)))
      start = .now
      guard let match = e.speakerMatch() else { print("화자 없음"); finish(1) }
      let finder = SpeakerPeopleFinder(match.cast, people: match.people)
      await finder.load()
      for speaker in match.speakers.speakers {
        let faces = finder.faces[speaker.id] ?? []
        print(speaker.id, "\(speaker.lines)줄 확신 \(finder.matches[speaker.id]?.confidence ?? .none) 높이 \(finder.tones[speaker.id].map { Int($0.pitch) } ?? 0)",
              faces.map { "\($0.candidate.lines)줄→\($0.scanned?.name ?? "없음")" })
      }
      let all = finder.faces.values.joined()
      print("스캔한 인물과 이어진 얼굴 \(all.count { $0.scanned != nil })/\(all.count)", String(format: "%.0f초", Date.now.timeIntervalSince(start)))
      e.teardown()
      finish(0)
    }

    // 실제 영상에서 창과 같은 길로 다시 맞춥니다. 글은 쓰지 않고 시각과 화자만 봅니다.
    if let real = env["REALCAST"]?.split(separator: "|").map(String.init), real.count == 3 {
      struct Real: Decodable { let lines: [[Double]] }
      let url = URL(filePath: real[0]), rows = try JSONDecoder().decode(Real.self, from: Data(contentsOf: URL(filePath: real[1]))).lines
      let lines = rows.map { DubbingLine(start: $0[0], end: $0[1], text: "시각만 쓰는 문장입니다.", speaker: "화자 \(Int($0[2]) + 1)") }
      func source(_ lines: [DubbingLine]) -> SpeakerSource {
        let cast = VoiceCast(lines: lines, language: "ko", limit: 40) { (url, $0.start, $0.end) }
        var made = SpeakerSource(people: cast, voices: cast, lines: lines.map { .init(url: url, start: $0.start, end: $0.end, text: $0.text, speaker: $0.speaker!) })
        made.assign = { labels in source(lines.enumerated().map { DubbingLine(start: $1.start, end: $1.end, text: $1.text, speaker: labels[$0]) }) }
        return made
      }
      let draft = SpeakerDraft(source(lines), registers: false), start = Date.now
      draft.rematch(count: Int(real[2]).flatMap { $0 == 0 ? nil : $0 }, connect: nil,
                    judge: env["JUDGE"].map { answer in FaceJudge(title: answer) { _, _ in answer == "yes" } })
      var stage = ""
      while let now = draft.working { if now.stage != stage { stage = now.stage; print(String(format: "%.0f초", Date.now.timeIntervalSince(start)), stage) }; try await Task.sleep(for: .milliseconds(100)) }
      print(String(format: "%.0f초 맞춤", Date.now.timeIntervalSince(start)), draft.problem ?? "", draft.state.summary.map { "\($0)" } ?? "-")
      if let studied = draft.studied {
        print("얼굴", studied.faces.count, "묶음", studied.groups.map(\.count).sorted(by: >), "견줄 문제", studied.exam.count(where: \.same), studied.exam.count { !$0.same })
      }
      await draft.waitUntilLoaded()
      print(String(format: "%.0f초 끝", Date.now.timeIntervalSince(start)))
      for s in draft.speakers {
        let match = draft.finder.matches[s.name]
        print(s.name, "\(s.lines)줄 확신 \(match?.confidence ?? .none) 높이 \(draft.finder.tones[s.name].map { "\(Int($0.pitch))\($0.isMixed ? " 섞임" : "")" } ?? "-") 목소리 \(draft.state.voices[s.name]?.rawValue ?? "-")",
              (draft.finder.faces[s.name] ?? []).map { "\($0.candidate.lines)줄 x\(String(format: "%.2f", $0.references[0].sample.faceCenterX))\($0.candidate.isTalking ? " 입" : "")" })
      }
      finish(0)
    }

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
    let cast = app.speakerSource(undo: nil)!.people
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
    let draft = SpeakerDraft(app.speakerSource(undo: undo)!, registers: false)
    check(!draft.canSave && !draft.canUndo && draft.state.voices == ["화자 1": .manLow, "화자 2": .womanBright], "바꾼 것이 없으면 저장할 것도 없음")
    for (speaker, name) in ["화자 1": "화자 2", "화자 2": " 지수 ", "화자 3": "지수"].sorted(by: { $0.key < $1.key }) { draft.type(name, for: speaker) }
    draft.type("지수님", for: "화자 3"); draft.type("지수", for: "화자 3")
    check(draft.voiceCast.speakers.map(\.name) == ["화자 2", "지수"] && draft.voiceCast.speakers.map(\.lines) == [2, 3], "목소리 단계에서는 합친 화자가 한 사람")
    check(try stored() == before, "저장하기 전에는 자막을 바꾸지 않음")
    draft.undo()
    check(draft.state.names["화자 3"] == nil && draft.state.names["화자 2"] == " 지수 ", "한 칸에 이어 쓴 이름을 한 번에 되돌림")
    draft.type("지수", for: "화자 3")
    undo.beginUndoGrouping()
    check(draft.save(), "저장")
    undo.endUndoGrouping()
    check(try stored().count == 3 && stored().allSatisfy { labels($0) == ["화자 2", "지수", "지수", "화자 2", "지수"] }, "원문과 두 언어 번역의 이름을 섞이지 않게 바꾸고 합침")
    check(SpeakerTimeline.load(from: paths.workspace(for: job)).map { t in (0..<3).map(t.label) } == ["화자 2", "지수", "지수"], "다시 받아써도 쓸 이름을 남김")
    for _ in 0..<100 where app.speakerLabels != ["화자 2", "지수"] { try await Task.sleep(for: .milliseconds(50)) }
    check(app.dubbingVoices == ["화자 2": .manLow, "지수": .womanBright], "고른 더빙 목소리가 사람을 따라감 \(app.dubbingVoices)")
    undo.undo()
    check(try stored() == before, "실행 취소 한 번으로 모두 되돌림")
    for _ in 0..<100 where app.speakerLabels.count != 3 { try await Task.sleep(for: .milliseconds(50)) }
    let same = SpeakerDraft(app.speakerSource(undo: undo)!, registers: false)
    same.type("화자 1", for: "화자 1"); same.type("  ", for: "화자 2")
    check(!same.hasChanges, "바꿀 것이 없으면 아무것도 하지 않음")

    // 줄마다 다시 맞춘 것도 저장해야 바뀝니다.
    let recast = app.speakerSource(undo: undo)!
    let after = recast.assign([0: "화자 1", 1: "화자 2", 2: "화자 1", 3: "화자 1", 4: "화자 1"])!
    check(after.people.speakers.map(\.lines) == [4, 1] && after.voices.speakers.count == 2, "다시 맞춘 화자를 창에서 먼저 보여 줌")
    check(try stored() == before, "다시 맞춰도 저장하기 전에는 그대로")
    undo.beginUndoGrouping()
    check(after.save(.init(names: ["화자 2": "지수"], voices: ["화자 1": .man])) == nil, "다시 맞춘 줄과 이름을 함께 저장")
    undo.endUndoGrouping()
    check(try stored().allSatisfy { labels($0) == ["화자 1", "지수", "화자 1", "화자 1", "화자 1"] }, "원문과 번역이 줄마다 바뀜")
    check(after.save(.init()) != nil, "그사이 자막이 바뀌었으면 덮어쓰지 않음")
    undo.undo()
    check(try stored() == before, "한 번에 되돌림")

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

    // 편집 모드: 자막의 화자를 스캔한 인물과 더빙 목소리에 맞춥니다.
    let e = app.editor
    defer { e.teardown() }
    func cue(_ start: Double, _ speaker: String) -> EditableSubtitleCue { .init(startTime: start, endTime: start + 2, text: "안녕하세요.", speaker: speaker) }
    let lines = who.enumerated().map { cue(Double($0) * 2.4, $1) }
    var project = VideoEditProject(clips: [VideoClipSegment(sourcePath: video.path, sourceDuration: 12)],
                                   subtitleTracks: [EditableSubtitleTrack(name: "KO 번역 자막", language: "ko", cues: lines), EditableSubtitleTrack(name: "원문 자막", language: "en", cues: lines.map { cue($0.startTime, $0.speaker!) })])
    project.dubbing = DubbingSettings(voices: ["화자 1": .woman])
    e.project = project
    func scanned(_ number: Int, _ name: String) -> RecognizedPerson {
      var vector = [Float](repeating: 0, count: 8)
      vector[number] = 1
      var person = RecognizedPerson(name: name, colorHex: "#3B82F6", thumbnailJPEGData: pictures[number],
                                    appearances: [.init(sourcePath: video.path, sourceDuration: 12, startTime: 0, endTime: 4)], centroidEmbedding: vector)
      person.faceBackend = backend
      return person
    }
    e.recognizedPeople = [scanned(0, "하늘"), scanned(1, "인물 2"), scanned(2, "인물 3")]
    let match = e.speakerMatch()!
    check(match.cast.speakers.map(\.name) == ["화자 1", "화자 2", "화자 3"] && match.voices == ["화자 1": .woman] && match.people.count == 3, "편집 자막의 화자와 스캔한 인물을 모음")
    let editing = SpeakerPeopleFinder(match.cast, people: match.people)
    await editing.show(sightings, references: references, checked: ["화자 1": 7, "화자 2": 6, "화자 3": 6],
                       tones: ["화자 1": VoiceTone(pitch: 118), "화자 2": VoiceTone(pitch: 226), "화자 3": VoiceTone(pitch: 231)])
    check(editing.faces["화자 1"]?.first?.scanned?.name == "하늘" && editing.faces["화자 2"]?.first?.scanned?.name == "인물 2", "말할 때 나온 얼굴로 스캔한 인물을 찾음")
    let original = e.project
    var choice = SpeakerDraft.Choice(names: ["화자 1": "하늘", "화자 2": "지수", "화자 3": "지수"], voices: ["화자 1": .manLow, "화자 2": .womanBright], tones: editing.tones)
    choice.people = [e.recognizedPeople[0].id: "다른 이름", e.recognizedPeople[1].id: "지수"]
    check(e.applySpeakerMatch(choice, match), "맞춘 결과를 적용")
    check(e.project.subtitleTracks.allSatisfy { $0.cues.map(\.speaker) == ["하늘", "지수", "지수", "하늘", "지수"] }, "번역과 원문 자막의 화자가 함께 바뀜")
    check(e.project.dubbing?.voices == ["하늘": .manLow, "지수": .womanBright] && e.project.dubbing?.tones?["하늘"]?.pitch == 118, "더빙 목소리가 사람을 따라감")
    check(e.recognizedPeople.map(\.name) == ["하늘", "지수", "인물 3"], "번호뿐인 인물에만 이름을 옮김")
    e.undo()
    check(e.project.subtitleTracks == original.subtitleTracks && e.project.dubbing == original.dubbing, "⌘Z 한 번으로 되돌림")
    // AI가 같은 사람이라고 한 스캔 인물은 저장할 때 합치고, 인물 탭에서 되돌립니다.
    let scannedPeople = e.recognizedPeople
    var joining = SpeakerDraft.Choice(voices: ["화자 1": .woman])
    joining.joins = [.init(source: scannedPeople[2].id, target: scannedPeople[0].id)]
    check(e.applySpeakerMatch(joining, match) && e.recognizedPeople.map(\.name) == ["하늘", "지수"], "같은 사람인 스캔 인물을 합침")
    e.undoPersonEdit()
    check(e.recognizedPeople == scannedPeople, "합친 인물을 한 번에 되돌림")
    let linked = SpeakerPeopleFinder(cast, links: ["화자 1": .init(centers: [reference(0), reference(2)].map(\.sample.embedding), confidence: .high)])
    await linked.show(sightings, references: references, checked: ["화자 1": 7, "화자 2": 6, "화자 3": 6], tones: [:])
    check(linked.faces["화자 1"]?.count == 1 && linked.faces["화자 1"]?.first?.references.count == 7, "합친 얼굴은 한 사람으로 보임")
    let order = FaceJudge(title: "순서에 흔들리는 모델") { first, _ in first == pictures[0] }
    let flip = try await order.isSame(pictures[0], pictures[1]), steady = try await FaceJudge(title: "") { _, _ in true }.isSame(pictures[0], pictures[1])
    check(flip == false && steady == true, "순서를 바꿔도 같다고 할 때만 합침")
    check(FaceJudge.strip(pictures).flatMap { NSBitmapImageRep(data: $0) }.map { [$0.pixelsWide, $0.pixelsHigh] } == [768, 256], "얼굴 세 장을 이어 붙임")
    check(FaceJudge.all().isEmpty && FaceJudge.ready(preferring: .gemma) == nil, "모델을 설치한 워커가 없으면 묻지 않음")

    // AI를 메모리에 올리는 동안에도 멈출 수 있어야 합니다.
    let stuck: @MainActor () async throws -> SpeakerDraft.Ask = { await Task.detached { usleep(3_000_000) }.value; return { _, _, _ in "" } }
    let begun = Date.now, waiting = Task { try await SpeakerDraft.wait(60, for: stuck) }
    try await Task.sleep(for: .milliseconds(200))
    waiting.cancel()
    let stopped = await waiting.result, slow = try? await SpeakerDraft.wait(0.2, for: stuck)
    check((try? stopped.get()) == nil && slow == nil && Date.now.timeIntervalSince(begun) < 2, "AI를 올리는 중에도 바로 멈추고, 오래 걸리면 기다리지 않음")

    // 편집 모드도 저장 전에는 그대로이고, 저장은 ⌘Z 한 번입니다.
    let source = e.speakerSource()!, moved = source.assign([0: "화자 1", 1: "화자 1", 2: "화자 2", 3: "화자 1", 4: "화자 2"])!
    check(e.project == original && moved.people.speakers.map(\.lines) == [3, 2], "편집 모드에서도 창에서만 먼저 바뀜")
    let twice = moved.assign([0: "화자 2", 1: "화자 1", 2: "화자 2", 3: "화자 1", 4: "화자 2"])!
    check(twice.save(.init(names: ["화자 2": "지수"], voices: ["화자 1": .manLow])) == nil && e.project.subtitleTracks.allSatisfy { $0.cues.map(\.speaker) == ["지수", "화자 1", "지수", "화자 1", "지수"] }
          && e.project.dubbing?.voices == ["화자 1": .manLow], "두 번 다시 맞춘 것과 이름, 목소리를 함께 저장 \(e.project.subtitleTracks.map { $0.cues.map(\.speaker) })")
    check(moved.save(.init()) != nil, "그사이 자막이 바뀌었으면 저장하지 않고 알려 줌")
    e.undo()
    check(e.project.subtitleTracks == original.subtitleTracks && e.project.dubbing == original.dubbing, "⌘Z 한 번으로 되돌림")
    // 맞춘 결과를 뱅크에 등록하면 다른 영상의 더빙과 채팅이 씁니다.
    let saved = await bank.register([
      .init(name: "지수", references: [reference(1)], tone: VoiceTone(pitch: 226), dubbing: .womanBright, prints: ["test": [1, 0]], videos: [video.path]),
      .init(name: "해설", tone: VoiceTone(pitch: 105), dubbing: .manLow),
      .init(name: "인물 3", references: [reference(2)], dubbing: .man),
    ])
    check(saved == 2, "등록한 사람 수를 알려 줌")
    await bank.waitForWrites()
    let reopened = FaceBankManager(folder: bank.folder)
    await reopened.load()
    check(reopened.bank == bank.bank && bank.bank.person(named: "지수")?.faces.count == 1 && bank.bank.person(named: "해설")?.voice?.dubbing == .manLow
          && !bank.bank.people.contains { $0.voice?.dubbing == .man }, "얼굴과 목소리를 등록하고 앱을 다시 켜도 남음")
    check(reopened.bank.person(soundingLike: ["test": [0.9, 0.1]])?.name == "지수", "등록한 성문으로 다음 영상에서 알아봄")
    e.project = VideoEditProject(clips: project.clips, subtitleTracks: [EditableSubtitleTrack(cues: [cue(0, "지수"), cue(3, "해설"), cue(6, "화자 1")])])
    check(e.dubbingVoices(for: ["지수", "해설", "화자 1"]) == ["지수": .womanBright, "해설": .manLow], "새 프로젝트의 더빙이 등록한 목소리를 씀")
    e.setDubbingVoice(.womanLow, for: "지수")
    check(e.dubbingVoices(for: ["지수"]) == ["지수": .womanLow], "직접 고른 목소리가 먼저")
    e.matchDubbingVoices()
    for _ in 0..<400 where e.voiceMatching != nil { try await Task.sleep(for: .milliseconds(50)) }
    check(e.project.dubbing?.voices["해설"] == .manLow && e.project.dubbing?.voices["지수"] == .womanLow && e.project.dubbing?.voices["화자 1"] != nil, "자동으로 정해도 등록한 목소리를 지킴")
    e.project = project
    let again = SpeakerPeopleFinder(match.cast, people: [])
    await again.show(sightings, references: references, checked: ["화자 1": 7, "화자 2": 6, "화자 3": 6], tones: ["화자 1": VoiceTone(pitch: 118), "화자 2": VoiceTone(pitch: 120)])
    check(again.faces["화자 2"]?.first?.known?.voice?.dubbing == .womanBright, "다음 영상에서 얼굴로 알아보고 목소리까지 찾음")

    // 채팅 더빙이 끝난 뒤 모르는 사람의 이름을 말하면 자막·더빙·뱅크에 함께 적습니다.
    let chat = e.editChat, face = reference(2)
    e.project = VideoEditProject(clips: project.clips, subtitleTracks: [EditableSubtitleTrack(cues: [cue(0, "화자 1"), cue(3, "화자 2")])])
    e.setDubbingVoice(.manBright, for: "화자 1")
    chat.attach(e)
    chat.unknownSpeakers = [.init(id: "화자 1", lines: 1, faces: [face], video: video.path)]
    chat.draft = "화자 1은 민수야"
    chat.submit(e, app: app)
    for _ in 0..<100 where chat.messages.last?.user != false { try await Task.sleep(for: .milliseconds(50)) }
    check(e.project.subtitleTracks[0].cues.map(\.speaker) == ["민수", "화자 2"] && e.project.dubbing?.voices["민수"] == .manBright && chat.unknownSpeakers.isEmpty,
          "채팅으로 알려 준 이름을 자막과 더빙 목소리에 적음: \(chat.messages.last?.text ?? "-")")
    let learned = await bank.person(like: [face])
    check(learned?.name == "민수" && learned?.voice?.dubbing == .manBright, "얼굴과 목소리를 뱅크에 저장해 다음 영상에서 알아봄")
    e.undo()
    check(e.project.subtitleTracks[0].cues.map(\.speaker) == ["화자 1", "화자 2"], "이름도 ⌘Z로 되돌림")
    if let learned { bank.remove([learned.id]) }
    e.project = project

    // 두 영상의 같은 번호는 다른 사람이고, 저마다 제 영상에서 살펴봅니다.
    let second = FileManager.default.temporaryDirectory.appending(path: "second-\(UUID().uuidString).mp4")
    try FileManager.default.copyItem(at: video, to: second)
    defer { try? FileManager.default.removeItem(at: second) }
    e.project = VideoEditProject(clips: [video, second].map { VideoClipSegment(sourcePath: $0.path, sourceDuration: 12) },
                                 subtitleTracks: [EditableSubtitleTrack(cues: [cue(1, "화자 1"), cue(13, "화자 1")])])
    let two = e.speakerMatch()!
    check(two.cast.speakers.count == 2 && Set(two.cast.speakers.compactMap { $0.samples.first?.source.lastPathComponent }) == [video.lastPathComponent, second.lastPathComponent]
          && two.cast.speakers.allSatisfy { $0.samples.first?.start == 1 }, "두 영상의 같은 번호를 나눠 제 영상에서 봄")
    let each = SpeakerPeopleFinder(two.cast)
    await each.load()
    check(each.matches.count == 2 && each.matches.values.allSatisfy { $0.checked == 1 }, "영상마다 화면을 읽음")
    e.project = VideoEditProject(clips: project.clips, subtitleTracks: [EditableSubtitleTrack(cues: [.init(startTime: 0, endTime: 2, text: "안녕하세요.")])])
    check(e.speakerMatch() == nil && e.errorMessage != nil, "화자가 없으면 할 일을 알려 줌")

    if let shots = env["SHOTS"] {
      func shot(_ name: String, _ finder: SpeakerPeopleFinder, match: EditorSpeakerMatch? = nil, dark: Bool, language: String = "ko", step: SpeakerDraft.Step = .people, merging: Bool = false) async throws {
        var source = SpeakerSource(people: finder.cast, voices: finder.cast, match: match, chosen: match?.voices ?? [:])
        source.lines = finder.cast.speakers.flatMap { s in s.samples.map { .init(url: $0.source, start: $0.start, end: $0.end, text: $0.text, speaker: s.name) } }
        let draft = SpeakerDraft(source, step: step, registers: true, finder: finder)
        if merging { draft.merge(["화자 2", "화자 3"], into: "화자 2") }
        let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 780, height: 660), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: SpeakerMatchView(draft: draft, count: 3).background(Color(nsColor: .windowBackgroundColor)).environment(\.locale, Locale(identifier: language)))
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
      try await shot("edit-light", editing, match: match, dark: false)
      try await shot("edit-dark", editing, match: match, dark: true)
      try await shot("edit-bank", again, match: match, dark: false)
      try await shot("edit-voices", editing, match: match, dark: false, step: .voices)
      try await shot("edit-merged", editing, match: match, dark: true, step: .voices, merging: true)
      try await shot("edit-en", editing, match: match, dark: false, language: "en")
      func part(_ name: String, _ view: some View) async throws {
        let host = NSHostingView(rootView: view.environment(e).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame.offsetBy(dx: -4000, dy: 0), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        try await Task.sleep(for: .seconds(1))
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
          host.cacheDisplay(in: host.bounds, to: rep)
          try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shots).appending(path: name + ".png"))
        }
        window.close()
      }
      try await part("bank-section", FaceBankSection(editor: e).frame(width: 296).padding(12))
      try await part("bar-button", HStack { Button("분할", systemImage: "scissors") {}; EditorSpeakerMatchButton(editor: e, title: "화자 맞추기").labelStyle(.titleAndIcon).fixedSize() }.labelStyle(.iconOnly).controlSize(.small).padding(12))
      if let known = bank.bank.person(named: "지수") {
        let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 760, height: 560), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(rootView: FaceBankSheet(editor: e, selection: [known.id]).background(Color(nsColor: .windowBackgroundColor)))
        window.orderBack(nil)
        try await Task.sleep(for: .seconds(2))
        let content = window.contentView!
        if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
          content.cacheDisplay(in: content.bounds, to: rep)
          try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shots).appending(path: "bank.png"))
        }
        window.close()
      }
      try await shot("edit-two", each, match: two, dark: false)
    }
    print("PASS SpeakerPeople")
    finish(0)
  }
}
