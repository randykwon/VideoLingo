import Foundation

/// 영상 편집 프로젝트의 최상위 비파괴(Non-destructive) 데이터 모델입니다.
/// 원본 영상은 변경하지 않고 클립 구간·자막 트랙·스타일·내보내기 설정을 JSON으로 저장합니다.
public struct VideoEditProject: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var title: String
    public var clips: [VideoClipSegment]
    public var sourceMarks: [SourceMark] = []
    /// Phase A: 프로젝트에 등록된 멀티 영상/이미지 미디어 빈 목록입니다.
    public var mediaBin: [MediaBinAsset]
    /// Phase B: 메인 비디오(V1) 위에 얹히는 V2 오버레이(B-Roll · PiP · 분할 화면) 클립 목록입니다.
    public var overlayClips: [VideoOverlayClip]
    /// Phase C: 2~4대 카메라 멀티캠 자동 동기화 및 스위칭 세션입니다.
    public var multicamSession: MulticamSession?
    /// Phase A: 편집 프리뷰에서 720p 경량 프록시 파일이 있을 경우 우선 사용할지 여부 (내보내기는 항상 원본 사용).
    public var useProxiesForPreview: Bool
    public var subtitleTracks: [EditableSubtitleTrack]
    public var audioTracks: [AudioBGMTrack]
    public var mixTracks: [AudioBGMTrack] {
        let solo = audioTracks.filter { $0.isSolo == true }
        return [bgmTrack].compactMap { $0 } + (solo.isEmpty ? audioTracks : solo)
    }
    public var videoLayers: [VideoOverlayClip] {
        overlayClips.sorted {
            if $0.layerOrder != $1.layerOrder { return $0.layerOrder < $1.layerOrder }
            return $0.timelineStart < $1.timelineStart
        }
    }

    /// 아래에서 위로 쌓이는 추가 영상 트랙(V2, V3…)입니다.
    public var videoLanes: [TimelineLane<VideoOverlayClip>] { EditTimelineEngine.lanes(videoLayers) }
    /// 추가 오디오 트랙(A2, A3…)입니다.
    public var audioLanes: [TimelineLane<AudioBGMTrack>] { EditTimelineEngine.lanes(audioTracks) }

    public var bgmTrack: AudioBGMTrack?
    /// 기능 #1: 번역 자막 기반 AI 다국어 더빙 오디오 트랙입니다.
    public var dubbingTrack: AudioDubbingTrack?
    /// 화자별 목소리와 원본 소리 크기입니다. 더빙 음성은 `audioTracks`의 클립입니다.
    public var dubbing: DubbingSettings?
    /// 기능 #3: Apple Vision 기반 얼굴·화면 개인정보 프라이버시 블러/모자이크 설정입니다.
    public var privacyBlur: PrivacyBlurConfig
    public var colorEffect: VideoEditColorEffect
    public var aspectPreset: VideoEditAspectPreset
    /// 9:16 또는 1:1 크롭 시 가로 기준점 (0.0 왼쪽 ~ 0.5 중앙 ~ 1.0 오른쪽).
    public var cropFocusX: Double
    public var resolutionPreset: VideoEditResolutionPreset
    public var exportOptions: VideoEditExportOptions
    /// 보강 B: 움직이는 인물을 실시간 추적하는 동적 리프레임 트랙.
    public var dynamicReframe: DynamicReframeTrack?
    /// 보강 B: 움직이는 물체에 부착된 추적 자막·스티커·이미지 목록.
    public var graphicLayers: [GraphicLayer] = []
    public var trackedAttachments: [MotionTrackedAttachment] = []
    /// 원본을 샷 카드로 나눈 색인(단계별 AI 편집·화면 설명). 없으면 nil.
    public var footageIndex: FootageIndex?
    /// 크기·방향이 다른 영상을 한 화면에 맞추는 방법(여러 영상 합치기).
    public var mixedSourceFit: MixedSourceFit = .blurFill
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String = "새 편집 프로젝트",
        clips: [VideoClipSegment] = [],
        mediaBin: [MediaBinAsset] = [],
        overlayClips: [VideoOverlayClip] = [],
        multicamSession: MulticamSession? = nil,
        useProxiesForPreview: Bool = true,
        subtitleTracks: [EditableSubtitleTrack] = [],
        audioTracks: [AudioBGMTrack] = [],
        bgmTrack: AudioBGMTrack? = nil,
        dubbingTrack: AudioDubbingTrack? = nil,
        privacyBlur: PrivacyBlurConfig = PrivacyBlurConfig(),
        colorEffect: VideoEditColorEffect = VideoEditColorEffect(),
        aspectPreset: VideoEditAspectPreset = .original,
        cropFocusX: Double = 0.5,
        resolutionPreset: VideoEditResolutionPreset = .original,
        exportOptions: VideoEditExportOptions = VideoEditExportOptions(),
        footageIndex: FootageIndex? = nil,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.title = title
        self.clips = clips
        self.mediaBin = mediaBin
        self.overlayClips = overlayClips
        self.multicamSession = multicamSession
        self.useProxiesForPreview = useProxiesForPreview
        self.subtitleTracks = subtitleTracks
        self.audioTracks = audioTracks
        self.bgmTrack = bgmTrack
        self.dubbingTrack = dubbingTrack
        self.privacyBlur = privacyBlur
        self.colorEffect = colorEffect
        self.aspectPreset = aspectPreset
        self.cropFocusX = min(1, max(0, cropFocusX.isFinite ? cropFocusX : 0.5))
        self.resolutionPreset = resolutionPreset
        self.exportOptions = exportOptions
        self.footageIndex = footageIndex
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, clips, sourceMarks, mediaBin, overlayClips, multicamSession, useProxiesForPreview, subtitleTracks, audioTracks, bgmTrack, dubbingTrack, dubbing, privacyBlur, colorEffect, aspectPreset, cropFocusX, resolutionPreset, exportOptions, dynamicReframe, graphicLayers, trackedAttachments, footageIndex, mixedSourceFit, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "새 편집 프로젝트"
        clips = try c.decodeIfPresent([VideoClipSegment].self, forKey: .clips) ?? []
        sourceMarks = try c.decodeIfPresent([SourceMark].self, forKey: .sourceMarks) ?? []
        mediaBin = try c.decodeIfPresent([MediaBinAsset].self, forKey: .mediaBin) ?? []
        overlayClips = try c.decodeIfPresent([VideoOverlayClip].self, forKey: .overlayClips) ?? []
        multicamSession = try c.decodeIfPresent(MulticamSession.self, forKey: .multicamSession)
        useProxiesForPreview = try c.decodeIfPresent(Bool.self, forKey: .useProxiesForPreview) ?? true
        subtitleTracks = try c.decodeIfPresent([EditableSubtitleTrack].self, forKey: .subtitleTracks) ?? []
        audioTracks = try c.decodeIfPresent([AudioBGMTrack].self, forKey: .audioTracks) ?? []
        bgmTrack = try c.decodeIfPresent(AudioBGMTrack.self, forKey: .bgmTrack)
        dubbingTrack = try c.decodeIfPresent(AudioDubbingTrack.self, forKey: .dubbingTrack)
        dubbing = try? c.decodeIfPresent(DubbingSettings.self, forKey: .dubbing)
        privacyBlur = try c.decodeIfPresent(PrivacyBlurConfig.self, forKey: .privacyBlur) ?? PrivacyBlurConfig()
        colorEffect = try c.decodeIfPresent(VideoEditColorEffect.self, forKey: .colorEffect) ?? VideoEditColorEffect()
        aspectPreset = try c.decodeIfPresent(VideoEditAspectPreset.self, forKey: .aspectPreset) ?? .original
        let rawFocus = try c.decodeIfPresent(Double.self, forKey: .cropFocusX) ?? 0.5
        cropFocusX = min(1, max(0, rawFocus.isFinite ? rawFocus : 0.5))
        resolutionPreset = try c.decodeIfPresent(VideoEditResolutionPreset.self, forKey: .resolutionPreset) ?? .original
        exportOptions = try c.decodeIfPresent(VideoEditExportOptions.self, forKey: .exportOptions) ?? VideoEditExportOptions()
        dynamicReframe = try c.decodeIfPresent(DynamicReframeTrack.self, forKey: .dynamicReframe)
        graphicLayers = try c.decodeIfPresent([GraphicLayer].self, forKey: .graphicLayers) ?? []
        trackedAttachments = try c.decodeIfPresent([MotionTrackedAttachment].self, forKey: .trackedAttachments) ?? []
        footageIndex = try? c.decodeIfPresent(FootageIndex.self, forKey: .footageIndex)
        mixedSourceFit = (try? c.decodeIfPresent(MixedSourceFit.self, forKey: .mixedSourceFit)) ?? .blurFill
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .now
    }

    public var totalDuration: TimeInterval {
        clips.reduce(0) { $0 + $1.effectiveDuration }
    }

    /// 현재 편집 프로젝트의 총 표시 자막 수입니다.
    public var totalCueCount: Int {
        subtitleTracks.reduce(0) { $0 + $1.cues.count }
    }

    /// 프레임 재인코딩이 필요한 영상 효과(크롭·해상도·색감·프라이버시 블러·V2 오버레이·클립 전환효과·1단계 전문 효과)가 활성화되어 있는지 여부입니다.
    public var hasActiveVideoFilters: Bool {
        aspectPreset != .original
            || resolutionPreset != .original
            || exportOptions.frameRate != .original
            || (colorEffect.isEnabled && !colorEffect.isIdentity)
            || (privacyBlur.isEnabled && !privacyBlur.boxes.isEmpty)
            || (dynamicReframe?.isActive == true)
            || !graphicLayers.isEmpty
            || !trackedAttachments.isEmpty
            || !overlayClips.isEmpty
            || clips.contains { $0.transitionIn.isActive || $0.hasActiveProEffects }
    }
}

