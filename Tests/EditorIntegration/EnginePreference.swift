import Foundation
import VideoLingoCore

@testable import VAutoLang

/// 옛 영상에서 되살린 음성 인식 엔진이 고른 기본 엔진을 덮어쓰지 않는지 봅니다.
@main struct EnginePreference {
  @MainActor static func main() {
    let defaults = UserDefaults.standard, domain = ProcessInfo.processInfo.processName
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { defaults.removePersistentDomain(forName: domain); exit(1) } }
    defaults.set("cohere", forKey: "sttEngine")
    let model = AppModel()
    check(model.sttEngine == .cohere, "저장된 엔진으로 시작")
    model.useSTTEngine(ofVideo: .whisperKit)
    model.qualityMode = .maximum
    check(model.sttEngine == .whisperKit && model.currentProcessingOptions().sttEngine == .whisperKit, "옛 영상은 처리하던 엔진으로 이어감")
    let new = model.currentProcessingOptions(forNewVideos: true)
    check(AppModel.preferredSTTEngine == .cohere && new.sttEngine == .cohere && new.sttModel == CohereSTTModel.id, "기본 엔진과 대량 번역은 그대로")
    model.useSTTEngine(ofVideo: nil)
    check(model.sttEngine == .cohere, "새 영상을 열면 기본 엔진으로 돌아옴")
    model.useSTTEngine(ofVideo: .whisperKit)
    model.sttEngine = .appleSpeech
    check(AppModel.preferredSTTEngine == .appleSpeech, "직접 고르면 기본 엔진이 바뀜")
    model.useSTTEngine(ofVideo: nil)
    check(model.sttEngine == .appleSpeech, "고른 엔진 유지")
    defaults.removePersistentDomain(forName: domain)
    exit(0)
  }
}
