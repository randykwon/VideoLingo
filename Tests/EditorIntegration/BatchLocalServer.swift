import Foundation
import VideoLingoCore

@testable import VAutoLang

/// 대량번역이 이 Mac의 자체 서버를 스스로 켜는지 봅니다. 진짜 llama-server와 내려받아 둔 모델로 번역 하나를 해 봅니다.
/// 설정과 작업 기록은 임시 홈에만 씁니다.
@main struct BatchLocalServer {
  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment, domain = ProcessInfo.processInfo.processName
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home),
      let models = env["MODELS"] else { print("FAIL run.sh로 실행하세요"); exit(1) }
    let defaults = UserDefaults.standard
    defaults.set(models, forKey: "VideoLingo.managedModelsFolder")
    defaults.set("qwen3-4b-q4", forKey: "VideoLingo.managedTranslationModel")
    defaults.set("없는 모델", forKey: "VideoLingo.managedSTTModel")
    let runtime = ManagedRuntimeManager.shared
    func finish(_ code: Int32) -> Never {
      runtime.shutdown()
      defaults.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    guard runtime.installed.contains("qwen3-4b-q4") else { print("SKIP qwen3-4b-q4 모델이 없습니다: \(models)"); finish(0) }

    var options = ProcessingOptions()
    options.sttEngine = .whisperKit
    options.translationEngine = .managedLlama
    var said: [String] = []
    options.targetLanguages = []
    try await runtime.prepare(&options) { said.append($0) }
    check(said.isEmpty && runtime.servers[.translation]?.phase != .ready, "받아쓰기만 할 때는 번역 서버를 켜지 않음")

    options.targetLanguages = ["ko"]
    try await runtime.prepare(&options) { said.append($0) }
    check(said == ["이 Mac의 번역 서버를 켜는 중…"] && runtime.servers[.translation]?.phase == .ready, "번역할 때 서버를 켬")
    func translate(_ options: ProcessingOptions) async throws -> (Int, String) {
      var request = URLRequest(url: URL(string: options.managedTranslationURL ?? "")!, timeoutInterval: 60)
      request.httpMethod = "POST"
      request.setValue("Bearer \(options.managedTranslationAPIKey ?? "")", forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: ["max_tokens": 60, "messages": [["role": "user", "content": "Translate into Korean, answer only: 今日はいい天気ですね"]]] as [String: Any])
      let (data, response) = try await URLSession.shared.data(for: request)
      let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
      let message = ((body?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String
      return ((response as! HTTPURLResponse).statusCode, message ?? "")
    }
    let first = try await translate(options)
    check(first.0 == 200 && first.1.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }, "작업에 넣은 주소와 키로 번역됨: \(first.1)")
    said = []
    let key = options.managedTranslationAPIKey
    try await runtime.prepare(&options) { said.append($0) }
    check(said.isEmpty && options.managedTranslationAPIKey == key, "이미 켜져 있으면 그대로 씀")

    if let pid = runtime.servers[.translation]?.pid { kill(pid, SIGKILL) }
    for _ in 0..<50 where runtime.servers[.translation]?.phase == .ready { try await Task.sleep(for: .milliseconds(100)) }
    try await runtime.prepare(&options) { said.append($0) }
    let second = try await translate(options)
    check(second.0 == 200 && options.managedTranslationAPIKey != key, "서버가 죽으면 다시 켜고 새 키를 씀")

    // 대량번역이 실제로 이 준비를 거치는지: 받아쓰기 모델이 없으면 연결 오류 대신 할 일을 알려야 합니다.
    let batch = BatchProcessor.shared
    options.sttEngine = .managedWhisper
    batch.configure(options: options)
    _ = batch.add([URL(filePath: CommandLine.arguments[1])])
    for _ in 0..<100 where batch.isCheckingExistingResults { try await Task.sleep(for: .milliseconds(100)) }
    batch.start()
    for _ in 0..<150 where batch.items.first?.isFinished != true { try await Task.sleep(for: .milliseconds(200)) }
    let message = batch.items.first?.message ?? ""
    check(batch.items.first?.status == .failed && message.contains("모델을 먼저 다운로드"), "대량번역이 서버 준비를 거침: \(message)")
    print("PASS BatchLocalServer")
    finish(0)
  }
}