// MARK: - 기능 #1: AI 다국어 더빙 오디오 트랙 모델

public struct DubbingSegment: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var sourceCueID: UUID?
    public var audioPath: String
    public var timelineStart: TimeInterval
    public var duration: TimeInterval
    public var text: String

    public init(
        id: UUID = UUID(),
        sourceCueID: UUID? = nil,
        audioPath: String,
        timelineStart: TimeInterval,
        duration: TimeInterval,
        text: String
    ) {
        self.id = id
        self.sourceCueID = sourceCueID
        self.audioPath = audioPath
        self.timelineStart = max(0, timelineStart.isFinite ? timelineStart : 0)
        self.duration = max(0.1, duration.isFinite ? duration : 0.5)
        self.text = text
    }

    public var audioURL: URL { URL(fileURLWithPath: audioPath) }
    public var timelineEnd: TimeInterval { timelineStart + duration }
}

public struct AudioDubbingTrack: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var language: String
    public var voiceName: String
    public var volume: Double
    /// 더빙 대사 구간에서 원본 영상 음성을 낮추는 배율 (0.0 음소거 ~ 0.6).
    public var originalAudioDuckingFactor: Double
    public var muteOriginalDuringDub: Bool
    public var isMuted: Bool
    public var segments: [DubbingSegment]

    public init(
        id: UUID = UUID(),
        name: String = "AI 다국어 더빙",
        language: String = "ko",
        voiceName: String = "자동",
        volume: Double = 1.0,
        originalAudioDuckingFactor: Double = 0.15,
        muteOriginalDuringDub: Bool = false,
        isMuted: Bool = false,
        segments: [DubbingSegment] = []
    ) {
        self.id = id
        self.name = name
        self.language = language
        self.voiceName = voiceName
        self.volume = min(1.5, max(0, volume.isFinite ? volume : 1.0))
        self.originalAudioDuckingFactor = min(1.0, max(0, originalAudioDuckingFactor.isFinite ? originalAudioDuckingFactor : 0.15))
        self.muteOriginalDuringDub = muteOriginalDuringDub
        self.isMuted = isMuted
        self.segments = segments.sorted { $0.timelineStart < $1.timelineStart }
    }
}

// MARK: - 기능 #3: Vision 기반 AI 자동 프라이버시 블러/모자이크 추적 모델

public enum PrivacyBlurStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case mosaic
    case gaussianBlur

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mosaic: "픽셀 모자이크"
        case .gaussianBlur: "가우시안 블러"
        }
    }
}

/// 좌상단 원점 기준 정규화(0.0 ~ 1.0) 사각형 영역입니다.
public struct NormalizedPrivacyRect: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        let cx = min(0.98, max(0, x.isFinite ? x : 0))
        let cy = min(0.98, max(0, y.isFinite ? y : 0))
        let cw = min(1.0 - cx, max(0.02, width.isFinite ? width : 0.1))
        let ch = min(1.0 - cy, max(0.02, height.isFinite ? height : 0.1))
        self.x = cx
        self.y = cy
        self.width = cw
        self.height = ch
    }
}

public struct TimedPrivacyBox: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case face
        case text
        case manual
    }

    public var id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var rect: NormalizedPrivacyRect
    public var kind: Kind
    public var label: String

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        rect: NormalizedPrivacyRect,
        kind: Kind = .face,
        label: String = ""
    ) {
        self.id = id
        self.startTime = max(0, startTime.isFinite ? startTime : 0)
        self.endTime = max(self.startTime + 0.1, endTime.isFinite ? endTime : self.startTime + 1.0)
        self.rect = rect
        self.kind = kind
        self.label = label
    }
}

