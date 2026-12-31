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

    // 같은 인물 합치기. 저장하기 전에는 창 안에서만 바뀝니다.
    let undo = UndoManager()
    app.dubbingVoices = [low: .manLow]
    let draft = SpeakerDraft(app.speakerSource(undo: undo)!, step: .voices, registers: false), view = VoiceCompare(draft.voiceCast)
    await view.load()
    let found = view.clips.count
    draft.merge([high, low], into: high)
    check(draft.voiceCast.speakers.map(\.name) == [high] && draft.voiceCast.speakers[0].lines == 2 && draft.voice(ofPerson: high) == .manLow, "창에서 두 화자를 합치고 고른 목소리를 이어받음")
    check(app.speakerLabels == [high, low] && app.dubbingVoices == [low: .manLow], "저장하기 전에는 그대로")
    view.adopt(draft.voiceCast)
    for _ in 0..<200 where view.isReadingVoices { try await Task.sleep(for: .milliseconds(20)) }
    check(view.clips.count == found && view.pitches[high] != nil && view.pitches[low] == nil, "이미 꺼낸 소리를 다시 씀")
    view.close()
    draft.setVoice(.man, forPerson: high)
    draft.undo()
    check(draft.voice(ofPerson: high) == .manLow && draft.canUndo, "마지막 것부터 되돌림")
    draft.undo()
    check(draft.voiceCast.speakers.map(\.name) == [high, low] && !draft.canUndo && !draft.hasChanges, "합치기도 되돌림")
    draft.merge([high, low], into: high)
    check(draft.save() && app.speakerLabels == [high] && app.dubbingVoices == [high: .manLow] && app.translations.values.allSatisfy { !$0.text.contains(low) }, "저장하면 번역과 목소리도 함께 바뀜")
    undo.undo()
    check(app.speakerLabels == [high, low] && app.dubbingVoices == [low: .manLow], "저장한 뒤에는 실행 취소로 되돌림")

    e.setDubbingVoice(.womanLow, for: low)
    let opened = e.project, editing = SpeakerDraft(e.speakerSource()!, step: .voices, registers: false)
    editing.merge([high, low], into: low)
    editing.setVoice(.man, forPerson: low)
    check(e.project == opened, "편집 모드에서도 저장하기 전에는 그대로")
    check(editing.save() && e.project.subtitleTracks[0].cues.allSatisfy { $0.speaker == low } && e.project.dubbing?.voices[low] == .man, "편집 모드에서 합친 화자와 목소리를 저장")
    e.undo()
    check(e.project.subtitleTracks == opened.subtitleTracks && e.project.dubbing == opened.dubbing, "⌘Z 한 번으로 모두 되돌림")
    app.dubbingVoices = [low: .manLow, "": .womanLow]

    // REAL=영상:초,초,초 를 주면 그 때의 소리만 잽니다.
    if let real = env["REAL"], let cut = real.lastIndex(of: ":") {
      let url = URL(filePath: String(real[..<cut]))
      let lines = real[real.index(after: cut)...].split(separator: ",").compactMap { Double($0) }.enumerated().map {
        DubbingLine(start: $1, end: $1 + 4, text: "얼굴을 찾아 보는 문장입니다.", speaker: $0 % 2 == 0 ? high : low)
      }
      let real = VoiceCompare(VoiceCast(lines: lines, language: "ko") { (url, $0.start, $0.end) }), begin = Date.now
      await real.load()
      print("실제 영상: 소리", real.clips.count, "높이", real.pitches.mapValues { Int($0) }, String(format: "%.1f초", Date.now.timeIntervalSince(begin)))
      real.close()
    }

    compare.close()
    print("PASS VoiceCompare")
    finish(0)
  }
}
