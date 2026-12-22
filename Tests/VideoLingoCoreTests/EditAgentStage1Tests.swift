import Foundation
import Testing
@testable import VideoLingoCore

@Test func editAgentCatalogDrivesPromptSchemaAndDecoder() throws {
    let names = EditAgentCatalog.tools.map(\.name)
    #expect(Set(names).count == names.count)
    for tool in EditAgentCatalog.tools {
        let args = try JSONSerialization.jsonObject(with: Data(tool.example.utf8)) as! [String: Any]
        if tool.group == .read {
            #expect(EditAgentCatalog.readToolNames.contains(tool.name))
        } else if tool.group == .ask {
            #expect(EditAgentQuestion.decode(args) != nil, "\(tool.name)")
        } else {
            // 모든 편집·제어 도구의 예시가 해석돼야 합니다(목록과 해석기가 어긋나지 않게).
            #expect(EditAgentPromptBuilder.decodeForTesting(tool: tool.name, args: args, duration: 60, playhead: 5) != nil, "\(tool.name)")
        }
        #expect(EditAgentCatalog.systemPrompt(allowReads: true).contains("- \(tool.name) "))
    }
    #expect(!EditAgentCatalog.systemPrompt(allowReads: false).contains("search_transcript"))
    for allow in [true, false] {
        let schema = EditAgentCatalog.responseSchema(allowReads: allow)
        let obj = try JSONSerialization.jsonObject(with: Data(schema.schemaJSON.utf8)) as! [String: Any]
        let items = ((obj["properties"] as! [String: Any])["actions"] as! [String: Any])["items"] as! [String: Any]
        #expect((items["anyOf"] as! [Any]).count == EditAgentCatalog.tools.count - (allow ? 0 : EditAgentCatalog.readToolNames.count))
    }
    // 새 도구들
    let sticker = EditAgentPromptBuilder.decodeForTesting(tool: "add_sticker", args: ["sticker": "lol", "time": 4], duration: 60, playhead: 0)
    #expect(sticker?.kind == .addSticker(id: "lol", time: 4, duration: 2, position: "topRight"))
    #expect(EditAgentPromptBuilder.decodeForTesting(tool: "add_sticker", args: ["sticker": "nope"], duration: 60, playhead: 0) == nil)
    #expect(EditAgentPromptBuilder.decodeForTesting(tool: "add_subtitle", args: ["text": "hi", "time": 7], duration: 60, playhead: 0)?.kind
        == .addSubtitleAt(time: 7, text: "hi"))
}

@Test func editAgentReadCallsAndGrounding() {
    let raw = #"{"reply":"찾아볼게요","actions":[{"tool":"search_transcript","args":{"query":"인공지능"}},{"tool":"cut_range","args":{"start":0,"end":2}}]}"#
    let reads = EditAgentPromptBuilder.parseReadCalls(raw)
    #expect(reads.count == 1 && reads[0].tool == "search_transcript")

    var cues = [
        EditableSubtitleCue(startTime: 0, endTime: 2, text: "반갑습니다 오늘 이야기"),
        EditableSubtitleCue(startTime: 2.3, endTime: 5.6, text: "인공지능이 방송 편집을\n어떻게 바꾸는지"),
        EditableSubtitleCue(startTime: 5.7, endTime: 7.3, text: "현장의 목소리를 들어 보겠습니다"),
    ]
    cues[0].speaker = "김하늘"
    let project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 30, sourceStart: 0, sourceEnd: 8)],
                                   subtitleTracks: [EditableSubtitleTrack(name: "ko", language: "ko", cues: cues)])
    let hits = EditAgentGrounding.searchTranscript(project, query: "인공지능 얘기하는 부분")
    #expect(hits.map(\.start) == [2.3])
    #expect(EditAgentGrounding.searchTranscript(project, query: "김하늘").map(\.start) == [0])
    let text = EditAgentGrounding.runRead(tool: "search_transcript", args: ["query": "현장"], project: project)
    #expect(text.contains("[5.7~7.3초]"))
    #expect(EditAgentGrounding.runRead(tool: "list_clips", args: [:], project: project).contains("#1 0.0~8.0초 a.mp4"))
    #expect(EditAgentGrounding.runRead(tool: "find_shots", args: ["query": "x"], project: project).contains("영상 색인이 없습니다"))
    let block = EditAgentGrounding.contextBlock(for: "아무거나", project: project, playhead: 0)
    #expect(block.contains("전체 3줄") && block.contains("김하늘: 반갑습니다"))
    let prompt = EditAgentPromptBuilder.buildUserPrompt(userRequest: "q", project: project, currentTime: 0, selectedClipIDs: [], recentHistory: [],
                                                        readResults: ["search_transcript(\"x\"): 일치하는 대사 없음"])
    #expect(prompt.contains("[조회 결과]") && prompt.contains("[대사"))
    // 실제 모델로 확인할 때 쓸 프롬프트를 임시 폴더에 남깁니다.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vl-agent-prompt")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? EditAgentCatalog.systemPrompt(allowReads: true).write(to: dir.appendingPathComponent("system.txt"), atomically: true, encoding: .utf8)
    try? EditAgentCatalog.responseSchema(allowReads: true).schemaJSON.write(to: dir.appendingPathComponent("schema.json"), atomically: true, encoding: .utf8)
    try? EditAgentPromptBuilder.buildUserPrompt(userRequest: "{{REQ}}", project: project, currentTime: 0, selectedClipIDs: [], recentHistory: [])
        .write(to: dir.appendingPathComponent("user.txt"), atomically: true, encoding: .utf8)
}