public struct PrivacyBlurConfig: Codable, Sendable, Equatable {
    public var isEnabled: Bool
    public var blurFaces: Bool
    public var blurScreenText: Bool
    /// 켜면 가장 크고 중앙에 있는 대표 화자 1명은 선명하게 유지하고 나머지 행인/배경 얼굴만 가립니다.
    public var excludePrimarySpeaker: Bool
    public var style: PrivacyBlurStyle
    /// 블러/모자이크 강도 (0.2 ~ 1.0, 기본 0.65).
    public var intensity: Double
    public var boxes: [TimedPrivacyBox]

    public init(
        isEnabled: Bool = false,
        blurFaces: Bool = true,
        blurScreenText: Bool = false,
        excludePrimarySpeaker: Bool = true,
        style: PrivacyBlurStyle = .mosaic,
        intensity: Double = 0.65,
        boxes: [TimedPrivacyBox] = []
    ) {
        self.isEnabled = isEnabled
        self.blurFaces = blurFaces
        self.blurScreenText = blurScreenText
        self.excludePrimarySpeaker = excludePrimarySpeaker
        self.style = style
        self.intensity = min(1.0, max(0.2, intensity.isFinite ? intensity : 0.65))
        self.boxes = boxes.sorted { $0.startTime < $1.startTime }
    }
}

/// 타임라인 배치와 별도로 보존하는 원본 음성 구간 및 복원 정보입니다.
public struct AudioSourceRange: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var rate: Double
    public var detachedID: UUID?
    public var originallyMuted: Bool
}

/// 편집 타임라인에 얹는 배경 음악(BGM) 또는 보조 오디오 트랙입니다.
public struct AudioBGMTrack: Codable, Sendable, Equatable, Identifiable {
    /// 기존 프로젝트의 범위 없는 트랙은 원본 전체를 1배속으로 재생합니다.
    /// 보조 오디오 채널끼리만 솔로를 적용합니다. V1과 BGM은 그대로 둡니다.
    public var isSolo: Bool?
    /// 같은 값을 가진 클립은 한 트랙에 나란히 놓입니다. nil이면 이 클립만의 트랙입니다.
    public var laneID: UUID?
    /// 분리한 음성을 원본 영상에 맞춰 편집합니다. 이전 프로젝트는 독립 상태를 유지합니다.
    public var linkedVideoID: UUID?
    public var segment: AudioSourceRange?
    /// 있으면 더빙 한 줄입니다.
    public var dub: DubClipInfo?
    public var sourceStart: Double { segment?.start ?? 0 }
    public var sourceEnd: Double { segment?.end ?? sourceDuration }
    public var playbackRate: Double { min(4, max(0.25, segment?.rate ?? 1)) }
    public var effectiveDuration: Double { max(0, sourceEnd - sourceStart) / playbackRate }
    public var timelineEnd: Double { timelineStart + effectiveDuration }

    public func sourceTime(at time: Double) -> Double? {
        let elapsed = time - timelineStart
        guard elapsed >= 0, effectiveDuration > 0, isLooping || time < timelineEnd else { return nil }
        return sourceStart + elapsed.truncatingRemainder(dividingBy: effectiveDuration) * playbackRate
    }

    public func canCut(at time: Double) -> Bool {
        !isLooping && time - timelineStart >= EditTimelineEngine.minimumClipDuration
            && timelineEnd - time >= EditTimelineEngine.minimumClipDuration
    }

    public var id: UUID
    public var sourcePath: String
    public var displayName: String
    public var sourceDuration: TimeInterval
    /// 타임라인 시작 시각(초).
    public var timelineStart: TimeInterval
    /// BGM 기본 음량 (0.0 ~ 1.5, 기본 0.30).
    public var volume: Double
    public var isMuted: Bool
    /// 영상 끝까지 BGM을 자동 반복할지 여부.
    public var isLooping: Bool
    public var fadeInDuration: TimeInterval
    public var fadeOutDuration: TimeInterval
    /// 자막(대사) 구간에서 BGM 음량을 자동으로 낮추는 오디오 덕킹 여부.
    public var duckDuringSubtitles: Bool
    /// 덕킹 시 BGM 음량 배율 (0.15 ~ 0.85, 기본 0.35).
    public var duckingFactor: Double
    /// 보강 A: 채널별 3밴드 EQ + 하이패스 설정.
    public var channelEQ: AudioChannelEQConfig?

    public init(
        id: UUID = UUID(),
        sourcePath: String,
        displayName: String? = nil,
        sourceDuration: TimeInterval,
        timelineStart: TimeInterval = 0,
        volume: Double = 0.30,
        isMuted: Bool = false,
        isLooping: Bool = true,
        fadeInDuration: TimeInterval = 1.0,
        fadeOutDuration: TimeInterval = 1.5,
        duckDuringSubtitles: Bool = true,
        duckingFactor: Double = 0.35
    ) {
        self.id = id
        self.sourcePath = sourcePath
        self.displayName = displayName ?? URL(fileURLWithPath: sourcePath).lastPathComponent
        self.sourceDuration = max(0.2, sourceDuration.isFinite ? sourceDuration : 0.2)
        self.timelineStart = max(0, timelineStart.isFinite ? timelineStart : 0)
        self.volume = min(1.5, max(0, volume.isFinite ? volume : 0.30))
        self.isMuted = isMuted
        self.isLooping = isLooping
        self.fadeInDuration = max(0, fadeInDuration.isFinite ? fadeInDuration : 1.0)
        self.fadeOutDuration = max(0, fadeOutDuration.isFinite ? fadeOutDuration : 1.5)
        self.duckDuringSubtitles = duckDuringSubtitles
        self.duckingFactor = min(0.85, max(0.15, duckingFactor.isFinite ? duckingFactor : 0.35))
    }

    public var sourceURL: URL {
        URL(fileURLWithPath: sourcePath)
    }
}

/// 편집 프리뷰와 내보내기에 동일하게 적용되는 화면 색감·선명도 효과입니다.
public struct VideoEditColorEffect: Codable, Sendable, Equatable {
    public var isEnabled: Bool
    public var brightness: Double
    public var contrast: Double
    public var saturation: Double
    public var warmth: Double
    public var sharpness: Double
    /// 보강 A: LUT · HSL · 3-Way 컬러 휠 · 5포인트 톤 커브 고급 색상 보정.
    public var advanced: AdvancedColorGradingConfig?

