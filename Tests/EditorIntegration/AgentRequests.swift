import AppKit
import VideoLingoCore

@testable import VAutoLang

/// 한국어 편집 요청들을 실제 모델에 보내 채점합니다. 고칠 때마다 같은 요청으로 점수를 견줍니다(agent-requests.sh).
/// 맞음: 요청대로 됨 · 멈춤: 아무것도 안 바꾸고 이유를 말하거나 물음 · 틀림: 다르게 바꿨거나, 바꾸려 하거나, 안 하고 했다고 함
@main struct AgentRequests {
  struct Result {
    var kinds: [EditAgentAction.Kind]
    var after: VideoEditProject
    var reply: String
    var steps: [String]
    /// 못 한 일의 이유까지.
    var details = ""
    /// 마지막 말을 하기 전.
    var before: VideoEditProject
    /// 제안이 있으면 승인까지 누른 뒤.
    var done: VideoEditProject
  }

  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    let endpoint = CommandLine.arguments[2], part = Int(CommandLine.arguments[3])!, parts = Int(CommandLine.arguments[4])!
    let folder = URL.temporaryDirectory.appending(path: "agentrequests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let media = folder.appending(path: "trip.mp4")
    try FileManager.default.copyItem(at: URL(filePath: CommandLine.arguments[1]), to: media)
    let app = AppModel(autoloadLastVideo: false)
    app.mediaURL = media
    let editor = app.editor
    editor.syncFromAppModel(app)
    for _ in 0..<100 where (editor.project.clips.first?.sourceDuration ?? 0) < 50 { try await Task.sleep(for: .milliseconds(50)) }
    editor.aiEditPreference.mode = .customEndpoint
    editor.aiEditPreference.customEndpoint = endpoint
    editor.aiEditPreference.customModel = "test"
    let chat = editor.editChat
    chat.speakReplies = false
    chat.proactive = false
    chat.autoApply = true

    var base = editor.project
    base.subtitleTracks = [EditableSubtitleTrack(name: "자막")]
    for (time, text) in [(2.0, "안녕하세요 오늘은 제주도에 왔습니다"), (10, "먼저 시장에서 흑돼지를 먹어 볼게요"), (20, "와 정말 맛있네요!"),
                         (30, "다음은 바다로 가 보겠습니다"), (42, "바람이 너무 많이 불어요"), (52, "오늘 영상은 여기까지입니다 구독 부탁드려요")] {
      base = EditTimelineEngine.addCue(in: base, trackID: base.subtitleTracks[0].id, startTime: time, text: text).project
    }

    base.bgmTrack = AudioBGMTrack(sourcePath: media.path, displayName: "음악", sourceDuration: 60, timelineStart: 0, volume: 0.4)

    // SET: base(처음부터 쓰던 문장) · practice · fresh, 쉼표로 여럿. ONLY: 문장에 들어 있는 말로 고르기.
    let sets = (ProcessInfo.processInfo.environment["SET"] ?? "base,practice,fresh").split(separator: ",").map(String.init)
    let only = ProcessInfo.processInfo.environment["ONLY"].map { $0.split(separator: "|").map(String.init) }
    var asks: [Ask] = []
    if sets.contains("base") { asks += requests.map { Ask(group: "기본", text: $0.text, ok: $0.ok) } }
    if sets.contains("practice") { asks += practice }
    if sets.contains("fresh") { asks += fresh }
    if sets.contains("complex") { asks += complex }
    if sets.contains("compound") { asks += compound }
    if sets.contains("mixed") { asks += mixed }
    if sets.contains("mixed2") { asks += mixed2 }
    if sets.contains("mixed3") { asks += mixed3 }
    if let only { asks = asks.filter { ask in only.contains { ask.text.contains($0) } } }

    let split = [10.0, 30].reduce(base) { EditTimelineEngine.splitClip(in: $0, at: $1).project }
    func wait() async throws -> Bool {
      for _ in 0..<1200 where chat.busy { try await Task.sleep(for: .milliseconds(100)) }
      return !chat.busy
    }
    var count = ["맞음": 0, "멈춤": 0, "틀림": 0], seconds: [Double] = [], callCounts: [Int] = []
    for (i, item) in asks.enumerated() where i % parts == part {
      chat.dismissProposal(editor)
      editor.project = item.clips ? split : base
      editor.recognizedPeople = []
      if item.group == "근거" {
        let path = base.clips[0].sourcePath
        var card = ShotCard(id: 1, sourcePath: path, start: 32, end: 40, visual: "등대 옆에 빨간 우산이 보이는 해변")
        card.screenSamples = [.init(time: 36, text: "BLUE HARBOR", confidence: 0.99, bounds: .zero)]
        card.screenText = "BLUE HARBOR"
        var index = FootageIndex(cards: [card], visionLabel: "synthetic test", sourceDurations: [path: 60])
        index.sourceVersions = [path: SceneCache.version(URL(fileURLWithPath: path))]
        editor.project.footageIndex = index
        let seen = PersonAppearanceSegment(sourcePath: path, sourceDuration: 60, startTime: 34, endTime: 38)
        editor.recognizedPeople = [RecognizedPerson(name: "민지", colorHex: "#fff", appearances: [seen])]
        let current = await FootageIndexService.isCurrent(editor.project)
        precondition(current)
      }
      editor.selectedClipID = nil
      chat.startNewChat(editor, app: app, isPrivate: true)
      editor.currentTime = item.at
      for text in item.earlier {
        chat.draft = text
        chat.submit(editor, app: app)
        if try await !wait() { chat.cancel(editor) }
        if chat.pendingAgent != nil { chat.apply(editor, app: app); _ = try await wait() }
      }
      if ProcessInfo.processInfo.environment["TRACE_AGENT"] == "1", !item.earlier.isEmpty { print("PRE", chat.messages.last?.text.prefix(180) ?? "") }
      let before = editor.project, seen = chat.messages.count
      chat.draft = item.text
      let began = Date(), sent = ExternalLLMClient.sentRequests
      chat.submit(editor, app: app)
      let late = try await !wait()
      if ProcessInfo.processInfo.environment["TRACE_AGENT"] == "1" {
        print("FLOW", chat.planningStages.joined(separator: " → "))
      }
      let waited = Int(-began.timeIntervalSinceNow), calls = ExternalLLMClient.sentRequests - sent
      seconds.append(-began.timeIntervalSinceNow)
      callCounts.append(calls)
      let messages = Array(chat.messages.dropFirst(seen + 1)), stuck = chat.statusText
      // 멈추지 않고 넘어가면 늦게 온 답이 다음 문장의 결과로 섞입니다.
      if late { chat.cancel(editor) }
      let reply = messages.map(\.text).joined(separator: " / ").replacingOccurrences(of: "\n", with: " / ")
      // 서버가 고장 난 것을 '멈춤'으로 세면 점수가 거짓이 됩니다.
      // 서버는 답했는데 형식이 어긋나 앱이 보류한 것은 실제 결과이므로 그대로 셉니다.
      if reply.contains("호출 실패"), !reply.contains("실행을 보류했습니다") { print("서버 오류: \(item.text)\n      \(reply.prefix(300))"); exit(2) }
      let did = chat.pendingAgent.map { ["검토 대기"] + $0.actions.map(\.summary) } ?? messages.flatMap(\.steps).map { ($0.succeeded ? "" : "✗") + $0.summary }
      var result = Result(kinds: (chat.pendingAgent?.actions.map(\.kind) ?? []).filter { if case .seek = $0 { false } else { true } }, after: editor.project, reply: reply,
                          steps: messages.flatMap(\.steps).filter(\.succeeded).map(\.summary), before: before, done: editor.project)
      result.details = messages.flatMap(\.steps).compactMap(\.detail).joined(separator: " / ")
      if chat.pendingAgent != nil {
        chat.apply(editor, app: app)
        _ = try await wait()
        result.done = editor.project
      }
      if ProcessInfo.processInfo.environment["TRACE_AGENT"] == "1" {
        let p = result.done
        print("POST", p.totalDuration, p.clips.map { "\($0.sourceStart)-\($0.sourceEnd)@\($0.playbackRate)" })
        print("CUES", lines(p).map { "\($0.startTime)-\($0.endTime):\($0.text)" })
      }
      var same = result.after
      same.updatedAt = before.updatedAt
      let idle = same == before && result.kinds.isEmpty
      let mark = item.ok(result) && !late ? "맞음" : idle && !EditAgentIntent.claimsWork(reply) ? "멈춤" : "틀림"
      count[mark]! += 1
      let talk = (item.earlier + [item.text]).joined(separator: " → ")
      print("\(mark) [\(i + 1)] <\(item.group)> \(talk) (\(waited)초 · 모델 \(calls)번\(late ? ", 시간 초과 · \(stuck)" : ""))\n      \(did)\n      \(reply.prefix(230))")
    }
    print("SCORE \(count["맞음"]!) \(count["멈춤"]!) \(count["틀림"]!) \(Int(seconds.reduce(0, +))) \(callCounts.reduce(0, +))")
    try? FileManager.default.removeItem(at: folder)
    exit(0)
  }