/// 같은 요청 안의 구간 편집은 모두 원래 시각 기준으로 한 번에 적용됩니다(에이전트 실행이 이렇게 묶어 보냄).
@Test func editAgentRangeOpsUseRequestTimeline() {
    let project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/tmp/a.mp4", sourceDuration: 30, sourceStart: 0, sourceEnd: 20)])
    let plan = AIEditPlan(summary: "t", operations: [
        AIEditOperation(kind: .cutRange(start: 0, end: 3), reason: ""),
        AIEditOperation(kind: .setSpeed(start: 10, end: 12, rate: 2), reason: ""),
    ])
    let conform = AIEditConform(plan, project: project)
    #expect(conform.issue == nil)
    let out = AIEditPlanExecutor.apply(plan, to: project).project
    let fast = out.clips.first { abs($0.playbackRate - 2) < 1e-9 }
    #expect(fast.map { abs($0.sourceStart - 10) < 1e-6 && abs($0.sourceEnd - 12) < 1e-6 } == true)
    #expect(abs(out.totalDuration - 16) < 1e-6)          // 20 − 3 − 1
    #expect(abs(conform.outputTime(for: 13) - 9) < 1e-6) // 12초 이후는 3초 자르기 + 1초 단축만큼 당겨짐
}

@Test func editDirectorCommandBoundaries() {
    func parse(_ q: String) -> [EditAgentAction]? {
        EditAgentLocalParser.parse(q, duration: 120, playhead: 30, selection: 10..<20)?.actions
    }
    for q in ["9:16으로 바꾸지 마","잡음 제거하지 마","여기에 우쉬 효과음 넣지 마","밝게 하지 마","4K 60fps로 설정하지 마","첫 장면만 밝게 해줘"] {
        #expect(parse(q)?.isEmpty == true)
    }
    for q in ["9:16으로 바꿔줘","잡음 제거해 줘","여기에 우쉬 효과음 넣어 줘","영상 전체를 밝게 해줘","잡음 제거 말고 밝기만 올려줘"] {
        #expect(parse(q)?.count == 1)
    }
    #expect(parse("자막에 ‘잡음 제거하지 마’라고 써줘")?.first?.kind == .addSubtitleAtPlayhead(text: "잡음 제거하지 마"))
}

@Test func editDirectorRanksJointEvidence() {
    var p = VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 20)])
    p.footageIndex = FootageIndex(cards: [
        .init(id: 1, sourcePath: "/a", start: 0, end: 5, visual: "바다"),
        .init(id: 2, sourcePath: "/a", start: 5, end: 9, speaker: "민지", visual: "바다"),
        .init(id: 3, sourcePath: "/b", start: 9, end: 11, speaker: "민지", visual: "바다")
    ], visionLabel: "test", sourceDurations: ["/a": 20])
    let matches = EditAgentGrounding.sceneMatches(p, query: "민지 바다")
    #expect(matches.count == 2)
    #expect(matches.first?.contains("민지") == true)
}