    public init(
        isEnabled: Bool = true,
        brightness: Double = 0,
        contrast: Double = 1,
        saturation: Double = 1,
        warmth: Double = 0,
        sharpness: Double = 0,
        advanced: AdvancedColorGradingConfig? = nil
    ) {
        self.isEnabled = isEnabled
        self.brightness = min(0.3, max(-0.3, brightness.isFinite ? brightness : 0))
        self.contrast = min(1.8, max(0.5, contrast.isFinite ? contrast : 1))
        self.saturation = min(2.0, max(0.0, saturation.isFinite ? saturation : 1))
        self.warmth = min(1.0, max(-1.0, warmth.isFinite ? warmth : 0))
        self.sharpness = min(1.5, max(0.0, sharpness.isFinite ? sharpness : 0))
        self.advanced = advanced
    }

    public var isIdentity: Bool {
        abs(brightness) < 0.001
            && abs(contrast - 1.0) < 0.001
            && abs(saturation - 1.0) < 0.001
            && abs(warmth) < 0.001
            && abs(sharpness) < 0.001
            && (advanced?.isIdentity ?? true)
    }

    public static let vivid = VideoEditColorEffect(contrast: 1.08, saturation: 1.18, sharpness: 0.25)
    public static let warm = VideoEditColorEffect(contrast: 1.03, saturation: 1.06, warmth: 0.35)
    public static let cinema = VideoEditColorEffect(brightness: -0.03, contrast: 1.16, saturation: 0.92, warmth: -0.15)
    public static let monochrome = VideoEditColorEffect(contrast: 1.12, saturation: 0)
}

/// 출력 화면 비율 및 숏폼 크롭 프리셋입니다.
public enum VideoEditAspectPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case original
    case landscape16x9
    case shortForm9x16
    case square1x1

    public var id: Self { self }

    public var title: String {
        switch self {
        case .original: "원본 비율"
        case .landscape16x9: "16:9 가로"
        case .shortForm9x16: "9:16 숏폼"
        case .square1x1: "1:1 정사각형"
        }
    }

    public var targetAspectRatio: Double? {
        switch self {
        case .original: nil
        case .landscape16x9: 16.0 / 9.0
        case .shortForm9x16: 9.0 / 16.0
        case .square1x1: 1.0
        }
    }
}

/// 출력 해상도 상한 프리셋입니다.
public enum VideoEditResolutionPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case original
    case p2160
    case p1080
    case p720

    public var id: Self { self }

    public var title: String {
        switch self {
        case .original: "원본 해상도"
        case .p2160: "4K UHD · 2160p"
        case .p1080: "1080p (Full HD)"
        case .p720: "720p (경량)"
        }
    }

    /// 긴 변 기준 최대 픽셀 수(4K → 3840, 1080p → 1920, 720p → 1280).
    public var maxLongEdge: Int? {
        switch self {
        case .original: nil
        case .p2160: 3840
        case .p1080: 1920
        case .p720: 1280
        }
    }
}

/// 화면 비율 크롭 및 리사이즈 결과 기하 정보입니다.
public struct VideoCropGeometry: Sendable, Equatable {
    public let cropX: Double
    public let cropY: Double
    public let cropWidth: Double
    public let cropHeight: Double
    public let outputWidth: Int
    public let outputHeight: Int

    public init(cropX: Double, cropY: Double, cropWidth: Double, cropHeight: Double, outputWidth: Int, outputHeight: Int) {
        self.cropX = cropX
        self.cropY = cropY
        self.cropWidth = cropWidth
        self.cropHeight = cropHeight
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
    }
}

