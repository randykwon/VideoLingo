import Foundation
import Testing
@testable import VideoLingoCore

private func projectWithLines() -> VideoEditProject {
    let cues = [
        EditableSubtitleCue(startTime: 10, endTime: 14, text: "인공지능 소개를 하겠습니다"),
        EditableSubtitleCue(startTime: 20, endTime: 23, text: "질문을 받겠습니다"),
    ]
    return VideoEditProject(clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 60, sourceStart: 0, sourceEnd: 60)],
                            subtitleTracks: [EditableSubtitleTrack(name: "ko", language: "ko", cues: cues)])
}

@Test func editAgentAskUserBecomesQuestionWithoutEdits() {
    let raw = #"{"reply":"어디를 자를까요?","actions":[{"tool":"ask_user","args":{"question":"어느 부분?","options":"12초 소개 | 48초 질문|12초 소개"}},{"tool":"cut_range","args":{"start":1,"end":2}}]}"#
    let r = EditAgentPromptBuilder.parseLLMResponse(raw, engineLabel: "t", duration: 60, playhead: 0)
    #expect(r?.actions.isEmpty == true)
    #expect(r?.question?.options == ["12초 소개", "48초 질문"])
}

@Test func editAgentRepairReportsBadCallsOnly() {
    let raw = #"{"reply":"","actions":[{"tool":"cut_range","args":{"start":1}},{"tool":"zoom_magic","args":{}},{"tool":"play","args":{}},{"tool":"search_transcript","args":{"query":"a"}}]}"#
    let notes = EditAgentRepair.problems(in: raw, duration: 60, playhead: 0, allowReads: false)
    #expect(notes.count == 3)
    #expect(notes.contains { $0.contains("cut_range") && $0.contains("end") })
    #expect(EditAgentRepair.problems(in: "그냥 글", duration: 60, playhead: 0, allowReads: true).count == 1)
    #expect(EditAgentRepair.problems(in: #"{"reply":"ok","actions":[{"tool":"cut_range","args":{"start":1,"end":2}}]}"#, duration: 60, playhead: 0, allowReads: false).isEmpty)
}

@Test func editAgentSnapsCutsToSentenceBoundaries() {
    let p = projectWithLines()
    let actions = [EditAgentAction(kind: .cutRange(start: 10.6, end: 22.4)), EditAgentAction(kind: .cutRange(start: 11.9, end: 12.1))]
    let out = EditAgentRepair.snapToSpeech(actions, project: p)
    #expect(out.actions[0].kind == .cutRange(start: 10, end: 23))
    // 문장 한가운데라 1.2초 안에 경계가 없으면 그대로 둡니다.
    #expect(out.actions[1].kind == .cutRange(start: 11.9, end: 12.1))
    #expect(out.notes.count == 1)
}

