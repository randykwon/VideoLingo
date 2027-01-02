import AppKit
import AVFoundation
import CryptoKit
import CoreImage
import Foundation
import Observation
import Vision
import VideoLingoCore

/// Playback-only adjustments. Defaults are shared across videos and restored on launch.
struct VideoAppearance: Codable, Equatable, Sendable {
    var brightness = 0.0
    var contrast = 1.0
    var saturation = 1.0
    var warmth = 0.0
    var sharpness = 0.0

    static func restored() -> Self {
        guard let data = UserDefaults.standard.data(forKey: "videoAppearance"),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              (-0.3...0.3).contains(value.brightness), (0.5...1.8).contains(value.contrast),
              (0...2.0).contains(value.saturation), (-1.0...1.0).contains(value.warmth),
              (0...1.5).contains(value.sharpness) else { return Self() }
        return value
    }
}

enum VideoAppearancePreset: String, CaseIterable, Identifiable {
    case original, vivid, warm, cool, cinema, monochrome
    var id: Self { self }
    var title: String {
        switch self {
        case .original: String(localized: "원본")
        case .vivid: String(localized: "선명하게")
        case .warm: String(localized: "따뜻하게")
        case .cool: String(localized: "차갑게")
        case .cinema: String(localized: "시네마")
        case .monochrome: String(localized: "흑백")
        }
    }
    var appearance: VideoAppearance {
        switch self {
        case .original: VideoAppearance()
        case .vivid: VideoAppearance(contrast: 1.15, saturation: 1.25, sharpness: 0.6)
        case .warm: VideoAppearance(saturation: 1.05, warmth: 0.45)
        case .cool: VideoAppearance(contrast: 1.05, warmth: -0.4)
        case .cinema: VideoAppearance(brightness: -0.03, contrast: 1.18, saturation: 0.85, warmth: 0.15, sharpness: 0.2)
        case .monochrome: VideoAppearance(contrast: 1.12, saturation: 0)
        }
    }
}

enum PlayerWorkspaceMode: String, CaseIterable, Identifiable {
    // 모드 전환 버튼에 이 순서대로 나옵니다.
    case viewing
    case translation
    case editing

    var id: Self { self }
    var title: String {
        switch self {
        case .translation: "번역"
        case .viewing: "감상"
        case .editing: "편집·생성"
        }
    }
    var symbol: String {
        switch self {
        case .translation: "character.book.closed"
        case .viewing: "play.rectangle.fill"
        case .editing: "scissors"
        }
    }
}

/// AVPlayer transfers a retained, read-only frame to the OCR worker; no code mutates its bytes.
private struct CapturedScreenFrame: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

/// One OCR request at a time across windows, off the main actor.
private actor ScreenTextOCRWorker {
    static let shared = ScreenTextOCRWorker()
    func recognize(_ frame: CapturedScreenFrame) -> String? {
        guard !Task.isCancelled else { return nil }
        let handler = VNImageRequestHandler(cvPixelBuffer: frame.buffer, options: [:])
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        try? handler.perform([request])
        let lines = (request.results ?? []).compactMap { observation -> String? in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence > 0.3 else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.count >= 2 ? text : nil
        }
        let joined = lines.joined(separator: " ")
        return joined.isEmpty ? nil : joined
    }

}

/// 앱 UI에서 선택적으로 숨길 수 있는 기능 플래그입니다.
enum FeatureVisibility {
    static let showDemosaicFeature = false
    static let showMobileShareFeature = false
}

@MainActor
@Observable
final class AppModel {
    /// 첫 창에서만 마지막으로 열었던 영상을 복원하기 위한 프로세스 전역 플래그입니다.
    static var hasAutoloadedInitialVideo = false