/// 타임라인에 배치된 개별 영상 클립 구간입니다.
public struct VideoClipSegment: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var timelineLabel: String?
    public var detachedAudioID: UUID?
    public var id: UUID
    public var sourcePath: String
    public var displayName: String
    /// 원본 영상의 전체 길이(초). 트림 상한 검증에 사용합니다.
    public var sourceDuration: TimeInterval
    /// 원본 영상 기준 시작 시각(초).
    public var sourceStart: TimeInterval
    /// 원본 영상 기준 종료 시각(초).
    public var sourceEnd: TimeInterval
    /// 재생 배속 (0.25 ~ 4.0, 기본 1.0).
    public var playbackRate: Double
    /// 클립 오디오 볼륨 (0.0 ~ 2.0, 기본 1.0).
    public var volume: Double
    public var isMuted: Bool
    /// 오디오 페이드 인/아웃 길이(초).
    public var fadeInDuration: TimeInterval
    public var fadeOutDuration: TimeInterval
    /// 경계에서 유지할 음량 비율. 기존 프로젝트의 nil은 무음까지 페이드합니다.
    public var fadeInFloor: Double?
    public var fadeOutFloor: Double?
    /// 이 클립으로 진입할 때 적용하는 영상 전환 효과(디졸브·암전·와이프·슬라이드·원형·줌 등).
    public var transitionIn: VideoClipTransition
    /// 자동 컷으로 생긴 시작 경계입니다. 이후 사용자가 바꾼 전환은 일괄 병합에서 보호합니다.
    public var autoCutTransition: VideoClipTransition?
    /// J컷: 이 클립의 소리를 화면보다 먼저(초) 들려줍니다. 앞 클립 소리와 크로스페이드합니다.
    public var audioLeadIn: TimeInterval = 0
    /// L컷: 이 클립의 소리를 화면이 바뀐 뒤에도(초) 이어서 들려줍니다.
    public var audioTailOut: TimeInterval = 0
    /// 점프컷을 가리는 확대(펀치인) 배율. nil이면 원래 크기입니다.
    public var punchInScale: Double?
    /// 1단계 전문 편집: 키프레임 애니메이션(확대·이동·회전·투명도) 목록입니다.
    public var keyframes: [ClipTransformKeyframe] = []
    /// 1단계 전문 편집: 속도 곡선(Speed Ramp) 설정입니다.
    public var speedCurve: SpeedCurveConfig?
    /// 1단계 전문 편집: 클립 마스크 설정입니다.
    public var mask: ClipMaskConfig?
    /// 1단계 전문 편집: 클립 블렌딩 모드입니다.
    public var blendMode: ClipBlendMode = .normal
    /// 1단계 전문 편집: 역재생 여부입니다.
    public var isReversed: Bool = false
    /// 1단계 전문 편집: 정지 화면(프리즈 프레임) 클립 설정입니다.
    public var freezeFrame: FreezeFrameConfig?
    /// 1단계 전문 편집: 흔들림 보정(안정화) 설정입니다.
    public var stabilization: VideoStabilizationConfig?

    /// 1단계 전문 수동 편집 효과 중 하나라도 활성화되어 있는지 여부입니다.
    public var hasActiveProEffects: Bool {
        !keyframes.isEmpty
            || (speedCurve?.isActive == true)
            || (mask?.isActive == true)
            || blendMode != .normal
            || isReversed
            || freezeFrame != nil
            || (stabilization?.isActive == true)
    }

    /// 방송 마감에서 J/L컷·크로스페이드를 쓸 수 있는 원본 여유(초)입니다.
    public var headHandle: TimeInterval { max(0, sourceStart) }
    public var tailHandle: TimeInterval { max(0, sourceDuration - sourceEnd) }

    public init(
        id: UUID = UUID(),
        sourcePath: String,
        displayName: String? = nil,
        sourceDuration: TimeInterval,
        sourceStart: TimeInterval = 0,
        sourceEnd: TimeInterval? = nil,
        playbackRate: Double = 1.0,
        volume: Double = 1.0,
        isMuted: Bool = false,
        fadeInDuration: TimeInterval = 0,
        fadeOutDuration: TimeInterval = 0,
        transitionIn: VideoClipTransition = VideoClipTransition()
    ) {
        let safeSourceDuration = max(0.1, sourceDuration.isFinite ? sourceDuration : 0.1)
        let clampedStart = min(max(0, sourceStart.isFinite ? sourceStart : 0), max(0, safeSourceDuration - 0.1))
        let rawEnd = sourceEnd ?? safeSourceDuration
        let clampedEnd = min(safeSourceDuration, max(clampedStart + 0.1, rawEnd.isFinite ? rawEnd : safeSourceDuration))
        self.id = id
        self.sourcePath = sourcePath
        self.displayName = displayName ?? URL(fileURLWithPath: sourcePath).lastPathComponent
        self.sourceDuration = safeSourceDuration
        self.sourceStart = clampedStart
        self.sourceEnd = clampedEnd
        self.playbackRate = min(4.0, max(0.25, playbackRate.isFinite ? playbackRate : 1.0))
        self.volume = min(2.0, max(0.0, volume.isFinite ? volume : 1.0))
        self.isMuted = isMuted
        self.fadeInDuration = max(0, fadeInDuration.isFinite ? fadeInDuration : 0)
        self.fadeOutDuration = max(0, fadeOutDuration.isFinite ? fadeOutDuration : 0)
        self.transitionIn = transitionIn
    }

    private enum CodingKeys: String, CodingKey {
        case id, timelineLabel, detachedAudioID, sourcePath, displayName, sourceDuration, sourceStart, sourceEnd, playbackRate, volume, isMuted, fadeInDuration, fadeOutDuration, transitionIn
        case audioLeadIn, audioTailOut, punchInScale, fadeInFloor, fadeOutFloor, autoCutTransition
        case keyframes, speedCurve, mask, blendMode, isReversed, freezeFrame, stabilization
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let sourcePath = try c.decode(String.self, forKey: .sourcePath)
        let displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        let sourceDuration = try c.decodeIfPresent(TimeInterval.self, forKey: .sourceDuration) ?? 1.0
        let sourceStart = try c.decodeIfPresent(TimeInterval.self, forKey: .sourceStart) ?? 0
        let sourceEnd = try c.decodeIfPresent(TimeInterval.self, forKey: .sourceEnd)
        let playbackRate = try c.decodeIfPresent(Double.self, forKey: .playbackRate) ?? 1.0
        let volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1.0
        let isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        let fadeInDuration = try c.decodeIfPresent(TimeInterval.self, forKey: .fadeInDuration) ?? 0
        let fadeOutDuration = try c.decodeIfPresent(TimeInterval.self, forKey: .fadeOutDuration) ?? 0
        let transitionIn = try c.decodeIfPresent(VideoClipTransition.self, forKey: .transitionIn) ?? VideoClipTransition()
        self.init(
            id: id,
            sourcePath: sourcePath,
            displayName: displayName,
            sourceDuration: sourceDuration,
            sourceStart: sourceStart,
            sourceEnd: sourceEnd,
            playbackRate: playbackRate,
            volume: volume,
            isMuted: isMuted,
            fadeInDuration: fadeInDuration,
            fadeOutDuration: fadeOutDuration,
            transitionIn: transitionIn
        )
        timelineLabel = try c.decodeIfPresent(String.self,forKey:.timelineLabel)
        detachedAudioID = try c.decodeIfPresent(UUID.self, forKey: .detachedAudioID)
        autoCutTransition = try c.decodeIfPresent(VideoClipTransition.self, forKey: .autoCutTransition)
        fadeInFloor = try c.decodeIfPresent(Double.self, forKey: .fadeInFloor)
        fadeOutFloor = try c.decodeIfPresent(Double.self, forKey: .fadeOutFloor)
        audioLeadIn = try c.decodeIfPresent(TimeInterval.self, forKey: .audioLeadIn) ?? 0
        audioTailOut = try c.decodeIfPresent(TimeInterval.self, forKey: .audioTailOut) ?? 0
        punchInScale = try c.decodeIfPresent(Double.self, forKey: .punchInScale)
        keyframes = try c.decodeIfPresent([ClipTransformKeyframe].self, forKey: .keyframes) ?? []
        speedCurve = try c.decodeIfPresent(SpeedCurveConfig.self, forKey: .speedCurve)
        mask = try c.decodeIfPresent(ClipMaskConfig.self, forKey: .mask)
        blendMode = try c.decodeIfPresent(ClipBlendMode.self, forKey: .blendMode) ?? .normal
        isReversed = try c.decodeIfPresent(Bool.self, forKey: .isReversed) ?? false
        freezeFrame = try c.decodeIfPresent(FreezeFrameConfig.self, forKey: .freezeFrame)
        stabilization = try c.decodeIfPresent(VideoStabilizationConfig.self, forKey: .stabilization)
    }

    public var sourceURL: URL {
        URL(fileURLWithPath: sourcePath)
    }

    /// 원본 기준 구간 길이(초).
    public var trimmedSourceDuration: TimeInterval {
        max(0.05, sourceEnd - sourceStart)
    }

    /// 배속·속도 곡선·프리즈 프레임이 반영된 타임라인 상의 실제 재생 길이(초).
    public var effectiveDuration: TimeInterval {
        if let freeze = freezeFrame {
            return freeze.duration
        }
        if let curve = speedCurve, curve.isActive {
            return curve.effectiveDuration(for: trimmedSourceDuration)
        }
        return trimmedSourceDuration / max(0.25, playbackRate)
    }
}

/// 편집 가능한 자막 트랙(번역 자막, 원문 자막, 사용자 추가 캡션 등)입니다.
public struct EditableSubtitleTrack: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var language: String
    public var isVisible: Bool
    public var style: SubtitleRenderStyle
    public var cues: [EditableSubtitleCue]

    public init(
        id: UUID = UUID(),
        name: String = "자막 트랙 1",
        language: String = "ko",
        isVisible: Bool = true,
        style: SubtitleRenderStyle = SubtitleRenderStyle(),
        cues: [EditableSubtitleCue] = []
    ) {
        self.id = id
        self.name = name
        self.language = language
        self.isVisible = isVisible
        self.style = style
        self.cues = cues.sorted { lhs, rhs in
            if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
            return lhs.endTime < rhs.endTime
        }
    }
}

