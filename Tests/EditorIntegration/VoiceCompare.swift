import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 원본 목소리를 꺼내 높이를 재고, 가까운 더빙 목소리를 찾고, 고른 것을 기억하는지 봅니다. 음성은 만들지 않습니다.
@main struct VoiceCompareCheck {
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
    let video = URL(filePath: CommandLine.arguments[1]).standardizedFileURL
    let high = "화자 1", low = "화자 2"

    // 편집 모드: 타임라인에서 앞 2초를 잘라 내고 순서를 바꿔도 원본의 제 대사를 찾아야 합니다.
    let app = AppModel(autoloadLastVideo: false), e = app.editor
    var late = VideoClipSegment(sourcePath: video.path, sourceDuration: 20), early = late
    late.sourceStart = 8; late.sourceEnd = 14
    early.id = UUID(); early.sourceStart = 0; early.sourceEnd = 5
    e.project = VideoEditProject(clips: [late, early], subtitleTracks: [EditableSubtitleTrack(cues: [
      EditableSubtitleCue(startTime: 0.2, endTime: 3.5, text: "정말 감사합니다. 점심 먹고 같이 가고 싶어요.", speaker: low),
      EditableSubtitleCue(startTime: 6.2, endTime: 9.5, text: "좋은 아침이에요. 산책하기 참 좋은 날이네요.", speaker: high),
    ])])
    let edited = e.voiceCast()!
    check(edited.speakers.map(\.name) == [high, low], "화자마다 나눔")
    check(abs(edited.speakers[1].samples[0].start - 8.2) < 0.01 && abs(edited.speakers[0].samples[0].start - 0.2) < 0.01, "편집한 뒤에도 원본의 제 대사를 찾음")

    // 첫 화자가 남자여도 여자 목소리를 주지 않아야 합니다. 순서대로 주면 화자 1은 늘 여성입니다.
    e.project.subtitleTracks[0].cues[0].speaker = high
    e.project.subtitleTracks[0].cues[1].speaker = low
    check(e.dubbingVoices(for: [high, low]).isEmpty, "정하기 전에는 자동으로 둠")
    var finished = false
    e.matchDubbingVoices { finished = true }
    for _ in 0..<400 where !finished { try await Task.sleep(for: .milliseconds(50)) }
    let matched = e.dubbingVoices(for: [high, low])
    print("자동으로 정한 목소리", matched.mapValues(\.rawValue), e.project.dubbing?.tones?.mapValues { Int($0.pitch) } ?? [:])
    check(matched[high]?.base == .man && matched[low]?.base == .woman, "편집 모드에서 원본에 맞춰 남녀를 정함")
    e.setDubbingVoice(.womanLow, for: high)
    finished = false
    e.matchDubbingVoices { finished = true }
    check(finished && e.dubbingVoices(for: [high])[high] == .womanLow, "직접 고른 목소리는 그대로 둠")
    e.matchDubbingVoices(again: true) { finished = false }
    for _ in 0..<400 where finished { try await Task.sleep(for: .milliseconds(50)) }
    check(e.dubbingVoices(for: [high])[high]?.base == .man && e.voiceMatching == nil, "다시 정하면 고른 목소리도 원본에 맞춤")