@Test func directorPreservesConstraintsAndRemembersChoices() {
    var p = VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 30)])
    p.subtitleTracks = [.init(cues: [.init(startTime: 4, endTime: 6, text: "오늘의 인터뷰입니다")])]
    let plan = EditDirector.plan(p, brief: "숏폼 전체 길이 유지 원음 유지", choices: ["색감":-1])
    #expect(plan.actions.contains { plan.roles[$0.id] == "색감" && !$0.isEnabled })
    #expect(plan.actions.contains { plan.roles[$0.id] == "화면" && $0.isEnabled })
    #expect(!plan.actions.contains { $0.isDestructiveCut || plan.roles[$0.id] == "음성" })
    let normal = EditDirector.plan(p, brief: "숏폼")
    #expect(normal.actions.contains { $0.isDestructiveCut })
}

@Test func directorRepairKeepsTextAndProtectsTimedWords() {
    var p = VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 10)])
    p.subtitleTracks = [.init(cues: [.init(startTime: 6, endTime: 12, text: "끝입니다")])]
    let result = EditDirector.repair(p)
    #expect(result.subtitleTracks[0].cues[0].endTime <= 10)
    #expect(result.subtitleTracks[0].cues[0].text == "끝입니다")
    #expect(EditDirector.review(result).count < EditDirector.review(p).count)
    p.subtitleTracks[0].cues[0].wordStarts = [6]
    #expect(EditDirector.repair(p) == p)
}

@Test func sceneAnalysisPreservesDialogueAndVisualBoundaries() throws {
    let clip = VideoClipSegment(sourcePath: "/test", sourceDuration: 12)
    var project = VideoEditProject(clips: [clip])
    project.subtitleTracks = [EditableSubtitleTrack(cues: [.init(startTime: 2, endTime: 4, text: "대화")])]
    let cards = FootageIndexer.visualCards(path: "/test", duration: 12, cuts: [6, 3, 9, 3, 11.99], firstID: 1)
    #expect(cards.map(\.start) == [0, 3, 6, 9])
    #expect(FootageIndexer.attachingDialogue(to: cards, project: project).map(\.transcript) == ["대화", "대화", "", ""])
    let old = FootageIndex(cards: cards, visionLabel: "Apple Vision", sourceDurations: ["/test": 12])
    let decoded = try JSONDecoder().decode(FootageIndex.self, from: JSONEncoder().encode(old))
    #expect(decoded.sourceVersions == nil)
    #expect(decoded.covers(project))
    #expect(!decoded.covers(VideoEditProject(clips: [.init(sourcePath: "/test", sourceDuration: 13)])))
}

@Test func sceneAnalysisMapsRepeatedEventsAndSpeedCurves() {
    let first = VideoClipSegment(sourcePath: "/test", sourceDuration: 12)
    var second = VideoClipSegment(sourcePath: "/test", sourceDuration: 12)
    second.playbackRate = 2
    second.isReversed = true
    let project = VideoEditProject(clips: [first, second])
    var cards = FootageIndexer.visualCards(path: "/test", duration: 12, cuts: [3], firstID: 1)
    for i in cards.indices { cards[i].evidence = [.init("박수", start: 2, end: 4)] }
    let index = FootageIndex(cards: cards, visionLabel: "", sourceDurations: ["/test": 12])
    #expect(index.timelineCards(for: project).map { $0.start } == [0, 3, 12, 16.5])
    #expect(index.eventRanges(in: project, labels: ["박수"], lead: 3, tail: 2) ==
            [AITimeRange(start: 0, end: 6), AITimeRange(start: 13, end: 18)])
    second.speedCurve = SpeedCurveConfig(preset: .montage)
    for time in stride(from: 0.0, through: 12, by: 0.5) {
        #expect(abs(second.sceneSourceTime(offset: second.sceneOffset(for: time)) - time) < 0.001)
    }
    second.freezeFrame = FreezeFrameConfig(sourceTime: 3, duration: 4)
    #expect(second.sceneInterval(start: 0, end: 3) == nil)
    #expect(second.sceneInterval(start: 3, end: 6) == 0..<4)
}