/// 타임라인 상의 개별 자막 항목입니다.
public struct EditableSubtitleCue: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var text: String
    public var speaker: String?
    /// 숏폼 다이내믹 자막에서 강조(볼드·하이라이트 컬러)할 핵심 키워드 목록입니다.
    public var highlightedKeywords: [String]
    /// 2분할 화면에서 자막을 놓을 쪽. nil이면 화면 가운데입니다.
    public var wordStarts: [Double]?
    public var ink: GraphicInk?
    public var zone: SubtitleZone?
    /// 음성 인식이 알려 준 낱말 시각. 긴 자막을 나눌 때만 쓰고 화면에는 보이지 않습니다.
    public var speech: CueSpeech?

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        text: String,
        speaker: String? = nil,
        highlightedKeywords: [String] = []
    ) {
        let safeStart = max(0, startTime.isFinite ? startTime : 0)
        let safeEnd = max(safeStart + 0.1, endTime.isFinite ? endTime : safeStart + 2.0)
        self.id = id
        self.startTime = safeStart
        self.endTime = safeEnd
        self.text = text
        self.speaker = speaker
        self.highlightedKeywords = highlightedKeywords
    }

    private enum CodingKeys: String, CodingKey {
        case id, startTime, endTime, text, speaker, highlightedKeywords, zone, wordStarts, ink, speech
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let rawStart = try c.decodeIfPresent(TimeInterval.self, forKey: .startTime) ?? 0
        let rawEnd = try c.decodeIfPresent(TimeInterval.self, forKey: .endTime) ?? (rawStart + 2.0)
        startTime = max(0, rawStart.isFinite ? rawStart : 0)
        endTime = max(startTime + 0.1, rawEnd.isFinite ? rawEnd : startTime + 2.0)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        speaker = try c.decodeIfPresent(String.self, forKey: .speaker)
        highlightedKeywords = try c.decodeIfPresent([String].self, forKey: .highlightedKeywords) ?? []
        wordStarts = try c.decodeIfPresent([Double].self, forKey: .wordStarts)
        ink = try c.decodeIfPresent(GraphicInk.self, forKey: .ink)
        zone = try c.decodeIfPresent(SubtitleZone.self, forKey: .zone)
        speech = try? c.decodeIfPresent(CueSpeech.self, forKey: .speech)
    }

    public var duration: TimeInterval {
        max(0.1, endTime - startTime)
    }
}

/// 프리뷰 오버레이와 번인/ASS 내보내기에 공통으로 사용하는 자막 렌더링 스타일입니다.
public struct SubtitleRenderStyle: Codable, Sendable, Equatable, Hashable {
    public var fontName: String
    /// 기준 1080p 화면 대비 논리 폰트 크기(pt, 12~64).
    public var fontSize: Double
    public var isBold: Bool
    public var isItalic: Bool
    /// "#RRGGBB" 형식의 글자 색상.
    public var textColorHex: String
    /// "#RRGGBB" 형식의 외곽선 색상.
    public var outlineColorHex: String
    public var outlineWidth: Double
    /// "#RRGGBB" 형식의 배경 박스 색상.
    public var backgroundColorHex: String
    /// 배경 박스 불투명도 (0.0 ~ 1.0).
    public var backgroundOpacity: Double
    /// 세로 위치 (0.08 상단 ~ 0.94 하단, 기본 0.88).
    public var positionY: Double
    /// 자막 등장·진행 애니메이션 효과.
    public var animation: SubtitleAnimationEffect
    /// 애니메이션 전환 속도(초, 0.08 ~ 1.0, 기본 0.25).
    public var animationDuration: Double
    /// 자막 외형·장식 비주얼 스타일 효과.
    public var visualEffect: SubtitleVisualEffect
    /// 노래방 단어 강조 · 네온 글로우 · 방송 바 포인트에 쓰이는 강조 색상("#RRGGBB").
    public var accentColorHex: String
    /// 그림자 강도 (0.0 ~ 1.0, 기본 0.65).
    public var shadowIntensity: Double
    /// 글자 자간(pt, -1.0 ~ 6.0, 기본 0.0).
    public var letterSpacing: Double
    /// 배경 박스 모서리 둥글기(pt, 0 ~ 28, 기본 8).
    public var cornerRadius: Double

    public init(
        fontName: String = "Apple SD Gothic Neo",
        fontSize: Double = 24,
        isBold: Bool = true,
        isItalic: Bool = false,
        textColorHex: String = "#FFFFFF",
        outlineColorHex: String = "#000000",
        outlineWidth: Double = 1.5,
        backgroundColorHex: String = "#000000",
        backgroundOpacity: Double = 0.55,
        positionY: Double = 0.88,
        animation: SubtitleAnimationEffect = .none,
        animationDuration: Double = 0.25,
        visualEffect: SubtitleVisualEffect = .classic,
        accentColorHex: String = "#FFD60A",
        shadowIntensity: Double = 0.65,
        letterSpacing: Double = 0.0,
        cornerRadius: Double = 8.0
    ) {
        self.fontName = fontName
        self.fontSize = min(64, max(12, fontSize.isFinite ? fontSize : 24))
        self.isBold = isBold
        self.isItalic = isItalic
        self.textColorHex = textColorHex
        self.outlineColorHex = outlineColorHex
        self.outlineWidth = min(6, max(0, outlineWidth.isFinite ? outlineWidth : 1.5))
        self.backgroundColorHex = backgroundColorHex
        self.backgroundOpacity = min(1, max(0, backgroundOpacity.isFinite ? backgroundOpacity : 0.55))
        self.positionY = min(0.95, max(0.08, positionY.isFinite ? positionY : 0.88))
        self.animation = animation
        self.animationDuration = min(1.0, max(0.08, animationDuration.isFinite ? animationDuration : 0.25))
        self.visualEffect = visualEffect
        self.accentColorHex = accentColorHex
        self.shadowIntensity = min(1.0, max(0.0, shadowIntensity.isFinite ? shadowIntensity : 0.65))
        self.letterSpacing = min(6.0, max(-1.0, letterSpacing.isFinite ? letterSpacing : 0.0))
        self.cornerRadius = min(28.0, max(0.0, cornerRadius.isFinite ? cornerRadius : 8.0))
    }