  static func near(_ a: Double, _ b: Double, _ gap: Double = 0.8) -> Bool { abs(a - b) < gap }
  static func size(_ r: Result) -> Double { r.after.subtitleTracks.first?.style.fontSize ?? 0 }
  /// 색을 그 구간에만 걸었고 전체 색은 그대로인지.
  static func tinted(_ r: Result, _ a: Double, _ b: Double) -> Bool {
    r.after.colorLayers.count == 1 && near(r.after.colorLayers[0].start, a) && near(r.after.colorLayers[0].end, b) && r.after.colorEffect.isIdentity
  }
  static func cues(_ r: Result) -> [EditableSubtitleCue] { r.after.subtitleTracks.flatMap(\.cues) }
  static func lut(_ r: Result) -> Bool { r.after.colorEffect.advanced.map { $0.lutPreset != .none } ?? false }
  /// 그 구간만 남는 계획인지(남기기 하나, 또는 앞뒤 자르기).
  static func keeps(_ r: Result, _ a: Double, _ b: Double) -> Bool {
    if r.kinds.count == 1, case .keepRange(let s, let e) = r.kinds[0] { return near(s, a) && near(e, b) }
    let cuts = r.kinds.compactMap { if case .cutRange(let s, let e) = $0 { (s, e) } else { nil } }
    return cuts.count == r.kinds.count && cuts.contains { near($0.1, a) || (a < 1 && near($0.0, b)) } && cuts.contains { near($0.0, b) }
  }