@Test func featureWikiTracksRealCatalogAndRespectsLookupRounds() {
    let docs = EditFeatureWiki.pages
    #expect(docs.compactMap(\.tool) == EditAgentCatalog.tools)
    for page in docs {
        #expect(EditFeatureWiki.search(page.title).contains(page))
        if let spec = page.tool {
            #expect(page.markdown.contains(spec.example))
            #expect(EditFeatureWiki.search(spec.name).first?.tool?.name == spec.name)
        }
    }
    let hits = EditFeatureWiki.search("대사 검색 후 자막 고쳐줘")
    #expect(hits.contains { $0.tool?.name == "search_transcript" })
    #expect(hits.contains { $0.tool?.name == "edit_subtitle" })
    for compact in [true, false] {
        let prompt = EditAgentCatalog.systemPrompt(allowReads: true, wiki: hits, compact: compact)
        #expect(prompt.contains("## 편집 기능 위키 검색 결과"))
        #expect(prompt.contains("자막 수정"))
        #expect(prompt.contains("search_transcript"))
        let final = EditAgentCatalog.systemPrompt(allowReads: false, wiki: hits, compact: compact)
        #expect(!final.contains("search_transcript"))
        #expect(final.contains("edit_subtitle"))
    }
}

@Test func featureWikiSearchDistinguishesEditingFromLookupAndQuestions() {
    for query in ["하일라이트 영상 만들어", "하이라이트 만드는 방법"] {
        let hits = EditFeatureWiki.search(query)
        #expect(hits.first?.title == "하이라이트 편집")
        #expect(!hits.contains { $0.tool?.name == "find_people_info" })
    }
    let hits = EditFeatureWiki.search("노이즈 줄이고 디졸브 넣고 4K 60fps로 바꿔줘")
    let names = Set(hits.compactMap { $0.tool?.name })
    #expect(names.isSuperset(of: ["configure_voice", "apply_transitions", "set_export_preset"]))
    #expect(EditFeatureWiki.search("인물 이름 찾아줘").first?.tool?.name == "find_people_info")
    #expect(EditFeatureWiki.search("자막 오타 고쳐줘").first?.tool?.name == "edit_subtitle")
    #expect(EditFeatureWiki.search("잡음 줄이기").first?.tool?.name == "configure_voice")
    #expect(EditFeatureWiki.search("무음 제거").first?.tool?.name == "remove_silences")
    #expect(EditFeatureWiki.isHelpQuestion("하이라이트 어떻게 만들어?"))
    #expect(EditFeatureWiki.isHelpQuestion("잔향 제거 기능 지원해?"))
    #expect(EditFeatureWiki.isHelpQuestion("하일라이트 영상 만들 수 있어?"))
    #expect(EditFeatureWiki.isHelpQuestion("하이라이트 만드는 방법 설명해줘"))
    #expect(EditFeatureWiki.manual("노이즈").contains("음성 보정"))
    #expect(!EditFeatureWiki.manual("노이즈").contains("noiseReduction"))
    #expect(!EditFeatureWiki.isHelpQuestion("하이라이트 영상 만들어줘"))
    #expect(EditFeatureWiki.search("xyz987xyz").isEmpty)
    #expect(EditFeatureWiki.context(hits, allowReads: true, limit: 850).count <= 850)
    #expect(!EditFeatureWiki.context(EditFeatureWiki.search("노이즈 ZZ_PRIVATE_42"), allowReads: true).contains("ZZ_PRIVATE_42"))
}