    var mediaURL: URL?
    var player = AVPlayer()
    var videoAppearance = VideoAppearance.restored() {
        didSet {
            if let data = try? JSONEncoder().encode(videoAppearance) {
                UserDefaults.standard.set(data, forKey: "videoAppearance")
            }
            applyVideoAppearance()
        }
    }
    var videoAppearanceEnabled = UserDefaults.standard.object(forKey: "videoAppearanceEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(videoAppearanceEnabled, forKey: "videoAppearanceEnabled")
            applyVideoAppearance()
        }
    }

    private static let playbackImageContext = CIContext(options: [.cacheIntermediates: false])

    private func applyVideoAppearance() {
        appearanceTask?.cancel()
        if isUsingMPVEngine {
            mpvEngine?.setVideoAppearance(
                enabled: videoAppearanceEnabled,
                brightness: videoAppearance.brightness,
                contrast: videoAppearance.contrast,
                saturation: videoAppearance.saturation
            )
            return
        }
        if isUsingCompatibilityStream || !videoAppearanceEnabled || videoAppearance == VideoAppearance() {
            player.currentItem?.videoComposition = nil
            return
        }
        appearanceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, !self.playerWindowClosed else { return }
            self.rebuildVideoAppearance()
        }
    }

    private func rebuildVideoAppearance() {
        guard let item = player.currentItem else { return }
        let settings = videoAppearance
        let context = Self.playbackImageContext
        // HLS 호환 스트림은 AVVideoComposition을 지원하지 않으며 적용 시 재생이 멈출 수 있습니다.
        if isUsingCompatibilityStream || !videoAppearanceEnabled || settings == VideoAppearance() {
            item.videoComposition = nil
        } else {
            item.videoComposition = AVVideoComposition(asset: item.asset, applyingCIFiltersWithHandler: { request in
                let extent = request.sourceImage.extent
                var image = request.sourceImage.clampedToExtent().applyingFilter("CIColorControls", parameters: [
                    kCIInputBrightnessKey: settings.brightness,
                    kCIInputContrastKey: settings.contrast,
                    kCIInputSaturationKey: settings.saturation
                ])
                if settings.warmth != 0 {
                    image = image.applyingFilter("CITemperatureAndTint", parameters: [
                        "inputNeutral": CIVector(x: 6500 + settings.warmth * 2000, y: 0),
                        "inputTargetNeutral": CIVector(x: 6500, y: 0)
                    ])
                }
                if settings.sharpness > 0 {
                    image = image.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: settings.sharpness])
                }
                request.finish(with: image.cropped(to: extent), context: context)
            })
        }
        // Ask AVPlayer to redraw the current frame when editing while paused.
        if player.rate == 0 {
            let time = player.currentTime()
            if time.isValid { player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) }
        }
    }

    /// Each window keeps its own selection; new windows restore the last chosen folder.
    var playerFolderPath = UserDefaults.standard.string(forKey: "playerFolderPath") ?? "" {
        didSet { UserDefaults.standard.set(playerFolderPath, forKey: "playerFolderPath") }
    }

    var selectedLanguage = UserDefaults.standard.string(forKey: "selectedLanguage") ?? "ko" {
        didSet { UserDefaults.standard.set(selectedLanguage, forKey: "selectedLanguage") }
    }
    var targetLanguages: [String] = UserDefaults.standard.stringArray(forKey: "targetLanguages") ?? ["ko"] {
        didSet { UserDefaults.standard.set(targetLanguages, forKey: "targetLanguages") }
    }
    var sourceLanguage = UserDefaults.standard.string(forKey: "sourceLanguage") ?? "" {
        didSet { UserDefaults.standard.set(sourceLanguage, forKey: "sourceLanguage") }
    }
    var sttEngine: STTEngineKind = STTEngineKind(rawValue: UserDefaults.standard.string(forKey: "sttEngine") ?? "") ?? AppModel.defaultSTTEngine {
        didSet {
            // 옛 영상을 이어서 처리하려고 되살린 엔진은 이 창에서만 씁니다. 고른 기본 엔진은 바꾸지 않습니다.
            sttEngineIsFromVideo = isRestoringSTTEngine
            guard !isRestoringSTTEngine else { return }
            UserDefaults.standard.set(sttEngine.rawValue, forKey: "sttEngine")
            broadcastSharedPreferences(engineChanged: true)
        }
    }
    @ObservationIgnored private var isRestoringSTTEngine = false
    @ObservationIgnored private var sttEngineIsFromVideo = false
    /// 사용자가 고른 기본 엔진입니다. 새 영상과 대량 번역은 이 엔진을 씁니다.
    static var preferredSTTEngine: STTEngineKind {
        STTEngineKind(rawValue: UserDefaults.standard.string(forKey: "sttEngine") ?? "") ?? defaultSTTEngine
    }

    /// 영상을 열 때 부릅니다. 그 영상을 처리한 엔진이 없으면 고른 기본 엔진으로 돌아갑니다.
    func useSTTEngine(ofVideo stored: STTEngineKind?) {
        guard stored != nil || sttEngineIsFromVideo else { return }
        let preferred = Self.preferredSTTEngine
        isRestoringSTTEngine = true
        sttEngine = stored ?? preferred
        isRestoringSTTEngine = false
        sttEngineIsFromVideo = sttEngine != preferred
    }
    var sttModel = UserDefaults.standard.string(forKey: "sttModel") ?? "large-v3-v20240930_626MB" {
        didSet {
            UserDefaults.standard.set(sttModel, forKey: "sttModel")
            broadcastSharedPreferences()
        }
    }
    var deepgramModel = UserDefaults.standard.string(forKey: "deepgramModel") ?? "nova-3" {
        didSet {
            UserDefaults.standard.set(deepgramModel, forKey: "deepgramModel")
            broadcastSharedPreferences()
        }
    }
    var customWhisperKitModels: [String] = UserDefaults.standard.stringArray(forKey: "customWhisperKitModels") ?? [] {
        didSet {
            UserDefaults.standard.set(customWhisperKitModels, forKey: "customWhisperKitModels")
            broadcastSharedPreferences()
        }
    }
    var customMLXModels: [String] = UserDefaults.standard.stringArray(forKey: "customMLXModels") ?? [] {
        didSet {
            UserDefaults.standard.set(customMLXModels, forKey: "customMLXModels")
            broadcastSharedPreferences()
        }
    }
    var translationEngine: TranslationEngineKind = AppModel.initialTranslationEngine() {
        didSet {
            UserDefaults.standard.set(translationEngine.rawValue, forKey: "translationEngine")
            broadcastSharedPreferences()
        }
    }
    var translationModel = AppModel.initialTranslationModel() {
        didSet {
            UserDefaults.standard.set(translationModel, forKey: "translationModel")
            broadcastSharedPreferences()
        }
    }
    var azureRegion = UserDefaults.standard.string(forKey: "azureRegion") ?? "koreacentral" {
        didSet {
            UserDefaults.standard.set(azureRegion, forKey: "azureRegion")
            broadcastSharedPreferences()
        }
    }
    var localTranslationAPI: LocalTranslationAPISettings = AppModel.loadLocalTranslationAPI() {
        didSet {
            if let data = try? JSONEncoder().encode(localTranslationAPI) {
                UserDefaults.standard.set(data, forKey: "localTranslationAPI")
            }
            broadcastSharedPreferences()
        }
    }
    var synthesizeSpeech = UserDefaults.standard.bool(forKey: "synthesizeSpeech") {
        didSet {
            UserDefaults.standard.set(synthesizeSpeech, forKey: "synthesizeSpeech")
            broadcastSharedPreferences()
        }
    }
    /// 원본 목소리를 듣고 더빙 목소리를 정하는 중이면 그 진행률입니다.
    private(set) var voiceMatching: Double?
    /// 남녀 목소리가 함께 들린 화자입니다.
    private(set) var mixedSpeakers: [String] = []
    @ObservationIgnored private var voiceMatchTask: Task<Void, Never>?
    var speechVoice = SpeechVoice(rawValue: UserDefaults.standard.string(forKey: "speechVoice") ?? "") ?? .woman {
        didSet {
            UserDefaults.standard.set(speechVoice.rawValue, forKey: "speechVoice")
            broadcastSharedPreferences()
        }
    }
    var dubbingServer = DubbingServer.chosen {
        didSet {
            UserDefaults.standard.set(dubbingServer.rawValue, forKey: DubbingServer.key)
            broadcastSharedPreferences()
        }
    }
    /// 번역 모드의 받아쓰기와 번역을 할 곳입니다. 대량 번역은 따로 고른 서버를 씁니다.
    var sttServer = WorkServer.chosen(.stt) {
        didSet {
            UserDefaults.standard.set(sttServer.rawValue, forKey: WorkServer.key(.stt))
            broadcastSharedPreferences()
        }
    }
    var translationServer = WorkServer.chosen(.translation) {
        didSet {
            UserDefaults.standard.set(translationServer.rawValue, forKey: WorkServer.key(.translation))
            broadcastSharedPreferences()
        }
    }
    var speechEngine = SpeechEngine.chosen {
        didSet {
            UserDefaults.standard.set(speechEngine.rawValue, forKey: SpeechEngine.key)
            broadcastSharedPreferences()
        }
    }
    var qualityMode = ProcessingQualityMode(rawValue: UserDefaults.standard.string(forKey: "qualityMode") ?? "enhanced") ?? .enhanced {
        didSet {
            UserDefaults.standard.set(qualityMode.rawValue, forKey: "qualityMode")
            broadcastSharedPreferences()
        }
    }
    var glossaryText = UserDefaults.standard.string(forKey: "qualityGlossary") ?? "" {
        didSet {
            UserDefaults.standard.set(glossaryText, forKey: "qualityGlossary")
            broadcastSharedPreferences()
        }
    }
    var continuousImprovement = UserDefaults.standard.object(forKey: "continuousQualityImprovement") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(continuousImprovement, forKey: "continuousQualityImprovement")
            broadcastSharedPreferences()
        }
    }
    /// 영상 전체를 듣고 줄마다 말한 사람을 붙입니다.
    var speakerDiarization = UserDefaults.standard.bool(forKey: "speakerDiarization") {
        didSet {
            UserDefaults.standard.set(speakerDiarization, forKey: "speakerDiarization")
            broadcastSharedPreferences()
        }
    }
    /// 지금 연 영상에서 말하는 사람 수. 0이면 알아서 셉니다. 영상마다 다르므로 저장하지 않습니다.
    var speakerCount = 0
    /// 받아쓰기가 끝나면 목소리 분석과 견줘 놓친 말과 섞인 줄을 다시 듣습니다. 화자를 나눌 때만 씁니다.
    var voiceRefinement = UserDefaults.standard.object(forKey: "voiceRefinement") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(voiceRefinement, forKey: "voiceRefinement")
            broadcastSharedPreferences()
        }
    }
    /// 한국어 번역을 원래 말의 길이에 맞춥니다.
    var fitsDubbing = UserDefaults.standard.object(forKey: "fitsDubbing") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(fitsDubbing, forKey: "fitsDubbing")
            broadcastSharedPreferences()
        }
    }
    var autoRetryUntranslated = UserDefaults.standard.object(forKey: "autoRetryUntranslated") as? Bool
        ?? UserDefaults.standard.object(forKey: "autoRetryReviewedAndUntranslated") as? Bool
        ?? true {
        didSet {
            UserDefaults.standard.set(autoRetryUntranslated, forKey: "autoRetryUntranslated")
            broadcastSharedPreferences()
        }
    }
    /// 키체인 API 키가 갱신될 때 열려 있는 모든 창의 준비 상태 배지를 즉시 새로 고치기 위한 카운터입니다.
    var keyStoreRevision = 0
    var showOriginalWithTranslation = UserDefaults.standard.object(forKey: "showOriginalWithTranslation") as? Bool ?? false {
        didSet { UserDefaults.standard.set(showOriginalWithTranslation, forKey: "showOriginalWithTranslation") }
    }
    var originalSubtitleTranslucent = UserDefaults.standard.object(forKey: "originalSubtitleTranslucent") as? Bool ?? true {
        didSet { UserDefaults.standard.set(originalSubtitleTranslucent, forKey: "originalSubtitleTranslucent") }
    }
    var originalSubtitleItalic = UserDefaults.standard.object(forKey: "originalSubtitleItalic") as? Bool ?? true {
        didSet { UserDefaults.standard.set(originalSubtitleItalic, forKey: "originalSubtitleItalic") }
    }
    var subtitlesEnabled = UserDefaults.standard.object(forKey: "subtitlesEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(subtitlesEnabled, forKey: "subtitlesEnabled") }
    }

    // 화면 글자 OCR 번역 자막 (재생 중 실시간). recognized→translated는 Translation 프레임워크가 채웁니다.
    var screenTextTranslationEnabled = false {
        didSet {
            UserDefaults.standard.set(screenTextTranslationEnabled, forKey: "screenTextTranslation")
            configureVideoOutput()
            startScreenTextLoop()
        }
    }
    var recognizedScreenText: String?
    var translatedScreenText: String?

    // 동작 설정 (적용된 기능들을 설정에서 변경) — 앱 재시작 후 반영
    var startMuted = UserDefaults.standard.object(forKey: "startMuted") as? Bool ?? true {
        didSet { UserDefaults.standard.set(startMuted, forKey: "startMuted") }
    }
    var autoloadLastVideoPreference = UserDefaults.standard.object(forKey: "autoloadLastVideo") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoloadLastVideoPreference, forKey: "autoloadLastVideo") }
    }
    var rememberPlaybackPosition = UserDefaults.standard.object(forKey: "rememberPlaybackPosition") as? Bool ?? true {
        didSet { UserDefaults.standard.set(rememberPlaybackPosition, forKey: "rememberPlaybackPosition") }
    }
    var volumeAdjustmentStep: Double {
        get {
            let stored = UserDefaults.standard.double(forKey: "volumeAdjustmentStep")
            return [0.01, 0.02, 0.05, 0.10].contains(stored) ? stored : 0.02
        }
        set {
            let allowed = [0.01, 0.02, 0.05, 0.10]
            UserDefaults.standard.set(
                allowed.contains(newValue) ? newValue : 0.02,
                forKey: "volumeAdjustmentStep"
            )
        }
    }

    static let playbackSpeedRange: ClosedRange<Double> = 0.1...3.0
    static let playbackSpeedPresets: [Double] = [0.1, 0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]

    /// 영상 재생 속도 (0.1× ~ 3.0×, 기본 1.0×).
    /// AVPlayer.defaultRate를 함께 갱신해 일시정지 후 재개·영상 전환·호환 스트림 전환에서도 선택한 속도가 유지됩니다.
    var playbackRate: Double = 1.0 {
        didSet {
            let clamped = min(Self.playbackSpeedRange.upperBound, max(Self.playbackSpeedRange.lowerBound, playbackRate))
            let rounded = (clamped * 100).rounded() / 100
            if abs(playbackRate - rounded) > 0.0001 {
                playbackRate = rounded
                return
            }
            let rate = Float(rounded)
            player.defaultRate = rate
            player.currentItem?.audioTimePitchAlgorithm = .spectral
            if player.timeControlStatus == .playing || player.rate > 0 {
                player.rate = rate
            }
            mpvEngine?.setSpeed(rounded)
        }
    }

    /// 플레이어 음량 (0.0 ~ 1.0). AVPlayer.volume은 @Observable이 아니므로
    /// 키보드·버튼·슬라이더 어디서 조절해도 UI가 즉시 1% 단위로 동기화되도록 상태로 보관합니다.
    var playerVolume: Double = 1.0 {
        didSet {
            let clamped = min(1.0, max(0.0, playerVolume))
            if abs(playerVolume - clamped) > 0.0001 {
                playerVolume = clamped
                return
            }
            if abs(Double(player.volume) - clamped) > 0.0005 {
                player.volume = Float(clamped)
            }
            mpvEngine?.setVolume(clamped)
        }
    }

    // 영상 복원 · 모자이크 제거(3트랙) 옵션
    var demosaicModel = DemosaicModel(rawValue: UserDefaults.standard.string(forKey: "demosaicModel") ?? "lamaCoreML") ?? .lamaCoreML {
        didSet { UserDefaults.standard.set(demosaicModel.rawValue, forKey: "demosaicModel") }
    }
    var demosaicRegionMode = DemosaicRegionMode(rawValue: UserDefaults.standard.string(forKey: "demosaicRegionMode") ?? "") ?? .face {
        didSet { UserDefaults.standard.set(demosaicRegionMode.rawValue, forKey: "demosaicRegionMode") }
    }
    var demosaicFidelity = UserDefaults.standard.object(forKey: "demosaicFidelity") as? Double ?? 0.7 {
        didSet { UserDefaults.standard.set(demosaicFidelity, forKey: "demosaicFidelity") }
    }
    var demosaicWatermark = UserDefaults.standard.object(forKey: "demosaicWatermark") as? Bool ?? true {
        didSet { UserDefaults.standard.set(demosaicWatermark, forKey: "demosaicWatermark") }
    }
    /// 테스트 구간 길이(초). 0이면 전체 영상, 5/10/30이면 현재 재생 위치부터 해당 초만큼 테스트합니다.
    var demosaicClipDurationSeconds = UserDefaults.standard.object(forKey: "demosaicClipDurationSeconds") as? Double ?? 5 {
        didSet { UserDefaults.standard.set(demosaicClipDurationSeconds, forKey: "demosaicClipDurationSeconds") }
    }
    var demosaicExternalBackend = VideoEnhancerBackend(rawValue: UserDefaults.standard.string(forKey: "demosaicExternalBackend") ?? "") ?? .comfyUI {
        didSet { UserDefaults.standard.set(demosaicExternalBackend.rawValue, forKey: "demosaicExternalBackend") }
    }
    var demosaicComfyUIURL = UserDefaults.standard.string(forKey: "demosaicComfyUIURL") ?? "http://127.0.0.1:8188" {
        didSet { UserDefaults.standard.set(demosaicComfyUIURL, forKey: "demosaicComfyUIURL") }
    }
    var demosaicComfyUIWorkflowPath = UserDefaults.standard.string(forKey: "demosaicComfyUIWorkflowPath") ?? "" {
        didSet { UserDefaults.standard.set(demosaicComfyUIWorkflowPath, forKey: "demosaicComfyUIWorkflowPath") }
    }
    var demosaicFlashVSRScale = UserDefaults.standard.object(forKey: "demosaicFlashVSRScale") as? Int ?? 2 {
        didSet { UserDefaults.standard.set(demosaicFlashVSRScale == 4 ? 4 : 2, forKey: "demosaicFlashVSRScale") }
    }
    var demosaicPrompt = UserDefaults.standard.string(forKey: "demosaicPrompt") ?? "" {
        didSet { UserDefaults.standard.set(demosaicPrompt, forKey: "demosaicPrompt") }
    }
    /// 현재 영상에서 사용자가 직접 지정한 모자이크 영역입니다. 영상이 바뀌면 다시 지정합니다.
    var demosaicManualRegions: [DemosaicRegion] = []
    /// 플레이어 창에서 모자이크 제거·복원 테스트 시트를 표시할지 여부입니다.
    var isShowingDemosaicSheet = false
    /// 플레이어/편집 창에서 영상 포맷 변환 시트를 표시할지 여부입니다.
    var isShowingFormatConverterSheet = false
    /// 플레이어 창에서 통합 STT·번역 LLM 선택/관리 시트를 표시할지 여부입니다.
    var isShowingModelManagerSheet = false
    /// 통합 모델 관리 시트를 열 때 기본으로 선택할 탭입니다 ("stt" 또는 "translation").
    var modelManagerInitialSection = "stt"

    func openModelManager(section: String = "stt") {
        modelManagerInitialSection = section
        isShowingModelManagerSheet = true
        refreshModelManager()
        ManagedRuntimeManager.shared.refreshInstalled()
    }

    static var openVideoURLs: [URL] {
        liveModels.compactMap(\.model).flatMap { model in
            [model.mediaURL].compactMap { $0 } + (model.isViewingMultiView ? model.multiView.tiles.map(\.url) : [])
        }
    }

    static func liveCaptions(for url: URL) -> ([TranscriptSegment], [TranslationSegment]) {
        guard let model = liveModels.compactMap(\.model).first(where: {
            $0.mediaURL?.diskFreeFileURL == url && !$0.transcript.isEmpty
        }) else { return ([], []) }
        return (model.transcript, Array(model.translations.values))
    }

    /// 종료 직전에 모든 편집기의 대기 중인 자동 저장을 끝냅니다.
    static func flushEditorSaves() {
        for box in liveModels { box.model?.editor.flushPendingSave() }
    }

    static func firstPlayerModelWithMedia() -> AppModel? {
        liveModels.compactMap(\.model).first { $0.mediaURL != nil }
    }
    var maximumRefinementPasses = UserDefaults.standard.object(forKey: "maximumRefinementPasses") == nil
        ? 3
        : max(1, UserDefaults.standard.integer(forKey: "maximumRefinementPasses")) {
        didSet {
            UserDefaults.standard.set(maximumRefinementPasses, forKey: "maximumRefinementPasses")
            broadcastSharedPreferences()
        }
    }
    /// 단축키를 누를 때마다 10%씩 순환하는 창 불투명도 단계입니다. (90% → 80% → … → 10% → 100%)
    static let translucencyLevels: [Double] = [0.9, 0.8, 0.7, 0.6, 0.5, 0.4, 0.3, 0.2, 0.1, 1.0]

    var windowOpacity: Double = {
        guard let stored = UserDefaults.standard.object(forKey: "windowOpacity") as? Double else { return 1 }
        return min(1, max(0.1, stored))
    }() {
        didSet {
            let clamped = min(1, max(0.1, (windowOpacity * 100).rounded() / 100))
            if abs(windowOpacity - clamped) > 0.0001 {
                windowOpacity = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "windowOpacity")
            applyWindowTransparency()
        }
    }

    /// 설정 화면의 반투명 토글 등 Bool 소비자를 위한 파생 속성입니다.
    var translucentMode: Bool {
        get { windowOpacity < 1 }
        set { windowOpacity = newValue ? (windowOpacity < 1 ? windowOpacity : 0.9) : 1 }
    }

    // 창별 보기 모드입니다. 창마다 전체보기·심플 보기·미니 뷰어를 독립적으로 전환합니다.
    var isSimpleMode = false
    var playerMode = PlayerWorkspaceMode(
        rawValue: UserDefaults.standard.string(forKey: "playerWorkspaceMode") ?? "translation"
    ) ?? .translation {
        didSet {
            UserDefaults.standard.set(playerMode.rawValue, forKey: "playerWorkspaceMode")
            guard playerMode != oldValue else {
                if playerMode == .editing { syncEditor() }
                return
            }
            if oldValue == .viewing && isViewingMultiView {
                tilesToResume = Set(multiView.tiles.filter(\.isPlaying).map(\.id))
                multiView.pauseAll()
            }
            if playerMode == .editing {
                resumesAfterEditing = isPlaying || player.timeControlStatus != .paused
                pausePlayback()
                syncEditor()
                editor.didEnterScreen()
            } else if oldValue == .editing {
                editor.didLeaveScreen()
            }
            // 다른 모드로 가면서 멈춘 영상은 돌아왔을 때 이어서 재생합니다.
            if playerMode == .viewing && isViewingMultiView {
                for tile in multiView.tiles where tilesToResume.contains(tile.id) { tile.play() }
                tilesToResume = []
            } else if playerMode != .editing, resumesAfterEditing {
                resumesAfterEditing = false
                if isUsingMPVEngine { mpvEngine?.play() } else { player.play() }
                isPlaying = true
            }
        }
    }
    @ObservationIgnored private var resumesAfterEditing = false
    @ObservationIgnored private var tilesToResume: Set<UUID> = []

    /// 어느 창, 어느 모드에서든 영상이 재생 중인지. 뒤에서 하는 디스크 복사가 재생에 길을 내줍니다.
    static var isAnyVideoPlaying: Bool {
        liveModels.compactMap(\.model).contains { $0.isPlaying || $0.editor.isPlaying || $0.multiView.anyPlaying }
    }
    /// 영상 감상 모드에서 1~16개 동시 재생 멀티 뷰를 활성화할지 여부입니다.
    var isViewingMultiView = false
    /// 이 창의 영상 목록에 보이는 순서. 보던 영상을 지웠을 때 다음 영상을 고릅니다.
    @ObservationIgnored var libraryOrder: [URL] = []
    let multiView = ViewingMultiViewController()
    /// 편집 모드(.editing)의 비파괴 타임라인·자막·내보내기 모델입니다.
    /// 프로젝트마다 새로 만듭니다. 이전 프로젝트에서 늦게 끝난 작업은 버려진 모델에만 남아 새 프로젝트에 닿지 않습니다.
    private(set) var editor = VideoEditorModel()
    /// 앱을 켜고 처음 편집 모드에 들어갈 때 마지막 프로젝트를 이어서 열지 여부입니다.
    @ObservationIgnored var restoresLastProject = false
    @ObservationIgnored var didSyncEditor = false
    /// 편집기에 마지막으로 반영한 플레이어 영상입니다. 목록에서 다른 프로젝트를 열어도 이 영상이 그대로면 되돌리지 않습니다.
    @ObservationIgnored var syncedMedia: URL?
    var isShowingProjects = false
    var isSwitchingProject = false
    /// 진행 중인 작업을 멈춰도 되는지 묻는 동안 기다리는 전환입니다.
    var pendingProjectTarget: EditProjectTarget?
    var projectProblem: EditProjectProblem?
    var projectNamePrompt: EditProjectNamePrompt?
    var projectToDelete: EditProjectRecord?

    /// 지금 편집기를 멈추고 새 편집기로 바꿉니다. 저장은 부르는 쪽에서 먼저 끝냅니다.
    func replaceEditor(_ build: (VideoEditorModel) -> Void) {
        let next = VideoEditorModel()
        next.adoptLayout(from: editor)
        let showsMultiView = editor.previewLayoutMode == .multiView
        editor.retire()
        next.sessionMediaPath = mediaURL?.diskFreeFileURL.path(percentEncoded: false)
        build(next)
        if showsMultiView, !next.project.clips.isEmpty { next.setPreviewLayoutMode(.multiView) }
        editor = next
    }

    /// 이 프로젝트를 열어 둔 다른 창의 편집기입니다.
    func otherEditor(showing id: UUID) -> VideoEditorModel? {
        Self.liveModels.compactMap(\.model).first { $0 !== self && !$0.playerWindowClosed && $0.editor.projectFile != nil && $0.editor.project.id == id }?.editor
    }
    /// 모든 영상을 libmpv 리얼 코덱 엔진(VideoToolbox 하드웨어 디코딩)으로 재생할지 여부입니다.
    var alwaysUseMPVEngine = UserDefaults.standard.bool(forKey: "alwaysUseMPVEngine") {
        didSet {
            UserDefaults.standard.set(alwaysUseMPVEngine, forKey: "alwaysUseMPVEngine")
            if alwaysUseMPVEngine, MPVLibrary.isAvailable, mediaURL != nil, !isUsingMPVEngine {
                setMPVEngineEnabled(true)
            }
        }
    }
    /// 단일 플레이어에서 libmpv 리얼 코덱 엔진이 활성화되었는지 여부입니다.
    private(set) var isUsingMPVEngine = false
    /// libmpv 플레이어 엔진 인스턴스입니다. (HEVC hev1·MKV·VP9·AV1 원본 무손실 하드웨어 디코딩)
    private(set) var mpvEngine: MPVPlayerEngine?
    /// 단일 플레이어에서 FFmpeg 코덱/떨림 보정 호환 스트림이 활성화되었는지 여부입니다.
    private(set) var isUsingCompatibilityStream = false
    private(set) var compatibilityAssessment: VideoCompatibilityAssessment?
    @ObservationIgnored private var compatibilitySessionID: String?
    @ObservationIgnored private var compatibilityCheckTask: Task<Void, Never>?

    func setViewingMultiView(_ enabled: Bool) {
        if enabled {
            if playerMode != .viewing {
                playerMode = .viewing
            }
            player.pause()
            mpvEngine?.pause()
            isPlaying = false
            if multiView.tiles.isEmpty, let current = mediaURL {
                multiView.addVideos([current], autoPlay: true)
            }
            isViewingMultiView = true
        } else {
            multiView.pauseAll()
            isViewingMultiView = false
        }
    }
    var isMiniViewer = false
    var hideTranscriptPanel = false
    /// macOS 네이티브 전체화면에서는 영상 이외의 앱 UI를 감추는 영화관 보기로 전환합니다.
    var isTheaterMode = false
    var snapshot: JobSnapshot?
    var transcript: [TranscriptSegment] = [] {
        didSet {
            guard !suppressDerivedRebuilds else { return }
            subtitleIndex = PlaybackSubtitleIndex(transcript)
            activeTranscriptSegmentIndex = nil
            rebuildDerivedTranscriptCaches()
            rebuildAlignedSentences()
            updateActiveTranscriptSegment(for: currentTime)
        }
    }
    var translations: [UUID: TranslationSegment] = [:] {
        didSet {
            guard !suppressDerivedRebuilds else { return }
            rebuildDerivedTranscriptCaches()
            rebuildAlignedSentences()
            updateActiveTranscriptSegment(for: currentTime)
        }
    }
    var currentTime: TimeInterval = 0 {
        didSet {
            guard !transcript.isEmpty || !alignedSentences.isEmpty || activeTranscriptSegmentID != nil || activeAlignedSentenceID != nil else { return }
            updateActiveTranscriptSegment(for: currentTime)
        }
    }
    /// 자막 목록은 이 값만 관찰합니다. 재생 시간은 0.2초마다 변하지만 이 ID는 실제 자막이
    /// 바뀔 때만 변하므로 긴 결과 목록 전체가 불필요하게 다시 그려지지 않습니다.
    private(set) var activeTranscriptSegmentID: UUID?
    /// 한 문장 단위로 정렬된 STT·번역 목록입니다. transcript/translations가 바뀔 때만 다시 계산합니다.
    private(set) var alignedSentences: [AlignedSentenceItem] = [] {
        didSet { speakerLabels = SpeakerLines.sorted(SpeakerLines.labels(in: transcript)) }
    }
    /// 이 영상의 자막에 붙은 화자들입니다.
    private(set) var speakerLabels: [String] = []
    /// ID 기준 O(1) 조회 및 미번역 카운트 캐시입니다.
    @ObservationIgnored private(set) var transcriptByID: [UUID: TranscriptSegment] = [:]
    private(set) var untranslatedSegmentCount: Int = 0
    /// 현재 재생 시각에 해당하는 단일 문장 ID입니다.
    private(set) var activeAlignedSentenceID: String?
    @ObservationIgnored private var activeTranscriptSegmentIndex: Int?
    @ObservationIgnored private var translationLinesCache: (id: UUID, text: String, lines: [String])?
    @ObservationIgnored private var subtitleIndex = PlaybackSubtitleIndex([])
    private(set) var activeOriginalSubtitle = ""
    private(set) var activeTranslationSubtitle: String?
    /// 영상 전체 길이입니다. AVPlayerItem의 길이는 비동기로 결정되고 관찰 대상도 아니라서,
    /// 정지 상태에서는 화면이 갱신되지 않아 타임라인이 비활성으로 남았습니다.
    var duration: TimeInterval = 0
    /// 재생 중인지 여부입니다. AVPlayer.timeControlStatus는 관찰 대상이 아니라 화면이 갱신되지 않아 별도로 둡니다.
    var isPlaying = false
    var errorMessage: String?
    var serviceMessage = String(localized: "서비스 확인 중")
    var serviceStatus: AIServiceStatus?
    var serviceIsAvailable = false
    var isRestartingService = false
    var databaseStatistics = DatabaseStatistics(jobCount: 0, transcriptCount: 0, translationCount: 0)
    var databaseSizeInBytes: Int64 = 0
    var managedModels: [ManagedModelRecord] = []
    var settingsMessage = ""
    var settingsIsBusy = false
    var resultDirectoryURL: URL?
    var isExportingMobilePackage = false
    var mobileExportMessage = ""

    let languages = ["ko", "en", "ja", "zh-Hans", "zh-Hant", "es", "fr", "de", "pt", "it", "ru", "vi"]
    let sourceLanguages = [
        "", "ko", "ja", "en", "zh", "zh-Hans", "zh-Hant", "es", "fr", "de", "pt", "it",
        "ru", "ar", "hi", "vi", "th", "id", "tr", "nl", "pl", "sv"
    ]
    /// WhisperKit은 저장소에서 `*이름/*` 패턴으로 모델을 찾습니다. 저장소에서 유일하게 매칭되는 12종 + 사용자 정의 모델을 제공합니다.
    var models: [String] {
        var result = ModelCatalog.whisperKitModels.map(\.id)
        for custom in customWhisperKitModels where !result.contains(custom) {
            result.append(custom)
        }
        return result
    }

    func addCustomWhisperKitModel(_ rawID: String) {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        if !models.contains(id) {
            customWhisperKitModels.append(id)
        }
        sttEngine = .whisperKit
        sttModel = id
    }

    func removeCustomWhisperKitModel(_ id: String) {
        customWhisperKitModels.removeAll { $0 == id }
        if sttModel == id {
            sttModel = ModelCatalog.whisperKitModels.first?.id ?? "large-v3-v20240930_626MB"
        }
    }

    func addCustomMLXModel(_ rawID: String) {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        if !mlxTranslationModels.contains(id) {
            customMLXModels.append(id)
        }
        translationEngine = .mlx
        translationModel = id
        refreshResults()
    }

    func removeCustomMLXModel(_ id: String) {
        customMLXModels.removeAll { $0 == id }
        if translationModel == id {
            translationModel = Self.defaultTranslationModel
            refreshResults()
        }
    }

    /// 외부 LLM 서버 주소입니다. 예: http://localhost:11434/v1 (Ollama), http://localhost:1234/v1 (LM Studio)
    var externalServerEndpoint: String = {
        let defaults = UserDefaults.standard
        let endpoint = defaults.string(forKey: "externalServerEndpoint") ?? ""
        if defaults.string(forKey: "translation.legacyEndpoint") == nil {
            defaults.set(endpoint, forKey: "translation.legacyEndpoint")
        }
        return endpoint
    }() {
        didSet {
            UserDefaults.standard.set(externalServerEndpoint, forKey: "externalServerEndpoint")
            broadcastSharedPreferences()
        }
    }
    /// 외부 서버에서 쓸 모델 이름입니다. 예: qwen2.5:7b
    var externalServerModel = UserDefaults.standard.string(forKey: "externalServerModel") ?? "" {
        didSet {
            UserDefaults.standard.set(externalServerModel, forKey: "externalServerModel")
            broadcastSharedPreferences()
        }
    }
    /// 연결 테스트 결과 메시지입니다.
    var externalServerTestMessage = ""
    var isTestingExternalServer = false
    var discoveredExternalModels: [String] = []
    var isFetchingExternalModels = false

    /// OpenAI 호환 서버의 `/v1/models`에서 설치된 모델 목록을 조회합니다.
    func fetchExternalServerModels() async {
        let effectiveKey = Self.translationKey(externalServerEndpoint)
        isFetchingExternalModels = true
        externalServerTestMessage = String(localized: "서버 모델 목록을 조회하는 중…")
        defer { isFetchingExternalModels = false }
        do {
            let fetched = try await ExternalLLMClient.fetchAvailableModels(
                endpoint: externalServerEndpoint,
                apiKey: effectiveKey
            )
            discoveredExternalModels = fetched
            if externalServerModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let first = fetched.first {
                externalServerModel = first
            }
            externalServerTestMessage = fetched.isEmpty
                ? String(localized: "서버에서 반환된 모델이 없습니다.")
                : String(localized: "모델 \(fetched.count)개를 불러왔습니다.")
        } catch {
            externalServerTestMessage = error.localizedDescription
        }
    }

    /// 설정 화면에서 외부 서버 연결을 실제로 확인합니다.
    func testExternalServerConnection() async {
        let effectiveKey = Self.translationKey(externalServerEndpoint)
        guard let config = ExternalLLMClient.Configuration(
            endpoint: externalServerEndpoint,
            model: externalServerModel,
            apiKey: effectiveKey
        ) else {
            externalServerTestMessage = String(localized: "주소와 모델 이름을 모두 입력하세요.")
            return
        }
        isTestingExternalServer = true
        externalServerTestMessage = String(localized: "연결 확인 중…")
        defer { isTestingExternalServer = false }
        do {
            let reply = try await ExternalLLMClient(configuration: config, timeout: 20).probe()
            externalServerTestMessage = String(localized: "연결 성공 · 응답: \(reply.prefix(40))")
        } catch {
            externalServerTestMessage = error.localizedDescription
        }
    }

    var mlxTranslationModels: [String] {
        var result = ModelCatalog.mlxTranslationModels.map(\.id)
        for custom in customMLXModels where !result.contains(custom) {
            result.append(custom)
        }
        return result
    }

    var translationModels: [String] {
        [
            "apple-foundation-models",
            ProcessingOptions.appleTranslationModelID,
            ProcessingOptions.externalServerModelID,
            ProcessingOptions.azureTranslationModelID,
            ProcessingOptions.localAPITranslationModelID
        ] + mlxTranslationModels
    }

    func syncTranslationModelForEngine() {
        switch translationEngine {
        case .mlx:
            if !mlxTranslationModels.contains(translationModel) {
                translationModel = Self.defaultTranslationModel
            }
        case .appleTranslation:
            translationModel = ProcessingOptions.appleTranslationModelID
        case .managedLlama:
            let modelID = ManagedRuntimeManager.shared.selectedTranslation
            translationModel = ProcessingOptions.managedLlamaModelPrefix + modelID
        case .appleFoundation:
            translationModel = "apple-foundation-models"
        case .azure:
            translationModel = ProcessingOptions.azureTranslationModelID
        case .localAPI:
            translationModel = ProcessingOptions.localAPITranslationModelID
        case .externalOpenAI:
            translationModel = ProcessingOptions.externalServerModelID
        }
    }

    @ObservationIgnored private var playerWindowClosed = false
    @ObservationIgnored private var isSyncingSharedPreferences = false
    @ObservationIgnored private var suppressDerivedRebuilds = false
    @ObservationIgnored private var appearanceTask: Task<Void, Never>?
    @ObservationIgnored private var videoLoadTask: Task<Void, Never>?
    @ObservationIgnored private var durationLoadTask: Task<Void, Never>?
    @ObservationIgnored private var cachedPositionKey: (path: String, key: String)?
    @ObservationIgnored private var videoOutput: AVPlayerItemVideoOutput?
    /// 새 작업은 60초를 사용하고, 저장된 작업을 재개할 때는 기존 청크 경계를 보존합니다.
    @ObservationIgnored private var processingChunkDuration = ProcessingOptions.defaultChunkDuration
    @ObservationIgnored private var screenTextTask: Task<Void, Never>?
    @ObservationIgnored private var lastPositionSaveWallTime: TimeInterval = 0
    @ObservationIgnored private var currentJobID: UUID?
    @ObservationIgnored private var autoRetriedJobIDs: Set<UUID> = []
    @ObservationIgnored private var pendingRetryChunkIndices: Set<Int> = []
    @ObservationIgnored private var databaseURL: URL?
    @ObservationIgnored private var workspaceURL: URL?
    @ObservationIgnored private var persistentStore: JobStore?
    @ObservationIgnored private var connection: NSXPCConnection?
    @ObservationIgnored private var connectionGeneration = UUID()
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var serviceHealthTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var currentRequest: StartJobRequest?
    @ObservationIgnored private var pendingResumeAfterRestart = false
    @ObservationIgnored private var timeObserver: Any?

    /// 열려 있는 창의 모델을 약한 참조로 모아 둡니다. 전체 음소거처럼 앱 단위 동작에 씁니다.
    private final class WeakModelBox {
        weak var model: AppModel?
        init(_ model: AppModel) { self.model = model }
    }

    private static var liveModels: [WeakModelBox] = []

    static var isEditingLLMBusy: Bool {
        liveModels.contains { box in
            guard let editor = box.model?.editor else { return false }
            return editor.isRunningAIEdit || editor.isRunningMultiClipAssembly
        }
    }

    /// 모든 플레이어 창의 소리를 끕니다.
    static func muteAllWindows() {
        liveModels.removeAll { $0.model == nil }
        for box in liveModels {
            box.model?.playerVolume = 0
            box.model?.multiView.muteAll()
        }
    }

    /// 키체인 API 키 저장 직후 열려 있는 모든 창의 준비 상태 표시를 즉시 갱신합니다.
    static func notifyAPIKeysUpdated() {
        liveModels.removeAll { $0.model == nil }
        for box in liveModels {
            box.model?.keyStoreRevision += 1
        }
    }

    /// 설정 창(⌘,)이나 다른 플레이어 창에서 바꾼 STT·번역·품질 설정을 열려 있는 모든 창에 즉시 동기화합니다.
    /// 대량 번역 창에서 바꾼 값을 저장하고 열린 창에도 알립니다.
    static func setVoiceRefinement(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "voiceRefinement")
        for box in liveModels { if let model = box.model, model.voiceRefinement != enabled { model.voiceRefinement = enabled } }
    }

    static func setSpeakerDiarization(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "speakerDiarization")
        for box in liveModels { if let model = box.model, model.speakerDiarization != enabled { model.speakerDiarization = enabled } }
    }

    private func broadcastSharedPreferences(engineChanged: Bool = false) {
        guard !isSyncingSharedPreferences else { return }
        Self.liveModels.removeAll { $0.model == nil }
        for box in Self.liveModels {
            guard let other = box.model, other !== self else { continue }
            other.isSyncingSharedPreferences = true
            defer { other.isSyncingSharedPreferences = false }
            let translationChanged = other.translationEngine != translationEngine || other.translationModel != translationModel
            if engineChanged || !(sttEngineIsFromVideo || other.sttEngineIsFromVideo), other.sttEngine != sttEngine { other.sttEngine = sttEngine }
            if other.sttModel != sttModel { other.sttModel = sttModel }
            if other.deepgramModel != deepgramModel { other.deepgramModel = deepgramModel }
            if other.customWhisperKitModels != customWhisperKitModels { other.customWhisperKitModels = customWhisperKitModels }
            if other.customMLXModels != customMLXModels { other.customMLXModels = customMLXModels }
            if other.translationEngine != translationEngine { other.translationEngine = translationEngine }
            if other.translationModel != translationModel { other.translationModel = translationModel }
            if other.azureRegion != azureRegion { other.azureRegion = azureRegion }
            if other.localTranslationAPI != localTranslationAPI { other.localTranslationAPI = localTranslationAPI }
            if other.externalServerEndpoint != externalServerEndpoint { other.externalServerEndpoint = externalServerEndpoint }
            if other.externalServerModel != externalServerModel { other.externalServerModel = externalServerModel }
            if other.synthesizeSpeech != synthesizeSpeech { other.synthesizeSpeech = synthesizeSpeech }
            if other.speechVoice != speechVoice { other.speechVoice = speechVoice }
            if other.dubbingServer != dubbingServer { other.dubbingServer = dubbingServer }
            if other.sttServer != sttServer { other.sttServer = sttServer }
            if other.translationServer != translationServer { other.translationServer = translationServer }
            if other.speechEngine != speechEngine { other.speechEngine = speechEngine }
            if other.qualityMode != qualityMode { other.qualityMode = qualityMode }
            if other.glossaryText != glossaryText { other.glossaryText = glossaryText }
            if other.continuousImprovement != continuousImprovement { other.continuousImprovement = continuousImprovement }
            if other.speakerDiarization != speakerDiarization { other.speakerDiarization = speakerDiarization }
            if other.fitsDubbing != fitsDubbing { other.fitsDubbing = fitsDubbing }
            if other.voiceRefinement != voiceRefinement { other.voiceRefinement = voiceRefinement }
            if other.maximumRefinementPasses != maximumRefinementPasses { other.maximumRefinementPasses = maximumRefinementPasses }
            if other.autoRetryUntranslated != autoRetryUntranslated { other.autoRetryUntranslated = autoRetryUntranslated }
            if translationChanged && other.canMutateStorage {
                other.refreshResults()
            }
        }
    }

    static func videoIsBeingProcessed(_ url: URL) -> Bool {
        let url = url.diskFreeFileURL
        if MediaLibrary.shared.isMovingVideo(url) { return true }
        let batch = BatchProcessor.shared
        if batch.isRunning, batch.items.contains(where: { $0.url.diskFreeFileURL == url }) { return true }
        return windowIsProcessing(url)
    }

    /// 열려 있는 창에서 직접 이 영상을 처리하는 중인지. 대량 번역 대기열은 보지 않습니다.
    static func windowIsProcessing(_ url: URL) -> Bool {
        let url = url.diskFreeFileURL
        return liveModels.contains { box in
            guard let model = box.model, model.mediaURL?.diskFreeFileURL == url else { return false }
            return model.snapshot.map { model.activeStatuses.contains($0.status) } ?? false
        }
    }

    /// 대량 번역에서 결과가 저장되었을 때 해당 영상을 보고 있는 창에 자막을 즉시 반영합니다.
    static func refreshOpenWindows(for url: URL) {
        let target = url.diskFreeFileURL
        liveModels.removeAll { $0.model == nil }
        for box in liveModels {
            guard let model = box.model else { continue }
            for tile in model.multiView.tiles where tile.url == target {
                tile.loadSubtitles(
                    preferredLanguage: model.multiView.subtitleLanguage,
                    preferredTranslationModel: model.translationModel
                )
            }
            guard model.mediaURL?.diskFreeFileURL == target else { continue }
            model.refreshResults()
        }
    }

    /// A moved file must not keep playing from an open descriptor in another window.
    /// 여러 개를 지울 때는 함께 넘겨야 곧 지워질 영상으로 넘어가지 않습니다.
    /// 삭제가 끝나면 돌려받은 값을 `restoreUndeleted`에 넘겨, 지우지 못한 영상을 되돌립니다.
    static func releaseDeletedVideos(_ urls: [URL]) -> [ReleasedVideo] {
        let targets = Set(urls.map(\.diskFreeFileURL))
        var released: [ReleasedVideo] = []
        for box in liveModels {
            guard let model = box.model else { continue }
            for (index, tile) in model.multiView.tiles.enumerated() where targets.contains(tile.url) {
                released.append(.init(model: model, url: tile.url, time: tile.currentTime, wasPlaying: tile.isPlaying, tile: (tile, index)))
            }
            for tile in model.multiView.tiles where targets.contains(tile.url) { model.multiView.removeTile(tile.id) }
            guard let target = model.mediaURL?.diskFreeFileURL, targets.contains(target) else { continue }
            var record = ReleasedVideo(model: model, url: target, time: model.currentTime, wasPlaying: model.isPlaying)
            defer { released.append(record) }
            model.savePlaybackPositionIfNeeded(force: true)
            // 보던 영상을 지워도 재생이 멈추지 않게 목록의 다음 영상으로 바로 넘어갑니다.
            if let next = model.videoAfterDeleting(target, along: targets) {
                record.next = next
                if record.wasPlaying { model.playLibraryVideo(next) } else { model.loadVideo(next, remember: true) }
                continue
            }
            model.releaseCompatibilitySession()
            model.isUsingCompatibilityStream = false
            model.deactivateMPVEngine(shutdown: false)
            model.compatibilityAssessment = nil
            model.player.pause()
            model.player.replaceCurrentItem(with: nil)
            model.videoOutput = nil
            model.appearanceTask?.cancel()
            model.mediaURL = nil
            model.isPlaying = false
            model.duration = 0
            model.currentTime = 0
            model.transcript = []
            model.translations = [:]
            model.recognizedScreenText = nil
            model.translatedScreenText = nil
            model.snapshot = nil
            model.currentJobID = nil
            model.currentRequest = nil
            model.statusTask?.cancel()
            model.resultDirectoryURL = nil
        }
        return released
    }

    struct ReleasedVideo {
        weak var model: AppModel?
        let url: URL
        let time: TimeInterval
        let wasPlaying: Bool
        var tile: (model: MultiViewTileModel, index: Int)?
        /// 대신 연 영상. 없으면 화면을 비웠습니다.
        var next: URL?
    }

    /// 지우지 못한 영상을 보던 위치로 되돌립니다. 그사이 사용자가 다른 영상을 열었으면 그대로 둡니다.
    static func restoreUndeleted(_ released: [ReleasedVideo], deleted: [URL]) {
        let deleted = Set(deleted.map(\.diskFreeFileURL))
        for record in released where !deleted.contains(record.url) {
            guard let model = record.model, !model.playerWindowClosed else { continue }
            if let tile = record.tile {
                model.multiView.restoreTile(tile.model, at: tile.index, time: record.time, playing: record.wasPlaying)
            } else if model.mediaURL?.diskFreeFileURL == record.next {
                model.loadVideo(record.url, remember: true, startAt: record.time)
                if record.wasPlaying { model.playLibraryVideo(record.url) }
            }
        }
    }

    /// 목록에서 지운 영상 다음 것, 없으면 바로 앞 것입니다. 편집 중이거나 멀티 뷰를 볼 때는 넘어가지 않습니다.
    private func videoAfterDeleting(_ url: URL, along targets: Set<URL>) -> URL? {
        guard !playerWindowClosed, playerMode != .editing, !(playerMode == .viewing && isViewingMultiView) else { return nil }
        let order = libraryOrder.map(\.diskFreeFileURL)
        guard let index = order.firstIndex(of: url) else { return nil }
        return order[index...].first { !targets.contains($0) } ?? order[..<index].last { !targets.contains($0) }
    }

    init(autoloadLastVideo: Bool = true) {
        AppModel.liveModels.removeAll { $0.model == nil }
        AppModel.liveModels.append(WeakModelBox(self))
        if !targetLanguages.contains(selectedLanguage) {
            targetLanguages.append(selectedLanguage)
        }
        // 시작 시 무음 설정(기본 켜짐). 사용자가 음량을 올리면 그때부터 소리가 납니다.
        playerVolume = startMuted ? 0 : 1.0
        player.volume = Float(playerVolume)
        connectService()
        beginServiceMonitoring()
        restoresLastProject = autoloadLastVideo
        if autoloadLastVideo {
            AppModel.hasAutoloadedInitialVideo = true
            restoreLastVideo()
        }
        if screenTextTranslationEnabled { startScreenTextLoop() }
    }

    /// Release the decoder immediately; active AI jobs keep their checkpoint monitor until completion.
    func closePlayerWindow() {
        guard !playerWindowClosed else { return }
        lastPositionSaveWallTime = 0
        savePlaybackPositionIfNeeded()
        playerWindowClosed = true
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        videoLoadTask?.cancel()
        videoLoadTask = nil
        durationLoadTask?.cancel()
        durationLoadTask = nil
        releaseCompatibilitySession()
        isUsingCompatibilityStream = false
        deactivateMPVEngine(shutdown: true)
        screenTextTask?.cancel()
        appearanceTask?.cancel()
        videoOutput = nil
        player.replaceCurrentItem(with: nil)
        editor.teardown()
        if snapshot.map({ activeStatuses.contains($0.status) }) != true {
            stopServiceMonitoring()
        }
    }

    private func stopServiceMonitoring() {
        statusTask?.cancel()
        serviceHealthTask?.cancel()
        reconnectTask?.cancel()
        let oldConnection = connection
        connection = nil
        oldConnection?.interruptionHandler = nil
        oldConnection?.invalidationHandler = nil
        oldConnection?.invalidate()
    }

    var activeTranscriptSegment: TranscriptSegment? {
        guard let index = activeTranscriptSegmentIndex,
              transcript.indices.contains(index),
              transcript[index].id == activeTranscriptSegmentID else { return nil }
        return transcript[index]
    }

    private func rebuildDerivedTranscriptCaches() {
        var lookup: [UUID: TranscriptSegment] = [:]
        lookup.reserveCapacity(transcript.count)
        var pending = 0
        for segment in transcript {
            lookup[segment.id] = segment
            if (translations[segment.id]?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pending += 1
            }
        }
        transcriptByID = lookup
        untranslatedSegmentCount = pending
    }

    private func rebuildAlignedSentences() {
        alignedSentences = SentenceAlignmentGrouper.group(transcript: transcript, translations: translations)
    }

    private func updateActiveTranscriptSegment(for time: TimeInterval) {
        let matchedIndex = subtitleIndex.segmentIndex(at: time)
        activeTranscriptSegmentIndex = matchedIndex
        let matchedID = matchedIndex.map { transcript[$0].id }
        if activeTranscriptSegmentID != matchedID { activeTranscriptSegmentID = matchedID }
        let matchedSentenceID = SentenceAlignmentGrouper.activeIndex(in: alignedSentences, at: time)
            .map { alignedSentences[$0].id }
        if activeAlignedSentenceID != matchedSentenceID { activeAlignedSentenceID = matchedSentenceID }
        updateSubtitleText()
    }

    private func updateSubtitleText() {
        let original = resolvedOriginalSubtitle
        let translation = resolvedTranslationSubtitle
        if activeOriginalSubtitle != original { activeOriginalSubtitle = original }
        if activeTranslationSubtitle != translation { activeTranslationSubtitle = translation }
    }

    private var resolvedOriginalSubtitle: String {
        guard let segment = activeTranscriptSegment else { return "" }
        let cues = segment.cues ?? []
        guard !cues.isEmpty,
              let cue = cues.first(where: { currentTime >= $0.startTime && currentTime < $0.endTime }) else {
            return segment.text
        }
        return cue.text
    }

    private var resolvedTranslationSubtitle: String? {
        guard let segment = activeTranscriptSegment,
              let translation = translations[segment.id]?.text,
              !translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let cues = segment.cues ?? []
        guard !cues.isEmpty,
              let cueIndex = cues.firstIndex(where: { currentTime >= $0.startTime && currentTime < $0.endTime }) else {
            return translation
        }
        let translatedLines: [String]
        if let cached = translationLinesCache, cached.id == segment.id, cached.text == translation {
            translatedLines = cached.lines
        } else {
            translatedLines = translation.split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            translationLinesCache = (segment.id, translation, translatedLines)
        }
        return translatedLines.indices.contains(cueIndex) ? translatedLines[cueIndex] : translation
    }

    var activeSubtitle: String {
        activeTranslationSubtitle ?? activeOriginalSubtitle
    }

    var canStart: Bool {
        guard let mediaURL, !isDubbing, !MediaLibrary.shared.isMovingVideo(mediaURL) else { return false }
        guard let status = snapshot?.status else { return true }
        return ![.queued, .extracting, .transcribing, .translating, .synthesizing, .refining].contains(status)
    }

    /// 이 영상의 결과를 고치거나 새로 만들어도 되는지입니다. 같은 영상을 더빙하는 동안에는 음성과 자막이 어긋나지 않게 막습니다.
    var canMutateStorage: Bool { !isProcessing && !isDubbing }
    private var isProcessing: Bool { snapshot.map { activeStatuses.contains($0.status) } ?? false }

    /// 받아쓰기·번역 설정은 다음 작업부터 쓰입니다. 더빙은 저장된 번역만 읽으므로 그동안 바꿔도 됩니다.
    var canChangeSettings: Bool { !isProcessing }

    var canRegenerate: Bool {
        mediaURL != nil && canMutateStorage
    }

    var canRegenerateSTT: Bool {
        canRegenerate && !transcript.isEmpty
    }

    /// 첫 STT 추출이 끝나(전사 결과가 있으면) 초기 STT/번역 진행 중이 아니라면,
    /// 품질 개선 등 후속 작업 중에도 특정 구간 재추출을 허용합니다.
    var canRegenerateSegment: Bool {
        guard mediaURL != nil, !isDubbing, !transcript.isEmpty else { return false }
        guard let status = snapshot?.status else { return true }
        // 초기 추출/번역 중에는 실행 파이프라인과 충돌 위험이 커서 막습니다.
        let initialStatuses: Set<JobStatus> = [.queued, .extracting, .transcribing, .translating, .synthesizing]
        return !initialStatuses.contains(status)
    }

    var glossaryEntries: [GlossaryEntry] {
        glossaryText.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "=", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            return GlossaryEntry(source: parts[0], target: parts[1])
        }
    }

    /// 비어 있지 않은 줄 중 `원문=번역` 형식이 맞지 않는 줄 수를 반환합니다.
    var glossaryInvalidLineCount: Int {
        glossaryText.split(separator: "\n").reduce(into: 0) { count, rawLine in
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let parts = trimmed.split(separator: "=", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if parts.count != 2 || parts[0].isEmpty || parts[1].isEmpty {
                count += 1
            }
        }
    }

    /// 현재 선택된 번역 엔진이 LLM 기반 2차 검수·용어집 프롬프트를 지원하는지 여부입니다.
    var supportsLLMTranslationControls: Bool {
        switch translationEngine {
        case .mlx, .managedLlama, .appleFoundation, .externalOpenAI: true
        case .appleTranslation, .azure, .localAPI: false
        }
    }

    /// 접힌 `모델·고급 설정` 헤더에 표시할 한 줄 요약입니다.
    var activeSTTDisplayName: String {
        switch sttEngine {
        case .whisperKit:
            ModelCatalog.whisperKitDescriptor(for: sttModel)?.displayName ?? sttModel
        case .cohere:
            CohereSTTModel.displayName
        case .managedWhisper:
            ManagedRuntimeManager.shared.selected(.stt)?.name ?? "whisper.cpp"
        case .appleSpeech:
            "Apple 음성 인식"
        case .deepgram:
            "Deepgram \(deepgramModel)"
        }
    }

    var activeTranslationDisplayName: String {
        switch translationEngine {
        case .mlx:
            ModelCatalog.mlxDescriptor(for: translationModel)?.displayName ?? translationModel
        case .appleTranslation:
            "Apple 전용 번역"
        case .managedLlama:
            ManagedRuntimeManager.shared.selected(.translation)?.name ?? "llama.cpp"
        case .appleFoundation:
            "Apple Intelligence"
        case .azure:
            "Azure 번역"
        case .localAPI:
            "로컬 API"
        case .externalOpenAI:
            externalServerModel.isEmpty ? "외부 서버" : externalServerModel
        }
    }

    /// 원격을 골랐으면 모델 대신 할 곳을 보여 줍니다.
    var sttPlaceName: String { sttServer == .remote ? String(localized: "분산 워커") : activeSTTDisplayName }
    var translationPlaceName: String { translationServer == .remote ? String(localized: "분산 워커") : activeTranslationDisplayName }

    var hasDownloadingManagedModels: Bool {
        managedModels.contains { $0.state == .downloading }
    }

    var advancedSettingsSummary: String {
        let qualityLabel: String = switch qualityMode {
        case .fast: "빠름"
        case .enhanced: "품질 강화"
        case .maximum: "최고 품질"
        }
        return "\(sttPlaceName) · \(translationPlaceName) · \(qualityLabel)"
    }

    /// 선택한 STT 엔진을 바로 실행하기 전에 확인이 필요한 항목을 알려줍니다.
    var sttReadinessWarning: String? { sttServer == .remote ? WorkServer.missing(.stt) : localSTTReadinessWarning }

    var localSTTReadinessWarning: String? {
        _ = keyStoreRevision
        switch sttEngine {
        case .whisperKit, .appleSpeech:
            return nil
        case .cohere:
            // 아직 확인하는 중이면 경고하지 않습니다.
            guard CohereSTTInstaller.shared.isInstalled != false else {
                return "Cohere 음성 인식 모델을 아직 받지 않았거나 모델이 있는 드라이브가 연결되지 않았습니다."
            }
            return CohereSTTModel.language(sourceLanguage) == nil ? "Cohere 음성 인식은 고른 원어를 지원하지 않습니다." : nil
        case .managedWhisper:
            let runtime = ManagedRuntimeManager.shared
            if !runtime.hasRuntimeExecutable(for: .stt) {
                return "whisper-server 런타임이 설치되지 않았습니다."
            }
            if let selected = runtime.selected(.stt), !runtime.installed.contains(selected.id) {
                return "선택한 GGML 모델이 다운로드되지 않았습니다."
            }
            return nil
        case .deepgram:
            return APIKeyStore.read(.deepgram).isEmpty
                ? "Deepgram API 키가 키체인에 저장되지 않았습니다."
                : nil
        }
    }

    /// 선택한 번역 엔진을 바로 실행하기 전에 확인이 필요한 항목을 알려줍니다.
    var translationReadinessWarning: String? { translationServer == .remote ? WorkServer.missing(.translation) : localTranslationReadinessWarning }

    var localTranslationReadinessWarning: String? {
        _ = keyStoreRevision
        switch translationEngine {
        case .mlx, .appleTranslation, .appleFoundation:
            return nil
        case .managedLlama:
            let runtime = ManagedRuntimeManager.shared
            if !runtime.hasRuntimeExecutable(for: .translation) {
                return "llama-server 런타임이 설치되지 않았습니다."
            }
            if let selected = runtime.selected(.translation), !runtime.installed.contains(selected.id) {
                return "선택한 GGUF 모델이 다운로드되지 않았습니다."
            }
            return nil
        case .azure:
            return APIKeyStore.read(.azure).isEmpty
                ? "Azure Translator API 키가 키체인에 저장되지 않았습니다."
                : nil
        case .localAPI:
            return localTranslationAPI.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "로컬 번역 API 주소를 입력하세요."
                : nil
        case .externalOpenAI:
            if externalServerEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || externalServerModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "외부 서버 주소와 모델 이름을 모두 입력하세요."
            }
            return nil
        }
    }

    func isModelDownloaded(kind: ManagedModelKind, modelID: String) -> Bool {
        managedModel(kind: kind, modelID: modelID)?.state == .downloaded
    }

    func sourceLanguageName(_ code: String) -> String {
        guard !code.isEmpty else { return String(localized: "자동 감지") }
        let localized = Locale.current.localizedString(forLanguageCode: code) ?? code.uppercased()
        return "\(localized) (\(code.uppercased()))"
    }

    func toggleTargetLanguage(_ language: String) {
        if targetLanguages.contains(language) {
            guard targetLanguages.count > 1 else {
                errorMessage = String(localized: "번역 언어는 하나 이상 선택해야 합니다.")
                return
            }
            targetLanguages.removeAll { $0 == language }
            if selectedLanguage == language, let first = targetLanguages.first {
                selectedLanguage = first
            }
        } else {
            targetLanguages.append(language)
            targetLanguages.sort {
                (languages.firstIndex(of: $0) ?? .max) < (languages.firstIndex(of: $1) ?? .max)
            }
            selectedLanguage = language
        }
        refreshResults()
    }

    /// 단축키를 누를 때마다 10%씩 낮추며 순환합니다. (100% → 90% → … → 10% → 100%)
    func cycleTranslucency() {
        let currentPercent = Int((windowOpacity * 100).rounded())
        if currentPercent <= 10 {
            windowOpacity = 1.0
            return
        }
        let nextTen = ((currentPercent - 1) / 10) * 10
        windowOpacity = Double(max(10, nextTen)) / 100.0
    }

    /// 창 불투명도를 지정한 폭(기본 ±10%)만큼 조절합니다.
    func adjustWindowOpacity(by delta: Double) {
        let currentPercent = Int((windowOpacity * 100).rounded())
        let step = Int((delta * 100).rounded())
        let nextPercent = min(100, max(10, currentPercent + step))
        windowOpacity = Double(nextPercent) / 100.0
    }

    func hideApplication() {
        NSApp.hide(nil)
    }

    /// 현재 활성 창을 macOS 네이티브 전체화면으로 전환합니다. (창마다 독립적으로 동작)
    func toggleFullScreen() {
        (NSApp.keyWindow ?? NSApp.mainWindow)?.toggleFullScreen(nil)
    }

    func applyWindowTransparency() {
        // 창별 투명도는 각 창의 WindowModeAccessor가 자기 NSWindow에만 반영하므로
        // 여기서 전역으로 창을 순회하지 않습니다. (다중 창에서 서로의 투명도를 덮어쓰지 않도록)
    }

    func openVideo() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "번역할 MP4 영상을 선택하세요")
        panel.allowedContentTypes = [.mpeg4Movie, .movie, .audiovisualContent]
        panel.allowsMultipleSelection = false
        PanelLocationMemory.restore(into: panel, purpose: .video)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        PanelLocationMemory.remember(url, purpose: .video)
        loadVideo(url, remember: true)
    }

    /// YouTube 다운로드 등 외부 툴에서 생성된 로컬 영상 파일을 바로 플레이어/편집 모드에 엽니다.
    func openDownloadedVideo(_ url: URL, switchToEditing: Bool = false) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        loadVideo(url, remember: true)
        if switchToEditing {
            playerMode = .editing
        }
    }

    /// 여러 영상 합치기: 편집 모드로 넘어가 합치기 창을 엽니다. 열린 영상이 없으면 먼저 파일을 고릅니다.
    func startMergingVideos() {
        if mediaURL == nil {
            let urls = VideoEditorModel.chooseMergeFiles()
            guard let first = urls.first else { return }
            loadVideo(first, remember: true)
            playerMode = .editing
            editor.openMergeSheet(with: urls)
        } else {
            playerMode = .editing
            editor.openMergeSheet()
        }
    }

    /// 시청 멀티 뷰에서 열려 있는 영상들을 그대로 편집 모드의 '멀티 보기' 작업 공간으로 넘겨 편집을 시작합니다.
    func openMultiViewInEditor(urls: [URL]) {
        var seen: Set<String> = []
        let validURLs: [URL] = urls.compactMap { raw in
            let std = raw.diskFreeFileURL
            let path = std.path(percentEncoded: false)
            guard FileManager.default.fileExists(atPath: path), seen.insert(path).inserted else { return nil }
            return std
        }
        guard let first = validURLs.first else { return }

        multiView.pauseAll()
        isViewingMultiView = false

        if mediaURL == nil {
            loadVideo(first, remember: true)
        }
        playerMode = .editing
        editor.importURLsToMediaBin(validURLs)
        editor.setPreviewLayoutMode(.multiView)
        editor.statusMessage = "멀티 뷰 영상 \(validURLs.count)개를 편집 멀티 보기로 불러왔습니다."
    }

    func openVideoFolder() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "재생할 영상 폴더를 선택하세요")
        panel.prompt = String(localized: "폴더 열기")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        PanelLocationMemory.restore(into: panel, purpose: .playerFolder)
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        PanelLocationMemory.remember(folder, purpose: .playerFolder)
        selectVideoFolder(folder)
    }

    func selectVideoFolder(_ folder: URL) {
        playerFolderPath = folder.diskFreeFileURL.path(percentEncoded: false)
        MediaLibrary.shared.addFolders([folder])
    }

    func setMPVEngineEnabled(_ enabled: Bool) {
        guard let mediaURL, enabled != isUsingMPVEngine else { return }
        if enabled {
            guard MPVLibrary.isAvailable else { return }
            _ = activateMPVEngine(for: mediaURL, using: compatibilityAssessment)
        } else {
            let resumeTime = currentTime
            let wasPlaying = isPlaying
            deactivateMPVEngine(shutdown: false)
            let item = AVPlayerItem(url: mediaURL)
            item.audioTimePitchAlgorithm = .spectral
            player.defaultRate = Float(playbackRate)
            videoOutput = nil
            player.replaceCurrentItem(with: item)
            configureVideoOutput()
            applyVideoAppearance()
            if resumeTime > 0.5 {
                player.seek(to: CMTime(seconds: resumeTime, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if wasPlaying {
                player.play()
                isPlaying = true
            }
        }
    }

    func setCompatibilityStreamEnabled(_ enabled: Bool) {
        guard let mediaURL, enabled != isUsingCompatibilityStream else { return }
        if enabled {
            if isUsingMPVEngine {
                deactivateMPVEngine(shutdown: false)
            }
            if let existing = compatibilityAssessment {
                activateCompatibilityStream(for: mediaURL, using: existing)
            } else {
                let targetURL = mediaURL
                let fallbackDuration = max(duration, 4)
                compatibilityCheckTask?.cancel()
                compatibilityCheckTask = Task { [weak self] in
                    let probed = await VideoCompatibilityInspector.shared.inspect(url: targetURL)
                    guard let self, self.mediaURL == targetURL, !Task.isCancelled else { return }
                    let assessment = probed ?? VideoCompatibilityAssessment(
                        info: VideoStreamProbeInfo(fileExtension: targetURL.pathExtension, codecName: "h264", duration: fallbackDuration),
                        issues: [.brokenFrameOrder]
                    )
                    self.compatibilityAssessment = assessment
                    self.activateCompatibilityStream(for: targetURL, using: assessment)
                }
            }
        } else {
            let resumeTime = currentTime
            let wasPlaying = player.timeControlStatus == .playing || isPlaying
            releaseCompatibilitySession()
            isUsingCompatibilityStream = false
            let item = AVPlayerItem(url: mediaURL)
            item.audioTimePitchAlgorithm = .spectral
            player.defaultRate = Float(playbackRate)
            videoOutput = nil
            player.replaceCurrentItem(with: item)
            configureVideoOutput()
            applyVideoAppearance()
            if resumeTime > 0.5 {
                player.seek(to: CMTime(seconds: resumeTime, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if wasPlaying { player.play() }
        }
    }

    @discardableResult
    private func activateMPVEngine(
        for url: URL,
        using assessment: VideoCompatibilityAssessment?,
        explicitStartTime: TimeInterval? = nil,
        explicitAutoPlay: Bool? = nil
    ) -> Bool {
        guard !playerWindowClosed else { return false }
        let engine: MPVPlayerEngine
        if let existing = mpvEngine {
            engine = existing
        } else if let created = MPVPlayerEngine() {
            mpvEngine = created
            engine = created
        } else {
            return false
        }

        let resumeTime = explicitStartTime ?? currentTime
        let wasPlaying = explicitAutoPlay ?? (isUsingMPVEngine ? isPlaying : (player.timeControlStatus != .paused || isPlaying))

        releaseCompatibilitySession(cancelCheckTask: false)
        isUsingCompatibilityStream = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        videoOutput = nil

        if let assessment, duration <= 0, assessment.info.duration > 0 {
            duration = assessment.info.duration
        }

        engine.onStateChange = { [weak self] time, dur, playing in
            guard let self, !self.playerWindowClosed, self.isUsingMPVEngine else { return }
            if time.isFinite, time >= 0, abs(self.currentTime - time) > 0.01 {
                self.currentTime = time
            }
            if dur.isFinite, dur > 0, abs(self.duration - dur) > 0.05 {
                self.duration = dur
            }
            if self.isPlaying != playing {
                self.isPlaying = playing
            }
            self.savePlaybackPositionIfNeeded()
        }

        isUsingMPVEngine = true
        isPlaying = wasPlaying
        engine.setVideoAppearance(
            enabled: videoAppearanceEnabled,
            brightness: videoAppearance.brightness,
            contrast: videoAppearance.contrast,
            saturation: videoAppearance.saturation
        )
        engine.load(
            url: url,
            startTime: resumeTime,
            autoPlay: wasPlaying,
            volume: playerVolume,
            speed: playbackRate
        )
        return true
    }

    private func deactivateMPVEngine(shutdown: Bool) {
        if shutdown {
            mpvEngine?.onStateChange = nil
            mpvEngine?.shutdown()
            mpvEngine = nil
        } else {
            mpvEngine?.stop()
        }
        isUsingMPVEngine = false
    }

    private func scheduleCompatibilityInspection(for url: URL) {
        compatibilityCheckTask?.cancel()
        compatibilityCheckTask = Task { [weak self] in
            var assessment = await VideoCompatibilityInspector.shared.inspect(url: url)
            guard !Task.isCancelled else { return }

            // 추가 안전망: AVFoundation 자체가 비디오 트랙을 디코딩 불가(isDecodable == false, 예: hev1/특수 프로파일)로
            // 판정한 경우에도 리얼 코덱(libmpv) 또는 호환 프록시로 자동 전환해 검은 화면(소리만 재생)을 방지합니다.
            let asset = AVURLAsset(url: url)
            if let videoTrack = try? await asset.loadTracks(withMediaType: .video).first {
                let decodable = (try? await videoTrack.load(.isDecodable)) ?? true
                if !decodable {
                    if let existing = assessment {
                        if !existing.issues.contains(.unsupportedCodec) {
                            assessment = VideoCompatibilityAssessment(
                                info: existing.info,
                                issues: existing.issues + [.unsupportedCodec]
                            )
                        }
                    } else {
                        let dur = (try? await asset.load(.duration).seconds) ?? 0
                        assessment = VideoCompatibilityAssessment(
                            info: VideoStreamProbeInfo(
                                fileExtension: url.pathExtension.lowercased(),
                                codecName: "unknown",
                                duration: dur.isFinite ? max(0, dur) : 0
                            ),
                            issues: [.unsupportedCodec]
                        )
                    }
                }
            }

            guard let assessment, !Task.isCancelled else { return }
            guard let self, self.mediaURL?.diskFreeFileURL == url.diskFreeFileURL, !self.playerWindowClosed else { return }
            self.compatibilityAssessment = assessment
            if self.duration <= 0 && assessment.info.duration > 0 {
                self.duration = assessment.info.duration
            }
            if assessment.needsCompatibilityProxy && !self.isUsingMPVEngine {
                // 1순위: libmpv 리얼 코덱 (재인코딩 없이 원본 화질 + VideoToolbox 하드웨어 디코딩)
                if MPVLibrary.isAvailable && self.activateMPVEngine(for: url, using: assessment) {
                    return
                }
                // 2순위 폴백: 고화질 FFmpeg VideoToolbox 호환 스트림
                self.activateCompatibilityStream(for: url, using: assessment)
            }
        }
    }

    private func activateCompatibilityStream(for url: URL, using assessment: VideoCompatibilityAssessment) {
        let resumeTime = currentTime
        let wasPlaying = player.timeControlStatus != .paused || isPlaying
        releaseCompatibilitySession(cancelCheckTask: false)
        guard let session = try? LocalCodecStreamProxy.shared.openSession(for: url, assessment: assessment) else { return }
        compatibilitySessionID = session.id
        isUsingCompatibilityStream = true
        if duration <= 0 && assessment.info.duration > 0 {
            duration = assessment.info.duration
        }
        let item = AVPlayerItem(url: session.playlistURL)
        item.audioTimePitchAlgorithm = .spectral
        item.preferredForwardBufferDuration = 12
        player.defaultRate = Float(playbackRate)
        videoOutput = nil
        player.automaticallyWaitsToMinimizeStalling = true
        player.replaceCurrentItem(with: item)
        configureVideoOutput()
        applyVideoAppearance()
        if resumeTime > 0.5 {
            player.seek(to: CMTime(seconds: resumeTime, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if wasPlaying {
            player.play()
            isPlaying = true
        }
    }

    private func releaseCompatibilitySession(cancelCheckTask: Bool = true) {
        if cancelCheckTask {
            compatibilityCheckTask?.cancel()
            compatibilityCheckTask = nil
        }
        if let id = compatibilitySessionID {
            LocalCodecStreamProxy.shared.releaseSession(id)
            compatibilitySessionID = nil
        }
    }

    func playLibraryVideo(_ url: URL) {
        if mediaURL?.diskFreeFileURL != url.diskFreeFileURL {
            loadVideo(url.diskFreeFileURL, remember: true)
        }
        guard mediaURL?.diskFreeFileURL == url.diskFreeFileURL else { return }
        if isUsingMPVEngine {
            mpvEngine?.play()
            isPlaying = true
            return
        }
        guard player.currentItem != nil else { return }
        player.play()
        isPlaying = true
    }

    func openLibraryVideo(_ url: URL) {
        playerMode = .viewing
        loadVideo(url.diskFreeFileURL, remember: true)
    }

    /// 대량 번역과 동일한 작업 키로 저장된 STT·번역을 불러오는 완료 결과 검토용 진입점입니다.
    func loadBatchReviewVideo(_ url: URL, options: ProcessingOptions) {
        sourceLanguage = options.sourceLanguage ?? ""
        targetLanguages = options.targetLanguages
        if !targetLanguages.contains(selectedLanguage) {
            selectedLanguage = targetLanguages.first ?? selectedLanguage
        }
        sttModel = options.sttModel
        applyRestoredTranslationModel(options.translationModel)
        if let batchQualityMode = options.qualityMode {
            qualityMode = batchQualityMode
        }
        processingChunkDuration = options.chunkDuration
        playerMode = .viewing
        let jobID = Self.stableJobID(
            forPath: url.path,
            sttModel: options.sttModel,
            sourceLanguage: options.sourceLanguage ?? "",
            chunkDuration: options.chunkDuration
        )
        loadVideo(url, remember: false, preferredJobID: jobID)
    }

    func seekVideo(by seconds: TimeInterval, exact: Bool = false) {
        if playerMode == .editing {
            editor.seek(to: editor.currentTime + seconds, exact: exact)
            return
        }
        if playerMode == .viewing && isViewingMultiView {
            multiView.seekAll(by: seconds)
            return
        }
        if isUsingMPVEngine {
            var target = max(0, currentTime + seconds)
            if duration.isFinite, duration > 0 {
                target = min(target, duration)
            }
            currentTime = target
            mpvEngine?.seek(to: target, exact: exact)
            return
        }
        guard player.currentItem != nil else { return }
        let current = player.currentTime().seconds
        guard current.isFinite else { return }
        var target = max(0, current + seconds)
        let duration = player.currentItem?.duration.seconds ?? 0
        if duration.isFinite, duration > 0 {
            target = min(target, duration)
        }
        currentTime = target
        let tolerance = exact ? CMTime.zero : CMTime(seconds: 0.08, preferredTimescale: 600)
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        )
    }

    /// 타임라인 스크러버에서 지정한 지점으로 바로 이동합니다.
    func seekVideo(to seconds: TimeInterval, exact: Bool = false) {
        if isUsingMPVEngine {
            var target = max(0, seconds)
            if duration.isFinite, duration > 0 { target = min(target, duration) }
            currentTime = target
            mpvEngine?.seek(to: target, exact: exact)
            return
        }
        guard player.currentItem != nil else { return }
        let total = player.currentItem?.duration.seconds ?? 0
        var target = max(0, seconds)
        if total.isFinite, total > 0 { target = min(target, total) }
        currentTime = target
        let tolerance = exact ? CMTime.zero : CMTime(seconds: 0.08, preferredTimescale: 600)
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: tolerance,
            toleranceAfter: tolerance
        )
    }

    func togglePlayback() {
        // 편집 모드에서는 화면에 없는 번역 플레이어가 아니라 편집 미리보기를 재생합니다.
        // (예전에는 메뉴·단축키가 숨은 플레이어를 켜서 같은 소리가 두 번 겹쳐 들렸습니다.)
        if playerMode == .editing {
            pausePlayback()
            editor.togglePlayback()
            return
        }
        if playerMode == .viewing && isViewingMultiView {
            multiView.togglePlayPauseAll()
            return
        }
        if isUsingMPVEngine {
            mpvEngine?.togglePlayback()
            isPlaying.toggle()
            return
        }
        guard player.currentItem != nil else { return }
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.play()
        }
        isPlaying = player.timeControlStatus == .playing
    }

    func pausePlayback() {
        player.pause()
        mpvEngine?.pause()
        isPlaying = false
    }

    func adjustVolume(by amount: Double) {
        if playerMode == .editing {
            editor.previewVolume = min(1.0, max(0.0, ((editor.previewVolume + amount) * 100).rounded() / 100))
            return
        }
        let next = ((playerVolume + amount) * 100).rounded() / 100
        playerVolume = min(1.0, max(0.0, next))
    }

    func setPlaybackRate(_ rate: Double) {
        let clamped = min(Self.playbackSpeedRange.upperBound, max(Self.playbackSpeedRange.lowerBound, rate))
        let rounded = (clamped * 100).rounded() / 100
        if playerMode == .viewing && isViewingMultiView {
            multiView.setPlaybackRateAll(Float(rounded))
        }
        playbackRate = rounded
    }

    func adjustPlaybackRate(by delta: Double) {
        let next = ((playbackRate + delta) * 10).rounded() / 10
        setPlaybackRate(next)
    }

    func resetPlaybackRate() {
        setPlaybackRate(1.0)
    }

    static func formatPlaybackRate(_ rate: Double) -> String {
        let roundedHundredths = (rate * 100).rounded()
        if Int(roundedHundredths) % 10 != 0 {
            return String(format: "%.2f×", rate)
        }
        return String(format: "%.1f×", rate)
    }

    // MARK: 채팅에서 이어 하는 더빙

    var isWorking: Bool { isProcessing }
    var hasTranslation: Bool { !transcript.isEmpty && !translations.isEmpty }
    /// 받아쓰기가 끝났고 번역하지 않은 줄이 없습니다.
    var hasFullTranslation: Bool { hasTranslation && snapshot?.status == .completed && untranslatedSegmentCount == 0 }

    /// 막 연 영상의 저장된 결과를 다 읽을 때까지 기다립니다.
    func finishLoadingVideo() async { await videoLoadTask?.value }

    /// 워커가 하지 못하는 일을 이 영상만 이 Mac에서 하게 합니다. 설정은 바꾸지 않습니다. 옮긴 일의 이름을 돌려주고, 이 Mac도 할 수 없으면 nil입니다.
    func moveWorkToThisMac() -> String? {
        let purpose: RemoteWorkerPool.Purpose = (snapshot?.sttProgress ?? 0) < 1 ? .stt : .translation
        guard let mediaURL, place(purpose) == .remote else { return nil }
        guard (purpose == .stt ? localSTTReadinessWarning : localTranslationReadinessWarning) == nil else { return nil }
        // 없는 모델을 말없이 몇 GB씩 내려받지 않습니다.
        if purpose == .stt, sttEngine == .whisperKit, managedModel(kind: .stt, modelID: sttModel)?.state != .downloaded { return nil }
        if purpose == .translation, translationEngine == .mlx, managedModel(kind: .translation, modelID: translationModel)?.state != .downloaded { return nil }
        worksHere = (mediaURL, (worksHere?.url == mediaURL ? worksHere?.purposes ?? [] : []).union([purpose]))
        return purpose == .stt ? "받아쓰기" : "번역"
    }

    @ObservationIgnored private var worksHere: (url: URL, purposes: Set<RemoteWorkerPool.Purpose>)?
    private func place(_ purpose: RemoteWorkerPool.Purpose) -> WorkServer {
        if let worksHere, worksHere.url == mediaURL, worksHere.purposes.contains(purpose) { return .thisMac }
        return purpose == .stt ? sttServer : translationServer
    }

    /// `namesSpeakers`이면 저장된 글에서 화자의 이름과 역할을 다시 찾습니다.
    /// `until`을 주면 그 시각까지만 받아쓰고 번역합니다.
    func startOrResume(namesSpeakers: Bool = false, until: TimeInterval? = nil) {
        guard let mediaURL else { return }
        errorMessage = nil
        Task {
            do {
                try await prepareManagedRuntimesIfNeeded()
                let paths = try AppPaths()
                let jobID = stableJobID(for: mediaURL)
                if currentJobID != jobID {
                    transcript = []
                    translations = [:]
                    snapshot = nil
                }
                currentJobID = jobID
                await FaceBankManager.shared.load()
                var options = currentProcessingOptions()
                if namesSpeakers { options.forceSpeakerReanalysis = true }
                if options.synthesizeSpeech { await DubbingServer.prepare() }
                try await prepareWorkers()
                var request = try makeRequest(jobID: jobID, mediaURL: mediaURL, paths: paths, options: options)
                request.untilTime = until
                currentRequest = request
                let store = try store(at: paths.database)
                try store.createJob(id: jobID, mediaURL: mediaURL, options: options)
                snapshot = JobSnapshot(id: jobID, status: .queued, message: String(localized: "AI 서비스에 작업 전달 중"))
                sendStart(request)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 원격을 골랐으면 맡을 워커를 확인합니다. 없으면 이 Mac에서 몰래 하지 않고 까닭을 알립니다.
    private func prepareWorkers() async throws {
        // 인물 뱅크에 등록한 사람의 정보를 번역에 씁니다.
        await FaceBankManager.shared.load()
        await WorkServer.prepare()
        // 받아쓰기가 이미 끝났으면 번역할 워커만 있으면 됩니다.
        let needsSTT = transcript.isEmpty || (snapshot?.sttProgress ?? 0) < 1
        for purpose in [RemoteWorkerPool.Purpose.stt, .translation] where place(purpose) == .remote {
            if purpose == .stt, !needsSTT { continue }
            if let problem = WorkServer.missing(purpose) { throw VideoLingoError.workerUnavailable(problem) }
        }
    }

    private func prepareManagedRuntimesIfNeeded() async throws {
        let manager = ManagedRuntimeManager.shared
        if sttEngine == .managedWhisper, place(.stt) == .thisMac {
            if let id = currentJobID {
                snapshot = JobSnapshot(id: id, status: .queued, message: "자체 whisper.cpp 서버 준비 중…")
            }
            try await manager.ensureReady(.stt)
        }
        if translationEngine == .managedLlama, place(.translation) == .thisMac {
            if let id = currentJobID {
                snapshot = JobSnapshot(id: id, status: .queued, message: "자체 llama.cpp 서버 준비 중…")
            }
            try await manager.ensureReady(.translation)
        }
    }

    func cancel() {
        guard let id = currentJobID, let service = remoteService() else { return }
        service.cancelJob(id.uuidString) { _ in }
    }

    // MARK: 앞부분만 받아쓰고 번역하기

    /// "여기까지만"을 누른 작업입니다. 끝나거나 새로 시작하면 지웁니다.
    private var finishingJobID: UUID?
    var isFinishingHere: Bool { isProcessing && finishingJobID != nil && finishingJobID == currentJobID }

    /// 아직 받아쓰는 중이라 여기서 끊을 수 있는지입니다. 일부 구간을 다시 하거나 화자만 나누는 작업은 끊을 것이 없습니다.
    var canFinishHere: Bool {
        guard let snapshot, [.queued, .extracting, .transcribing, .translating].contains(snapshot.status), !isFinishingHere,
              let request = currentRequest, request.jobID == snapshot.id,
              request.speakerTask == nil, request.retryChunkIndices == nil else { return false }
        return snapshot.sttProgress < 1
    }

    /// 처음부터 이어서 받아쓴 곳의 끝입니다. 다 받아썼으면 nil입니다.
    var transcribedEnd: TimeInterval? {
        PartialWork.transcribedEnd(transcript, chunkDuration: processingChunkDuration, duration: duration)
    }

    /// 받아쓰던 구간까지만 받아쓰고, 거기까지 번역한 뒤 끝냅니다. 나머지는 시작/재개로 이어집니다.
    func finishHere() {
        guard canFinishHere, let id = currentJobID, let service = remoteService() else { return }
        errorMessage = nil
        finishingJobID = id
        service.finishJobHere(id.uuidString) { [weak self] accepted in
            Task { @MainActor in
                guard let self, self.finishingJobID == id else { return }
                if accepted {
                    // AI 서버가 다시 켜져 이어서 하더라도 여기서 멈추게 합니다.
                    let next = (self.transcript.map(\.chunkIndex).max() ?? -1) + 2
                    self.currentRequest?.untilTime = Double(next) * self.processingChunkDuration
                } else {
                    self.finishingJobID = nil
                    self.errorMessage = String(localized: "받아쓰기가 이미 끝났거나 아직 준비 중이라 여기서 끊지 못했습니다.")
                }
            }
        }
    }

    var canOpenDemosaicSheet: Bool {
        mediaURL != nil && canMutateStorage
    }

    var canStartDemosaic: Bool {
        let needsManualRegions = demosaicRegionMode == .manual
            && demosaicModel != .flashVSRMLX
            && demosaicModel != .seedVR2
        return mediaURL != nil
            && canMutateStorage
            && (!needsManualRegions || !demosaicManualRegions.isEmpty)
    }

    var demosaicTrack: VideoEnhancerTrack {
        get { demosaicModel.track }
        set {
            guard demosaicModel.track != newValue else { return }
            switch newValue {
            case .coreMLNative: demosaicModel = .lamaCoreML
            case .mlxFlashVSR: demosaicModel = .flashVSRMLX
            case .comfyOrUVMPS: demosaicModel = .wanVACE
            }
        }
    }

    /// 현재 영상의 복원/모자이크 제거를 시작합니다. (STT·번역과 별개의 작업)
    func startDemosaic() {
        guard let mediaURL, canStartDemosaic else { return }
        errorMessage = nil
        do {
            let paths = try AppPaths()
            let jobID = UUID()
            let workspace = paths.workspace(for: jobID)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            let bookmark = try? mediaURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            let currentSec = player.currentTime().seconds
            let clipStart: Double? = (demosaicClipDurationSeconds > 0 && currentSec.isFinite && currentSec >= 0) ? currentSec : nil
            let clipDuration: Double? = demosaicClipDurationSeconds > 0 ? demosaicClipDurationSeconds : nil
            let workflowTrimmed = demosaicComfyUIWorkflowPath.trimmingCharacters(in: .whitespacesAndNewlines)
            let promptTrimmed = demosaicPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let options = DemosaicOptions(
                model: demosaicModel,
                regionMode: demosaicRegionMode,
                fidelity: demosaicFidelity,
                temporalStabilization: true,
                watermarkSynthetic: demosaicWatermark,
                manualRegions: demosaicManualRegions,
                clipStartSeconds: clipStart,
                clipDurationSeconds: clipDuration,
                externalBackend: demosaicExternalBackend,
                comfyUIBaseURL: demosaicComfyUIURL,
                comfyUIWorkflowPath: workflowTrimmed.isEmpty ? nil : workflowTrimmed,
                flashVSRScale: demosaicFlashVSRScale == 4 ? 4 : 2,
                prompt: promptTrimmed.isEmpty ? nil : promptTrimmed
            )
            let request = StartDemosaicRequest(
                jobID: jobID,
                mediaURL: mediaURL,
                securityScopedBookmark: bookmark,
                options: options,
                databaseURL: paths.database,
                workspaceURL: workspace,
                modelsURL: paths.models,
                uiLanguageCode: LocalizationManager.shared.language.localeCode
            )
            currentJobID = jobID
            currentRequest = nil
            resultDirectoryURL = workspace
            snapshot = JobSnapshot(id: jobID, status: .queued, message: String(localized: "모자이크 제거 준비 중"))
            guard let service = remoteService() else {
                errorMessage = VideoLingoError.serviceUnavailable.localizedDescription
                return
            }
            let payload = try WireCodec.encode(request)
            service.startDemosaic(payload) { [weak self] data, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error { self.errorMessage = error; return }
                    if let data { self.snapshot = try? WireCodec.decode(JobSnapshot.self, from: data) }
                    self.beginPolling()
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func regenerateSTTAndTranslations() {
        guard canRegenerate, let mediaURL else { return }
        errorMessage = nil
        do {
            let paths = try AppPaths()
            let store = try store(at: paths.database)
            if let currentJobID {
                try store.deleteJob(jobID: currentJobID)
            }
            try MediaSidecarStore.deleteAllGeneratedResults(for: mediaURL)
            let newJobID = UUID()
            UserDefaults.standard.set(newJobID.uuidString, forKey: stableJobKey(for: mediaURL))
            currentJobID = nil
            currentRequest = nil
            snapshot = nil
            transcript = []
            translations = [:]
            processingChunkDuration = ProcessingOptions.defaultChunkDuration
            startOrResume()
        } catch {
            errorMessage = String(localized: "STT·번역 재생성 준비 실패: \(error.localizedDescription)")
        }
    }

    func regenerateTranslations() {
        guard canRegenerate,
              let mediaURL,
              let currentJobID else { return }
        errorMessage = nil
        do {
            let paths = try AppPaths()
            try store(at: paths.database).deleteTranslations(
                jobID: currentJobID,
                language: selectedLanguage,
                modelID: translationModel
            )
            let sidecar = try MediaSidecarStore(
                mediaURL: mediaURL,
                jobID: currentJobID,
                sttModel: sttModel,
                sourceLanguage: sourceLanguage.isEmpty ? nil : sourceLanguage
            )
            try sidecar.deleteTranslationResults(language: selectedLanguage, modelID: translationModel)
            translations = [:]
            if var currentSnapshot = snapshot {
                currentSnapshot.translationProgress = 0
                currentSnapshot.lastTranslationText = nil
                currentSnapshot.message = String(localized: "번역 재생성 준비 완료")
                currentSnapshot.updatedAt = .now
                try store(at: paths.database).save(snapshot: currentSnapshot)
                snapshot = currentSnapshot
            }
            startOrResume()
        } catch {
            errorMessage = String(localized: "번역 재생성 준비 실패: \(error.localizedDescription)")
        }
    }

    /// 전체 STT 구간을 다시 추출하되 기존 결과를 먼저 지우지 않습니다.
    /// 각 구간별 후보를 비교해 품질이 더 나은 결과만 반영합니다.
    func regenerateSTT() {
        guard canRegenerateSTT else { return }
        retrySegments(transcript.sorted { $0.chunkIndex < $1.chunkIndex })
    }

    /// 현재 선택한 번역 언어 기준으로 아직 번역이 채워지지 않은 STT 구간들입니다.
    var untranslatedSegments: [TranscriptSegment] {
        transcript.filter { segment in
            (translations[segment.id]?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// 번역이 안 된 구간만 STT 추출과 번역을 다시 시도합니다. 이미 번역된 구간은 그대로 보존합니다.
    func retryUntranslatedSegments() {
        guard canRegenerateSegment else { return }
        let pending = untranslatedSegments
        guard !pending.isEmpty else {
            errorMessage = String(localized: "번역이 안 된 항목이 없습니다.")
            return
        }
        if canMutateStorage {
            retrySegments(pending)
        } else {
            queueSegmentRetry(pending)
        }
    }

    /// 기존 결과를 보존한 채 지정 구간의 후보를 만들고 더 나을 때만 교체합니다.
    private func retrySegments(_ segments: [TranscriptSegment]) {
        guard canRegenerate, let mediaURL, let currentJobID, !segments.isEmpty else { return }
        errorMessage = nil
        Task {
            do {
                try await prepareManagedRuntimesIfNeeded()
                try await prepareWorkers()
                let paths = try AppPaths()
                let options = currentProcessingOptions()
                let request = try makeRequest(
                    jobID: currentJobID,
                    mediaURL: mediaURL,
                    paths: paths,
                    options: options,
                    retryChunkIndices: segments.map(\.chunkIndex)
                )
                currentRequest = request
                snapshot = JobSnapshot(
                    id: currentJobID,
                    status: .queued,
                    message: String(localized: "기존 결과를 유지하며 재추출 후보 비교 준비 중")
                )
                sendStart(request)
            } catch {
                errorMessage = String(localized: "미번역 항목 재시도 준비 실패: \(error.localizedDescription)")
            }
        }
    }

    /// 작업이 완료되면 번역이 비어 있는 구간만 한 번 자동으로 재시도합니다.
    /// STT 품질 상태가 `reviewed`라는 이유만으로 다시 추출하지 않습니다.
    /// 무한 반복을 막기 위해 작업마다 한 번만 수행합니다.
    private func autoRetryUntranslatedAfterCompletionIfNeeded() {
        guard autoRetryUntranslated,
              let jobID = currentJobID,
              canRegenerate,
              !autoRetriedJobIDs.contains(jobID) else { return }
        let targets = untranslatedSegments
        guard !targets.isEmpty else { return }
        autoRetriedJobIDs.insert(jobID)
        retrySegments(targets)
    }

    /// 작업 실행 중(주로 품질 개선 단계)에는 즉시 처리할 수 없으므로, 대상 청크를 대기열에 넣고
    /// 현재 작업을 멈춘 뒤 완료되는 즉시 재추출합니다. (초기 STT/번역 중에는 canRegenerateSegment로 이미 차단됨)
    private func queueSegmentRetry(_ segments: [TranscriptSegment]) {
        guard !segments.isEmpty else { return }
        segments.forEach { pendingRetryChunkIndices.insert($0.chunkIndex) }
        errorMessage = nil
        if var current = snapshot {
            current.message = String(localized: "현재 작업을 멈추고 선택 구간을 재추출 대기열에 추가했습니다")
            current.updatedAt = .now
            snapshot = current
        }
        if let id = currentJobID, let service = remoteService() {
            service.cancelJob(id.uuidString) { _ in }
        }
    }

    /// 대기열에 쌓인 구간을 작업 종료 후 한 번에 재추출합니다. (pollOnce의 종료 처리에서 호출)
    private func flushPendingSegmentRetries() {
        let indices = pendingRetryChunkIndices
        pendingRetryChunkIndices.removeAll()
        guard !indices.isEmpty else { return }
        refreshResults()
        let segments = transcript.filter { indices.contains($0.chunkIndex) }
        guard !segments.isEmpty else { return }
        retrySegments(segments)
    }

    func regenerateSTT(for segment: TranscriptSegment) {
        guard canRegenerateSegment, let mediaURL, let currentJobID else { return }
        guard canMutateStorage else { queueSegmentRetry([segment]); return }
        do {
            let paths = try AppPaths()
            let store = try store(at: paths.database)
            try store.deleteTranscript(jobID: currentJobID, chunkIndex: segment.chunkIndex)
            let remaining = try store.transcript(jobID: currentJobID)
            let sidecar = try MediaSidecarStore(
                mediaURL: mediaURL,
                jobID: currentJobID,
                sttModel: sttModel,
                sourceLanguage: sourceLanguage.isEmpty ? nil : sourceLanguage
            )
            try sidecar.saveTranscripts(remaining)
            for language in targetLanguages {
                try sidecar.deleteTranslationResults(language: language, modelID: translationModel)
            }
            transcript = remaining
            translations.removeValue(forKey: segment.id)
            startOrResume()
        } catch {
            errorMessage = String(localized: "선택 구간 STT 재생성 준비 실패: \(error.localizedDescription)")
        }
    }

    func regenerateTranslation(for segment: TranscriptSegment) {
        guard canRegenerateSegment, let mediaURL, let currentJobID else { return }
        guard canMutateStorage else { queueSegmentRetry([segment]); return }
        do {
            let paths = try AppPaths()
            try store(at: paths.database).deleteTranslation(
                transcriptID: segment.id,
                language: selectedLanguage,
                modelID: translationModel
            )
            let sidecar = try MediaSidecarStore(
                mediaURL: mediaURL,
                jobID: currentJobID,
                sttModel: sttModel,
                sourceLanguage: sourceLanguage.isEmpty ? nil : sourceLanguage
            )
            try sidecar.deleteTranslationResults(language: selectedLanguage, modelID: translationModel)
            translations.removeValue(forKey: segment.id)
            startOrResume()
        } catch {
            errorMessage = String(localized: "선택 문장 번역 재생성 준비 실패: \(error.localizedDescription)")
        }
    }

    func refreshServiceStatus() {
        guard let connection, let service = remoteService(on: connection) else {
            serviceIsAvailable = false
            serviceMessage = String(localized: "내장 AI 서버 연결 안 됨")
            scheduleReconnect()
            return
        }
        let generation = connectionGeneration
        service.serviceStatus { [weak self] data, error in
            Task { @MainActor in
                guard let self, self.connection != nil, self.connectionGeneration == generation else { return }
                if let error {
                    self.serviceIsAvailable = false
                    self.serviceMessage = String(localized: "상태 확인 실패: \(error)")
                    return
                }
                guard let data, let status = try? WireCodec.decode(AIServiceStatus.self, from: data) else {
                    self.serviceIsAvailable = false
                    self.serviceMessage = String(localized: "내장 AI 서버 응답 오류")
                    return
                }
                self.serviceStatus = status
                self.serviceIsAvailable = true
                self.isRestartingService = false
                self.serviceMessage = status.activeJobCount == 0
                    ? String(localized: "내장 AI 서버 정상")
                    : String(localized: "내장 AI 서버 정상 · 작업 \(status.activeJobCount)개 실행 중")
                self.resumeAfterRestartIfNeeded()
                if self.managedModels.contains(where: { $0.state == .downloading }) {
                    self.refreshModelManager()
                }
            }
        }
    }

    func restartService() {
        let wasProcessing = snapshot.map { activeStatuses.contains($0.status) } ?? false
        pendingResumeAfterRestart = wasProcessing && currentRequest != nil
        isRestartingService = true
        serviceIsAvailable = false
        serviceMessage = String(localized: "내장 AI 서버 재시작 중")
        statusTask?.cancel()

        guard let connection, let service = remoteService(on: connection) else {
            forceReconnect(after: .milliseconds(100))
            return
        }
        let generation = connectionGeneration
        service.restart { [weak self] accepted in
            Task { @MainActor in
                guard let self, self.connection != nil, self.connectionGeneration == generation else { return }
                if accepted {
                    self.forceReconnect(after: .milliseconds(800))
                } else {
                    self.isRestartingService = false
                    self.serviceMessage = String(localized: "내장 AI 서버 재시작 요청 실패")
                }
            }
        }
    }

    func refreshSettings() {
        refreshDatabaseStatistics()
        refreshModelManager()
        refreshServiceStatus()
    }

    func refreshDatabaseStatistics() {
        do {
            let paths = try AppPaths()
            databaseStatistics = try store(at: paths.database).statistics()
            databaseSizeInBytes = databaseFilesSize(at: paths.database)
        } catch {
            settingsMessage = error.localizedDescription
        }
    }

    func optimizeDatabase() {
        guard canMutateStorage else {
            settingsMessage = String(localized: "실행 중인 작업을 완료하거나 취소한 후 DB를 최적화하세요.")
            return
        }
        settingsIsBusy = true
        do {
            let paths = try AppPaths()
            try store(at: paths.database).optimize()
            settingsMessage = String(localized: "DB 체크포인트와 최적화를 완료했습니다.")
            refreshDatabaseStatistics()
        } catch {
            settingsMessage = error.localizedDescription
        }
        settingsIsBusy = false
    }

    func deleteAllDatabaseData() {
        guard canMutateStorage else {
            settingsMessage = String(localized: "실행 중인 작업이 있어 DB를 초기화할 수 없습니다.")
            return
        }
        settingsIsBusy = true
        do {
            let paths = try AppPaths()
            try store(at: paths.database).deleteAllJobs()
            snapshot = nil
            transcript = []
            translations = [:]
            settingsMessage = String(localized: "모든 작업·STT·번역 DB 기록을 삭제했습니다.")
            refreshDatabaseStatistics()
        } catch {
            settingsMessage = error.localizedDescription
        }
        settingsIsBusy = false
    }

    func revealDatabase() {
        guard let paths = try? AppPaths() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([paths.database])
    }

    func revealModelsFolder() {
        guard let paths = try? AppPaths() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([paths.models])
    }

    func refreshModelManager() {
        guard let paths = try? AppPaths(), let service = remoteService() else { return }
        service.modelManagerSnapshot(at: paths.models.path) { [weak self] data, error in
            Task { @MainActor in
                guard let self else { return }
                if let error { self.settingsMessage = error; return }
                guard let data, let result = try? WireCodec.decode(ModelManagerSnapshot.self, from: data) else { return }
                self.managedModels = result.models
            }
        }
    }

    func downloadModel(kind: ManagedModelKind, modelID: String) {
        guard let paths = try? AppPaths(), let service = remoteService() else {
            settingsMessage = String(localized: "내장 AI 서버에 연결할 수 없습니다.")
            return
        }
        do {
            let request = ModelManagementRequest(kind: kind, modelID: modelID, modelsURL: paths.models)
            service.startModelDownload(try WireCodec.encode(request)) { [weak self] data, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error, data == nil { self.settingsMessage = error; return }
                    if let data, let record = try? WireCodec.decode(ManagedModelRecord.self, from: data) {
                        self.upsertManagedModel(record)
                        self.settingsMessage = String(localized: "\(modelID) 다운로드를 시작했습니다.")
                    }
                }
            }
        } catch {
            settingsMessage = error.localizedDescription
        }
    }

    func deleteModel(kind: ManagedModelKind, modelID: String) {
        guard canMutateStorage, let paths = try? AppPaths(), let service = remoteService() else {
            settingsMessage = String(localized: "실행 중인 작업을 중지하고 서버 연결을 확인하세요.")
            return
        }
        do {
            let request = ModelManagementRequest(kind: kind, modelID: modelID, modelsURL: paths.models)
            service.deleteManagedModel(try WireCodec.encode(request)) { [weak self] data, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error { self.settingsMessage = error; return }
                    if let data, let record = try? WireCodec.decode(ManagedModelRecord.self, from: data) {
                        self.upsertManagedModel(record)
                        self.settingsMessage = String(localized: "\(modelID) 모델 파일을 삭제했습니다.")
                    }
                }
            }
        } catch {
            settingsMessage = error.localizedDescription
        }
    }

    func managedModel(kind: ManagedModelKind, modelID: String) -> ManagedModelRecord? {
        managedModels.first { $0.kind == kind && $0.modelID == modelID }
    }

    /// 얼굴 모자이크 제거용 Core ML 모델을 직접 URL에서 내려받아 Models/Demosaic 에 배치합니다.
    func downloadDemosaicModel(name: String, sourceURL: URL) {
        guard let paths = try? AppPaths(), let service = remoteService() else {
            settingsMessage = String(localized: "내장 AI 서버에 연결할 수 없습니다.")
            return
        }
        do {
            let request = ModelManagementRequest(kind: .demosaic, modelID: name, modelsURL: paths.models, sourceURL: sourceURL)
            service.startModelDownload(try WireCodec.encode(request)) { [weak self] data, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error, data == nil { self.settingsMessage = error; return }
                    if let data, let record = try? WireCodec.decode(ManagedModelRecord.self, from: data) {
                        self.upsertManagedModel(record)
                        self.settingsMessage = String(localized: "\(name) 다운로드를 시작했습니다.")
                    }
                }
            }
        } catch {
            settingsMessage = error.localizedDescription
        }
    }

    func refreshResults() {
        guard let id = currentJobID, let databaseURL, let mediaURL else { return }
        do {
            let store = try store(at: databaseURL)
            let databaseTranscript = try store.transcript(jobID: id)
            let databaseTranslations = try store.translations(
                jobID: id,
                language: selectedLanguage,
                modelID: translationModel
            )
            let sidecar = try MediaSidecarStore(
                mediaURL: mediaURL,
                jobID: id,
                sttModel: sttModel,
                sourceLanguage: sourceLanguage.isEmpty ? nil : sourceLanguage
            )
            transcript = databaseTranscript.isEmpty
                ? try sidecar.loadTranscripts()
                : databaseTranscript
            if databaseTranslations.isEmpty {
                translations = Dictionary(uniqueKeysWithValues: try sidecar.loadTranslations(
                    language: selectedLanguage,
                    modelID: translationModel
                ).map { ($0.transcriptID, $0) })
            } else {
                translations = databaseTranslations
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: 더빙

    /// 저장된 번역이 있고 이 영상이 처리 중이 아닐 때만 만듭니다.
    var canDub: Bool { canEditSpeakers && !translations.isEmpty }

    /// 지금 연 영상을 더빙하는 중이면 그 작업입니다. 더빙은 `DubbingCenter`가 영상과 따로 만듭니다.
    var dubbing: DubbingCenter.Item? {
        guard mediaURL != nil, let item = DubbingCenter.shared.item(currentJobID), item.isActive else { return nil }
        return item
    }
    var isDubbing: Bool { dubbing != nil }

    /// 보고 있는 언어로 만들어 둔 더빙 영상입니다. 만드는 중에는 파일이 덜 됐으므로 없는 것으로 봅니다.
    var dubbedVideoURL: URL? {
        guard canMutateStorage, let currentJobID, let paths = try? AppPaths() else { return nil }
        return DubbedFile.latest(language: selectedLanguage, workspace: paths.workspace(for: currentJobID))
    }

    /// 이 영상의 화자마다 고른 목소리입니다. 비어 있으면 모두 같은 목소리로 읽습니다.
    var dubbingVoices: [String: SpeechVoice] {
        get {
            access(keyPath: \.dubbingVoices)
            guard let currentJobID else { return [:] }
            let saved = UserDefaults.standard.dictionary(forKey: "dubbingVoices")?[currentJobID.uuidString] as? [String: String]
            return (saved ?? [:]).filter { $0.key.isEmpty || speakerLabels.contains($0.key) }.compactMapValues(SpeechVoice.init)
        }
        set {
            guard let currentJobID else { return }
            withMutation(keyPath: \.dubbingVoices) {
                var all = UserDefaults.standard.dictionary(forKey: "dubbingVoices") ?? [:]
                all[currentJobID.uuidString] = newValue.isEmpty ? nil : newValue.mapValues(\.rawValue)
                UserDefaults.standard.set(all, forKey: "dubbingVoices")
            }
        }
    }

    /// 이 영상의 화자마다 사용자가 직접 정한 정보입니다.
    var speakerCards: [String: SpeakerCard] {
        get {
            access(keyPath: \.speakerCards)
            guard let currentJobID, let data = UserDefaults.standard.dictionary(forKey: "speakerCards")?[currentJobID.uuidString] as? Data,
                  let saved = try? JSONDecoder().decode([String: SpeakerCard].self, from: data) else { return [:] }
            return saved.filter { speakerLabels.contains($0.key) }
        }
        set {
            guard let currentJobID else { return }
            withMutation(keyPath: \.speakerCards) {
                var all = UserDefaults.standard.dictionary(forKey: "speakerCards") ?? [:]
                // 적는 중인 메모의 띄어쓰기를 지우지 않도록, 빈 카드만 뺍니다.
                let kept = newValue.filter { $0.value != SpeakerCard() }
                all[currentJobID.uuidString] = kept.isEmpty ? nil : try? JSONEncoder().encode(kept)
                UserDefaults.standard.set(all, forKey: "speakerCards")
            }
        }
    }

    /// 인물 뱅크에 등록한 목소리로 아는 정보입니다.
    private var bankCards: [String: SpeakerCard] {
        let bank = FaceBankManager.shared.bank
        return Dictionary(uniqueKeysWithValues: speakerLabels.compactMap { label in
            SpeakerCard.gender(bank.person(named: label)?.voice?.tone).map { (label, SpeakerCard(gender: $0)) }
        })
    }

    /// 목소리와 말끝, 인물 뱅크로 알아낸 화자 정보입니다. 사용자가 정하지 않은 것을 채웁니다.
    func heardCards() async -> [String: SpeakerCard] {
        await FaceBankManager.shared.load()
        guard let currentJobID, let folder = try? AppPaths().workspace(for: currentJobID) else { return [:] }
        let transcript = transcript, bank = bankCards
        let heard = await Task.detached { SpeakerCard.heard(in: transcript, timeline: SpeakerTimeline.load(from: folder)) }.value
        return SpeakerCard.merged(bank, with: heard)
    }

    /// 받아쓰기는 그대로 두고, 화자 정보와 말 길이에 맞춰 번역만 처음부터 다시 합니다.
    func retranslate() {
        guard canEditSpeakers, supportsLLMTranslationControls, let mediaURL, let currentJobID else { return }
        errorMessage = nil
        Task {
            do {
                try await prepareManagedRuntimesIfNeeded()
                try await prepareWorkers()
                // 준비하는 사이 다른 영상을 열었으면 그만둡니다.
                guard self.currentJobID == currentJobID, canEditSpeakers else { return }
                let request = try makeRequest(jobID: currentJobID, mediaURL: mediaURL, paths: AppPaths(),
                                              options: currentProcessingOptions(), speakerTask: .retranslate)
                currentRequest = request
                snapshot = JobSnapshot(id: currentJobID, status: .queued, message: String(localized: "다시 번역할 준비 중"))
                sendStart(request)
            } catch {
                errorMessage = String(localized: "다시 번역하지 못했습니다: \(error.localizedDescription)")
            }
        }
    }

    /// 원본 목소리와 얼굴을 보며 목소리를 고를 때 쓰는 화자와 대사입니다.
    func voiceCast(limit: Int = 3) -> VoiceCast? {
        guard let mediaURL else { return nil }
        let cast = VoiceCast(lines: DubbingPlan.lines(transcript: transcript, translations: translations), language: selectedLanguage, limit: limit) {
            (mediaURL, $0.start, $0.end)
        }
        return cast.speakers.isEmpty ? nil : cast
    }

    /// 원본 목소리를 듣고 화자마다 남녀에 맞는 목소리를 정합니다.
    func matchDubbingVoices() {
        guard voiceMatching == nil, let currentJobID else { return }
        let speakers = speakerLabels, cast = voiceCast(limit: 10)
        voiceMatching = 0
        mixedSpeakers = []
        voiceMatchTask = Task { [weak self] in
            let tones = if let cast { await VoiceCompare.tones(of: cast, among: Set(speakers), progress: { self?.voiceMatching = $0 }) } else { [String: VoiceTone]() }
            await FaceBankManager.shared.load()
            guard let self else { return }
            voiceMatching = nil
            guard !Task.isCancelled, self.currentJobID == currentJobID else { return }
            // 인물 뱅크에 등록한 사람은 영상이 달라도 같은 목소리로 읽습니다.
            dubbingVoices = EditorDubbing.voices(for: speakers, chosen: FaceBankManager.shared.bank.dubbingVoices(for: speakers), tones: tones,
                genders: EditorDubbing.genders(of: speakers, in: transcript.map(\.text).joined(separator: "\n")), among: SpeechVoice.choices)
            mixedSpeakers = speakers.filter { tones[$0]?.isMixed == true }
            // 예전에 나눈 화자에는 잰 목소리가 없으므로, 들은 김에 적어 번역에도 씁니다.
            if canEditSpeakers, let folder = try? AppPaths().workspace(for: currentJobID), var timeline = SpeakerTimeline.load(from: folder) {
                timeline.hear(tones)
                try? timeline.save(to: folder)
            }
        }
    }

    func stopMatchingVoices() { voiceMatchTask?.cancel() }

    func saveDubbedVideo(_ source: URL) {
        guard let mediaURL, let currentJobID, let paths = try? AppPaths() else { return }
        DubbingCenter.shared.saveAs(source, for: .init(id: currentJobID, video: mediaURL, options: currentProcessingOptions(), paths: paths))
    }

    /// 받아쓰기와 번역은 그대로 두고, 저장된 번역으로 음성을 입힌 영상만 만듭니다.
    /// `speakers`를 주면 그 화자들의 음성만 다시 만들고, 나머지는 마지막 더빙의 음성을 그대로 씁니다.
    func startDubbing(remaking speakers: [String]? = nil) {
        guard canDub, let mediaURL, let currentJobID else { return }
        errorMessage = nil
        do {
            var options = currentProcessingOptions()
            options.speakerVoices = dubbingVoices.isEmpty ? nil : dubbingVoices
            // 화자가 없는 줄은 빈 이름으로 고릅니다.
            if let voice = dubbingVoices[""] { options.speechVoice = voice }
            DubbingCenter.shared.start(jobID: currentJobID, video: mediaURL, options: options, paths: try AppPaths(), speakers: speakers)
        } catch {
            errorMessage = String(localized: "더빙을 시작하지 못했습니다: \(error.localizedDescription)")
        }
    }

    // MARK: 화자

    /// 서비스가 이 영상을 처리하는 동안 고치면 서로 덮어쓰므로 쉴 때만 고칩니다.
    var canEditSpeakers: Bool {
        guard let mediaURL, canMutateStorage, !transcript.isEmpty else { return false }
        return BatchProcessor.shared.queueState(for: mediaURL)?.isActive != true
    }

    /// 저장된 자막을 목소리 분석과 견줘 다듬고, 글이 바뀐 구간만 다시 번역합니다. 화자 이름은 그대로 둡니다.
    func refineTranscriptByVoice() {
        guard canEditSpeakers, let mediaURL, let currentJobID else { return }
        errorMessage = nil
        do {
            var options = currentProcessingOptions().refiningByVoice(true)
            options.speakerDiarization = true
            let request = try makeRequest(jobID: currentJobID, mediaURL: mediaURL, paths: AppPaths(), options: options, speakerTask: .refine)
            currentRequest = request
            snapshot = JobSnapshot(id: currentJobID, status: .queued, message: String(localized: "받아쓰기 다듬기 준비 중"))
            sendStart(request)
        } catch {
            errorMessage = String(localized: "받아쓰기를 다듬지 못했습니다: \(error.localizedDescription)")
        }
    }

    /// 저장된 자막에서 화자만 처음부터 다시 나눕니다. 글과 번역은 그대로 둡니다.
    func separateSpeakersAgain() {
        guard canEditSpeakers, let mediaURL, let currentJobID else { return }
        errorMessage = nil
        do {
            let request = try makeRequest(jobID: currentJobID, mediaURL: mediaURL, paths: AppPaths(),
                                          options: currentProcessingOptions(), speakerTask: .redo)
            currentRequest = request
            // 번호의 뜻이 바뀌므로 옛 번호에 적은 정보는 다른 사람 것이 됩니다.
            speakerCards = [:]
            snapshot = JobSnapshot(id: currentJobID, status: .queued, message: String(localized: "화자 나누기 준비 중"))
            sendStart(request)
        } catch {
            errorMessage = String(localized: "화자를 나누지 못했습니다: \(error.localizedDescription)")
        }
    }

    func renameSpeaker(_ old: String, to raw: String, undo: UndoManager?) {
        let new = SpeakerLabelRewriter.sanitizedSpeakerName(raw.replacingOccurrences(of: "\n", with: " "))
        guard !new.isEmpty, new.count <= 40, new != old else { return }
        let cards = speakerCards
        defer { if speakerLabels.contains(new), !speakerLabels.contains(old) { moveCards(cards, names: [old: new], undo: undo) } }
        editSpeakers(undo: undo, action: String(localized: "화자 이름 바꾸기")) { segments, translations, timeline in
            segments = segments.map { SpeakerLines.rename(old, to: new, in: $0) }
            translations = translations.map { SpeakerLabelRewriter.rewrite($0, using: [old: new]) }
            timeline?.rename(old, to: new)
        }
    }

    /// 화자 맞추기 창이 다룰 내용입니다.
    func speakerSource(undo: UndoManager?) -> SpeakerSource? {
        guard mediaURL != nil, !transcript.isEmpty, let currentJobID else { return nil }
        let timeline = (try? AppPaths()).flatMap { SpeakerTimeline.load(from: $0.workspace(for: currentJobID)) }
        return speakerSource([:], opened: transcript, transcript, translations, timeline, undo: undo)
    }

    /// `recast`는 창에서 다시 맞춘 줄마다의 화자입니다.
    private func speakerSource(_ recast: [CastEngine.CueKey: String], opened: [TranscriptSegment], _ transcript: [TranscriptSegment],
                               _ translations: [UUID: TranslationSegment], _ timeline: SpeakerTimeline?, undo: UndoManager?) -> SpeakerSource? {
        guard let mediaURL, let job = currentJobID else { return nil }
        let locate: (DubbingLine) -> (url: URL, start: Double, end: Double)? = { (mediaURL, $0.start, $0.end) }
        let people = VoiceCast(lines: SpeakerPeople.lines(in: transcript, timeline: timeline), language: sourceLanguage, limit: 40, locate: locate)
        // 번역이 없으면 원문으로 목소리만 견줍니다.
        let spoken = DubbingPlan.lines(transcript: transcript, translations: translations)
        let voices = spoken.isEmpty ? VoiceCast(speakers: people.speakers.map { .init(name: $0.name, lines: $0.lines, samples: Array($0.samples.prefix(3))) }, language: sourceLanguage)
            : VoiceCast(lines: spoken, language: selectedLanguage, locate: locate)
        let cues = CastEngine.cues(in: transcript)
        var source = SpeakerSource(people: people, voices: voices, lines: cues.map { .init(url: mediaURL, start: $0.start, end: $0.end, text: $0.text, speaker: $0.label) },
                                   chosen: dubbingVoices)
        source.assign = { [weak self] labels in
            guard let self, currentJobID == job, self.transcript == opened else { return nil }
            let next = Dictionary(labels.map { (cues[$0.key].key, $0.value) }) { first, _ in first }
            var segments = transcript, translated = Array(translations.values), turns = timeline
            CastEngine.assign(next, segments: &segments, translations: &translated, timeline: &turns)
            return speakerSource(next, opened: opened, segments, Dictionary(translated.map { ($0.transcriptID, $0) }) { first, _ in first }, turns, undo: undo)
        }
        source.save = { [weak self] choice in
            guard let self, currentJobID == job else { return String(localized: "그사이 다른 영상을 열어 저장하지 못했습니다.") }
            guard recast.isEmpty || self.transcript == opened else {
                return String(localized: "그사이 자막이 바뀌어 저장하지 못했습니다. 창을 닫고 다시 열어 보세요.")
            }
            return saveSpeakerMatch(choice, recast: recast, undo: undo)
        }
        source.dub = { [weak self] in self?.startDubbing() }
        source.dubObstacle = { [weak self] in
            guard let self, canDub else { return String(localized: "번역이 끝난 영상에서 쓸 수 있습니다") }
            if isDubbing { return String(localized: "지금 만드는 더빙이 끝나면 할 수 있습니다") }
            return dubbingServer == .remote && RemoteWorkerPool.shared.speechWorkers(engine: speechEngine).isEmpty ? DubbingServer.missing(speechEngine) : nil
        }
        return source
    }

    /// 다시 맞춘 줄, 이름, 더빙 목소리를 한 번에 저장합니다. 자막은 실행 취소 한 번으로 되돌립니다. 저장하지 못하면 까닭을 돌려줍니다.
    private func saveSpeakerMatch(_ choice: SpeakerDraft.Choice, recast: [CastEngine.CueKey: String], undo: UndoManager?) -> String? {
        let names = choice.names.mapValues { SpeakerLabelRewriter.sanitizedSpeakerName($0.replacingOccurrences(of: "\n", with: " ")) }
            .filter { !$0.value.isEmpty && $0.value.count <= 40 && $0.value != $0.key }
        let old = dubbingVoices, cards = speakerCards, failure = errorMessage
        if !recast.isEmpty || !names.isEmpty {
            guard canEditSpeakers else { return String(localized: "이 영상을 처리하는 중에는 화자를 고칠 수 없습니다") }
            errorMessage = nil
            editSpeakers(undo: undo, action: String(localized: "화자 맞추기")) { segments, translations, timeline in
                CastEngine.assign(recast, segments: &segments, translations: &translations, timeline: &timeline)
                if !names.isEmpty { SpeakerPeople.rename(names, segments: &segments, translations: &translations, timeline: &timeline) }
            }
            if let problem = errorMessage { errorMessage = failure; return problem }
            errorMessage = failure
        }
        // 한 이름으로 합친 화자는 창에서 같은 목소리를 줍니다.
        var voices = old
        for (speaker, voice) in choice.voices where names[speaker] == nil { voices[speaker] = voice }
        for (speaker, name) in names { if let voice = choice.voices[speaker] { voices[name] = voice } }
        for speaker in old.keys where choice.voices[speaker] == nil && names[speaker] == nil { voices[speaker] = nil }
        if voices != old {
            dubbingVoices = voices
            registerVoiceUndo(undo, back: old, forward: voices)
        }
        moveCards(cards, names: names, undo: undo)
        return nil
    }

    /// 이름을 바꾼 화자에게 정보를 옮깁니다. 한 이름으로 합치면 먼저 정한 것을 남기고 빈 곳만 채웁니다.
    private func moveCards(_ old: [String: SpeakerCard], names: [String: String], undo: UndoManager?) {
        var moved: [String: SpeakerCard] = [:]
        for (speaker, card) in old.sorted(by: { (names[$0.key] == nil ? 0 : 1, $0.key) < (names[$1.key] == nil ? 0 : 1, $1.key) }) {
            let name = names[speaker] ?? speaker
            moved[name] = moved[name]?.filled(with: card) ?? card
        }
        guard moved != old else { return }
        speakerCards = moved
        registerCardUndo(undo, back: old, forward: moved)
    }

    private func registerCardUndo(_ undo: UndoManager?, back: [String: SpeakerCard], forward: [String: SpeakerCard]) {
        guard let undo, let job = currentJobID else { return }
        undo.registerUndo(withTarget: self) { [weak undo] model in
            MainActor.assumeIsolated {
                guard model.currentJobID == job else { return }
                model.speakerCards = back
                model.registerCardUndo(undo, back: forward, forward: back)
            }
        }
    }

    private func registerVoiceUndo(_ undo: UndoManager?, back: [String: SpeechVoice], forward: [String: SpeechVoice]) {
        guard let undo, let job = currentJobID else { return }
        undo.registerUndo(withTarget: self) { [weak undo] model in
            MainActor.assumeIsolated {
                guard model.currentJobID == job else { return }
                model.dubbingVoices = back
                model.registerVoiceUndo(undo, back: forward, forward: back)
            }
        }
        undo.setActionName(String(localized: "화자 맞추기"))
    }

    /// 이 문장이 든 자막 줄이 말한 사람을 바꿉니다.
    func assignSpeaker(_ label: String, to item: AlignedSentenceItem, undo: UndoManager?) {
        editSpeakers(undo: undo, action: String(localized: "화자 고치기")) { segments, translations, _ in
            guard let index = segments.firstIndex(where: { $0.id == item.segmentID }) else { return }
            (segments[index], translations) = SpeakerLines.assign(
                label, from: item.startTime, to: item.endTime, in: segments[index], translations: translations)
        }
    }

    private func editSpeakers(
        undo: UndoManager?, action: String,
        change: (inout [TranscriptSegment], inout [TranslationSegment], inout SpeakerTimeline?) -> Void
    ) {
        guard canEditSpeakers, let currentJobID else { return }
        do {
            let paths = try AppPaths()
            let store = try store(at: paths.database)
            let segments = try store.transcript(jobID: currentJobID)
            let translated = try store.allTranslations(jobID: currentJobID)
            let timeline = SpeakerTimeline.load(from: paths.workspace(for: currentJobID))
            var newSegments = segments, newTranslated = translated, newTimeline = timeline
            change(&newSegments, &newTranslated, &newTimeline)
            guard newSegments != segments else { return }
            try saveSpeakers(jobID: currentJobID, newSegments, newTranslated, newTimeline)
            registerSpeakerUndo(undo, action: action, jobID: currentJobID,
                                back: (segments, translated, timeline), forward: (newSegments, newTranslated, newTimeline))
        } catch {
            errorMessage = String(localized: "화자를 저장하지 못했습니다: \(error.localizedDescription)")
        }
    }

    private typealias SpeakerState = (segments: [TranscriptSegment], translations: [TranslationSegment], timeline: SpeakerTimeline?)

    private func registerSpeakerUndo(_ undo: UndoManager?, action: String, jobID: UUID, back: SpeakerState, forward: SpeakerState) {
        guard let undo else { return }
        undo.registerUndo(withTarget: self) { [weak undo] model in
            MainActor.assumeIsolated {
                // 그사이 다른 영상을 열었거나 자막이 다시 만들어졌으면 옛 내용으로 덮지 않습니다.
                guard model.currentJobID == jobID, model.canEditSpeakers,
                      let stored = try? model.store(at: AppPaths().database).transcript(jobID: jobID), stored == forward.segments else {
                    model.errorMessage = String(localized: "자막이 바뀌어 화자 수정을 되돌릴 수 없습니다.")
                    return
                }
                do {
                    try model.saveSpeakers(jobID: jobID, back.segments, back.translations, back.timeline)
                    model.registerSpeakerUndo(undo, action: action, jobID: jobID, back: forward, forward: back)
                } catch { model.errorMessage = error.localizedDescription }
            }
        }
        undo.setActionName(action)
    }

    private func saveSpeakers(jobID: UUID, _ segments: [TranscriptSegment], _ translated: [TranslationSegment], _ timeline: SpeakerTimeline?) throws {
        guard let mediaURL else { return }
        let paths = try AppPaths()
        let store = try store(at: paths.database)
        let saved = try store.snapshot(jobID: jobID) ?? snapshot ?? JobSnapshot(id: jobID, status: .completed)
        try store.saveSpeakerResolvedResults(transcripts: segments, translations: translated, snapshot: saved)
        try timeline?.save(to: paths.workspace(for: jobID))
        // 영상 옆 결과 파일도 맞춥니다.
        let sidecar = try MediaSidecarStore(mediaURL: mediaURL, jobID: jobID, sttModel: sttModel,
                                            sourceLanguage: sourceLanguage.isEmpty ? nil : sourceLanguage)
        try sidecar.saveTranscripts(segments)
        for (language, values) in Dictionary(grouping: translated, by: \.targetLanguage) {
            for (model, values) in Dictionary(grouping: values, by: \.modelID) {
                try sidecar.saveTranslations(values, language: language, modelID: model, transcripts: segments)
            }
        }
        refreshResults()
    }

    func exportSRT() {
        refreshResults()
        guard !transcript.isEmpty else {
            errorMessage = String(localized: "내보낼 자막이 없습니다.")
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(mediaURL?.deletingPathExtension().lastPathComponent ?? "subtitle")-\(selectedLanguage).srt"
        panel.directoryURL = resultDirectoryURL
        PanelLocationMemory.restore(into: panel, purpose: .export)
        panel.allowedContentTypes = [.init(filenameExtension: "srt")!]
        let speakers = NSButton(checkboxWithTitle: String(localized: "줄 앞에 화자 표시 넣기"), target: nil, action: nil)
        speakers.state = UserDefaults.standard.object(forKey: "exportsSpeakerLabels") as? Bool ?? true ? .on : .off
        if !speakerLabels.isEmpty {
            let box = NSStackView(views: [speakers])
            box.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
            panel.accessoryView = box
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        PanelLocationMemory.remember(url, purpose: .export)
        if !speakerLabels.isEmpty { UserDefaults.standard.set(speakers.state == .on, forKey: "exportsSpeakerLabels") }
        do {
            try SubtitleExporter.srt(transcript: transcript, translations: translations, speakers: speakers.state == .on).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func exportMobilePackage() {
        refreshResults()
        guard let mediaURL else {
            errorMessage = String(localized: "먼저 영상을 열어 주세요.")
            return
        }
        guard !transcript.isEmpty else {
            errorMessage = String(localized: "공유할 STT 결과가 없습니다.")
            return
        }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(mediaURL.deletingPathExtension().lastPathComponent).videolingo"
        panel.directoryURL = resultDirectoryURL
        PanelLocationMemory.restore(into: panel, purpose: .export)
        panel.allowedContentTypes = [.videoLingoPackage]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        PanelLocationMemory.remember(destination, purpose: .export)

        let transcriptTrack = VideoLingoCaptionTrack(
            id: "transcript-\(sourceLanguage.isEmpty ? "auto" : sourceLanguage)",
            kind: .transcript,
            languageCode: sourceLanguage.isEmpty ? nil : sourceLanguage,
            displayName: String(localized: "원문 STT"),
            cues: transcript.map {
                VideoLingoCaptionCue(startTime: $0.startTime, endTime: $0.endTime, text: $0.text)
            }
        )
        var tracks = [transcriptTrack]
        let languagesToExport = Array(Set(targetLanguages + [selectedLanguage])).sorted()
        for language in languagesToExport {
            let storedTranslations: [UUID: TranslationSegment]
            if language == selectedLanguage {
                storedTranslations = translations
            } else if let currentJobID, let databaseURL,
                      let values = try? store(at: databaseURL).translations(
                        jobID: currentJobID,
                        language: language,
                        modelID: translationModel
                      ) {
                storedTranslations = values
            } else {
                storedTranslations = [:]
            }
            let translatedCues = transcript.compactMap { segment -> VideoLingoCaptionCue? in
                guard let text = storedTranslations[segment.id]?.text, !text.isEmpty else { return nil }
                return VideoLingoCaptionCue(startTime: segment.startTime, endTime: segment.endTime, text: text)
            }
            if !translatedCues.isEmpty {
                tracks.append(VideoLingoCaptionTrack(
                    id: "translation-\(language)",
                    kind: .translation,
                    languageCode: language,
                    displayName: String(localized: "\(language) 번역"),
                    cues: translatedCues
                ))
            }
        }

        isExportingMobilePackage = true
        mobileExportMessage = String(localized: "모바일 패키지를 만드는 중…")
        let title = mediaURL.deletingPathExtension().lastPathComponent
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { [destination, mediaURL, title, tracks] in
                    try VideoLingoPackageIO.write(
                        to: destination,
                        mediaURL: mediaURL,
                        title: title,
                        tracks: tracks
                    )
                }.value
                mobileExportMessage = String(localized: "모바일 공유 패키지를 저장했습니다.")
            } catch {
                errorMessage = error.localizedDescription
                mobileExportMessage = ""
            }
            isExportingMobilePackage = false
        }
    }

    func revealOutput() {
        // 원본 옆에 저장하지 못한 경우 앱 관리 폴더에 결과가 있으므로 실제 위치를 우선 엽니다.
        let target = mediaURL.flatMap { MediaSidecarStore.existingResultsDirectoryURL(for: $0) }
            ?? resultDirectoryURL
        guard let target else { return }
        if !FileManager.default.fileExists(atPath: target.path) {
            guard (try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)) != nil else {
                errorMessage = String(localized: "결과 폴더를 열 수 없습니다. 저장 권한을 확인하세요.")
                return
            }
        }
        resultDirectoryURL = target
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    private func connectService() {
        guard !playerWindowClosed || snapshot.map({ activeStatuses.contains($0.status) }) == true else { return }
        guard connection == nil else { return }
        serviceMessage = String(localized: "내장 AI 서버 연결 중")
        let connection = NSXPCConnection(serviceName: "com.vvv.VideoLingo.AIService")
        let generation = UUID()
        connectionGeneration = generation
        connection.remoteObjectInterface = NSXPCInterface(with: VideoLingoAIServiceProtocol.self)
        connection.interruptionHandler = { @Sendable [weak self] in
            Task { @MainActor in self?.handleConnectionLoss(generation, message: String(localized: "내장 AI 서버 연결 중단")) }
        }
        connection.invalidationHandler = { @Sendable [weak self] in
            Task { @MainActor in self?.handleConnectionLoss(generation, message: String(localized: "내장 AI 서버 연결 종료")) }
        }
        connection.resume()
        self.connection = connection
        refreshServiceStatus()
    }

    private func remoteService() -> VideoLingoAIServiceProtocol? {
        guard let connection else { return nil }
        return remoteService(on: connection)
    }

    private func remoteService(on connection: NSXPCConnection) -> VideoLingoAIServiceProtocol? {
        let generation = connectionGeneration
        return connection.remoteObjectProxyWithErrorHandler { @Sendable [weak self] _ in
            Task { @MainActor in self?.handleConnectionLoss(generation, message: String(localized: "내장 AI 서버 응답 없음")) }
        } as? VideoLingoAIServiceProtocol
    }

    private func sendStart(_ request: StartJobRequest) {
        guard let service = remoteService() else {
            errorMessage = VideoLingoError.serviceUnavailable.localizedDescription
            return
        }
        do {
            let payload = try WireCodec.encode(request)
            finishingJobID = nil
            service.startJob(payload) { [weak self] data, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error { self.errorMessage = error; return }
                    if let data { self.snapshot = try? WireCodec.decode(JobSnapshot.self, from: data) }
                    self.beginPolling()
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func beginPolling() {
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                await self?.pollOnce()
                // 고빈도 실시간 갱신은 재설계 전까지 중단하고 저빈도 상태 확인만 유지합니다.
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func pollOnce() async {
        guard let id = currentJobID, let service = remoteService() else { return }
        let result: Result<JobSnapshot, Error> = await withCheckedContinuation { continuation in
            service.snapshot(for: id.uuidString) { data, error in
                if let error {
                    continuation.resume(returning: .failure(NSError(domain: "VideoLingo", code: 1, userInfo: [NSLocalizedDescriptionKey: error])))
                } else if let data {
                    do { continuation.resume(returning: .success(try WireCodec.decode(JobSnapshot.self, from: data))) }
                    catch { continuation.resume(returning: .failure(error)) }
                } else {
                    continuation.resume(returning: .failure(VideoLingoError.invalidPayload))
                }
            }
        }
        switch result {
        case .success(let value):
            let checkpointChanged = snapshot?.sttProgress != value.sttProgress
                || snapshot?.translationProgress != value.translationProgress
                || snapshot?.refinementRevision != value.refinementRevision
            snapshot = value
            if checkpointChanged { refreshResults() }
            if playerWindowClosed, [.completed, .failed, .cancelled].contains(value.status) {
                stopServiceMonitoring()
                return
            }
            if [.completed, .failed, .cancelled].contains(value.status) {
                statusTask?.cancel()
                if !pendingRetryChunkIndices.isEmpty {
                    flushPendingSegmentRetries()   // 대기 중인 구간 재추출을 우선 처리
                } else if value.status == .cancelled {
                    refreshResults()
                } else if value.status == .completed {
                    refreshResults()
                    if currentRequest?.speakerTask == nil { autoRetryUntranslatedAfterCompletionIfNeeded() }
                }
            }
        case .failure(let error):
            statusTask?.cancel()
            guard !isRestartingService else { return }
            if currentRequest != nil {
                pendingResumeAfterRestart = true
                serviceMessage = String(localized: "저장된 작업 상태 복원 중")
                refreshServiceStatus()
            } else {
                serviceMessage = String(localized: "작업 상태 확인 실패 · 시작/재개 가능: \(error.localizedDescription)")
            }
        }
    }

    private var activeStatuses: Set<JobStatus> {
        [.queued, .extracting, .transcribing, .translating, .synthesizing, .refining]
    }

    private func beginServiceMonitoring() {
        serviceHealthTask?.cancel()
        serviceHealthTask = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                self?.refreshServiceStatus()
                // Idle playback needs no high-frequency AI service health checks.
                let busy = self?.snapshot.map { [.queued, .extracting, .transcribing, .translating, .synthesizing, .refining].contains($0.status) } ?? false
                try? await Task.sleep(for: .seconds(busy ? 3 : 15))
            }
        }
    }

    private func handleConnectionLoss(_ generation: UUID, message: String) {
        guard connection != nil, connectionGeneration == generation else { return }
        if snapshot.map({ activeStatuses.contains($0.status) }) == true, currentRequest != nil {
            pendingResumeAfterRestart = true
        }
        connection = nil
        serviceStatus = nil
        serviceIsAvailable = false
        serviceMessage = message
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            self.connectService()
        }
    }

    private func forceReconnect(after delay: Duration) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            let oldConnection = self.connection
            self.connection = nil
            oldConnection?.invalidate()
            self.reconnectTask = nil
            self.connectService()
        }
    }

    private func resumeAfterRestartIfNeeded() {
        guard pendingResumeAfterRestart, let request = currentRequest else { return }
        pendingResumeAfterRestart = false
        serviceMessage = String(localized: "내장 AI 서버 정상 · 저장 지점에서 재개 중")
        guard request.sttWorkers?.isEmpty == true || request.translationWorkers?.isEmpty == true else { return sendStart(request) }
        // 앱을 막 켜서 워커를 아직 확인하지 못한 채 되살린 작업입니다.
        Task {
            await WorkServer.prepare()
            guard var request = currentRequest, request.jobID == currentJobID else { return }
            if request.sttWorkers != nil { request.sttWorkers = RemoteWorkerPool.shared.aiWorkers(for: .stt) }
            if request.translationWorkers != nil { request.translationWorkers = RemoteWorkerPool.shared.aiWorkers(for: .translation) }
            currentRequest = request
            sendStart(request)
        }
    }

    private func upsertManagedModel(_ record: ManagedModelRecord) {
        managedModels.removeAll { $0.id == record.id }
        managedModels.append(record)
        managedModels.sort { $0.id < $1.id }
    }

    private func databaseFilesSize(at databaseURL: URL) -> Int64 {
        [databaseURL, URL(filePath: databaseURL.path + "-wal"), URL(filePath: databaseURL.path + "-shm")]
            .reduce(into: Int64(0)) { total, url in
                let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
                total += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
            }
    }

    /// 재생 중 주기적으로 현재 프레임을 OCR해 recognizedScreenText를 갱신합니다.
    /// 번역은 뷰의 Translation 프레임워크(.translationTask)가 이어받아 translatedScreenText를 채웁니다.
    private func startScreenTextLoop() {
        screenTextTask?.cancel()
        guard screenTextTranslationEnabled else {
            recognizedScreenText = nil
            translatedScreenText = nil
            return
        }
        screenTextTask = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                await self?.recognizeCurrentScreenText()
                try? await Task.sleep(for: .milliseconds(800))
            }
        }
    }

    private func recognizeCurrentScreenText() async {
        guard screenTextTranslationEnabled, !playerWindowClosed,
              player.timeControlStatus == .playing,
              let item = player.currentItem, let buffer = currentVideoFrame() else { return }
        let text = await ScreenTextOCRWorker.shared.recognize(CapturedScreenFrame(buffer: buffer))
        guard !Task.isCancelled, screenTextTranslationEnabled, !playerWindowClosed,
              player.currentItem === item else { return }
        if recognizedScreenText != text { recognizedScreenText = text }
    }

    private func configureVideoOutput() {
        guard let item = player.currentItem else { return }
        if let videoOutput { item.remove(videoOutput) }
        videoOutput = nil
        guard screenTextTranslationEnabled else { return }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        item.add(output)
        videoOutput = output
    }

    private func currentVideoFrame() -> CVPixelBuffer? {
        guard let output = videoOutput else { return nil }
        let time = player.currentTime()
        guard output.hasNewPixelBuffer(forItemTime: time) else { return nil }
        return output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
    }

    private func setupPlayerObserver() {
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.playerWindowClosed, !self.isUsingMPVEngine else { return }
                let seconds = time.seconds.isFinite ? time.seconds : 0
                if self.currentTime != seconds { self.currentTime = seconds }
                var playing = self.player.timeControlStatus == .playing
                // 편집 모드에서는 화면에 없는 번역 플레이어가 소리를 내면 편집 미리보기와 겹치므로 바로 멈춥니다.
                if playing && self.playerMode == .editing {
                    self.player.pause()
                    playing = false
                }
                if self.isPlaying != playing { self.isPlaying = playing }
                if let duration = self.player.currentItem?.duration.seconds,
                   duration.isFinite, duration > 0, self.duration != duration {
                    self.duration = duration
                }
                self.savePlaybackPositionIfNeeded()
            }
        }
    }

    /// 현재 재생 위치를 영상별로 저장합니다. (10초마다 스로틀, 끝부분이면 저장 대신 삭제)
    private func savePlaybackPositionIfNeeded(force: Bool = false) {
        guard rememberPlaybackPosition, let url = mediaURL else { return }
        let now = Date.now.timeIntervalSince1970
        if !force {
            guard now - lastPositionSaveWallTime >= 10 else { return }
        }
        lastPositionSaveWallTime = now
        let time = isUsingMPVEngine ? currentTime : player.currentTime().seconds
        guard time.isFinite, time > 1 else { return }
        let key = positionKey(for: url)
        let totalDuration = isUsingMPVEngine ? duration : (player.currentItem?.duration.seconds ?? duration)
        if totalDuration.isFinite, totalDuration > 0, time > totalDuration - 5 {
            UserDefaults.standard.removeObject(forKey: key)   // 거의 끝까지 봤으면 다음엔 처음부터
        } else {
            UserDefaults.standard.set(time, forKey: key)
        }
    }

    private func positionKey(for url: URL) -> String {
        let path = url.path
        if let cached = cachedPositionKey, cached.path == path {
            return cached.key
        }
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let key = "VideoLingo.playbackPosition.\(digest)"
        cachedPositionKey = (path, key)
        return key
    }

    private struct AsyncVideoMetadataLoad: Sendable {
        let paths: AppPaths
        let jobID: UUID
        let workspaceURL: URL
        let resultDirectoryURL: URL
        let storedOptions: ProcessingOptions?
        let snapshot: JobSnapshot?
        let discoveredSTTModel: String?
        let discoveredSourceLanguage: String?
        let discoveredTranslationModel: String?
        let transcript: [TranscriptSegment]
        let translations: [UUID: TranslationSegment]
        let subtitleIndex: PlaybackSubtitleIndex
        let alignedSentences: [AlignedSentenceItem]
        let transcriptByID: [UUID: TranscriptSegment]
        let untranslatedSegmentCount: Int
    }

    private func loadVideo(_ url: URL, remember: Bool, preferredJobID: UUID? = nil, startAt: TimeInterval? = nil) {
        let standardizedURL = url.diskFreeFileURL
        // 이전 영상 재생 위치를 전환 전에 기록합니다.
        if mediaURL != nil, mediaURL?.diskFreeFileURL != standardizedURL {
            savePlaybackPositionIfNeeded(force: true)
        }

        statusTask?.cancel()
        videoLoadTask?.cancel()
        durationLoadTask?.cancel()
        appearanceTask?.cancel()
        releaseCompatibilitySession()
        isUsingCompatibilityStream = false
        compatibilityAssessment = nil
        currentRequest = nil
        demosaicManualRegions.removeAll()

        if mediaURL != standardizedURL { speakerCount = 0 }
        mediaURL = standardizedURL
        resumesAfterEditing = false
        if timeObserver == nil { setupPlayerObserver() }

        // 이전 재생 위치가 있으면 그 시점부터 이어봅니다.
        var initialTime: TimeInterval = 0
        if rememberPlaybackPosition,
           let saved = UserDefaults.standard.object(forKey: positionKey(for: standardizedURL)) as? Double,
           saved > 1 {
            initialTime = saved
        }
        if let startAt { initialTime = startAt }
        duration = 0
        isPlaying = false

        if alwaysUseMPVEngine && MPVLibrary.isAvailable && activateMPVEngine(
            for: standardizedURL,
            using: nil,
            explicitStartTime: initialTime,
            explicitAutoPlay: false
        ) {
            // 모든 영상에 libmpv 리얼 코덱 기본 사용 모드
        } else {
            if isUsingMPVEngine {
                deactivateMPVEngine(shutdown: false)
            }
            let item = AVPlayerItem(url: standardizedURL)
            item.audioTimePitchAlgorithm = .spectral
            player.defaultRate = Float(playbackRate)
            videoOutput = nil
            player.replaceCurrentItem(with: item)
            configureVideoOutput()
            applyVideoAppearance()
            if initialTime > 1 {
                player.seek(
                    to: CMTime(seconds: initialTime, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)
                )
            }
            scheduleCompatibilityInspection(for: standardizedURL)

            // 이미 생성된 item.asset을 재사용해 외장 디스크 중복 헤더 읽기를 피합니다.
            let asset = item.asset
            durationLoadTask = Task { [weak self] in
                guard let loaded = try? await asset.load(.duration) else { return }
                let seconds = loaded.seconds
                guard seconds.isFinite, seconds > 0 else { return }
                guard let self, !Task.isCancelled, self.player.currentItem === item, !self.playerWindowClosed else { return }
                self.duration = seconds
            }
        }

        recognizedScreenText = nil
        translatedScreenText = nil
        lastPositionSaveWallTime = 0
        snapshot = nil
        suppressDerivedRebuilds = true
        transcript = []
        translations = [:]
        subtitleIndex = PlaybackSubtitleIndex([])
        activeTranscriptSegmentIndex = nil
        activeTranscriptSegmentID = nil
        alignedSentences = []
        activeAlignedSentenceID = nil
        transcriptByID = [:]
        untranslatedSegmentCount = 0
        activeOriginalSubtitle = ""
        activeTranslationSubtitle = nil
        suppressDerivedRebuilds = false

        currentTime = initialTime
        processingChunkDuration = ProcessingOptions.defaultChunkDuration
        resultDirectoryURL = MediaSidecarStore.directoryURL(for: standardizedURL)
        errorMessage = nil

        if remember {
            UserDefaults.standard.set(standardizedURL.path, forKey: "lastMediaPath")
        }

        let fallbackJobID = stableJobID(for: standardizedURL)
        let preferredLang = selectedLanguage
        let preferredModel = translationModel
        let currentSTTModel = sttModel
        let currentSourceLang = sourceLanguage

        // SQLite 조회, 외장 디스크 사이드카 스캔, 문장 정렬(NLP)을 모두 백그라운드에서 1회만 수행해
        // 영상 전환 시 메인 스레드 멈춤을 제거합니다.
        videoLoadTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () throws -> AsyncVideoMetadataLoad? in
                guard FileManager.default.fileExists(atPath: standardizedURL.path) else {
                    return nil
                }
                try Task.checkCancellation()
                let paths = try AppPaths()
                let bgStore = try JobStore(url: paths.database)
                let databaseJobID: UUID? = if let preferredJobID {
                    preferredJobID
                } else {
                    try bgStore.mostRecentJobID(for: standardizedURL)
                }
                try Task.checkCancellation()

                var dbTranscript = try databaseJobID.map { try bgStore.transcript(jobID: $0) } ?? []
                let databaseHasResults = !dbTranscript.isEmpty
                let discoveredSidecar = databaseHasResults ? nil : try MediaSidecarStore.discoverResults(
                    for: standardizedURL,
                    preferredLanguage: preferredLang,
                    preferredTranslationModel: preferredModel
                )
                try Task.checkCancellation()

                let jobID = databaseHasResults
                    ? databaseJobID!
                    : discoveredSidecar?.jobID ?? databaseJobID ?? fallbackJobID

                let storedOptions = try bgStore.processingOptions(jobID: jobID)
                let loadedSnapshot = try bgStore.snapshot(jobID: jobID)

                let effectiveLanguage: String = {
                    if let stored = storedOptions {
                        let targets = stored.targetLanguages.isEmpty ? ["ko"] : stored.targetLanguages
                        return targets.contains(preferredLang) ? preferredLang : targets[0]
                    }
                    return preferredLang
                }()
                let effectiveTranslationModel: String = {
                    if let stored = storedOptions {
                        if stored.translationModel == "apple-foundation-models", preferredModel != "apple-foundation-models" {
                            return preferredModel
                        }
                        return stored.translationModel
                    }
                    return discoveredSidecar?.translationModel ?? preferredModel
                }()
                let effectiveSTTModel = discoveredSidecar?.sttModel ?? storedOptions?.sttModel ?? currentSTTModel
                let effectiveSourceLang = discoveredSidecar?.sourceLanguage ?? storedOptions?.sourceLanguage ?? currentSourceLang

                if dbTranscript.isEmpty, jobID != databaseJobID {
                    dbTranscript = try bgStore.transcript(jobID: jobID)
                }
                let dbTranslations = try bgStore.translations(
                    jobID: jobID,
                    language: effectiveLanguage,
                    modelID: effectiveTranslationModel
                )
                try Task.checkCancellation()

                let finalTranscript: [TranscriptSegment]
                let finalTranslations: [UUID: TranslationSegment]
                if !dbTranscript.isEmpty {
                    finalTranscript = dbTranscript
                    if !dbTranslations.isEmpty {
                        finalTranslations = dbTranslations
                    } else if let sidecar = try? MediaSidecarStore(
                        mediaURL: standardizedURL,
                        jobID: jobID,
                        sttModel: effectiveSTTModel,
                        sourceLanguage: effectiveSourceLang.isEmpty ? nil : effectiveSourceLang
                    ), let sidecarTranslations = try? sidecar.loadTranslations(
                        language: effectiveLanguage,
                        modelID: effectiveTranslationModel
                    ), !sidecarTranslations.isEmpty {
                        finalTranslations = Dictionary(uniqueKeysWithValues: sidecarTranslations.map { ($0.transcriptID, $0) })
                    } else {
                        finalTranslations = [:]
                    }
                } else if let discoveredSidecar {
                    finalTranscript = discoveredSidecar.transcripts
                    finalTranslations = Dictionary(uniqueKeysWithValues: discoveredSidecar.translations.map { ($0.transcriptID, $0) })
                } else {
                    finalTranscript = []
                    finalTranslations = [:]
                }
                try Task.checkCancellation()

                let subtitleIndex = PlaybackSubtitleIndex(finalTranscript)
                let aligned = SentenceAlignmentGrouper.group(
                    transcript: finalTranscript,
                    translations: finalTranslations
                )
                var byID: [UUID: TranscriptSegment] = [:]
                byID.reserveCapacity(finalTranscript.count)
                var pendingCount = 0
                for seg in finalTranscript {
                    byID[seg.id] = seg
                    if (finalTranslations[seg.id]?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        pendingCount += 1
                    }
                }
                let resultDir = MediaSidecarStore.existingResultsDirectoryURL(for: standardizedURL)
                    ?? MediaSidecarStore.directoryURL(for: standardizedURL)

                return AsyncVideoMetadataLoad(
                    paths: paths,
                    jobID: jobID,
                    workspaceURL: paths.workspace(for: jobID),
                    resultDirectoryURL: resultDir,
                    storedOptions: storedOptions,
                    snapshot: loadedSnapshot,
                    discoveredSTTModel: discoveredSidecar?.sttModel,
                    discoveredSourceLanguage: discoveredSidecar?.sourceLanguage,
                    discoveredTranslationModel: discoveredSidecar?.translationModel,
                    transcript: finalTranscript,
                    translations: finalTranslations,
                    subtitleIndex: subtitleIndex,
                    alignedSentences: aligned,
                    transcriptByID: byID,
                    untranslatedSegmentCount: pendingCount
                )
            }

            do {
                let loaded = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard let self, !Task.isCancelled, !self.playerWindowClosed,
                      self.mediaURL?.diskFreeFileURL == standardizedURL else { return }

                guard let loaded else {
                    if remember {
                        self.errorMessage = String(localized: "영상 파일을 찾을 수 없습니다: \(standardizedURL.lastPathComponent)")
                    }
                    return
                }

                self.databaseURL = loaded.paths.database
                self.currentJobID = loaded.jobID
                self.workspaceURL = loaded.workspaceURL
                self.resultDirectoryURL = loaded.resultDirectoryURL
                if let stt = loaded.discoveredSTTModel { self.sttModel = stt }
                if let src = loaded.discoveredSourceLanguage { self.sourceLanguage = src }
                if let tm = loaded.discoveredTranslationModel { self.translationModel = tm }
                self.useSTTEngine(ofVideo: loaded.storedOptions?.sttEngine)
                if let storedOptions = loaded.storedOptions {
                    self.applyProcessingOptions(storedOptions)
                }
                self.snapshot = loaded.snapshot

                self.suppressDerivedRebuilds = true
                self.transcript = loaded.transcript
                self.translations = loaded.translations
                self.subtitleIndex = loaded.subtitleIndex
                self.activeTranscriptSegmentIndex = nil
                self.alignedSentences = loaded.alignedSentences
                self.transcriptByID = loaded.transcriptByID
                self.untranslatedSegmentCount = loaded.untranslatedSegmentCount
                self.suppressDerivedRebuilds = false
                self.updateActiveTranscriptSegment(for: self.currentTime)

                if loaded.snapshot.map({ self.activeStatuses.contains($0.status) }) == true,
                   let options = loaded.storedOptions {
                    self.currentRequest = try self.makeRequest(
                        jobID: loaded.jobID,
                        mediaURL: standardizedURL,
                        paths: loaded.paths,
                        options: options
                    )
                    self.pendingResumeAfterRestart = true
                    self.serviceMessage = String(localized: "저장된 작업을 내장 AI 서버에 복원 중")
                    if self.serviceIsAvailable { self.resumeAfterRestartIfNeeded() }
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.mediaURL?.diskFreeFileURL == standardizedURL else { return }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func restoreLastVideo() {
        guard let path = UserDefaults.standard.string(forKey: "lastMediaPath") else { return }
        let url = URL(filePath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            UserDefaults.standard.removeObject(forKey: "lastMediaPath")
            return
        }
        loadVideo(url, remember: false)
    }

    private func stableJobID(for url: URL) -> UUID {
        let key = stableJobKey(for: url)
        if let value = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: value) { return id }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }

    /// 저장된 작업의 번역 모델을 복원하되, 사용자가 이미 Apple Intelligence에서 옮겨 갔다면 되돌리지 않습니다.
    /// 시스템이 Apple Intelligence 모델 자산을 회수하면 앱에서 복구할 수 없어, 다시 선택되면 작업이 전부 실패합니다.
    private func applyRestoredTranslationModel(_ restored: String) {
        if restored == "apple-foundation-models", translationModel != "apple-foundation-models" { return }
        translationModel = restored
    }

    /// 고른 적이 없으면 Cohere를 씁니다. 모델을 아직 받지 않은 Mac에서는 바로 쓸 수 있는 WhisperKit으로 시작합니다.
    static var defaultSTTEngine: STTEngineKind {
        CohereSTTInstaller.shared.folder.map(CohereSTTModel.isInstalled(at:)) == true ? .cohere : .whisperKit
    }

    /// 기본 번역 모델입니다. Apple Intelligence는 시스템이 모델 자산을 임의로 회수하면
    /// 앱에서 복구할 방법이 없어, 앱이 직접 내려받아 관리하는 Qwen을 기본으로 씁니다.
    static let defaultTranslationModel = "mlx-community/Qwen3-8B-4bit"

    /// 저장된 값을 쓰되, 예전 기본값(Apple Intelligence)에 머물러 있던 사용자는 한 번만 Qwen으로 옮깁니다.
    static func initialTranslationModel() -> String {
        let defaults = UserDefaults.standard
        let stored = defaults.string(forKey: "translationModel")
        let migrated = defaults.bool(forKey: "translationModelMigratedToQwen")
        if !migrated {
            defaults.set(true, forKey: "translationModelMigratedToQwen")
            if stored == nil || stored == "apple-foundation-models" {
                defaults.set(defaultTranslationModel, forKey: "translationModel")
                return defaultTranslationModel
            }
        }
        return stored ?? defaultTranslationModel
    }

    private static func initialTranslationEngine() -> TranslationEngineKind {
        if let raw = UserDefaults.standard.string(forKey: "translationEngine"),
           let kind = TranslationEngineKind(rawValue: raw) {
            return kind
        }
        let model = initialTranslationModel()
        if model == "apple-foundation-models" { return .appleFoundation }
        if model == ProcessingOptions.externalServerModelID { return .externalOpenAI }
        if model == ProcessingOptions.appleTranslationModelID { return .appleTranslation }
        if model == ProcessingOptions.azureTranslationModelID { return .azure }
        if model == ProcessingOptions.localAPITranslationModelID { return .localAPI }
        if model.hasPrefix(ProcessingOptions.managedLlamaModelPrefix) { return .managedLlama }
        return .mlx
    }

    private static func loadLocalTranslationAPI() -> LocalTranslationAPISettings {
        guard let data = UserDefaults.standard.data(forKey: "localTranslationAPI"),
              let decoded = try? JSONDecoder().decode(LocalTranslationAPISettings.self, from: data) else {
            return LocalTranslationAPISettings()
        }
        return decoded
    }

    /// 배치 처리 등에서 파일 경로 기반으로 단일 창과 동일한 안정적 jobID를 얻습니다.
    static func stableJobID(
        forPath path: String,
        sttModel: String,
        sourceLanguage: String,
        chunkDuration: TimeInterval = ProcessingOptions.defaultChunkDuration
    ) -> UUID {
        let identity = [
            path,
            sttModel,
            sourceLanguage,
            String(format: "chunk-%.3f", chunkDuration),
            "speaker-diarization-v1",
            "speech-timing-v2"
        ].joined(separator: "|")
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        let key = "VideoLingo.job.\(digest)"
        if let value = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: value) { return id }
        let id = UUID()
        UserDefaults.standard.set(id.uuidString, forKey: key)
        return id
    }

    /// `forNewVideos`이면 열린 영상에서 되살린 엔진 대신 고른 기본 엔진을 씁니다.
    func currentProcessingOptions(forNewVideos: Bool = false) -> ProcessingOptions {
        let sttEngine = forNewVideos ? Self.preferredSTTEngine : sttEngine
        let runtime = ManagedRuntimeManager.shared
        let effectiveOpenAIKey = translationEngine == .externalOpenAI ? Self.translationKey(externalServerEndpoint) : nil
        let effectiveSTTModel: String = switch sttEngine {
        case .whisperKit: sttModel
        case .managedWhisper: "managed-whisper:\(runtime.selectedSTT)"
        case .appleSpeech: "apple-speech"
        case .cohere: CohereSTTModel.id
        case .deepgram: "deepgram:\(deepgramModel)"
        }
        var options = ProcessingOptions(
            sourceLanguage: sourceLanguage.isEmpty ? nil : sourceLanguage,
            targetLanguages: targetLanguages,
            chunkDuration: processingChunkDuration,
            sttModel: effectiveSTTModel,
            translationModel: translationModel,
            synthesizeSpeech: synthesizeSpeech,
            qualityMode: qualityMode,
            glossary: glossaryEntries,
            continuousImprovement: continuousImprovement,
            externalServerEndpoint: externalServerEndpoint,
            externalServerModel: externalServerModel,
            externalServerAPIKey: effectiveOpenAIKey,
            maximumRefinementPasses: maximumRefinementPasses,
            sttEngine: sttEngine,
            translationEngine: translationEngine,
            managedSTTURL: ManagedRuntimeRole.stt.baseURL.absoluteString,
            managedSTTAPIKey: runtime.authorization(for: .stt),
            managedTranslationURL: ManagedRuntimeRole.translation.baseURL.appendingPathComponent("v1/chat/completions").absoluteString,
            managedTranslationAPIKey: runtime.authorization(for: .translation),
            deepgramAPIKey: APIKeyStore.read(.deepgram),
            deepgramModel: deepgramModel,
            azureAPIKey: APIKeyStore.read(.azure),
            azureRegion: azureRegion,
            localTranslationAPI: localTranslationAPI,
            localTranslationAPIKey: APIKeyStore.read(.localTranslation),
            speakerDiarization: speakerDiarization ? true : nil,
            speakerCount: !forNewVideos && speakerCount > 0 ? speakerCount : nil,
            speechVoice: speechVoice
        ).refiningByVoice(voiceRefinement)
        options.fitsDubbing = fitsDubbing
        if !forNewVideos {
            let cards = SpeakerCard.merged(speakerCards, with: bankCards)
            options.speakerCards = cards.isEmpty ? nil : cards
        }
        return options
    }

    private func makeRequest(
        jobID: UUID,
        mediaURL: URL,
        paths: AppPaths,
        options: ProcessingOptions,
        retryChunkIndices: [Int] = [],
        speakerTask: SpeakerTask? = nil
    ) throws -> StartJobRequest {
        databaseURL = paths.database
        let workspace = paths.workspace(for: jobID)
        workspaceURL = workspace
        resultDirectoryURL = MediaSidecarStore.existingResultsDirectoryURL(for: mediaURL)
            ?? MediaSidecarStore.directoryURL(for: mediaURL)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let bookmark = try? mediaURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        return StartJobRequest(
            jobID: jobID,
            mediaURL: mediaURL,
            securityScopedBookmark: bookmark,
            options: options,
            databaseURL: paths.database,
            workspaceURL: workspace,
            retryChunkIndices: retryChunkIndices,
            speakerTask: speakerTask,
            speechWorkers: options.synthesizeSpeech ? DubbingServer.workers() : [],
            dubbingFolderURL: DubbingFolder.destination(for: mediaURL),
            sttWorkers: place(.stt) == .remote ? RemoteWorkerPool.shared.aiWorkers(for: .stt) : nil,
            translationWorkers: place(.translation) == .remote ? RemoteWorkerPool.shared.aiWorkers(for: .translation) : nil
        )
    }

    private func applyProcessingOptions(_ options: ProcessingOptions) {
        processingChunkDuration = options.chunkDuration
        sourceLanguage = options.sourceLanguage ?? ""
        targetLanguages = options.targetLanguages.isEmpty ? ["ko"] : options.targetLanguages
        if !targetLanguages.contains(selectedLanguage) {
            selectedLanguage = targetLanguages[0]
        }
        if options.effectiveSTTEngine == .whisperKit {
            sttModel = options.sttModel
        }
        if let dgModel = options.deepgramModel, !dgModel.isEmpty {
            deepgramModel = dgModel
        }
        if let engine = options.translationEngine { translationEngine = engine }
        applyRestoredTranslationModel(options.translationModel)
        synthesizeSpeech = options.synthesizeSpeech
        if let voice = options.speechVoice { speechVoice = voice }
        qualityMode = options.qualityMode ?? .fast
        glossaryText = (options.glossary ?? []).map { "\($0.source)=\($0.target)" }.joined(separator: "\n")
        continuousImprovement = options.continuousImprovement ?? false
        maximumRefinementPasses = max(1, options.maximumRefinementPasses ?? 3)
    }

    private func stableJobKey(for url: URL) -> String {
        let engineModelKey: String = switch sttEngine {
        case .whisperKit: sttModel
        case .managedWhisper: "managed-whisper:\(ManagedRuntimeManager.shared.selectedSTT)"
        case .appleSpeech: "apple-speech"
        case .cohere: CohereSTTModel.id
        case .deepgram: "deepgram:\(deepgramModel)"
        }
        let identity = [url.path, engineModelKey, sourceLanguage, "speaker-diarization-v1", "speech-timing-v2"].joined(separator: "|")
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return "VideoLingo.job.\(digest)"
    }

    private func store(at url: URL) throws -> JobStore {
        if let persistentStore { return persistentStore }
        let created = try JobStore(url: url)
        persistentStore = created
        return created
    }
}