@Test func editAgentExampleBankLearnsAndRecalls() throws {
    var bank: [EditAgentExample] = []
    bank = EditAgentExampleBank.adding(.init(request: "인트로 너무 길어 줄여줘", actionsJSON: #"[{"tool":"cut_range"}]"#), to: bank)
    bank = EditAgentExampleBank.adding(.init(request: "색감 따뜻하게", actionsJSON: #"[{"tool":"adjust_color"}]"#), to: bank)
    bank = EditAgentExampleBank.adding(.init(request: "인트로 너무 길어 줄여줘!", actionsJSON: #"[{"tool":"keep_range"}]"#), to: bank)
    #expect(bank.count == 2)
    let hits = EditAgentExampleBank.relevant(to: "인트로 좀 줄여", in: bank)
    #expect(hits.first?.actionsJSON.contains("keep_range") == true)
    #expect(EditAgentExampleBank.relevant(to: "자막 크게", in: bank).isEmpty)
    #expect(EditAgentExampleBank.removing(request: "인트로 너무 길어 줄여줘", from: bank).count == 1)

    let raw = #"{"reply":"x","actions":[{"tool":"search_transcript","args":{"query":"a"}},{"tool":"cut_range","args":{"start":0,"end":3}}]}"#
    let json = try #require(EditAgentExampleBank.actionsJSON(fromRaw: raw))
    #expect(json.contains("cut_range") && !json.contains("search_transcript"))
}

@Test func editAgentRepairCatchesNoOpSpeedForCutRequest() {
    let raw = #"{"reply":"세리나가 말하는 부분을 자르겠습니다","actions":[{"tool":"set_speed_range","args":{"start":2,"end":3.6,"rate":1}}]}"#
    let notes = EditAgentRepair.problems(in: raw, duration: 60, playhead: 0, allowReads: false, request: "세리나가 말하는 부분 잘라줘")
    #expect(notes.count == 2)
    let ok = #"{"reply":"","actions":[{"tool":"cut_range","args":{"start":2,"end":3.6}}]}"#
    #expect(EditAgentRepair.problems(in: ok, duration: 60, playhead: 0, allowReads: false, request: "세리나 부분 잘라줘").isEmpty)
}

// MARK: 랜덤 영상 만들기

private struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

private func threeTrackProject(long: Double = 400) -> VideoEditProject {
    var v2 = VideoOverlayClip(sourcePath: "/tmp/b.mp4", sourceDuration: 1000, sourceStart: 100, sourceEnd: 100 + long, layerOrder: 0)
    v2.laneID = UUID()
    var v3 = VideoOverlayClip(sourcePath: "/tmp/c.mp4", sourceDuration: 1000, sourceStart: 0, sourceEnd: long, layerOrder: 1)
    v3.laneID = UUID()
    // V4는 V1과 같은 원본입니다.
    var v4 = VideoOverlayClip(sourcePath: "/tmp/a.mp4", sourceDuration: 5000, sourceStart: 0, sourceEnd: long, layerOrder: 2)
    v4.laneID = UUID()
    let cues = stride(from: 0.0, to: long, by: 4).map { EditableSubtitleCue(startTime: $0, endTime: $0 + 3, text: "대사 \(Int($0))") }
    return VideoEditProject(clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 5000, sourceStart: 0, sourceEnd: long)],
                            overlayClips: [v2, v3, v4], subtitleTracks: [EditableSubtitleTrack(name: "ko", cues: cues)])
}

@Test func randomCutUnderstandsTheReportedRequest() {
    // 실제로 실패했던 문장(오타 포함).
    let r = EditAgentLocalParser.intercept("v1, v2,v3에서 랜던하게 영상을 뽑아서 3분짜리 영상 만들어줘")
    #expect(r?.actions.map(\.kind) == [.randomCut(RandomTrackCut(tracks: [1, 2, 3], duration: 180))])
    func read(_ s: String) -> RandomTrackCut.Reading? { RandomTrackCut.read(s) }
    #expect(read("V1~V3에서 무작위로 5초씩 뽑아 1분 30초 영상 만들어줘") == .ready(.init(tracks: [1, 2, 3], duration: 90, clipLength: 5)))
    #expect(read("V1에서 3분짜리 랜덤 영상 만들어줘") == .ready(.init(tracks: [1], duration: 180)))
    #expect(read("브이 1, 브이 2 랜덤으로 섞어서 삼분 영상") == .ready(.init(tracks: [1, 2], duration: 180)))
    #expect(read("v1,2,3 랜덤으로 뽑아 2분 반짜리 만들어") == .ready(.init(tracks: [1, 2, 3], duration: 150)))
    #expect(read("v1,3분짜리 랜덤 영상 만들어") == .ready(.init(tracks: [1], duration: 180)))
    #expect(read("전체 트랙에서 랜덤하게 뽑아 45초로 만들어줘") == .ready(.init(duration: 45)))
    #expect(read("랜덤하게 섞어줘") == .needsDuration)
    #expect(read("3분짜리 영상 만들어줘") == nil)
    #expect(EditAgentLocalParser.intercept("v1, v2에서 랜덤하게 뽑아 만들어줘")?.question?.options.contains("3분") == true)
    // 다른 편집이 섞이면 언어 모델이 나눠 처리합니다.
    #expect(EditAgentLocalParser.intercept("v1, v2에서 랜덤하게 뽑아 1분 만들고 디졸브 전환 넣어줘") == nil)
}

@Test func randomCutBuildsExactLengthFromEveryTrack() throws {
    let project = threeTrackProject()
    for seed in 0..<20 {
        var rng = SeededRNG(state: UInt64(seed))
        let out = try RandomTrackCut(tracks: [1, 2, 3], duration: 180).build(from: project, using: &rng).get()
        #expect(abs(out.project.totalDuration - 180) < 0.1)
        #expect(Set(out.project.clips.map(\.sourcePath)) == ["/tmp/a.mp4", "/tmp/b.mp4", "/tmp/c.mp4"])
        let n = out.counts.values
        #expect(n.max()! - n.min()! <= 1)
        #expect(out.project.overlayClips.isEmpty && out.notes.isEmpty)
        #expect(zip(out.project.clips, out.project.clips.dropFirst()).allSatisfy { $0.sourcePath != $1.sourcePath })
        for clip in out.project.clips where clip.sourcePath == "/tmp/b.mp4" { #expect(clip.sourceStart >= 100 && clip.sourceEnd <= 500) }
        #expect(!out.project.subtitleTracks[0].cues.isEmpty)
        #expect(out.project.subtitleTracks[0].cues.allSatisfy { $0.endTime <= out.project.totalDuration + 0.01 })
    }
}

@Test func randomCutNeverRepeatsFootageAndReportsShortfall() throws {
    // 원본 전체가 30초뿐이라 더 넓힐 곳도 없습니다.
    var project = threeTrackProject(long: 30)
    project.clips[0].sourceDuration = 30
    for i in project.overlayClips.indices {
        project.overlayClips[i].sourceStart = 0
        project.overlayClips[i].sourceEnd = 30
        project.overlayClips[i].sourceDuration = 30
    }
    var rng = SeededRNG(state: 7)
    let out = try RandomTrackCut(duration: 300).build(from: project, using: &rng).get()
    // V1과 V4가 같은 원본이라 실제로 쓸 수 있는 건 90초뿐입니다.
    #expect(out.project.totalDuration <= 90.01 && out.project.totalDuration > 80)
    #expect(out.notes.contains { $0.contains("모자라") })
    for (path, clips) in Dictionary(grouping: out.project.clips, by: \.sourcePath) {
        let s = clips.sorted { $0.sourceStart < $1.sourceStart }
        #expect(zip(s, s.dropFirst()).allSatisfy { $0.sourceEnd <= $1.sourceStart + 0.001 }, "\(path)")
    }
    let missing = RandomTrackCut(tracks: [1, 9], duration: 10).build(from: project, using: &rng)
    #expect(try missing.get().notes.contains { $0.contains("V9") })
    if case .success = RandomTrackCut(tracks: [2], duration: 10).build(from: project, using: &rng, isUsable: { _ in false }) { Issue.record("원본이 없으면 실패해야 합니다") }
}

@Test func editAgentRejectsUnrequestedDecorations() throws {
    let request = "v1, v2,v3에서 랜던하게 영상을 뽑아서 3분짜리 영상 만들어줘"
    // 실제로 나왔던 답입니다.
    let raw = #"{"reply":"","actions":[{"tool":"set_aspect_ratio","args":{"preset":"shortForm9x16"}},{"tool":"apply_design_template","args":{"template":"shortsViral"}},{"tool":"add_sticker","args":{"sticker":"fire","time":0}}]}"#
    let notes = EditAgentRepair.problems(in: raw, duration: 60, playhead: 0, allowReads: false, request: request)
    #expect(notes.contains { $0.contains("random_cut") })
    #expect(notes.filter { $0.contains("요청에 없는") }.count == 3)
    let parsed = try #require(EditAgentPromptBuilder.parseLLMResponse(raw, engineLabel: "t", duration: 60, playhead: 0))
    #expect(EditAgentRelevance.filtered(parsed, request: request).actions.isEmpty)
    #expect(EditAgentRelevance.filtered(parsed, request: "세로 쇼츠로 바꾸고 불꽃 스티커 넣어줘").actions.count == 3)
    #expect(EditAgentRelevance.filtered(parsed, request: "알아서 재미있게 꾸며줘 부탁해").actions.count == 3)

    // 잘못 배운 예시와, 흔한 말만 겹치는 예시는 다시 보여 주지 않습니다.
    let bank = [EditAgentExample(request: "자막이 없는 것은 만들어", actionsJSON: #"[{"tool":"add_sticker","args":{"sticker":"fire"}}]"#),
                EditAgentExample(request: "영상 밝게 만들어줘", actionsJSON: #"[{"tool":"adjust_color","args":{"brightness":0.1}}]"#)]
    #expect(EditAgentExampleBank.relevant(to: request, in: bank).isEmpty)
    #expect(EditAgentExampleBank.relevant(to: "자막이 없는 곳 만들어줘", in: bank).isEmpty)
}

@Test func randomCutCombinesWithWholeVideoEdits() {
    let request = "v1, v2 장면을 랜덤하게 뽑아 1분짜리 세로 영상 만들고 전환 넣어줘"
    #expect(EditAgentLocalParser.intercept(request) == nil)
    let actions = [EditAgentAction(kind: .randomCut(.init(tracks: [1, 2], duration: 60))),
                   EditAgentAction(kind: .applyTransitionToAllClips(type: .crossDissolve, duration: 0.45))]
    #expect(!EditAgentLocalParser.violatesScope(actions, request: request))
    #expect(EditAgentLocalParser.violatesScope([actions[1]], request: "이 장면만 전환 넣어줘"))
    let raw = #"{"reply":"","actions":[{"tool":"random_cut","args":{"duration":60,"tracks":"1,2"}}]}"#
    #expect(EditAgentRepair.problems(in: raw, duration: 60, playhead: 0, allowReads: false, request: request).contains { $0.contains("set_aspect_ratio") })
}

/// 실제 프로젝트에서 나온 실패: 올려 둔 구간의 합이 요청보다 짧아 3분 대신 169초가 됐고 0.4초짜리 컷이 섞였습니다.
@Test func randomCutWidensToTheRestOfTheSourceOnlyWhenShort() throws {
    let project = threeTrackProject(long: 55)
    for seed in 0..<20 {
        var rng = SeededRNG(state: UInt64(seed))
        let out = try RandomTrackCut(tracks: [1, 2, 3], duration: 180).build(from: project, using: &rng).get()
        #expect(abs(out.project.totalDuration - 180) < 0.1)
        #expect(out.project.clips.allSatisfy { $0.effectiveDuration >= 0.99 })
        #expect(out.notes.contains { $0.contains("나머지") })
        for (_, clips) in Dictionary(grouping: out.project.clips, by: \.sourcePath) {
            let s = clips.sorted { $0.sourceStart < $1.sourceStart }
            #expect(zip(s, s.dropFirst()).allSatisfy { $0.sourceEnd <= $1.sourceStart + 0.001 })
        }
        // 충분할 때는 사용자가 고른 구간을 벗어나지 않습니다.
        let short = try RandomTrackCut(tracks: [1, 2, 3], duration: 60).build(from: project, using: &rng).get()
        #expect(short.notes.isEmpty)
        for clip in short.project.clips where clip.sourcePath == "/tmp/b.mp4" { #expect(clip.sourceStart >= 100 && clip.sourceEnd <= 155) }
    }
}

@Test func randomCutCanBeAskedAgainAfterTracksWereEmptied() throws {
    let request = "v1, v2,v3, v4에서 랜덤하게 영상과 음성을 뽑아서 3분짜리 영상 만들어줘"
    let cut = RandomTrackCut(tracks: [1, 2, 3, 4], duration: 180)
    #expect(EditAgentLocalParser.intercept(request)?.actions.map(\.kind) == [.randomCut(cut)])
    let bin = ["a", "b", "c", "d"].map { MediaBinAsset(sourcePath: "/tmp/\($0).mp4", duration: 400) }
        + [MediaBinAsset(sourcePath: "/tmp/still.png", duration: 5, isImage: true)]
    var project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 400, sourceStart: 0, sourceEnd: 3)], mediaBin: bin)
    // 원본에서 떼어 둔 음성은 새 컷의 음성과 겹치므로 빠지고, 따로 넣은 음악은 남습니다.
    project.audioTracks = [AudioBGMTrack(sourcePath: "/tmp/a.mp4", sourceDuration: 400), AudioBGMTrack(sourcePath: "/tmp/music.mp3", sourceDuration: 400)]
    var rng = SeededRNG(state: 3)
    let out = try cut.build(from: project, using: &rng).get()
    #expect(abs(out.project.totalDuration - 180) < 0.1)
    #expect(Set(out.project.clips.map(\.sourcePath)) == Set(bin.prefix(4).map(\.sourcePath)))
    #expect(out.project.clips.allSatisfy { !$0.isMuted })
    #expect(out.project.audioTracks.map(\.sourcePath) == ["/tmp/music.mp3"])
    #expect(out.notes.filter { $0.contains("보관함") }.count == 3)
}

@Test func translatedFolderAndSRTInteroperate() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("movie.mp4")
    let job = UUID()
    let store = try MediaSidecarStore(mediaURL: url, jobID: job, sttModel: "demo", sourceLanguage: "en")
    let original = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 1.125, endTime: 3.75, text: "Welcome")
    try store.saveTranscripts([original])
    let translation = TranslationSegment(transcriptID: original.id, jobID: job, targetLanguage: "ko", modelID: "demo", text: "어서\n오세요")
    try store.saveTranslations([translation], language: "ko", modelID: "demo", transcripts: [original])
    func load() -> [TranscriptCue] {
        MediaSidecarStore.subtitleCues(from: store.directoryURL, language: "ko", model: "demo")
    }
    let expected = try #require(load().first)
    #expect(expected.text == "어서\n오세요")
    for file in try FileManager.default.contentsOfDirectory(at: store.directoryURL, includingPropertiesForKeys: nil)
        where file.pathExtension != "srt" || !file.lastPathComponent.hasPrefix("translation-") {
        try FileManager.default.removeItem(at: file)
    }
    #expect(load() == [expected])
    #expect(MediaSidecarStore.exportedCues(for: url, language: "ko", model: "demo") == [expected])
    let text = SubtitleExporter.srt(cues: [.init(startTime: 1.125, endTime: 3.75, text: expected.text)])
    #expect(text.contains("00:00:01,125 --> 00:00:03,750"))
    #expect(SubtitleParser.parse(text) == [expected])
}

@Test func screenMetadataTracksTrimReverseAndRepeatedClips() throws {
    var clip = VideoClipSegment(sourcePath: "/tmp/metadata.mp4", sourceDuration: 10, sourceStart: 2, sourceEnd: 8)
    clip.isReversed = true
    var project = VideoEditProject(clips: [clip, .init(sourcePath: clip.sourcePath, sourceDuration: 10)])
    var card = ShotCard(id: 1, sourcePath: clip.sourcePath, start: 0, end: 10)
    card.screenSamples = [.init(time: 1, text: "trimmed", confidence: 1, bounds: .zero),
                          .init(time: 5, text: "SEOUL", confidence: 0.9, bounds: .zero)]
    let index = FootageIndex(cards: [card], visionLabel: "Apple Vision", sourceDurations: [clip.sourcePath: 10])
    project.footageIndex = try JSONDecoder().decode(FootageIndex.self, from: JSONEncoder().encode(index))
    #expect(index.timelineText(for: project).map { $0.time } == [3, 7, 11])
    #expect(index.timelineCards(for: project).first?.card.screenText == "SEOUL")
    let evidence = EditAgentGrounding.videoEvidence(project: project, request: "SEOUL", playhead: 3, selected: [])
    #expect(evidence.contains("SEOUL"))
    #expect(evidence.contains("화면 글자 OCR"))
}

@Test func screenTextFeedsVisionEditingThemesAndBRollWithoutSpeech() throws {
    let path = "/tmp/demo.mp4"
    let clip = VideoClipSegment(sourcePath: path, sourceDuration: 10, sourceStart: 2, sourceEnd: 8)
    var project = VideoEditProject(clips: [clip])
    var card = ShotCard(id: 1, sourcePath: path, start: 0, end: 10)
    let samples: [ScreenTextSample] = [
        .init(time: 1, text: "REMOVED", confidence: 1, bounds: .zero),
        .init(time: 3, text: "표지판", confidence: 0.98, bounds: .zero),
        .init(time: 5, text: "서울역", confidence: 0.93, bounds: .zero),
        .init(time: 6, text: "서울역", confidence: 0.92, bounds: .zero)
    ]
    card.screenSamples = samples
    card.screenText = ScreenTextSample.summary(samples)
    let index = FootageIndex(cards: [card], visionLabel: "Apple Vision", sourceDurations: [path: 10])
    project.footageIndex = index
    #expect(FootageIndexer.visionPrompt(cards: [card]).user.contains("서울역"))
    let hints = index.screenTextHints(for: project, query: "서울역 장면", limit: 1)
    #expect(hints == ["[3.00s · 93%] 서울역"])
    let prompt = AIEditPromptBuilder.buildPrompt(project: project, signals: nil, recipe: nil, userInstruction: "서울역 장면")
    #expect(prompt.user.contains("서울역"))
    #expect(!prompt.user.contains("REMOVED"))
    let report = MultimodalReportBuilder.build(project: project, signals: nil, footageIndex: index, recognizedPeople: [], bgmBankItems: [])
    #expect(report.text.screenTextCount == 3)
    #expect(report.text.screenTextHints?.count == 2)
    #expect(!report.text.hasTranscript && report.text.cueCount == 0 && report.text.wordsPerMinute == 0)
    let theme = MultimodalThemePromptBuilder.buildUserPrompt(report: report, options: .init())
    #expect(theme.contains("서울역") && !theme.contains("REMOVED"))
    var asset = MediaBinAsset(sourcePath: path, duration: 10, inPoint: 2, outPoint: 8)
    asset.screenSamples = samples
    #expect(BRollPlanner.score(text: "서울역 주변", asset: asset) > BRollPlanner.score(text: "다른 곳", asset: asset))
    let list = BRollPlanner.llmPrompt(cues: [], assets: [asset]).user
    #expect(list.contains("서울역") && !list.contains("REMOVED"))
}

@Test func twoStageCandidatesKeepCaptionAndSoundSeparate() {
    let project = projectWithLines()
    let pair = EditAgentIntent.direct("8초에 ‘시작’ 자막 넣고 우쉬 효과음도 같이 넣어줘", project: project, playhead: 0)
    #expect(pair?.count == 2)
    #expect(pair?.first?.kind == .addSubtitleAt(time: 8, text: "시작"))
    if case .insertSFX(let id, _, let time) = pair?.last?.kind {
        #expect(id == "sfx-whoosh" && time == 8)
    } else { Issue.record("Expected a sound effect, not another caption") }
    #expect(EditAgentIntent.pairedActions("8초에 ‘시작’ 자막 넣고 우쉬 소리는 넣지마", project: project) == nil)
}

@Test func twoStageCandidatesRequireDistinctSceneEvidence() {
    var project = projectWithLines()
    let question = "인공지능 장면은 삭제하고 질문 부분은 빠르게 해줘"
    let pair = EditAgentIntent.pairedActions(question, project: project)
    #expect(pair?.first?.kind == .cutRange(start: 10, end: 14))
    #expect(pair?.last?.kind == .setSpeedRange(start: 20, end: 23, rate: 1.5))
    project.subtitleTracks[0].cues.append(.init(startTime: 40, endTime: 45, text: "두 번째 질문"))
    #expect(EditAgentIntent.pairedActions(question, project: project) == nil)
}
