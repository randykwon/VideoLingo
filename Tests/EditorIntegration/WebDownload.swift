import CryptoKit
import Foundation
import VideoLingoCore

@testable import VAutoLang

/// 웹 공유에서 영상과 자막 내려받기: 진짜 서버를 127.0.0.1에만 띄워 받은 파일이 원본과 같은지 봅니다.
/// 상시 실행 중인 공유 서버와 고정 이름은 건드리지 않습니다. HOLD=초를 주면 브라우저로 볼 수 있게 기다립니다.
@main struct WebDownload {
  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home) else { print("FAIL run.sh로 실행하세요"); exit(1) }
    let server = LibraryWebServer.shared
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { server.stop(); exit(1) } }

    // macOS처럼 자모가 풀린 한글 이름에 공백과 따옴표를 섞습니다.
    let folder = URL(filePath: home).appending(path: "영상"), name = "한글 \"영상\" 1.mp4"
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let movie = folder.appending(path: name.decomposedStringWithCanonicalMapping), other = folder.appending(path: "second.mp4")
    let source = URL(filePath: CommandLine.arguments[1])
    for url in [movie, other] { try? FileManager.default.removeItem(at: url); try FileManager.default.copyItem(at: source, to: url) }
    let original = try Data(contentsOf: source)

    let options = ProcessingOptions(), job = UUID()
    let sidecar = try MediaSidecarStore(mediaURL: movie, jobID: job, sttModel: options.sttModel, sourceLanguage: "ja", alternateRootURL: nil)
    let line = TranscriptSegment(jobID: job, chunkIndex: 0, startTime: 1, endTime: 3, text: "こんにちは")
    try sidecar.saveTranscripts([line])
    try sidecar.saveTranslations([TranslationSegment(transcriptID: line.id, jobID: job, targetLanguage: "ko", modelID: options.translationModel, text: "안녕하세요")],
      language: "ko", modelID: options.translationModel, transcripts: [line])

    let movies = [movie, other].map { SharedMovie(url: $0, translated: $0 == movie) }
    server.start(movies, on: [PlaybackNetwork(name: "test-only", address: "127.0.0.1", mask: UInt32.max)])
    for _ in 0..<50 where server.link == nil && server.active { try await Task.sleep(for: .milliseconds(100)) }
    guard let base = server.link else { check(false, "서버 시작: \(server.failure ?? "")"); return }
    let session = URLSession(configuration: .ephemeral), id = movies[0].id
    func get(_ path: String, _ headers: [String: String] = [:]) async throws -> (HTTPURLResponse, Data) {
      var request = URLRequest(url: URL(string: path, relativeTo: base)!)
      for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
      let (data, response) = try await session.data(for: request)
      return (response as! HTTPURLResponse, data)
    }

    let (full, bytes) = try await get("download/\(id)")
    check(full.statusCode == 200 && bytes == original, "원본과 똑같이 받아짐 (\(bytes.count)바이트)")
    let disposition = full.value(forHTTPHeaderField: "Content-Disposition") ?? ""
    let sent = disposition.components(separatedBy: "UTF-8''").last?.removingPercentEncoding
    check(disposition.hasPrefix("attachment") && sent == name && Array(sent!.unicodeScalars) == Array(name.unicodeScalars), "한글 이름이 합쳐진 글자로 전달됨")

    let etag = full.value(forHTTPHeaderField: "ETag") ?? "", half = original.count / 2
    let (rest, tail) = try await get("download/\(id)", ["Range": "bytes=\(half)-", "If-Range": etag])
    check(rest.statusCode == 206 && original.prefix(half) + tail == original, "끊긴 곳부터 이어받음")
    let (again, whole) = try await get("download/\(id)", ["Range": "bytes=\(half)-", "If-Range": "\"old\""])
    check(again.statusCode == 200 && whole == original, "그사이 파일이 바뀌었으면 처음부터 받음")

    let (srt, text) = try await get("srt/\(id)/t:ko?dl=1")
    check(srt.statusCode == 200 && String(decoding: text, as: UTF8.self) == "1\n00:00:01,000 --> 00:00:03,000\n안녕하세요\n", "번역 자막을 SRT로 받음")
    check((srt.value(forHTTPHeaderField: "Content-Disposition") ?? "").hasSuffix(".srt"), "자막 이름이 영상과 같음")
    check(try await get("srt/\(movies[1].id)/t:ko?dl=1").0.statusCode == 404, "자막이 없으면 빈 파일을 주지 않음")
    check(try await get("download/unknown").0.statusCode == 404, "공유하지 않은 영상은 못 받음")
    let play = try await get("video/\(id)").0
    check(play.value(forHTTPHeaderField: "Content-Disposition") == nil, "재생은 그대로")

    // 번역 요청: 앱이 받기 전에는 저장된 요청으로, 받은 뒤에는 대기열 상태로 보입니다.
    let second = movies[1].id, origin = base.absoluteString.components(separatedBy: "/").prefix(3).joined(separator: "/")
    func ask(_ id: String, _ headers: [String: String]) async throws -> Int {
      var request = URLRequest(url: URL(string: "translate/\(id)", relativeTo: base)!)
      request.httpMethod = "POST"
      for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
      return (try await session.data(for: request).1 as! HTTPURLResponse).statusCode
    }
    func states() async throws -> [String: WebTranslationMailbox.Status] {
      try JSONDecoder().decode([String: WebTranslationMailbox.Status].self, from: await get("requests").1)
    }
    let mine = ["X-Playback": "translate", "Origin": origin]
    let outside = try await ask(second, ["X-Playback": "translate", "Origin": "http://evil.example"])
    let afterOutside = try await states()
    check(outside == 404 && afterOutside.isEmpty, "다른 사이트에서 몰래 요청할 수 없음")
    let opened = try await get("translate/\(second)").0.statusCode, unknown = try await ask("unknown", mine), none = try await states()
    check(opened == 405 && unknown == 404 && none.isEmpty, "주소를 열기만 해서는 요청되지 않고, 공유하지 않은 영상은 요청할 수 없음")
    let twice = try await (ask(second, mine), ask(second, mine))
    let saved = try await states()
    check(twice == (202, 202) && saved == [second: .init(state: "saved")], "앱이 꺼져 있으면 요청을 저장해 둠")
    let batch = BatchProcessor.shared
    UserDefaults.standard.set("없는 모델", forKey: "VideoLingo.managedSTTModel")
    var settings = ProcessingOptions()
    settings.sourceLanguage = "ja"
    settings.sttEngine = .managedWhisper  // 받아쓰기 모델이 없어 곧바로 실패합니다.
    batch.configureIfNeeded(options: settings)
    WebTranslationReceiver.shared.exchange()
    check(batch.items.map(\.url.lastPathComponent) == ["second.mp4"] && batch.batchSourceLanguage == "ja", "대량 번역 대기열에 한 번만 들어감")
    check(["waiting", "working"].contains(try await states()[second]?.state), "페이지에 진행 상태가 보임")
    for _ in 0..<100 where batch.isRunning || batch.queueState(for: other)?.isActive == true { try await Task.sleep(for: .milliseconds(100)) }
    WebTranslationReceiver.shared.exchange()
    check(try await states()[second]?.state == "failed", "실패하면 페이지에서 다시 요청할 수 있음")
    batch.remove(ids: Set(batch.items.map(\.id)))
    WebTranslationReceiver.shared.exchange()
    if env["HOLD"] != nil { WebTranslationReceiver.shared.start() }

    if let hold = env["HOLD"].flatMap(Double.init) { print("OPEN", base.absoluteString); fflush(stdout); try await Task.sleep(for: .seconds(hold)) }
    server.stop()
    print("PASS WebDownload")
    exit(0)
  }
}
