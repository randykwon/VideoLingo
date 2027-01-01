import AVFoundation
import AppKit
import SwiftUI
import VideoLingoCore

@testable import VAutoLang

/// 편집 모드의 더빙 클립을 봅니다: 원본 소리가 더빙 동안만 줄어드는지, 수백 줄이어도 트랙이 늘지 않는지, 화면.
/// 음성은 만들지 않고 정해진 높이의 소리를 대신 씁니다.
@main struct EditorDubCheck {
  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let env = ProcessInfo.processInfo.environment
    var failed = false
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failed = true } }
    let folder = FileManager.default.temporaryDirectory.appending(path: "editor-dub-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let speech = folder.appending(path: "speech.wav")
    try tone(1000, seconds: 2, to: speech)

    let app = AppModel(autoloadLastVideo: false), e = app.editor
    defer { e.teardown() }
    let cues = [(4.0, "화자 1", "안녕하세요."), (8, "화자 2", "반갑습니다."), (14, "화자 1", "날씨가 좋네요."), (20, "화자 2", "그러게요.")]
      .map { EditableSubtitleCue(startTime: $0.0, endTime: $0.0 + ($0.0 == 20 ? 4 : 2), text: $0.2, speaker: $0.1) }  // 마지막 줄은 더빙(2초)보다 원래 말(4초)이 깁니다.
    var project = VideoEditProject(clips: [VideoClipSegment(sourcePath: CommandLine.arguments[1], sourceDuration: 30)],
                                   subtitleTracks: [EditableSubtitleTrack(cues: cues)])
    project.dubbing = DubbingSettings(originalVolume: 0.1)
    let voices = EditorDubbing.voices(for: ["화자 1", "화자 2"], chosen: [:])
    func made(_ cues: [EditableSubtitleCue]) -> [EditorDubbing.Made] {
      EditorDubbing.lines(cues, range: nil, voices: voices).map { .init(line: $0, file: speech, duration: 2) }
    }
    project = EditorDubbing.placing(made(cues), language: "ko", range: nil, in: project)

    // 워커가 만든 목소리: 견본을 받은 뒤에만 고를 수 있습니다.
    let store = MadeVoices.shared, sample = try Data(contentsOf: speech), id = MadeVoices.id(sample)
    check(store.ready.isEmpty && SpeechVoice.choices.count == 6, "견본을 받기 전에는 원래 목소리만")
    let site = folder.appending(path: "site/v1/audio/voices")
    try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
    for name in ["manDeep", "womanHusky", "manElder"] { try sample.write(to: site.appending(path: name)) }
    let web = Process(), log = Pipe()
    web.executableURL = URL(filePath: "/usr/bin/python3")
    web.arguments = ["-u", "-c", "import http.server,sys,functools;s=http.server.ThreadingHTTPServer(('127.0.0.1',0),functools.partial(http.server.SimpleHTTPRequestHandler,directory=sys.argv[1]));print(s.server_address[1],flush=True);s.serve_forever()", folder.appending(path: "site").path]
    web.standardOutput = log
    web.standardError = FileHandle.nullDevice
    try web.run()
    defer { web.terminate() }
    let port = String(decoding: log.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let maker = SpeechWorker(name: "가짜", baseURL: URL(string: "http://127.0.0.1:\(port)")!, token: "")
    await store.update(from: [(maker, ["manDeep": id, "womanHusky": id, "manElder": "다른 지문", "later": id])])
    check(store.ready == [.womanHusky, .manDeep], "지문이 맞는 견본만 받음: \(store.ready)")
    check(SpeechVoice.women.last == .womanHusky && SpeechVoice.men.last == .manDeep && SpeechVoice.manDeep.sample != nil, "받은 목소리는 남녀 목록에 나오고 미리 들을 수 있음")
    check(store.usable(["manDeep": id, "womanHusky": "다른 지문"]) == [.manDeep], "견본이 다른 워커와는 섞어 쓰지 않음")

    // 내보내는 소리
    let built = try await VideoEditCompositionBuilder.build(project: project)
    let out = folder.appending(path: "mix.m4a")
    let session = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetAppleM4A)!
    session.audioMix = built.audioMix
    try await session.export(to: out, as: .m4a)
    let sound = try samples(out)
    let before = level(sound, 440, 1, 3), under = level(sound, 440, 4.4, 5.6), after = level(sound, 440, 11, 13)
    check(under < before * 0.2 && under > before * 0.03, "더빙 동안 원본 소리가 줄어듦 (\(percent(under / before)))")
    check(abs(after / before - 1) < 0.1, "더빙이 끝나면 원본 소리가 돌아옴 (\(percent(after / before)))")
    let tail = level(sound, 440, 22.4, 23.8), later = level(sound, 440, 25, 27)
    check(tail < before * 0.2 && abs(later / before - 1) < 0.1, "더빙이 먼저 끝나도 원래 말이 끝날 때까지 조용함 (\(percent(tail / before)) → \(percent(later / before)))")
    check(level(sound, 1000, 4.4, 5.6) > 0.1 && level(sound, 1000, 1, 3) < 0.01, "더빙은 제자리에서만 들림")

    // 긴 영상
    let many = (0..<600).map { EditableSubtitleCue(startTime: Double($0) * 3, endTime: Double($0) * 3 + 2, text: "줄 \($0)", speaker: "화자 \($0 % 3 + 1)") }
    var long = project
    long.clips = (0..<60).map { _ in VideoClipSegment(sourcePath: CommandLine.arguments[1], sourceDuration: 30) }
    long = EditorDubbing.placing(made(many), language: "ko", range: nil, in: long)
    let start = Date.now
    let big = try await VideoEditCompositionBuilder.build(project: long)
    let tracks = try await big.composition.loadTracks(withMediaType: .audio).count
    check(long.audioTracks.count == 600 && tracks == 4, "600줄도 오디오 트랙 \(tracks)개로 합침 (\(String(format: "%.1f", Date.now.timeIntervalSince(start)))초)")

    // 화면
    e.project = project
    e.duration = 30
    e.selectedTrackID = project.subtitleTracks[0].id
    e.selectionIn = 7
    e.selectionOut = 17
    check(e.dubbingGain(at: 5) < 0.11 && e.dubbingGain(at: 2) == 1, "미리보기도 같은 구간에서 줄임")
    // 미리보기에서 더빙이 끊기지 않는지: 재생 중에 자꾸 다시 감으면 말이 토막 납니다.
    e.previewVolume = 0.002
    // 재생 엔진은 화면이 있어야 움직입니다.
    let stage = NSWindow(contentRect: NSRect(x: -6000, y: 0, width: 1400, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
    stage.isReleasedWhenClosed = false
    stage.contentView = NSHostingView(rootView: VideoEditorWorkspaceView().environment(app).environment(ThemeManager.shared))
    stage.orderBack(nil)
    e.setMPVEngineEnabled(true)
    for _ in 0..<250 where !e.isUsingMPVEngine || e.isBuildingPreview { try await Task.sleep(for: .milliseconds(20)) }
    if e.isUsingMPVEngine {
      e.seek(to: 3)
      try await Task.sleep(for: .milliseconds(500))
      e.play()
      let id = project.audioTracks.min { $0.timelineStart < $1.timelineStart }!.id
      var heard = 0.0, farthest = 0.0, first: Double?, before: (Double, Double)?
      let begin = CACurrentMediaTime()
      while e.currentTime < 6.3, CACurrentMediaTime() - begin < 12 {
        if let player = e.audioPlayers[id], player.rate > 0, let clip = project.audioTracks.first(where: { $0.id == id }), let at = clip.sourceTime(at: e.currentTime) {
          let now = player.currentTime().seconds
          if now > 0, first == nil { first = now }
          // 제 빠르기로 나아간 만큼만 들린 것으로 셉니다.
          if let before, now > before.1, now - before.1 < (CACurrentMediaTime() - before.0) * 1.5 + 0.005 { heard += now - before.1 }
          before = (CACurrentMediaTime(), now)
          if heard > 0.3 { farthest = max(farthest, abs(now - at)) }
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      e.pause()
      check((first ?? 9) < 0.25, "첫마디부터 들림 (\(String(format: "%.2f", first ?? 9))초 위치부터)")
      check(heard > 1.5, "미리보기에서 더빙이 끊기지 않음 (2초 중 \(String(format: "%.2f", heard))초)")
      check(farthest < 0.3, "더빙이 화면과 맞음 (가장 어긋난 때 \(String(format: "%.2f", farthest))초)")
    } else { print("참고 재생 엔진이 없어 미리보기 소리는 보지 않음") }
    stage.orderOut(nil)
    stage.contentView = nil

    // 일부 화자만 다시: 같은 글·목소리라도 새 파일로 읽고, 멈추면 이어서 하고, 다른 화자는 건드리지 않습니다.
    func base(_ line: VideoEditorModel.Spoken) -> URL { folder.appending(path: "line-\(line.text.hashValue)-\(line.voice.rawValue).wav") }
    var saved: Set<URL> = []
    func files(_ lines: [VideoEditorModel.Spoken]) -> [SpeechLine] { VideoEditorModel.speechFiles(lines, base: base) { saved.contains($0) } }
    typealias Spoken = VideoEditorModel.Spoken
    let plain = Spoken(text: "가", voice: .woman, language: "ko")
    saved.insert(base(plain))
    let again = files([Spoken(text: "가", voice: .woman, language: "ko", current: base(plain), again: "화자 1"), Spoken(text: "나", voice: .man, language: "ko", again: "화자 2")])
    check(again[0].take == 1 && again[0].file != base(plain) && again[1].take == nil, "목소리가 그대로면 다르게 다시 읽고, 처음 만드는 줄은 그냥 만듦")
    saved.insert(again[0].file)
    check(files([Spoken(text: "가", voice: .woman, language: "ko", current: again[0].file)])[0].file == again[0].file, "전체를 다시 만들어도 다시 만든 음성을 씀")
    check(files([Spoken(text: "가", voice: .woman, language: "ko", current: base(plain), again: "화자 1")])[0].take == 2, "되돌린 뒤 다시 만들면 또 다르게 읽음")
    check(files([Spoken(text: "가", voice: .man, language: "ko", current: again[0].file, again: "화자 1")])[0].take == nil, "목소리를 바꾸면 그 목소리로 만듦")
    check(e.redubSpeakers(range: nil).map(\.lines) == [2, 2] && e.redubSpeakers(range: 7..<17).map(\.lines) == [1, 1], "화자마다 다시 만들 줄을 셈")
    let usual = e.redubSpeakers(range: nil).first!.voice
    e.setDubbingVoice(usual == .man ? .manLow : .man, for: "화자 1")
    check(e.redubSpeakers(range: nil).map(\.isChosen) == [true, false], "더빙한 뒤 목소리를 바꾼 화자는 미리 체크됨")
    e.setDubbingVoice(usual, for: "화자 1")

    // 읽을 말
    project = e.project
    project.subtitleTracks[0].name = "KO 번역 자막"
    project.subtitleTracks.append(EditableSubtitleTrack(name: "원문 STT 자막", language: "ja", cues: cues.map {
      EditableSubtitleCue(startTime: $0.startTime, endTime: $0.endTime, text: "こんにちは。", speaker: $0.speaker) }))
    e.project = project
    e.selectedTrackID = project.subtitleTracks[1].id
    check(e.dubbingCaptions?.language == "ko", "원어 자막을 눌러 둬도 번역을 읽음")
    e.setDubbingReading(.original)
    check(e.dubbingCaptions?.language == "ja" && e.project.dubbing?.originalVolume == 0.1, "원어를 고르면 원어 자막을 읽고 다른 설정은 그대로")
    e.seek(to: 0)
    if let shots = env["SHOTS"] {
      func shot(_ name: String, _ view: some View, _ size: NSSize) async throws {
        let host = NSHostingView(rootView: view.environment(app).environment(ThemeManager.shared).environment(\.colorScheme, .dark)
          .frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -6000, y: 0), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderBack(nil)
        try await Task.sleep(for: .seconds(2))
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
          host.cacheDisplay(in: host.bounds, to: rep)
          try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: shots).appending(path: name + ".png"))
        }
        window.orderOut(nil)
      }
      try await shot("dub-panel", EditorDubbingSection().padding(12), NSSize(width: 340, height: 560))
      try await shot("dub-again", RedubSpeakersView(speakers: [.init(name: "화자 1", lines: 12, voice: .man, isChosen: true), .init(name: "화자 2", lines: 8, voice: .woman)],
                                                     note: "다 되면 타임라인의 클립이 바뀌고, ⌘Z로 되돌릴 수 있습니다.", start: { _ in }), NSSize(width: 380, height: 260))
      try await shot("dub-editor", VideoEditorWorkspaceView(), NSSize(width: 1500, height: 1000))
      e.project = long
      e.duration = 1800
      e.fitTimelineToView()
      let begin = Date.now
      try await shot("dub-long", VideoEditorWorkspaceView(), NSSize(width: 1500, height: 1000))
      print("참고 600줄 화면", String(format: "%.1f초(기다림 2초 포함)", Date.now.timeIntervalSince(begin)))
    }
    print(failed ? "FAIL EditorDub" : "PASS EditorDub")
    if failed { exit(1) }
  }

  static func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

  static func tone(_ hertz: Double, seconds: Double, to url: URL) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 24_000))!
    buffer.frameLength = buffer.frameCapacity
    for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = Float(0.4 * sin(2 * .pi * hertz * Double(i) / 24_000)) }
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
  }

  static func samples(_ url: URL) throws -> (rate: Double, values: [Float]) {
    let file = try AVAudioFile(forReading: url)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    return (file.processingFormat.sampleRate, Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))))
  }

  /// 이 구간에서 한 높이의 소리 크기입니다.
  static func level(_ sound: (rate: Double, values: [Float]), _ hertz: Double, _ from: Double, _ to: Double) -> Double {
    var real = 0.0, imaginary = 0.0
    let range = Int(from * sound.rate)..<min(sound.values.count, Int(to * sound.rate))
    for i in range {
      let angle = 2 * Double.pi * hertz * Double(i) / sound.rate
      real += Double(sound.values[i]) * cos(angle)
      imaginary += Double(sound.values[i]) * sin(angle)
    }
    return 2 * hypot(real, imaginary) / Double(max(1, range.count))
  }
}