@Test func agentVideoEvidenceUsesTimelineAndBoundsPrompt() {
    var clip = VideoClipSegment(sourcePath: "/private/raw.mov", sourceDuration: 30, sourceStart: 10, sourceEnd: 20)
    clip.playbackRate = 2
    var project = VideoEditProject(clips: [clip, clip])
    var shot = ShotCard(id: 1, sourcePath: clip.sourcePath, start: 12, end: 16, visual: "해변", people: 2)
    shot.screenText = "결승전\n시작"
    shot.evidence = [.init("박수", start: 13, end: 15)]
    let removed = ShotCard(id: 2, sourcePath: clip.sourcePath, start: 1, end: 4, visual: "삭제된 장면")
    project.footageIndex = .init(cards: [removed, shot], visionLabel: "test", sourceDurations: [clip.sourcePath: 30])
    let profile = VideoEditSignalProfile(sourcePath: clip.sourcePath, duration: 30, silences: [.init(start: 17, end: 18)])
    let block = EditAgentGrounding.videoEvidence(project: project, request: "박수 장면", playhead: 0, selected: [], profile: profile)
    #expect(block.contains("1.5–2.5초 · V1 신호 · 박수"))
    #expect(block.contains("6.5–7.5초 · V1 신호 · 박수"))
    #expect(block.contains("3.5–4.0초 · V1 신호 · 무음"))
    #expect(block.contains("결승전 시작"))
    #expect(!block.contains("삭제된 장면") && !block.contains("/private"))
    let prompt = EditAgentPromptBuilder.buildUserPrompt(userRequest: "박수 장면", project: project, currentTime: 0, selectedClipIDs: [], videoEvidence: block)
    #expect(prompt.contains(block) && prompt.hasSuffix("박수 장면"))
    let small = EditAgentGrounding.videoEvidence(project: project, request: "박수", playhead: 0, selected: [], budget: 90)
    #expect(small.count <= 90 && small.contains("박수"))
    project.footageIndex?.sourceDurations[clip.sourcePath] = 5
    #expect(!EditAgentGrounding.videoEvidence(project: project, request: "박수", playhead: 0, selected: []).contains("박수"))
}

@Test func agentTranscriptSearchPairsAnswersAndDecodesOldTurns() throws {
    var record = ChatRecord(projectID: UUID())
    let legacy = ChatTurn(user: true, text: "키보드 입력")
    let decoded = try JSONDecoder().decode(ChatTurn.self, from: JSONEncoder().encode(legacy))
    #expect(decoded.voiceInput == nil)
    record.append(decoded)
    var spoken = ChatTurn(user: true, text: "목소리로 질문")
    spoken.voiceInput = true
    record.append(spoken)
    record.append(ChatTurn(user: false, text: "첫 번째 답변"))
    record.append(ChatTurn(user: false, text: "완료했습니다"))
    record.append(ChatTurn(user: true, text: "다음 작업"))
    let reload = try JSONDecoder().decode(ChatRecord.self, from: JSONEncoder().encode(record))
    let exchange = reload.exchanges(voiceOnly: true, query: "완료")
    #expect(exchange.count == 1 && exchange.first?.question.id == spoken.id)
    #expect(exchange.first?.replies.count == 2)
    #expect(reload.exchanges(voiceOnly: false).count == 3)
}