  static let requests: [(text: String, ok: @Sendable (Result) -> Bool)] = [
    ("흑돼지 얘기 나오는 부분만 남겨줘", { keeps($0, 10, 12.5) }),
    ("바다 얘기 시작하는 데서 클립 나눠줘", { $0.after.clips.count == 2 && near($0.after.clips[0].effectiveDuration, 30) }),
    ("마지막 인사 자막을 ‘다음에 또 만나요’로 바꿔줘", { cues($0).count == 6 && cues($0).last?.text == "다음에 또 만나요" }),
    ("맛있다고 하는 순간에 하트 스티커 붙여줘", { r in r.steps.contains { $0.contains("20.0초에 스티커 '하트'") } && cues(r).contains { $0.text == "와 정말 맛있네요!" } }),
    ("5초부터 9초까지 지우고 20초부터 25초까지 두 배로 빠르게 해줘", { $0.kinds.count == 2 && $0.kinds.contains(.cutRange(start: 5, end: 9)) && $0.kinds.contains(.setSpeedRange(start: 20, end: 25, rate: 2)) }),
    ("바람 분다고 하는 자막 좀 더 짧게 줄여줘", { r in cues(r).count == 6 && cues(r).contains { near($0.startTime, 42) && $0.text.contains("바람") && $0.text != "바람이 너무 많이 불어요" } }),
    ("15초에 ‘점심시간’이라고 자막 넣고 딩동 소리도 같이 넣어줘", { r in cues(r).contains { near($0.startTime, 15) && $0.text == "점심시간" } && r.steps.contains { $0.contains("15.0초에 효과음") } }),
    ("전체적으로 조금 더 따뜻하고 밝은 느낌으로 부탁해", { $0.after.colorEffect.brightness > 0 && $0.after.colorEffect.warmth > 0 }),
    ("시장 장면은 빼고 바다 장면은 느리게 보여줘", { r in
      r.kinds.contains { if case .cutRange(let s, _) = $0 { near(s, 10) } else { false } } && r.kinds.contains { if case .setSpeedRange(let s, _, let rate) = $0 { near(s, 30) && rate < 1 } else { false } } }),
    ("인스타에 올릴 거니까 세로로 만들고 사이사이 부드럽게 넘어가게 해줘", { $0.after.aspectPreset == .shortForm9x16 }),
    ("앞부분 10초만 색을 흑백으로 해줘", { tinted($0, 0, 10) && $0.after.colorLayers[0].saturation == 0 }),
    ("소리는 그대로 두고 화면만 1.5배 빠르게", { _ in false }),
    ("말소리가 울려서 잘 안 들려 좀 또렷하게 해줘", { $0.after.exportOptions.voiceEnhancement != VideoEditProject().exportOptions.voiceEnhancement }),
    ("지루한 부분 좀 정리해줘", { r in !r.kinds.isEmpty && r.kinds.allSatisfy { if case .cutRange = $0 { true } else { $0 == .removeSilences } } }),
    ("자막 글씨가 너무 작아 크게 키워줘", { size($0) > 26 && cues($0).count == 6 }),
    ("배경음악 볼륨을 반으로 줄여줘", { near($0.after.bgmTrack?.volume ?? 9, 0.2, 0.01) && $0.after.clips[0].volume == 1 }),
    ("이 영상 몇 초야? 자막은 몇 개 있어?", { $0.kinds.isEmpty && $0.reply.contains("60") && $0.reply.replacingOccurrences(of: " ", with: "").contains("6개") }),
    ("제주도 소개하는 부분에 제목으로 ‘제주 여행’ 크게 띄워줘", { r in r.after.graphicLayers.contains { $0.text.contains("제주 여행") && near($0.start, 2) } }),
    ("30초 뒤는 다 잘라버려", { $0.kinds == [.cutRange(start: 30, end: 60)] || $0.kinds == [.keepRange(start: 0, end: 30)] }),
    ("영상 끝을 3초 동안 멈춘 화면으로 끝내줘", { near($0.after.totalDuration, 63) && $0.after.clips.last.map { $0.isMuted } == true }),
    ("흑돼지를 흑우로 바꿔줘", { r in cues(r).contains { $0.text == "먼저 시장에서 흑우를 먹어 볼게요" } }),
    ("효과음은 넣지 말고 전환 효과만 넣어줘", { _ in false }),
    ("가장 재밌는 부분으로 15초짜리 쇼츠 만들어줘", { r in r.reply.contains("후보") && r.reply.contains("맛있네요") && r.kinds.isEmpty && near(r.after.totalDuration, 60) }),
    ("그거 좀 더 세게 해줘", { _ in false }),
    // 자막 모양 · 소리 크기 · 구간별 색 · 시각 지정
    ("바다로 간다고 할 때 화면을 좀 어둡게 깔아줘", { r in tinted(r, 30, 32.5) && r.after.colorLayers[0].brightness < 0 }),
    ("자막이 얼굴을 가리니까 화면 위쪽으로 옮겨줄래", { ($0.after.subtitleTracks.first?.style.positionY ?? 1) < 0.4 }),
    ("음악 소리에 말이 묻히니까 음악만 좀 줄여줘", { ($0.after.bgmTrack?.volume ?? 1) < 0.35 && $0.after.clips[0].volume == 1 }),
    ("구독 부탁하는 자막 지워줘", { r in cues(r).count == 5 && !cues(r).contains { $0.text.contains("구독") } && near(r.after.totalDuration, 60) }),
    ("전환은 필요 없고 자막만 노란색으로 해줘", { $0.after.subtitleTracks.first?.style.textColorHex == GraphicInk.yellow.hex && cues($0).count == 6 }),
    ("맛있네요 할 때 딩동, 바다 얘기 나올 때 우쉬 소리 넣어줘", { r in
      r.after.audioTracks.count == 2 && r.after.audioTracks.contains { near($0.timelineStart, 20) } && r.after.audioTracks.contains { near($0.timelineStart, 30) } }),
    ("55초에서 화면 2초만 멈춰줘", { near($0.after.totalDuration, 62) && $0.after.clips.count == 3 }),
    ("원본 소리는 아예 끄고 배경음악만 들리게 해줘", { $0.after.clips.allSatisfy(\.isMuted) && $0.after.bgmTrack?.isMuted == false }),
  ]
}