    private enum CodingKeys: String, CodingKey {
        case fontName, fontSize, isBold, isItalic, textColorHex, outlineColorHex, outlineWidth,
             backgroundColorHex, backgroundOpacity, positionY,
             animation, animationDuration, visualEffect, accentColorHex, shadowIntensity, letterSpacing, cornerRadius
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fName = try c.decodeIfPresent(String.self, forKey: .fontName) ?? "Apple SD Gothic Neo"
        let fSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 24
        let bold = try c.decodeIfPresent(Bool.self, forKey: .isBold) ?? true
        let italic = try c.decodeIfPresent(Bool.self, forKey: .isItalic) ?? false
        let textHex = try c.decodeIfPresent(String.self, forKey: .textColorHex) ?? "#FFFFFF"
        let outHex = try c.decodeIfPresent(String.self, forKey: .outlineColorHex) ?? "#000000"
        let outW = try c.decodeIfPresent(Double.self, forKey: .outlineWidth) ?? 1.5
        let bgHex = try c.decodeIfPresent(String.self, forKey: .backgroundColorHex) ?? "#000000"
        let bgOp = try c.decodeIfPresent(Double.self, forKey: .backgroundOpacity) ?? 0.55
        let posY = try c.decodeIfPresent(Double.self, forKey: .positionY) ?? 0.88
        let anim = try c.decodeIfPresent(SubtitleAnimationEffect.self, forKey: .animation) ?? .none
        let animDur = try c.decodeIfPresent(Double.self, forKey: .animationDuration) ?? 0.25
        let vis = try c.decodeIfPresent(SubtitleVisualEffect.self, forKey: .visualEffect) ?? .classic
        let accent = try c.decodeIfPresent(String.self, forKey: .accentColorHex) ?? "#FFD60A"
        let shadow = try c.decodeIfPresent(Double.self, forKey: .shadowIntensity) ?? 0.65
        let spacing = try c.decodeIfPresent(Double.self, forKey: .letterSpacing) ?? 0.0
        let radius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 8.0
        self.init(
            fontName: fName,
            fontSize: fSize,
            isBold: bold,
            isItalic: italic,
            textColorHex: textHex,
            outlineColorHex: outHex,
            outlineWidth: outW,
            backgroundColorHex: bgHex,
            backgroundOpacity: bgOp,
            positionY: posY,
            animation: anim,
            animationDuration: animDur,
            visualEffect: vis,
            accentColorHex: accent,
            shadowIntensity: shadow,
            letterSpacing: spacing,
            cornerRadius: radius
        )
    }

    /// 원문 보조 자막용 기본 스타일입니다.
    public static var secondaryOriginal: SubtitleRenderStyle {
        SubtitleRenderStyle(
            fontSize: 18,
            isBold: false,
            isItalic: true,
            textColorHex: "#E5E5EA",
            outlineWidth: 1.0,
            backgroundOpacity: 0.45,
            positionY: 0.93
        )
    }

    public static func parseHexRGB(_ hex: String) -> (r: UInt8, g: UInt8, b: UInt8) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return (255, 255, 255)
        }
        let r = UInt8((value >> 16) & 0xFF)
        let g = UInt8((value >> 8) & 0xFF)
        let b = UInt8(value & 0xFF)
        return (r, g, b)
    }
}

public enum VideoEditExportMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 자막을 영상 프레임에 영구 합성(하드섭)하여 MP4로 내보냅니다.
    case burnInMP4
    /// 플레이어에서 켜고 끌 수 있는 소프트 자막 트랙(mov_text) + SRT와 함께 MP4로 내보냅니다.
    case softSubtitleMP4
    /// 필터/재인코딩 없이 빠른 무손실 컷·병합 MP4로 내보냅니다(단일/동일 코덱 클립).
    case losslessCopyMP4
    /// 편집한 자막 트랙만 SRT / WebVTT / ASS 파일로 내보냅니다.
    case subtitleOnly

    public var id: Self { self }

    public var title: String {
        switch self {
        case .burnInMP4: "자막 입힌 MP4 (하드섭)"
        case .softSubtitleMP4: "소프트 자막 MP4 (켜기/끄기)"
        case .losslessCopyMP4: "빠른 무손실 컷 MP4"
        case .subtitleOnly: "자막 파일만 내보내기"
        }
    }
}

public enum VideoEditCodec: String, Codable, Sendable, CaseIterable, Identifiable {
    case h264
    case hevc
    case av1
    case vp9

    public var requiresFFmpeg: Bool { self == .av1 || self == .vp9 }

    public var id: Self { self }

    public var title: String {
        switch self {
        case .h264: "H.264 (호환성 우선)"
        case .av1: "AV1 (FFmpeg · libsvtav1)"
        case .vp9: "VP9 (FFmpeg · libvpx-vp9)"
        case .hevc: "HEVC / H.265 (고효율)"
        }
    }
}

public enum VideoEditSubtitleFileFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case srt
    case vtt
    case ass

    public var id: Self { self }

    public var fileExtension: String { rawValue }
    public var title: String { rawValue.uppercased() }
}

/// 최종 믹스용 EQ. 적용하지 않은 프로젝트는 필터 없이 기존 내보내기 경로를 사용합니다.
public struct MasterAudioEffects: Codable, Sendable, Equatable {
    public static let frequencies = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    public var bands = [Double](repeating: 0, count: frequencies.count)
    public var gain = 0.0
    public var highPass = false
    public var noiseReduction = false
    public var compressor = false
    public var echo = false
    public var limiter = false

    public init() {}

    public enum Preset: String, CaseIterable, Sendable {
        case flat = "초기화"
        case voice = "대사 선명하게"
        case podcast = "팟캐스트"
        case bass = "저음 강조"
        case music = "음악"
        case warm = "따뜻한 음색"
    }

    public init(_ preset: Preset) {
        self.init()
        switch preset {
        case .flat: return
        case .voice:
            bands = [-5,-4,-2,-2,-1,1,3,3,1,0]
            highPass = true
        case .podcast:
            bands = [-6,-4,1,-2,-1,1,2,2,-1,-2]
            highPass = true
            noiseReduction = true
            compressor = true
        case .bass: bands = [4,5,4,2,0,0,0,0,0,0]
        case .music: bands = [2,3,2,0,-1,-1,0,2,3,2]
        case .warm: bands = [0,1,3,2,1,0,-1,-1,-2,-2]
        }
        limiter = true
    }

    public var filters: [String] {
        func db(_ value: Double) -> Double { value.isFinite ? min(12, max(-12, value)) : 0 }
        var result: [String] = []
        if highPass { result.append("highpass=f=80") }
        if noiseReduction { result.append("afftdn=nr=10:nf=-40") }
        for (hz, level) in zip(Self.frequencies, bands) where db(level) != 0 {
            result.append("equalizer=f=\(hz):t=o:w=1:g=\(db(level))")
        }
        if compressor { result.append("acompressor=threshold=0.125:ratio=3:attack=10:release=160:makeup=1.5") }
        if echo { result.append("aecho=0.85:0.9:95|190:0.22|0.12") }
        if db(gain) != 0 { result.append("volume=\(db(gain))dB") }
        if limiter { result.append("alimiter=limit=0.891:level=false:latency=true") }
        return result.isEmpty ? [] : ["aresample=48000"] + result
    }
}