@Test func visionEditingCuesSurviveSavingAndReachTheAgent() throws {
    let json = #"{"shots":[{"n":1,"visual":"달리던 선수가 멈춤","change":"결승선을 넘음","role":"action","priority":5,"reason":"두 팔을 올리는 장면"},{"n":2,"visual":"다음 장면","role":"invalid","priority":999}]}"#
    let items = FootageIndexer.parseVision(json, count: 2)
    #expect(items[2]?.cue.priority == 0 && items[2]?.cue.role == "neutral")
    var project = VideoEditProject(clips: [.init(sourcePath: "/sample", sourceDuration: 30)])
    var card = ShotCard(id: 1, sourcePath: "/sample", start: 12, end: 15, visual: try #require(items[1]?.visual))
    card.editCue = items[1]?.cue
    let index = FootageIndex(cards: [card], visionLabel: "test", sourceDurations: ["/sample": 30])
    project.footageIndex = try JSONDecoder().decode(FootageIndex.self, from: JSONEncoder().encode(index))
    let block = EditAgentGrounding.videoEvidence(project: project, request: "결승선", playhead: 0, selected: [])
    #expect(block.contains("12.0–15.0초 · V1 비전 LLM"))
    #expect(block.contains("중요도 5/5") && block.contains("결승선을 넘음"))
    #expect(EditAgentGrounding.findShots(project, query: "결승선").first?.contains("두 팔") == true)
    #expect(FootageIndexer.line(card).contains("주요 동작"))
}

@Test func wikiAndInspectionUseTheSameCommands() {
    for theme in ProductionTheme.allCases {
        #expect(EditFeatureWiki.search(theme.rawValue).contains { $0.detail == theme.guide })
    }
    #expect(EditFeatureWiki.search("뮤비 만들어줘").contains { $0.detail == ProductionTheme.music.guide })
    #expect(EditFeatureWiki.Inspection.match("OCR 분석") == .ocr)
    #expect(EditFeatureWiki.Inspection.match("영상 전체 분석해줘") == .full)
    #expect(EditFeatureWiki.Inspection.match("영상 정보 보기") == .overview)
    #expect(EditFeatureWiki.Inspection.match("영상 정보 보기 방법은?") == nil)
    #expect(EditFeatureWiki.search("자체 자막").contains { $0.title == "화면 글자 분석" })
}

@Test func editEvidenceRoutingAndIsolation() {
    typealias Source = EditEvidenceSource
    #expect(Source.route("자막 쉽게 넣는 법", lookup: "find_shots", help: true).isEmpty)
    #expect(Source.route("전체를 1.5배속으로 해줘").isEmpty)
    #expect(Source.route("자막 잠깐 숨겨줘").isEmpty)
    #expect(Source.route("시장 장면은 빼고 바다 장면은 느리게 보여줘") == [.dialogue, .scenes])
    #expect(Source.route("민지가 등장하는 장면", names: ["민지"]) == [.people, .scenes])
    #expect(Source.route("민지만 찾아줘", names: ["민지"]) == [.people])
    #expect(Source.route("화면에 나오는 글자 검색", lookup: "search_transcript").contains(.screen))
    #expect(Source.route("자체 자막 읽어줘", lookup: "search_transcript") == [.screen])
    #expect(Source.route("바다 얘기 부분") == [.dialogue])
    #expect(Source.route("하이라이트 만들어줘") == Set(Source.allCases))
    let clip = VideoClipSegment(sourcePath: "/private/test.mov", sourceDuration: 20, sourceStart: 0, sourceEnd: 20)
    var project = VideoEditProject(clips: [clip])
    var shot = ShotCard(id: 1, sourcePath: clip.sourcePath, start: 5, end: 8, visual: "해변")
    shot.screenText = "축제"
    project.footageIndex = .init(cards: [shot], visionLabel: "test", sourceDurations: [clip.sourcePath: 20])
    func block(_ sources: Set<Source>) -> String {
        EditAgentGrounding.videoEvidence(project: project, request: "영상", playhead: 0, selected: [], sources: sources)
    }
    #expect(block([.screen]).contains("축제") && !block([.screen]).contains("해변"))
    #expect(block([.scenes]).contains("해변") && !block([.scenes]).contains("축제"))
    #expect(!block([.people]).contains("해변") && !block([.people]).contains("축제"))
}

@Test func agentPersonEvidenceUsesEditedTimelineAndExcludesUnrequestedNames() {
    var clip = VideoClipSegment(sourcePath: "/edited.mov", sourceDuration: 30, sourceStart: 10, sourceEnd: 20)
    clip.playbackRate = 2
    let seen = PersonAppearanceSegment(sourcePath: clip.sourcePath, sourceDuration: 30, startTime: 12, endTime: 16)
    let person = RecognizedPerson(name: "민지", colorHex: "#fff", appearances: [seen])
    let project = VideoEditProject(clips: [clip])
    func block(_ source: EditEvidenceSource) -> String {
        EditAgentGrounding.videoEvidence(project: project, request: "누가", playhead: 0, selected: [],
            people: [person], sources: [source])
    }
    #expect(block(.people).contains("1.0–3.0초 · V1 인물 · 민지"))
    #expect(!block(.screen).contains("민지"))
}

@Test func previewRequiresAllOriginalCutIntervals() {
    let p = VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 60)])
    let q = "5초에서 8초까지와 45초에서 50초까지 두 구간을 삭제하고 남은 부분을 순서대로 이어줘."
    let cuts = EditAgentIntent.requestedCuts(q) ?? []
    #expect(cuts.count == 2)
    #expect(!EditAgentVerifier.preview(Array(cuts.prefix(1)), project: p, request: q).problems.isEmpty)
    let preview = EditAgentVerifier.preview(cuts, project: p, request: q)
    #expect(preview.problems.isEmpty)
    #expect(preview.project.totalDuration == 52)
    #expect(preview.project.clips.map(\.sourceStart) == [0, 8, 50])
    #expect(p.totalDuration == 60)
    #expect(EditAgentIntent.requestedCuts("5초부터 10초까지와 30초부터 40초까지 삭제하지 마") == nil)
    #expect(EditAgentIntent.requestedCuts("5초부터 10초까지 삭제하고 30초부터 40초까지 두 배속") == nil)
}

