import AppKit
import AVFoundation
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
          if "reel_picks" in json.dumps(asked.get("response_format")): return self.reply({"choices": [{"message": {"role": "assistant", "content": json.dumps({"picks": [{"n": 2, "why": "대법관 월급 소식"}, {"n": 4, "why": "중요한 이야기"}]})}, "finish_reason": "stop"}]})
          if "dub_lines" in json.dumps(asked.get("response_format")): return self.reply({"choices": [{"message": {"role": "assistant", "content": json.dumps({"lines": [{"n": int(x.split(". ", 1)[0]), "source": x.split(". ", 1)[1][:8], "text": "Polished line."} for x in asked["messages"][-1]["content"].split(":\n")[-1].split("\n") if ". " in x]})}, "finish_reason": "stop"}]})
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
    import datetime, time
    def day(n): return (datetime.date.today() - datetime.timedelta(days=n)).strftime("%Y%m%d")
    def v(i, t, d=600, **k): return dict(id=i, title=t, duration=d, **k)
    if "--write-auto-subs" in a:
        # 낱말마다 시각이 있는 자동 자막입니다. 다섯 줄마다 말하는 사람이 바뀝니다.
        ev = [dict(tStartMs=n * 4000, dDurationMs=3900, segs=[dict(utf8=(">> " if n % 5 == 0 else "") + str(n) + "번째로 중요한"), dict(utf8=" 이야기를 들려 드리겠습니다.", tOffsetMs=900)]) for n in range(72)]
        open(a[a.index("-o") + 1].replace("%(id)s", url[-11:]) + ".ko.json3", "w").write(json.dumps({"events": ev}))
    elif "search_query=" in url and "%EB%89%B4%EC%8A%A4" in url: print(json.dumps({"entries": [{"id": "UCnews", "title": "김어준의 겸손은힘들다 뉴스공장", "channel_is_verified": True}]}))
    elif "UCnews/videos" in url: print(json.dumps({"entries": [v("hhhhhhhhhhh", "텐밀희 필통")]}))
    elif "UCnews/streams" in url: print(json.dumps({"entries": [v("iiiiiiiiiii", "[홍사훈쑈] 오늘"), v("jjjjjjjjjjj", "김어준의 겸손은힘들다 뉴스공장 오늘", live_status="is_live"), v("kkkkkkkkkkk", "김어준의 겸손은힘들다 뉴스공장 어제"), v("lllllllllll", "김어준의 겸손은힘들다 뉴스공장 그제")]}))
    elif "-j" in a and "-o" not in a and url.endswith("lllllllllll"):
        for i, d, k in (("jjjjjjjjjjj", 0, "is_live"), ("lllllllllll", 2, "was_live"), ("kkkkkkkkkkk", 1, "was_live")): print(json.dumps(v(i, "김어준의 겸손은힘들다 뉴스공장 " + i[0], upload_date=day(d), live_status=k, channel_id="UCnews", language="ko")))
    elif "search_query=" in url and "%EB%A7%A4%EB%B6%88%EC%87%BC" in url: print(json.dumps({"entries": [{"id": "UCshow", "title": "[팟빵] 최욱의 매불쇼"}, {"id": "UCfan2", "title": "매불쇼 좋았다"}]}))
    elif url.endswith("/playlists"): print(json.dumps({"entries": [{"id": "PLother", "title": "수요난장판"}, {"id": "PLcinema", "title": "시네마 지옥"}]}))
    elif url.endswith("list=PLcinema"): print(json.dumps({"entries": [v("eeeeeeeeeee", "Old hit", timestamp=time.time() - 85 * 86400, view_count=942000), v("fffffffffff", "Recent hit", timestamp=time.time() - 20 * 86400, view_count=853000), v("ggggggggggg", "New", timestamp=time.time() - 2 * 86400, view_count=509000)]}))
    elif "-j" in a and "-o" not in a and len([x for x in a if "watch?v=" in x]) > 1:
        # 정확한 날짜로는 첫 영상이 기간 밖입니다.
        for i, d, n in (("eeeeeeeeeee", 115, 942000), ("fffffffffff", 15, 853618), ("ggggggggggg", 2, 509000)): print(json.dumps(v(i, "시네마 " + i[0], upload_date=day(d), view_count=n, channel_id="UCshow", channel="[팟빵] 최욱의 매불쇼", language="ko")))
    elif "search_query=" in url: print(json.dumps({"entries": [{"id": "UCofficial", "title": "뜬뜬", "channel_is_verified": True}, {"id": "UCfan", "title": "이서진 핑계고 모음"}]}))
    elif "/search?query=" in url: print(json.dumps({"entries": [v("aaaaaaaaaaa", "이서진 예고", 20), v("bbbbbbbbbbb", "차승원 편"), v("ccccccccccc", "포켓형은 핑계고 #이서진"), v("ddddddddddd", "새해는 핑계고 #이서진")]}))
    elif "-j" in a: print(json.dumps(v(url[-11:], "포켓형은 핑계고 #이서진", language="ko")))
    elif url.startswith("ytsearch"): print(json.dumps({"entries": []}))
    else:
        if url.endswith("ccccccccccc") and os.path.exists(\#(String(reflecting: folder.appending(path: "blocked").path))): print("ERROR: Private video"); sys.exit(1)
        folder = os.path.dirname(a[a.index("-o") + 1])
        piece = os.path.join(folder, "포켓형은 핑계고 [" + url[-11:] + "].f616.mp4")
        # 화면만 받고 소리에서 거부당합니다. 다시 부르면 이어받아 합칩니다.
        if url.endswith("fffffffffff") and not os.path.exists(piece): shutil.copy(\#(String(reflecting: movie)), piece); print("ERROR: unable to download video data: HTTP Error 403: Forbidden"); sys.exit(1)
        if os.path.exists(piece): os.remove(piece)
        to = os.path.join(folder, "포켓형은 핑계고 [" + url[-11:] + "].mp4")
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
    let app = AppModel(autoloadLastVideo: false)
    // 앱은 영상을 열 때 편집기를 새로 만듭니다.
    var e: VideoEditorModel { app.editor }
    var chat: VAutoLang.EditChat { app.editor.editChat }
    app.sttServer = .remote; app.translationServer = .remote; app.dubbingServer = .remote
    app.speakerDiarization = false; app.qualityMode = .fast; app.continuousImprovement = false
    // 앱에 정해 둔 언어가 달라도 영상의 말과 요청한 언어를 따릅니다.
    app.sourceLanguage = "ja"; app.targetLanguages = ["ko"]; app.selectedLanguage = "ko"
    app.openDownloadedVideo(first, switchToEditing: true)
    app.syncEditor()
    check(e.primarySourceURL?.lastPathComponent == "first.mp4", "첫 영상을 편집 화면에 엶")
    e.aiEditPreference.mode = .customEndpoint; e.aiEditPreference.customEndpoint = base + "/v1"; e.aiEditPreference.customModel = "plan"
    chat.speakReplies = false; chat.proactive = false
    chat.attach(e)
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
    let before = e.project.id, old = e
    try await ask(sentence)
    var seen = try await get("/seen")
    let said = chat.messages.map(\.text)
    check(e.project.id != before && e.primarySourceURL?.lastPathComponent.contains("ccccccccccc") == true, "공식 채널의 이서진 편을 받아 편집 화면에 엶: \(e.primarySourceURL?.lastPathComponent ?? "-")")
    check(e !== old && old.isRetired && app.pendingProjectTarget == nil, "편집기를 새로 만들어도 묻지 않고 이어 감")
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
    check(chat.messages.contains { $0.text.contains("다음 후보") && $0.text.contains("까닭") }, "다른 영상으로 바꾼 까닭을 알림")
    check(e.primarySourceURL?.lastPathComponent.contains("ddddddddddd") == true && !e.dubClips.isEmpty, "다음 후보로 끝까지: \(e.primarySourceURL?.lastPathComponent ?? "-")")

    // 4. 지금 연 영상 더빙과 중지
    app.openDownloadedVideo(first, switchToEditing: true)
    app.syncEditor()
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
    check(!e.dubClips.isEmpty && e.primarySourceURL?.lastPathComponent == "first.mp4", "다시 말하면 이어서 마침")
    check(e.project.subtitleTracks.allSatisfy { !$0.cues.isEmpty }, "지금 연 영상도 자막이 들어감")

    // 5. 기간·조회수로 골라 나눠 더빙하고 파일로 만들기
    let parts = "유튜브에서 매불쇼 시네마 지옥 중 최근 3달간영상중에 가장 힛트수가 높은 영상을 다운로드 받아 5분짜리씩 쪼개서 영어 더빙 테스트를 해서 다운로드 폴더에 결과를 만들어 "
    chat.attach(e)
    try await ask(parts, seconds: 240)
    check(e.primarySourceURL?.lastPathComponent.contains("fffffffffff") == true, "어림한 날짜에 속지 않고 기간 안에서 조회수가 가장 높은 영상: \(e.primarySourceURL?.lastPathComponent ?? "-")")
    check(calls().filter { $0.hasSuffix("watch?v=fffffffffff") }.count >= 2 && !downloads.items.contains { $0.outputFilePath?.contains(".f616") == true }, "소리를 거부당하면 같은 영상을 다시 받고, 남은 조각을 영상으로 여기지 않음")
    check(chat.messages.contains { $0.text.contains("853,618") }, "고른 까닭(날짜와 조회수)을 알림")
    func movies() -> [URL] { (fm.enumerator(at: out, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).filter { $0.lastPathComponent.contains("영어 더빙") && $0.pathExtension == "mp4" }.sorted { $0.path < $1.path } }
    check(!movies().isEmpty && chat.messages.last?.text.contains("저장한 곳") == true, "다운로드 폴더에 파일을 만듦: \(chat.messages.last?.text ?? "")")
    var total = 0.0
    for movie in movies() { total += try await AVURLAsset(url: movie).load(.duration).seconds }
    check(abs(total - e.project.totalDuration) < 1, "만든 파일 \(movies().count)개의 길이 합이 영상과 같음: \(total)초")
    let made = try movies().map { try fm.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
    try await ask(parts, seconds: 240)
    check(try movies().map { try fm.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date } == made, "다시 해도 끝난 파일을 다시 만들지 않음")
    // 6. 지금 연 영상을 여러 편으로 나누기
    let whole = movies().count
    try await ask("이 영상 1분씩 쪼개서 영어로 더빙해서 다운로드 폴더에 저장해줘", seconds: 240)
    let pieces = Array(movies().filter { $0.deletingLastPathComponent().lastPathComponent != "out" })
    check(pieces.count >= 4 && movies().count == whole + pieces.count, "\(pieces.count)편으로 나눔: \(pieces.map(\.lastPathComponent))")
    total = 0
    for movie in pieces { total += try await AVURLAsset(url: movie).load(.duration).seconds }
    check(abs(total - e.project.totalDuration) < 1.5, "편들의 길이 합이 영상과 같음: \(total)초")
    // 7. 최신 방송의 하이라이트와 영어 더빙 하이라이트
    chat.attach(e)
    let sttBefore = try await get("/seen")["stt"] ?? 0
    try await ask("최근 겸손은 힘들다 뉴스공장 유튜브에서 최근 영상의 하일라이트를 1분짜리로 만들고  영어 더빙 하일라이트도 만들어", seconds: 240)
    check(calls().contains { $0.hasSuffix("watch?v=kkkkkkkkkkk") } && !downloads.items.contains { $0.videoID == "jjjjjjjjjjj" || $0.videoID == "iiiiiiiiiii" }, "지금 방송 중인 것과 다른 방송을 빼고 가장 최근 편을 받음")
    let reels = (try fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)).filter { $0.lastPathComponent.contains("하이라이트 1분") && $0.pathExtension == "mp4" }.sorted { $0.path.count < $1.path.count }
    check(reels.count == 2 && reels[1].lastPathComponent.contains("영어 더빙"), "원본 소리와 영어 더빙 하이라이트 두 파일: \(reels.map(\.lastPathComponent)) \(chat.messages.last?.text ?? "")")
    var lengths: [Double] = []
    for reel in reels { lengths.append(try await AVURLAsset(url: reel).load(.duration).seconds) }
    check(lengths.allSatisfy { (50...66).contains($0) } && abs(lengths[0] - lengths[1]) < 0.5, "두 파일의 길이가 1분쯤: \(lengths)")
    check(chat.messages.contains { $0.text.contains("원본에서 고른 대목") && $0.text.contains("초 · ‘") && $0.text.contains("중요한 이야기") && !$0.text.contains("월급") && !$0.text.contains("까닭") }, "원본의 어느 대목인지 알림: \(chat.messages.map(\.text).filter { $0.contains("하이라이트") }.last { $0.contains("대목") } ?? "-")")
    check(e.translatedTrack("en")?.cues.allSatisfy { $0.text.hasSuffix("Polished line.") } == true && e.dubClips.allSatisfy { $0.dub?.text == "Polished line." }, "더빙할 말을 편집 모델로 한 번 더 옮김")
    check(chat.messages.last?.text.contains("원본 소리: ") == true && chat.messages.last?.text.contains("영어 더빙: ") == true, "두 파일의 위치를 함께 알림")
    check(e.primarySourceURL == reels[0] || e.primarySourceURL?.lastPathComponent == reels[0].lastPathComponent, "하이라이트를 편집 화면에 엶")
    check(try await (get("/seen")["stt"] ?? 0) - sttBefore <= 2, "긴 영상이 아니라 하이라이트만 받아씀")
    e.teardown()
    finish(0)
  }
}