public struct VideoEditExportOptions: Codable, Sendable, Equatable {
    public var mode: VideoEditExportMode
    public var codec: VideoEditCodec
    public var subtitleFileFormat: VideoEditSubtitleFileFormat
    public var alsoSaveSRTSidecar: Bool
    public var masterAudio = MasterAudioEffects()
    /// 보강 A: AI 대사 복원 · 노이즈 제거 · 잔향 제거 설정.
    public var voiceEnhancement = VoiceEnhancementConfig()
    /// 보강 A: 명시적 출력 프레임레이트 설정 (원본/24/30/60fps).
    public var frameRate: VideoEditFrameRatePreset = .original
    public var masterFilters: [String] {
        voiceEnhancement.ffmpegAudioFilters()
            + masterAudio.filters
            + (normalizeLoudness ? ["loudnorm=I=-16:TP=-1.5:LRA=11"] : [])
    }
    /// EQ와 음향 효과 뒤에 -16 LUFS 라우드니스 정규화를 적용합니다.
    public var normalizeLoudness: Bool
    /// 방송 납품 마스터(음량 규격·합법 색 범위·프레임레이트·QC·편집 목록)입니다.
    public var broadcast: BroadcastDeliveryOptions = BroadcastDeliveryOptions()

    public init(
        mode: VideoEditExportMode = .burnInMP4,
        codec: VideoEditCodec = .h264,
        subtitleFileFormat: VideoEditSubtitleFileFormat = .srt,
        alsoSaveSRTSidecar: Bool = true,
        normalizeLoudness: Bool = false,
        frameRate: VideoEditFrameRatePreset = .original,
        voiceEnhancement: VoiceEnhancementConfig = VoiceEnhancementConfig()
    ) {
        self.mode = mode
        self.codec = codec
        self.subtitleFileFormat = subtitleFileFormat
        self.alsoSaveSRTSidecar = alsoSaveSRTSidecar
        self.normalizeLoudness = normalizeLoudness
        self.frameRate = frameRate
        self.voiceEnhancement = voiceEnhancement
    }

    private enum CodingKeys: String, CodingKey {
        case mode, codec, subtitleFileFormat, alsoSaveSRTSidecar, normalizeLoudness, broadcast, masterAudio, voiceEnhancement, frameRate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(VideoEditExportMode.self, forKey: .mode) ?? .burnInMP4
        codec = try c.decodeIfPresent(VideoEditCodec.self, forKey: .codec) ?? .h264
        subtitleFileFormat = try c.decodeIfPresent(VideoEditSubtitleFileFormat.self, forKey: .subtitleFileFormat) ?? .srt
        alsoSaveSRTSidecar = try c.decodeIfPresent(Bool.self, forKey: .alsoSaveSRTSidecar) ?? true
        masterAudio = try c.decodeIfPresent(MasterAudioEffects.self, forKey: .masterAudio) ?? MasterAudioEffects()
        if masterAudio.bands.count != MasterAudioEffects.frequencies.count { masterAudio.bands = MasterAudioEffects().bands }
        voiceEnhancement = try c.decodeIfPresent(VoiceEnhancementConfig.self, forKey: .voiceEnhancement) ?? VoiceEnhancementConfig()
        frameRate = try c.decodeIfPresent(VideoEditFrameRatePreset.self, forKey: .frameRate) ?? .original
        normalizeLoudness = try c.decodeIfPresent(Bool.self, forKey: .normalizeLoudness) ?? false
        broadcast = try c.decodeIfPresent(BroadcastDeliveryOptions.self, forKey: .broadcast) ?? BroadcastDeliveryOptions()
    }
}

/// 타임라인 상의 클립 배치 구간 정보입니다.
public struct TimelineClipPlacement: Sendable, Equatable {
    public let clipIndex: Int
    public let clip: VideoClipSegment
    public let timelineStart: TimeInterval
    public let timelineEnd: TimeInterval

    public init(clipIndex: Int, clip: VideoClipSegment, timelineStart: TimeInterval, timelineEnd: TimeInterval) {
        self.clipIndex = clipIndex
        self.clip = clip
        self.timelineStart = timelineStart
        self.timelineEnd = timelineEnd
    }
}

/// 원본 영상의 시간을 기준으로 저장해 컷 이동·분할·트림과 독립적으로 유지합니다.
public struct SourceMark: Codable, Equatable, Identifiable, Sendable {
    public enum Rating: String, Codable, Sendable, CaseIterable {
        case favorite = "즐겨찾기"
        case rejected = "제외 후보"
        case keyword = "키워드"
    }
    public var id = UUID()
    public let path: String
    public var start: Double
    public var end: Double
    public let rating: Rating
    public let tags: [String]

    public func interval(in p: TimelineClipPlacement) -> Range<Double>? {
        guard p.clip.sourcePath == path else { return nil }
        let a = max(start, p.clip.sourceStart), b = min(end, p.clip.sourceEnd)
        guard b > a else { return nil }
        let t = p.timelineStart + (a - p.clip.sourceStart) / p.clip.playbackRate
        return t..<(t + (b - a) / p.clip.playbackRate)
    }

    /// 선택 부분만 교체하며 양쪽에 남는 기존 표시는 보존합니다.
    public static func updating(_ marks: [Self], in placements: [TimelineClipPlacement],
                                range: Range<Double>?, rating: Rating?, keywords: String) -> [Self] {
        var tags: [String] = []
        for part in keywords.split(whereSeparator: { $0 == "," || $0 == "#" || $0.isNewline }) {
            let tag = String(part.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
            if !tag.isEmpty && !tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                tags.append(tag)
            }
        }
        guard rating != .keyword || !tags.isEmpty else { return marks }
        var result = marks
        for p in placements {
            let a = max(p.timelineStart, range?.lowerBound ?? p.timelineStart)
            let b = min(p.timelineEnd, range?.upperBound ?? p.timelineEnd)
            guard b - a > 0.000001 else { continue }
            let start = p.clip.sourceStart + (a - p.timelineStart) * p.clip.playbackRate
            let end = min(p.clip.sourceEnd, p.clip.sourceStart + (b - p.timelineStart) * p.clip.playbackRate)
            let path = p.clip.sourcePath
            var kept = [Self]()
            for mark in result {
                guard mark.path == path && mark.start < end && mark.end > start else {
                    kept.append(mark)
                    continue
                }
                if mark.start < start - 0.000001 {
                    var left = mark
                    left.end = start
                    kept.append(left)
                }
                if mark.end > end + 0.000001 {
                    var right = mark
                    right.id = UUID()
                    right.start = end
                    kept.append(right)
                }
            }
            if let rating { kept.append(Self(path: path, start: start, end: end, rating: rating, tags: tags)) }
            result = kept
        }
        return result
    }
}