@Test func readOnlyAndConditionalNegation() {
    let q = "빨간 우산의 시각을 알려줘. 편집하지 마."
    #expect(EditAgentIntent.isMixed(q))
    #expect(EditAgentIntent.readOnlyQuestion(q))
    #expect(!EditAgentIntent.readOnlyQuestion("‘편집하지 마’ 자막 넣어줘"))
    #expect(!EditAgentIntent.readOnlyQuestion("색은 바꾸지 말고 1.5배속으로 해줘"))
    let p = VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 60)])
    #expect(!EditAgentVerifier.preview([.init(kind: .splitAt(time: 15))], project: p, request: q).problems.isEmpty)
}

@Test func timedOCRRequiresSimultaneousAppearance() {
    var p = VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 60)])
    var card = ShotCard(id: 1, sourcePath: "/a", start: 32, end: 40)
    card.screenSamples = [33.0, 36.0].map { .init(time: $0, text: "BLUE HARBOR", confidence: 1, bounds: .zero) }
    p.footageIndex = .init(cards: [card], visionLabel: "test", sourceDurations: ["/a":60])
    let seen = PersonAppearanceSegment(sourcePath: "/a", sourceDuration: 60, startTime: 34, endTime: 38)
    let person = RecognizedPerson(name: "민지", colorHex: "#fff", appearances: [seen])
    let q = "민지가 나오면서 화면에 BLUE HARBOR가 보이는 시각에 ‘항구 도착’ 자막을 하나만 넣어줘."
    if case .resolved(let action, _) = EditAgentIntent.screenAnchor(q, project: p, people: [person]) {
        #expect(action.kind == .addSubtitleAt(time: 36, text: "항구 도착"))
    } else { Issue.record("교집합을 찾지 못함") }
    if case .unclear = EditAgentIntent.screenAnchor(q, project: p, people: []) {} else { Issue.record("인물 정보 누락") }
    let split = "화면에 BLUE HARBOR 글자가 보이는 시각에서 클립을 한 번만 분할해줘. 대사 기준으로 자르지 마."
    if case .unclear = EditAgentIntent.screenAnchor(split, project: p, people: []) {} else { Issue.record("복수 시각") }
}

@Test func newCaptionCoversExactlyTheFreezeAndPreservesSpeech() {
    var p = VideoEditProject(clips: [.init(sourcePath: "/a", sourceDuration: 60)])
    let track = EditableSubtitleTrack(name: "대사")
    p.subtitleTracks = [track]
    p = EditTimelineEngine.addCue(in: p, trackID: track.id, startTime: 20, text: "원래 대사").project
    let actions: [EditAgentAction] = [.init(kind: .editSubtitle(time: 20, text: "새 제목")), .init(kind: .insertFreezeFrame(duration: 2, time: 20))]
    let request = "화면 2초 멈추고 ‘새 제목’ 자막 넣어줘"
    let fixed = EditAgentIntent.corrected(actions, request: request, project: p)
    let preview = EditAgentVerifier.preview(fixed, project: p, request: request)
    #expect(preview.pairedFreeze)
    #expect(preview.project.totalDuration == 62)
    let cues = preview.project.subtitleTracks.flatMap(\.cues)
    #expect(cues.contains { $0.startTime == 20 && $0.endTime == 22 && $0.text == "새 제목" })
    #expect(cues.contains { $0.startTime == 22 && $0.text == "원래 대사" })
}
