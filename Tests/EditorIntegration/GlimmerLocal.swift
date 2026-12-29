import Foundation
import VideoLingoCore

@testable import VAutoLang

/// 진짜 Muse Glimmer 1.5로 번역과 편집용 형식 응답을 받아 봅니다. 모델이 없으면 건너뜁니다.
/// 메모리를 15GB 넘게 쓰므로 기본 목록에는 없습니다: CHECKS=GlimmerLocal
/// ENGINE=<llama-server가 있는 폴더>면 설치된 엔진 대신 그 엔진을 임시 홈에 복사해 씁니다.
/// DOWNLOAD=1이면 앱의 다운로드 기능으로 먼저 모델 폴더에 받습니다(15.7GB).
@main struct GlimmerLocal {
  @MainActor static func main() async throws {
    let env = ProcessInfo.processInfo.environment, domain = ProcessInfo.processInfo.processName
    guard Bundle.main.bundleIdentifier == nil, let home = env["CFFIXED_USER_HOME"], URL.applicationSupportDirectory.path.hasPrefix(home),
      let models = env["MODELS"] else { print("FAIL run.sh로 실행하세요"); exit(1) }
    let id = "muse-glimmer15-30b-q4", defaults = UserDefaults.standard
    defaults.set(models, forKey: "VideoLingo.managedModelsFolder")
    if let engine = env["ENGINE"] {
      let folder = URL.applicationSupportDirectory.appending(path: "VideoLingo")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: URL(filePath: engine), to: folder.appending(path: "ManagedRuntime"))
    }
    let runtime = ManagedRuntimeManager.shared
    func finish(_ code: Int32) -> Never {
      runtime.shutdown()
      defaults.removePersistentDomain(forName: domain)
      exit(code)
    }
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { finish(1) } }
    let model = ManagedRuntimeModelCatalog.model(id)!
    if env["DOWNLOAD"] == "1", !runtime.store.installed(model) {
      let watch = Task { @MainActor in
        while !Task.isCancelled {
          if let now = runtime.transfers[id] { print("  \(now.phase) \(Int(now.progress * 100))%") }
          try? await Task.sleep(for: .seconds(20))
        }
      }
      do { try await runtime.download(model) } catch { check(false, "다운로드: \(error.localizedDescription)") }
      watch.cancel()
      check(runtime.installed.contains(id), "앱의 다운로드 기능으로 받아 확인까지 마침")
    }
    runtime.refreshInstalled()
    guard runtime.installed.contains(id) else { print("SKIP \(id) 모델이 없습니다: \(models)"); finish(0) }

    for role in [ManagedRuntimeRole.translation, .editing] {
      await runtime.select(model, for: role)
      check(runtime.selected(role)?.id == id, "\(role.title)에 선택됨")
      let began = Date()
      do { try await runtime.ensureReady(role) } catch { print(runtime.logs[role] ?? ""); check(false, "\(role.title) 서버: \(error.localizedDescription)") }
      print("  \(role.title) 준비 \(Int(Date().timeIntervalSince(began)))초")
      let client = ExternalLLMClient(configuration: .init(endpoint: role.baseURL.absoluteString, model: "local", apiKey: runtime.authorization(for: role))!, maxAttempts: 1)
      if role == .translation {
        for line in ["おはようございます。今日はどこへ行きますか？", "I can't believe you did that. Call me when you get home."] {
          let asked = Date()
          let text = try await client.complete(instructions: "영상 자막을 한국어로 번역하세요. 번역문만 출력하세요.", prompt: line, maximumTokens: 1024)
          check(text.contains { ("가"..."힣").contains($0) } && !text.contains("<|"), "번역 \(String(format: "%.1f", Date().timeIntervalSince(asked)))초: \(line) → \(text)")
        }
      } else {
        let schema = LLMResponseSchema(name: "cuts", schemaJSON: #"{"type":"object","properties":{"keep":{"type":"array","items":{"type":"integer"}},"reason":{"type":"string"}},"required":["keep","reason"]}"#)
        let asked = Date()
        let text = try await client.complete(instructions: "You choose which subtitle lines to keep in a short trailer.",
          prompt: "[1] 안녕하세요\n[2] 음... 어...\n[3] 드디어 정상에 도착했습니다!\nKeep the two most meaningful lines.", maximumTokens: 1024, schema: schema)
        let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        check((object?["keep"] as? [Int])?.isEmpty == false && object?["reason"] is String, "편집 형식 응답 \(String(format: "%.1f", Date().timeIntervalSince(asked)))초: \(text)")
      }
      try? await Task.sleep(for: .milliseconds(300))
      for line in (runtime.logs[role] ?? "").split(separator: "\n") where line.contains("eval time") || line.contains("buffer size") { print("  " + line) }
      await runtime.stop(role)
    }
    print("PASS GlimmerLocal")
    finish(0)
  }
}
