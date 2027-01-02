import AppKit
import Foundation
import VideoLingoCore

@testable import VAutoLang

/// 채팅 한마디로 영상 찾기 → 내려받기 → 열기 → 받아쓰기·번역 → 더빙까지 가는지 봅니다.
/// yt-dlp와 워커, 편집 모델은 가짜이고 AI 서비스와 앱은 진짜입니다. 인터넷을 쓰지 않습니다.
@main struct ChatWebDub {
  static let worker = #"""
  import http.server, json, sys, threading
  wav = open(sys.argv[1], "rb").read()
  lock, seen, mode = threading.Lock(), {"stt": 0, "llm": 0, "tts": 0, "plan": 0, "denied": 0}, {"deny": 0}
  class H(http.server.BaseHTTPRequestHandler):
      protocol_version = "HTTP/1.1"
      def log_message(self, *a): pass
      def reply(self, body, status=200, kind="application/json"):
          data = body if isinstance(body, bytes) else json.dumps(body).encode()
          self.send_response(status); self.send_header("Content-Type", kind); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
      def do_GET(self):
          if self.path.startswith("/deny/"): mode["deny"] = int(self.path[6:]); return self.reply({})
          if self.path == "/health": return self.reply({"status": "ok", "version": "test", "accelerator": "test"})
          if self.path == "/v1/system": return self.reply({"effective_performance": {"stt_concurrency": 1, "llm_concurrency": 1}, "defaults": {"stt_model": "stt", "llm_model": "Qwen3-8B"}, "runtime": {"in_flight": {}, "tts": {"models": ["qwen3-tts-1.7b"]}}})
          self.reply(seen)
      def do_POST(self):
          body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
          kind = {"/v1/audio/transcriptions": "stt", "/v1/audio/speech": "tts"}.get(self.path, "llm")
          asked = json.loads(body) if kind != "stt" else {}
          if kind == "llm" and asked.get("model") == "plan": kind = "plan"
          with lock:
              seen[kind] += 1
              deny = kind == "llm" and mode["deny"] > 0
              if deny: mode["deny"] -= 1; seen["denied"] += 1
          if deny: return self.reply({"error": {"message": "bad key"}}, 401)
          if kind == "stt":
              text = "오늘은 날씨가 좋아서 다 같이 산책을 하러 나갔습니다."
              return self.reply({"text": text, "language": "ko", "segments": [{"start": 2, "end": 8, "text": text, "avg_logprob": -0.1, "no_speech_prob": 0.01}]})
          if kind == "tts": return self.reply(wav, kind="audio/wav")
          content = json.dumps({"channel": "핑계고", "people": ["이서진"], "topic": "", "order": "relevance"}) if kind == "plan" else "The weather was lovely today, so we all went out for a walk."
          self.reply({"choices": [{"message": {"role": "assistant", "content": content}, "finish_reason": "stop"}]})
  s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
  print(s.server_address[1], flush=True)
  s.serve_forever()
  """#

  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let env = ProcessInfo.processInfo.environment, fm = FileManager.default
    guard let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home) else { print("FAIL run.sh로 실행하세요"); exit(1) }
    let folder = URL(filePath: home), movie = CommandLine.arguments[1], out = folder.appending(path: "out", directoryHint: .isDirectory)
    let server = Process(), pipe = Pipe()
    func finish(_ code: Int32) -> Never { server.terminate(); exit(code) }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    server.executableURL = URL(filePath: "/usr/bin/python3")
    server.arguments = ["-c", worker, CommandLine.arguments[2]]
    server.standardOutput = pipe
    try server.run()
    let base = "http://127.0.0.1:" + String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    func get(_ path: String) async throws -> [String: Int] { (try? JSONDecoder().decode([String: Int].self, from: await URLSession.shared.data(from: URL(string: base + path)!).0)) ?? [:] }

    // 이름이 같은 팬 채널, 예고편, 다른 출연자를 섞습니다.
    let tool = folder.appending(path: "yt-dlp"), log = folder.appending(path: "calls.txt")
    try #"""
    #!/usr/bin/python3
    import json, os, shutil, sys
    a = sys.argv[1:]; url = a[-1]
    open(\#(String(reflecting: log.path)), "a").write(url + "\n")
    def v(i, t, d=600, **k): return dict(id=i, title=t, duration=d, **k)
    if "search_query=" in url: print(json.dumps({"entries": [{"id": "UCofficial", "title": "뜬뜬", "channel_is_verified": True}, {"id": "UCfan", "title": "이서진 핑계고 모음"}]}))
    elif "/search?query=" in url: print(json.dumps({"entries": [v("aaaaaaaaaaa", "이서진 예고", 20), v("bbbbbbbbbbb", "차승원 편"), v("ccccccccccc", "포켓형은 핑계고 #이서진"), v("ddddddddddd", "새해는 핑계고 #이서진")]}))
    elif "-j" in a: print(json.dumps(v(url[-11:], "포켓형은 핑계고 #이서진", language="ko")))
    elif url.startswith("ytsearch"): print(json.dumps({"entries": []}))
    else:
        if url.endswith("ccccccccccc") and os.path.exists(\#(String(reflecting: folder.appending(path: "blocked").path))): print("ERROR: Private video"); sys.exit(1)
        folder = os.path.dirname(a[a.index("-o") + 1]); to = os.path.join(folder, "포켓형은 핑계고 [" + url[-11:] + "].mp4")
        shutil.copy(\#(String(reflecting: movie)), to)
        print("\#(YouTubeProgressParser.titlePrefix)포켓형은 핑계고"); print("\#(YouTubeProgressParser.filePrefix)" + to)
    """#.write(to: tool, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    func calls() -> [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    try fm.createDirectory(at: out, withIntermediateDirectories: true)
    UserDefaults.standard.set(out.path, forKey: YouTubeDownloadManager.outputDirKey)
    let downloads = YouTubeDownloadManager.shared
    downloads.testTool = tool
    try RemoteWorkerPool.shared.add(name: "가짜 워커", address: base, token: "", usesAuthentication: false)
    await RemoteWorkerPool.shared.refreshAll()

    let first = folder.appending(path: "first.mp4")
    try? fm.copyItem(at: URL(filePath: movie), to: first)
    let app = AppModel(autoloadLastVideo: false), e = app.editor, chat = e.editChat
    app.sttServer = .remote; app.translationServer = .remote; app.dubbingServer = .remote
    app.speakerDiarization = false; app.qualityMode = .fast; app.continuousImprovement = false
    // 앱에 정해 둔 언어가 달라도 영상의 말과 요청한 언어를 따릅니다.
    app.sourceLanguage = "ja"; app.targetLanguages = ["ko"]; app.selectedLanguage = "ko"
    app.mediaURL = first
    e.syncFromAppModel(app)
    e.aiEditPreference.mode = .customEndpoint; e.aiEditPreference.customEndpoint = base + "/v1"; e.aiEditPreference.customModel = "plan"
    chat.speakReplies = false; chat.proactive = false
    func ask(_ text: String, seconds: Double = 90) async throws {
      chat.draft = text
      chat.submit(e, app: app)
      let start = Date.now
      while chat.busy, -start.timeIntervalSinceNow < seconds { try await Task.sleep(for: .milliseconds(50)) }
      if chat.busy { print("아직:", chat.statusText); chat.messages.forEach { print("  ", $0.text) } }
      check(!chat.busy, "\(Int(-start.timeIntervalSinceNow))초 만에 끝남")
    }
    let sentence = "유튜브 핑계고 채널에서 이서진 나온 영상을 다운로드 받아 영어로 더빙해줘"

    // 1. 번역 도중 워커가 키를 거절해도 이어서 끝까지
    _ = try await get("/deny/3")
    let before = e.project.id
    try await ask(sentence)
    var seen = try await get("/seen")
    let said = chat.messages.map(\.text)
    check(e.project.id != before && e.primarySourceURL?.lastPathComponent.contains("ccccccccccc") == true, "공식 채널의 이서진 편을 받아 편집 화면에 엶: \(e.primarySourceURL?.lastPathComponent ?? "-")")
    check(said.contains(sentence) && said.contains { $0.contains("다른 후보") }, "요청과 진행 이야기가 새 영상의 채팅으로 따라옴")
    check(app.targetLanguages == ["en"] && app.sourceLanguage == "ko", "영상의 말은 한국어, 번역은 영어")
    let track = e.translatedTrack("en")
    check(track?.cues.isEmpty == false && !e.project.subtitleTracks.contains { $0.cues.isEmpty }, "영어 자막 \(track?.cues.count ?? 0)개, 빈 트랙 없음")
    let lines = EditorDubbing.lines(track?.cues ?? [], range: nil, voices: [:]).count
    check(e.dubClips.count == lines && lines > 0 && e.dubClips.allSatisfy { $0.dub?.language.hasPrefix("en") == true }, "영어 더빙 \(e.dubClips.count)/\(lines)줄")
    check(seen["denied"] == 3 && said.last?.contains("더빙을 마쳤습니다") == true, "키를 거절당해도 이어서 마침: \(said.last ?? "")")

    // 2. 같은 말을 다시 하면 받은 영상과 만든 결과를 그대로 씀
    let used = calls().filter { $0.hasSuffix("watch?v=ccccccccccc") }.count
    try await ask(sentence)
    let again = try await get("/seen")
    check(again["stt"] == seen["stt"] && again["tts"] == seen["tts"] && again["llm"] == seen["llm"], "받아쓰기·번역·음성을 다시 하지 않음")
    check(calls().filter { $0.hasSuffix("watch?v=ccccccccccc") }.count == used + 1, "다시 받지 않고 언어만 확인함")
    check(chat.messages.last?.text.contains("더빙을 마쳤습니다") == true && e.dubClips.count == lines, "다시 해도 겹치지 않음")

    // 3. 첫 영상을 못 받으면 다음 후보로
    for item in downloads.items { if let file = item.outputFileURL { try? fm.removeItem(at: file) } }
    fm.createFile(atPath: folder.appending(path: "blocked").path, contents: nil)
    try await ask(sentence)
    check(e.primarySourceURL?.lastPathComponent.contains("ddddddddddd") == true && !e.dubClips.isEmpty, "다음 후보로 끝까지: \(e.primarySourceURL?.lastPathComponent ?? "-")")

    // 4. 지금 연 영상 더빙과 중지
    app.openDownloadedVideo(first, switchToEditing: true)
    e.syncFromAppModel(app)
    chat.attach(e)
    chat.draft = "이 영상 영어로 더빙해줘"
    seen = try await get("/seen")
    chat.submit(e, app: app)
    for _ in 0..<400 where !app.isWorking { try await Task.sleep(for: .milliseconds(20)) }
    check(app.isWorking && chat.busy, "지금 연 영상으로 시작함")
    chat.cancel(e)
    for _ in 0..<300 where app.isWorking || chat.busy { try await Task.sleep(for: .milliseconds(50)) }
    check(!app.isWorking && !chat.busy && e.dubClips.isEmpty, "중지를 누르면 번역 작업까지 멈춤")
    try await ask("이 영상 영어로 더빙해줘")
    if e.dubClips.isEmpty {
      chat.messages.suffix(3).forEach { print("  ", $0.text) }
      print("  편집:", e === app.editor, e.isRetired, e.lockedLanes, e.statusMessage ?? "-", e.project.clips.map(\.sourcePath), app.mediaURL?.path ?? "-", e.project.subtitleTracks.count)
      e.importSubtitlesFromAppModel(app)
      print("  다시:", e.errorMessage ?? "-", e.statusMessage ?? "-", e.project.subtitleTracks.map { ($0.name, $0.language, $0.cues.count) })
    }
    check(!e.dubClips.isEmpty && e.primarySourceURL?.lastPathComponent == "first.mp4", "다시 말하면 이어서 마침")
    check(e.project.subtitleTracks.allSatisfy { !$0.cues.isEmpty }, "지금 연 영상도 자막이 들어감")
    e.teardown()
    finish(0)
  }
}