    // 번역 모드
    let paths = try AppPaths(), job = UUID(), store = try JobStore(url: paths.database)
    try store.createJob(id: job, mediaURL: video, options: ProcessingOptions(sourceLanguage: "en"))
    let segment = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 0, endTime: 13, text: "[\(high)] Good morning.\n[\(low)] Thank you.", language: "en",
                                    cues: [TranscriptCue(startTime: 0.1, endTime: 4, text: "[\(high)] Good morning."), TranscriptCue(startTime: 8.1, endTime: 12, text: "[\(low)] Thank you.")])
    let ko = TranslationSegment(transcriptID: segment.id, jobID: job, targetLanguage: "ko", modelID: app.translationModel,
                                text: "[\(high)] 좋은 아침이에요. 산책하기 참 좋은 날이네요.\n[\(low)] 정말 감사합니다. 점심 먹고 같이 가고 싶어요.")
    try store.saveSpeakerResolvedResults(transcripts: [segment], translations: [ko], snapshot: JobSnapshot(id: job, status: .completed, progress: 1))
    app.playLibraryVideo(video)
    for _ in 0..<200 where app.translations.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
    let cast = app.voiceCast()!
    check(cast.speakers.map(\.name) == [high, low] && cast.speakers.allSatisfy { $0.samples.count == 1 }, "번역 모드에서도 화자와 대사를 찾음")

    UserDefaults.standard.set("remote", forKey: "dubbingServer")
    app.matchDubbingVoices()
    for _ in 0..<400 where app.voiceMatching != nil { try await Task.sleep(for: .milliseconds(50)) }
    check(app.dubbingVoices[high]?.base == .woman && app.dubbingVoices[low]?.base == .man, "번역 모드에서도 원본에 맞춰 남녀를 정함")
    app.dubbingVoices = [:]
    let compare = VoiceCompare(cast)
    let start = Date.now
    await compare.load()
    let pitches = compare.pitches
    print("높이", pitches.mapValues { Int($0) }, String(format: "%.1f초", Date.now.timeIntervalSince(start)))
    check(compare.clips.count == 2 && !compare.isReadingVoices, "macOS가 못 읽는 영상(mkv)에서도 원본 대사를 꺼냄")
    check((pitches[high] ?? 0) > (pitches[low] ?? 999) * 1.25, "두 목소리의 높이를 구별함")
    let one = compare.closest(for: high, sample: nil), two = compare.closest(for: low, sample: nil)
    print("가까운 목소리", one?.rawValue ?? "-", two?.rawValue ?? "-")
    check(one?.base == .woman && two?.base == .man, "높이가 가까운 더빙 목소리를 알려 줌")
    check(!compare.isFindingFaces && compare.faces.values.allSatisfy(\.isEmpty), "얼굴이 없는 영상이면 지어내지 않음")

    // 이 Mac의 목소리는 앱에 든 견본과 달라 견주지 않습니다.
    UserDefaults.standard.set("thisMac", forKey: "dubbingServer")
    check(compare.closest(for: high, sample: cast.speakers[0].samples[0]) == nil, "로컬 목소리는 견본을 만들기 전에 추천하지 않음")
    UserDefaults.standard.set("remote", forKey: "dubbingServer")

    // 만들어 둔 견본
    let sample = cast.speakers[0].samples[0]
    check(!compare.isMade(sample), "아직 견본이 없음")
    try FileManager.default.createDirectory(at: VoiceCompare.folder!, withIntermediateDirectories: true)
    for voice in SpeechVoice.allCases { try FileManager.default.copyItem(at: compare.clips[sample.id]!, to: compare.file(sample, voice)) }
    compare.refresh(sample)
    check(compare.isMade(sample) && !compare.isMade(cast.speakers[1].samples[0]), "만든 견본을 그 대사에만 씀")

    // 고른 목소리
    app.dubbingVoices[low] = .manLow
    app.dubbingVoices[""] = .womanLow
    app.dubbingVoices["없는 화자"] = .man
    check(app.dubbingVoices == [low: .manLow, "": .womanLow], "고른 목소리를 기억하고 없는 화자는 뺌")

    check(app.voicesInUse(for: [high, low]) == [high: .womanLow, low: .manLow], "고르지 않은 화자는 실제로 쓰일 목소리를 보여 줌")

    // 같은 인물 합치기
    let undo = UndoManager(), mergedView = VoiceCompare(app.voiceCast()!)
    await mergedView.load()
    let found = mergedView.clips.count
    app.dubbingVoices = [low: .manLow]
    let joined = app.mergeSpeakers([high, low], into: high, undo: undo)
    check(joined?.cast.speakers.map(\.name) == [high] && joined?.cast.speakers[0].lines == 2 && app.speakerLabels == [high], "번역 모드에서 두 화자를 합침")
    check(app.dubbingVoices == [high: .manLow] && app.translations.values.allSatisfy { !$0.text.contains(low) }, "번역과 고른 목소리도 따라감")
    mergedView.adopt(joined!.cast, faces: [:])
    check(!mergedView.isReady, "합친 뒤 소리를 다시 살펴봄")
    for _ in 0..<200 where !mergedView.isReady { try await Task.sleep(for: .milliseconds(20)) }
    check(mergedView.clips.count == found && mergedView.pitches[high] != nil, "이미 꺼낸 소리를 다시 씀")
    mergedView.close()
    let back = joined?.undo?()
    check(back?.speakers.map(\.name) == [high, low] && app.speakerLabels == [high, low] && app.dubbingVoices == [low: .manLow], "바로 되돌림")
    let speakers = e.project.subtitleTracks[0].cues.map(\.speaker), editing = e.mergeSpeakers([high, low], into: low)
    check(editing?.cast.speakers.map(\.name) == [low] && e.project.subtitleTracks[0].cues.allSatisfy { $0.speaker == low }, "편집 모드에서 두 화자를 합침")
    check(editing?.undo?()?.speakers.count == 2 && e.project.subtitleTracks[0].cues.map(\.speaker) == speakers, "편집 모드에서도 바로 되돌림")
    let again = e.mergeSpeakers([high, low], into: low)
    e.setDubbingVoice(.man, for: low)
    check(again?.undo?() == nil && e.project.dubbing?.voices[low] == .man, "다른 편집을 한 뒤에는 엉뚱한 것을 되돌리지 않음")
    app.dubbingVoices = [low: .manLow, "": .womanLow]

    // REAL=영상:초,초,초 를 주면 그 때 나온 얼굴 수만 셉니다. 그림은 남기지 않습니다.
    if let real = env["REAL"], let cut = real.lastIndex(of: ":") {
      let url = URL(filePath: String(real[..<cut]))
      let lines = real[real.index(after: cut)...].split(separator: ",").compactMap { Double($0) }.enumerated().map {
        DubbingLine(start: $1, end: $1 + 4, text: "얼굴을 찾아 보는 문장입니다.", speaker: $0 % 2 == 0 ? high : low)
      }
      let real = VoiceCompare(VoiceCast(lines: lines, language: "ko") { (url, $0.start, $0.end) }), begin = Date.now
      await real.load()
      print("실제 영상: 얼굴", real.faces.mapValues(\.count), "소리", real.clips.count, "높이", real.pitches.mapValues { Int($0) }, String(format: "%.1f초", Date.now.timeIntervalSince(begin)))
      real.close()
    }

    if let shots = env["SHOT"] {
      func shot(_ name: String, _ view: some View, dark: Bool) async throws {
        let window = NSWindow(contentRect: .init(x: -4000, y: 0, width: 780, height: 620), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)).environment(\.locale, Locale(identifier: "ko")))
        window.orderBack(nil)
        try await Task.sleep(for: .seconds(4))
        let content = window.contentView!
        if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
          content.cacheDisplay(in: content.bounds, to: rep)
          try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shots).appending(path: name + ".png"))
        }
        window.close()
      }
      try await shot("voice-dark", VoiceCompareView(cast: cast, voices: { app.dubbingVoices }) { _, _ in }, dark: true)
      if let path = env["FACES"] {
        let faces = VoiceCompare(cast)
        let data = try path.split(separator: ":").map { try Data(contentsOf: URL(filePath: String($0))) }
        faces.pretend([high: data, low: data.reversed()])
        try await shot("voice-light", VoiceCompareView(compare: faces, voices: [high: .womanBright, low: .man]), dark: false)
        try await shot("voice-merge", VoiceCompareView(compare: faces, voices: [high: .womanBright, low: .man], selection: [high, low]), dark: false)
      }
    }
    compare.close()
    print("PASS VoiceCompare")
    finish(0)
  }
}
