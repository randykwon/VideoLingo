import AppKit
import AVFoundation
import Foundation
import Observation
import UniformTypeIdentifiers
import VideoLingoCore

/// 편집 모드(`.editing`)의 상태·프리뷰 플레이어·Undo/Redo·자동 저장·내보내기를 총괄하는 뷰모델입니다.
@MainActor
@Observable
final class VideoEditorModel {
    let player = AVPlayer()
    let channelBus = ChannelBus()
    var lockedLanes: Set<EditorFocusedTrack> = []
    /// 미리보기에서 이 영상 트랙만 봅니다(.mainVideo = V1만, .videoOverlay = 그 V트랙만). 저장·내보내기에는 영향이 없습니다.
    var soloVideoTrack: EditorFocusedTrack?
    /// 미리보기를 영상 트랙별 칸으로 나눠 동시에 봅니다(미리보기 전용).
    var showsTrackMonitor = false
    /// 편집 화면을 처음 열 때 기본 레이아웃(멀티보기)을 한 번 적용했는지.
    var didApplyDefaultLayout = false
    var sweepMode = false
    var canvasMode = CanvasTool.off
    var canvasOffset = CGSize.zero
    var canvasScale = 1.0
    var canvasRotation = 0.0
    var selectedGraphicID: UUID?
    var drawingGraphic = false
    var graphicNotice = ""
    var desk = EditWorkspace.basic
    var showInspector = true
    var timelineOnly = false
    var showKeys = false
    let deskMedia = DeskMedia()
    let editChat = EditChat()


    var project = VideoEditProject() {
        didSet {
            if oldValue.id != project.id {
                stopBackgroundAnalysis()
                themeBaseline = nil
                projectSnapshotBeforeThemeAgent = nil
                multimodalReport = nil
                multimodalSuggestions = []
                themedEditVariants = []
                analyzedClips = []
                detectedSceneCuts = []
                sceneCutThumbnails = [:]
                sceneCutStatus = ""
                sceneCutError = nil
                lockedLanes.removeAll()
                extraVideoLaneIDs = [UUID()]
                hoveredVideoRow = nil
                deskMedia.reset()
                personAutoFill.cancel(reset: true)
                faceFinder.reset()
                editChat.reset()
                canvasMode = .off
                sweepMode = false
            }
            if oldValue.id != project.id || oldValue.clips != project.clips {
                skimmer.stop()
                selectionIn = nil
                selectionOut = nil
            }
            if oldValue.clips != project.clips {
                if oldValue.clips.map(\.id) != project.clips.map(\.id) {
                    selectedClipID = project.clips.first(where: { $0.id == clipFocus })?.id
                }
                cachedClipPlacements = EditTimelineEngine.clipPlacements(in: project.clips)
                updatePlayheadClip()
                hasPreviewKeyframes = project.clips.contains { !$0.keyframes.isEmpty }
                hasPreviewTransitions = project.clips.contains { $0.transitionIn.isActive }
                let current = Set(project.clips.map(\.id))
                for id in thumbnailKeys.keys.filter({ !current.contains($0) }) {
                    thumbnailTasks.removeValue(forKey: id)?.cancel()
                    thumbnailKeys[id] = nil
                    clipThumbnails[id] = nil
                }
                thumbnailOrder.removeAll { !current.contains($0) }
                for id in waveformKeys.keys.filter({!current.contains($0)}) {
                    waveformTasks.removeValue(forKey:id)?.cancel()
                    waveformKeys[id]=nil;clipWaveforms[id]=nil
                }
            }
            if oldValue.subtitleTracks != project.subtitleTracks {
                rebuildOverlapCache(previous: oldValue.subtitleTracks)
            }
            if oldValue.audioTracks != project.audioTracks {
                if let selectedAudioTrackID, !project.audioTracks.contains(where: { $0.id == selectedAudioTrackID }) {
                    self.selectedAudioTrackID = nil
                }
                cachedAudioLanes = project.audioLanes
            }
            if oldValue.audioTracks != project.audioTracks || oldValue.subtitleTracks != project.subtitleTracks {
                let quiet = EditorDubbing.quietRanges(in: project)
                if quiet != dubbingQuiet {
                    dubbingQuiet = quiet
                    if isUsingMPVEngine { applyPreviewVolume() }
                }
            }
            if oldValue.audioTracks != project.audioTracks || oldValue.bgmTrack != project.bgmTrack {
                channelBus.synchronize(project.audioTracks + [project.bgmTrack].compactMap { $0 })
                syncAudioLayers(playing: isPlaying, at: currentTime, forceSeek: true)
            }
            if oldValue.overlayClips != project.overlayClips {
                cachedVideoLanes = project.videoLanes
                refreshOverlayPlayerPool()
                syncSecondaryPlayers(playing: isPlaying, at: currentTime, forceSeek: true)
            }
        }
    }
    var linkedDrag: (owner: UUID, videos: Set<UUID>, dx: CGFloat)?
    private(set) var detachingClipID: UUID?
    @ObservationIgnored private var detachTask: Task<Void, Never>?
    private(set) var selectedClipIDs: Set<UUID> = []
    private var clipFocus: UUID?
    @ObservationIgnored private var clipAnchor: UUID?
    var selectedClipID: UUID? {
        get { clipFocus }
        set {
            clipFocus = newValue
            clipAnchor = newValue
            selectedClipIDs = Set([newValue].compactMap { $0 })
        }
    }

    func selectClip(_ id: UUID, extending: Bool) {
        guard let end = project.clips.firstIndex(where: { $0.id == id }) else { return }
        if extending, let start = project.clips.firstIndex(where: { $0.id == clipAnchor }) {
            selectedClipIDs = Set(project.clips[min(start,end)...max(start,end)].map(\.id))
            clipFocus = id
        } else {
            selectedClipID = id
        }
        focusMainClips()
    }

    func selectClipRows(_ ids: Set<UUID>) {
        guard ids != selectedClipIDs else { return }
        let ordered = project.clips.map(\.id).filter(ids.contains)
        guard let first = ordered.first else { selectedClipID = nil; return }
        if let anchor = clipAnchor, ids.contains(anchor) {
            clipFocus = anchor == ordered.last ? first : ordered.last
        } else {
            clipAnchor = first
            clipFocus = ordered.last
        }
        selectedClipIDs = Set(ordered)
        focusMainClips()
        if let p = clipPlacements.first(where: { $0.clip.id == clipFocus }) { seek(to: p.timelineStart) }
    }

    private func focusMainClips() {
        selectedCueID = nil
        selectedAudioTrackID = nil
        selectedOverlayID = nil
        focusedTrack = .mainVideo
    }

    let skimmer = SourceSkimmer()
    /// 더빙이 들려 원본 소리를 줄이는 구간입니다.
    /// 원본 목소리를 듣고 더빙 목소리를 정하는 중이면 그 진행률입니다.
    var voiceMatching: Double?
    @ObservationIgnored var voiceMatchTask: Task<Void, Never>?
    @ObservationIgnored private(set) var dubbingQuiet: [Range<Double>] = []
    var selectionIn: Double?
    var selectionOut: Double?
    var markedInterval: Range<Double>? {
        guard let a = selectionIn, let b = selectionOut, b > a else { return nil }
        return a..<b
    }

    func setReviewPoint(start: Bool) {
        let time = skimmer.time ?? currentTime
        if start {
            selectionIn = time
            if let selectionOut, selectionOut <= time { self.selectionOut = nil }
        } else {
            selectionOut = time
            if let selectionIn, selectionIn >= time { self.selectionIn = nil }
        }
        statusMessage = "선별 \(start ? "시작" : "끝") · \(Self.formatTimestamp(time))"
    }

    func markSource(_ rating: SourceMark.Rating?, keywords: String = "", clipID: UUID? = nil) {
        let range = clipID == nil ? markedInterval : nil
        if clipID == nil && range == nil && (selectionIn != nil || selectionOut != nil) {
            statusMessage = "⌥I와 ⌥O로 구간의 시작과 끝을 모두 지정하세요."
            return
        }
        let ids: Set<UUID> = if let clipID, !selectedClipIDs.contains(clipID) { [clipID] } else { selectedClipIDs }
        let targets = range != nil ? clipPlacements : clipPlacements.filter { ids.contains($0.clip.id) }
        guard !targets.isEmpty else { statusMessage = "먼저 V1 클립을 선택하세요."; return }
        let updated = SourceMark.updating(project.sourceMarks, in: targets, range: range, rating: rating, keywords: keywords)
        guard updated != project.sourceMarks else { return }
        mutateProject { $0.sourceMarks = updated }
        selectionIn = nil
        selectionOut = nil
        statusMessage = "\(rating?.rawValue ?? "표시 해제") · 원본 구간 표시만 변경했습니다."
    }

    var editFPS = 30.0
    var editFrames = 1
    var precisionTool: EditTimelineEngine.PrecisionEdit = .rollOut

    func precisionEdit(_ tool: EditTimelineEngine.PrecisionEdit, id: UUID, forward: Bool) {
        precisionTool = tool
        let delta = (forward ? 1.0 : -1.0) * Double(editFrames) / editFPS
        guard let i = project.clips.firstIndex(where: { $0.id == id }),
              let next = EditTimelineEngine.adjusting(project.clips, at: i, tool: tool, delta: delta) else {
            statusMessage = "인접 클립 또는 원본 여유 구간이 부족합니다. 이동 폭과 페이드를 확인하세요."
            return
        }
        pause()
        var updated = project
        updated.clips = next
        updated.updatedAt = .now
        let p = EditTimelineEngine.clipPlacements(in: next)[i]
        let target = tool == .rollOut ? p.timelineEnd : p.timelineStart
        commitProject(updated, rebuildComposition: true, targetTime: target)
        selectClip(id, extending: false)
        statusMessage = "\(tool.rawValue) \(forward ? "+" : "−")\(editFrames)프레임 · \(editFPS) fps"
    }

    func deleteClipSelection() {
        let ids = selectedClipIDs
        guard ids.count < project.clips.count, let first = project.clips.firstIndex(where: { ids.contains($0.id) }) else {
            statusMessage = "영상 클립은 하나 이상 남겨 주세요."
            return
        }
        var next = project
        for clip in project.clips.reversed() where ids.contains(clip.id) {
            next = EditTimelineEngine.deleteClip(in: next, clipID: clip.id, rippleSubtitles: rippleSubtitles)
        }
        commitProject(next, rebuildComposition: true)
        selectedClipID = next.clips[min(first, next.clips.count - 1)].id
        statusMessage = "클립 \(ids.count)개 리플 삭제 · ⌘Z로 되돌리기"
    }

    func mergeSelectedClips() {
        guard !isExporting else { return }
        let snapshot = project
        guard let range = EditTimelineEngine.selectedRange(in: snapshot.clips, ids: selectedClipIDs) else {
            statusMessage = "Shift+클릭으로 연속된 클립을 선택하세요."
            return
        }
        let slice = snapshot.clips[range]
        if let merged = EditTimelineEngine.mergedSegment(slice) {
            replaceSelection(range, with: merged)
            return
        }
        var clips = Array(slice)
        let first = clips[0]
        guard first.audioLeadIn == 0, clips.last?.audioTailOut == 0,
              clips.allSatisfy({ $0.detachedAudioID == nil }) else {
            statusMessage = "분리된 음성을 복원하고 선택 구간 바깥으로 이어지는 J/L컷을 제거한 뒤 병합하세요."
            return
        }
        clips[0].transitionIn = VideoClipTransition()
        let draft = VideoEditProject(clips: clips)
        let directory = projectFileURL(for: primarySourceURL ?? first.sourceURL)
            .deletingLastPathComponent().appending(path: "MergedClips")
        let url = directory.appending(path: "\(UUID().uuidString).mp4")
        let exporter = VideoEditExporter()
        activeExporter = exporter
        isExporting = true
        exportProgress = 0
        exportStatusMessage = "클립 병합 중…"
        errorMessage = nil
        exportTask = Task { [weak self] in
            defer {
                self?.isExporting = false
                self?.activeExporter = nil
                self?.exportStatusMessage = ""
            }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let output = try await exporter.export(project: draft, to: url) { [weak self] progress, _ in
                    Task { @MainActor in self?.exportProgress = progress }
                }
                let duration = try await AVURLAsset(url: output).load(.duration).seconds
                try Task.checkCancellation()
                guard let self, self.project.id == snapshot.id, self.project.clips == snapshot.clips else {
                    throw CancellationError()
                }
                guard abs(duration - draft.totalDuration) < 0.05 else {
                    try? FileManager.default.removeItem(at: output)
                    self.errorMessage = "병합 후 길이가 달라 적용하지 않았습니다. 내부 영상 전환을 확인하세요."
                    return
                }
                var merged = VideoClipSegment(sourcePath: output.path, displayName: "병합 · \(first.displayName)",
                                              sourceDuration: draft.totalDuration, transitionIn: first.transitionIn)
                merged.autoCutTransition = first.autoCutTransition
                self.replaceSelection(range, with: merged)
            } catch {
                try? FileManager.default.removeItem(at: url)
                self?.statusMessage = "병합을 취소했습니다. 기존 클립을 유지합니다."
                if !(error is CancellationError) && !Task.isCancelled { self?.errorMessage = error.localizedDescription }
            }
        }
    }

    private func replaceSelection(_ range: Range<Int>, with merged: VideoClipSegment) {
        mutateProject(rebuildComposition: true) { $0.clips.replaceSubrange(range, with: [merged]) }
        selectClip(merged.id, extending: false)
        statusMessage = "클립 \(range.count)개 병합 완료 · ⌘Z로 되돌리기"
    }

    var selectedTrackID: UUID?
    var selectedCueID: UUID?
    var rippleSubtitles = true

    /// 타임라인 확대 배율 (초당 픽셀 수: 장시간 영상 자동 맞춤 ~ 최대 140 pt/sec).
    var pixelsPerSecond: Double = 36
    private var cachedClipPlacements: [TimelineClipPlacement] = []
    @ObservationIgnored private var cachedVideoLanes: [TimelineLane<VideoOverlayClip>] = []
    @ObservationIgnored private var cachedAudioLanes: [TimelineLane<AudioBGMTrack>] = []
    @ObservationIgnored private var cachedOverlapByTrack: [UUID: Set<UUID>] = [:]
    /// 타임라인 자막/핸들 드래그 시 클립 경계·플레이헤드·인접 자막 자석 스냅 여부.
    var snapEnabled = true
    var snapToAnalysis = true
    /// 드래그 중 현재 스냅된 기준 시각 (타임라인에 수직 가이드선 표시용).
    var activeSnapGuideTime: TimeInterval?

    /// 타임라인 클립 썸네일 스트립 캐시 (clip.id -> [NSImage]).
    private(set) var clipThumbnails: [UUID: [NSImage]] = [:]
    @ObservationIgnored private var thumbnailOrder: [UUID] = []
    @ObservationIgnored private var thumbnailKeys: [UUID: String] = [:]
    @ObservationIgnored private var thumbnailTasks: [UUID: Task<Void, Never>] = [:]

    /// 기능 #2: 타임라인 클립 오디오 파형 피크 캐시 (clip.id -> [0...1] Float 배열).
    private(set) var clipWaveforms: [UUID: [Float]] = [:]
    @ObservationIgnored private var waveformKeys: [UUID: String] = [:]
    @ObservationIgnored private var waveformTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var preferredSubtitleLanguage: String = "ko"
    @ObservationIgnored var preferredTranslationModel: String = ""
    @ObservationIgnored var showOriginalSubtitlesPreferred: Bool = false
    @ObservationIgnored private var primarySourceSubtitleCache: (path: String, translated: [EditableSubtitleCue], original: [EditableSubtitleCue])?

    /// 기능 #1: AI 다국어 더빙 합성 상태.
    var isSynthesizingDubbing = false
    var dubbingProgress: Double = 0
    var dubbingStatusMessage = ""
    var availableDubbingVoices: [SystemDubbingVoice] = []
    var selectedDubbingVoice: String = ""
    @ObservationIgnored private var dubbingTask: Task<Void, Never>?

    /// 기능 #3: Apple Vision 프라이버시 블러/모자이크 추적 상태.
    var isTrackingPrivacy = false
    var privacyProgress: Double = 0
    var privacyStatusMessage = ""
    @ObservationIgnored private var privacyTask: Task<Void, Never>?

    /// AI 클립 소개 자막 (테마별 화면 맞춤 생성) 상태.
    var isGeneratingClipIntroSubtitles = false
    var clipIntroSubtitleStatus = ""
    var clipIntroSubtitleError: String?
    var selectedClipIntroTheme: ClipIntroSubtitleTheme = .vlog
    /// `0`이면 각 클립 전체 길이에 맞춰 표시합니다.
    var clipIntroDisplayDuration: Double = 3.5
    var clipIntroPositionZone: ClipIntroPositionZone = .top
    var clipIntroCustomInstruction: String = ""
    @ObservationIgnored private var clipIntroTask: Task<Void, Never>?

    /// 편집 클립용 새 STT · 번역 자막 생성 상태.
    var isGeneratingClipSTT = false
    var clipSTTProgress: Double = 0
    var clipSTTStatus = ""
    var clipSTTError: String?
    var clipSTTScope: EditorClipSTTScope = .allClips
    var clipSTTSourceLanguage: String = "auto"
    var clipSTTIncludeTranslation: Bool = true
    var clipSTTTargetLanguage: String = "ko"
    var clipSTTReplaceExisting: Bool = true
    @ObservationIgnored private var clipSTTTask: Task<Void, Never>?

    /// 화면 분석 자동 컷 인식 상태.
    @ObservationIgnored var jobRuns: [EditorJob: UUID] = [:]
    @ObservationIgnored var themeBaseline: VideoEditProject?
    @ObservationIgnored private var cutRun = UUID()
    @ObservationIgnored private var speechRun = UUID()
    @ObservationIgnored private var introRun = UUID()
    @ObservationIgnored private var analyzedClips: [VideoClipSegment] = []
    var sceneCutsAreStale: Bool {
        !detectedSceneCuts.isEmpty && !Self.sameTiming(analyzedClips, project.clips)
    }
    static func sameTiming(_ left: [VideoClipSegment], _ right: [VideoClipSegment]) -> Bool {
        left.elementsEqual(right) { a, b in
            a.id == b.id && a.sourcePath == b.sourcePath && a.sourceStart == b.sourceStart &&
            a.sourceEnd == b.sourceEnd && a.playbackRate == b.playbackRate && a.isReversed == b.isReversed &&
            a.speedCurve == b.speedCurve && a.freezeFrame == b.freezeFrame
        }
    }
    var isDetectingSceneCuts = false
    var sceneCutProgress: Double = 0
    var sceneCutStatus = ""
    var sceneCutError: String?
    var detectedSceneCuts: [AutoDetectedSceneCut] = []
    var sceneCutThumbnails: [UUID: NSImage] = [:]
    var sceneCutSensitivity: SceneCutDetectionSensitivity = .balanced
    var sceneCutMinGapSeconds: Double = 1.2
    var sceneCutAutoTransition: VideoTransitionType = .none
    var isShowingSceneCutSheet = false
    /// 여러 영상 합치기 창과, 창을 열 때 미리 넣어 둘 파일들.
    var isShowingMergeSheet = false
    /// 클립 뱅크 목록에 키보드 포커스가 있으면 편집 단축키 대신 목록이 키를 받습니다.
    var clipBankHasFocus = false
    /// 편집 사이드바의 파일 목록에 포커스가 있는지. 이때 ↑↓·Return·Delete 등은 타임라인에 쓰지 않습니다.
    @ObservationIgnored var fileListHasFocus = false
    var pendingMergeURLs: [URL] = []
    @ObservationIgnored private var sceneCutTask: Task<Void, Never>?

    // MARK: - 멀티 영상 편집 상태 (Phase A: 미디어 빈·프록시 / Phase B: V2 오버레이 / Phase C: 멀티캠 / Phase D: AI 스토리 조립)
    var selectedOverlayID: UUID?
    var selectedAudioTrackID: UUID?
    var selectedMediaBinAssetID: UUID?
    var focusedTrack: EditorFocusedTrack = .mainVideo
    var isShowingEditorShortcutsPopover = false
    var mediaBinThumbnails: [UUID: NSImage] = [:]
    var proxyProgressByAssetID: [UUID: Double] = [:]
    var isIndexingMediaBin = false
    var mediaBinStatusMessage = ""

    /// Phase B: 실시간 프리뷰용 V2 오버레이 플레이어 및 이미지 캐시.
    @ObservationIgnored var audioPlayers: [UUID: AVPlayer] = [:]
    /// 오디오 클립을 마지막으로 제자리에서 재생한 때입니다.
    @ObservationIgnored var audioStarts: [UUID: TimeInterval] = [:]
    var overlayPlayers: [UUID: AVPlayer] = [:]
    @ObservationIgnored var overlayImageCache: [String: NSImage] = [:]
    @ObservationIgnored var preparedOverlayStarts: [UUID: Double] = [:]
    @ObservationIgnored var lastOverlaySyncTime: TimeInterval = -999

    /// Phase C: 멀티캠 모니터 모드 및 4대 앵글 동기화 플레이어.
    var previewLayoutMode: EditorPreviewLayoutMode = .single
    let multiViewController = EditorMultiViewController()
    var isMulticamMode: Bool {
        get { previewLayoutMode == .multicam }
        set {
            if newValue {
                previewLayoutMode = .multicam
            } else if previewLayoutMode == .multicam {
                previewLayoutMode = .single
            }
        }
    }
    var multicamPlayers: [AVPlayer] = []
    var isSyncingMulticam = false
    var multicamSyncProgress: Double = 0
    var multicamStatusMessage = ""
    @ObservationIgnored var multicamSyncTask: Task<Void, Never>?

    /// 편집 문법 감독: 요청 문장, 프리셋(nil이면 LLM이 결정), 마지막 결과.
    var directorBrief = ""
    var directorPreset: EditGrammarPreset?
    /// 얼굴 움직임으로 듣는 사람의 반응을 찾아 리액션 분할에 씁니다.
    var directorDetectsReactions = true
    /// 대화 연출(편집 문법) 또는 음악 몽타주(박자 그리드).
    var directorMode: DirectorMode = .dialogue
    /// 비평가가 결과를 점검해 한두 번 다시 자르게 합니다.
    var directorUsesCritic = true
    var directorCriticNotes: [String] = []
    /// 방송 편집: QC 결과, 안전 영역 가이드, 진행 상태.
    var broadcastQCReport: BroadcastQCReport?
    var broadcastQCReportURL: URL?
    var broadcastSideFiles: [URL] = []
    var isRunningBroadcastQC = false
    var showsBroadcastQC = false
    var showsSafeAreaGuides = false
    var broadcastStatus = ""
    var previewNominalFPS: Double = 0
    var isPlacingBRoll = false
    /// 긴 자막을 뜻에 맞게 나누는 작업. 끝나면 nil입니다.
    var captionPhrasingTask: Task<Void, Never>?
    /// 대사에 맞는 그림을 찾는 작업. 끝나면 nil입니다.
    var pictureTask: Task<Void, Never>?
    var pictureStatus = ""
    var isRunningDirector = false
    var directorShots: [EditGrammarShot] = []
    var directorSummary = ""
    @ObservationIgnored var directorTask: Task<Void, Never>?
    @ObservationIgnored var proxyBatchTask: Task<Void, Never>?
    @ObservationIgnored var binIndexTask: Task<Void, Never>?

    /// Phase D: LLM 멀티클립 자동 조립 & B-Roll 매칭 상태.
    var multiClipPromptText: String = ""
    var multiClipTargetSeconds: TimeInterval = 60
    var isRunningMultiClipAssembly = false
    var pendingMultiClipPlan: MultiClipAssemblyPlan?
    var multiClipErrorMessage: String?
    @ObservationIgnored var multiClipTask: Task<Void, Never>?

    /// 인물 얼굴·목소리 인식 & 스토리 편집 상태.
    var personRecognitionMode: PersonRecognitionMode = .face
    var recognizedPeople: [RecognizedPerson] = []
    var lastFacePeople: [RecognizedPerson] = []
    var lastVoicePeople: [RecognizedPerson] = []
    var faceVoiceMappings: [PersonStoryEngine.FaceVoiceMappingCandidate] = []
    var selectedPersonIDs: Set<UUID> = []
    var personThumbnails: [UUID: NSImage] = [:]
    let personAutoFill = PersonAutoFill()
    let faceFinder = FaceFinderModel()
    let screenCaptions = ScreenCaptionModel()
    @ObservationIgnored private var projectWithSubtitles: UUID?
    /// 새 프로젝트의 영상 길이를 재는 중입니다. 자막은 길이를 안 뒤에 찾습니다.
    @ObservationIgnored private(set) var isMeasuring = false
    var isScanningPeople = false
    var isReclusteringPeople = false
    /// 저장된 인물 스캔 기록을 백그라운드에서 읽는 중인지.
    var isLoadingPersonScans = false
    @ObservationIgnored var personScanLoadTask: Task<Void, Never>?
    @ObservationIgnored var personScanLoadRun = 0
    var personScanProgress: Double = 0
    var personScanStatus = ""
    /// 끝까지 마친 스캔 횟수(취소·실패와 구분).
    @ObservationIgnored var completedPersonScans = 0
    @ObservationIgnored var personScanRun = 0
    var personScanError: String?
    @ObservationIgnored var personReclusterTask: Task<Void, Never>?
    var faceClusterSensitivity: Double = 0.24
    /// 인물 얼굴·목소리 감지 순간 앞뒤로 확장할 여유 시간(초).
    var faceCapturePadSeconds: Double = 0.4
    /// 인물 캡쳐 1개 구간의 최소 보장 길이(초).
    var faceCaptureMinDuration: Double = 0.8
    /// 인물 캡쳐 구간 경계 기준 (시간 기준 / 대사 끝 기준).
    var faceCaptureBoundaryMode: PersonCaptureBoundaryMode = .fixedTime
    var personStoryTemplate: PersonStoryTemplate = .spotlight
    var personStoryTargetDuration: TimeInterval = 60
    var personStoryPrompt = ""
    var aiStoryOptions = AIStoryDirectingOptions()
    var personStoryTransition: VideoTransitionType = .crossDissolve
    var personStoryAutoFrame = false
    var personStoryDraft: PersonStoryDraft?
    var isGeneratingPersonStory = false
    var personStoryError: String?
    /// 인물 스캔 결과 버전 이력(최신순) 및 현재 활성 버전 ID.
    var personScanVersions: [PersonScanVersion] = []
    var activePersonScanVersionID: UUID?
    /// 저장된 클립 스토리 보관함 목록.
    var savedClipStories: [SavedClipStory] = []
    var activeSavedClipStoryID: UUID?
    @ObservationIgnored var savedClipStoriesSaveTask: Task<Void, Never>?
    /// 인물 합치기·분리 작업의 다단계 실행 취소/다시 실행 스택.
    struct PersonEditUndoSnapshot {
        let people: [RecognizedPerson]
        let selectedIDs: Set<UUID>
        let actionLabel: String
    }
    var personEditUndoStack: [PersonEditUndoSnapshot] = []
    var personEditRedoStack: [PersonEditUndoSnapshot] = []
    /// 사용자 저장 인물 설정·민감도 프리셋 목록.
    var savedPersonSettingsPresets: [PersonCaptureSettingsPreset] = []
    var personSettingsSavedNotice: String = ""
    /// 말하는 사람별 음성 분리 상태.
    var isSeparatingSpeakerAudio = false
    var speakerSeparationProgress: Double = 0
    var speakerSeparationStatus = ""
    var speakerSeparationError: String?
    var separatedSpeakerStems: [SpeakerAudioStemResult] = []
    var speakerSeparationBackgroundAttenuation: Double = 0.0
    var speakerSeparationMuteOriginalV1: Bool = true
    var speakerSeparationIncludeResidual: Bool = false
    var previewingSpeakerStemID: UUID?
    @ObservationIgnored var speakerSeparationTask: Task<Void, Never>?
    @ObservationIgnored var speakerStemPreviewPlayer: AVPlayer?
    @ObservationIgnored var personScanNextVersionNumber: Int = 1
    @ObservationIgnored var personScanVersionSaveTask: Task<Void, Never>?
    @ObservationIgnored var lastFaceSamples: [FaceSample] = []
    @ObservationIgnored var lastVoiceSamples: [VoiceSample] = []
    @ObservationIgnored var lastRandomStoryConceptID: String?
    @ObservationIgnored var randomStoryHistory = PersonStoryEngine.RandomStoryHistory()
    @ObservationIgnored var personScanTask: Task<Void, Never>?
    @ObservationIgnored var personStoryTask: Task<Void, Never>?

    // VLM 경계선 인물 검증 · 자연어 영상 검색 상태
    var vlmSettings: VLMConnectionSettings = VideoEditorModel.loadPersistedVLMSettings()
    var isRunningVLMVerification = false
    var vlmVerificationProgress: Double = 0
    var vlmVerificationStatus: String = ""
    var vlmVerificationResults: [VLMFaceVerificationResult] = []
    var vlmVerificationError: String?

    var vlmSearchQuery: String = ""
    var vlmSearchFrameCount: Int = 24
    var isRunningVLMSearch = false
    var vlmSearchProgress: Double = 0
    var vlmSearchStatus: String = ""
    var vlmSearchMatches: [VLMVideoSearchMatch] = []
    var vlmSearchThumbnails: [UUID: NSImage] = [:]
    var vlmSearchError: String?
    @ObservationIgnored var vlmVerificationTask: Task<Void, Never>?
    @ObservationIgnored var vlmSearchTask: Task<Void, Never>?

    // 보강 A/B/C: 동적 리프레임 · 모션 트래킹 · 스톡/효과음 라이브러리 상태
    var isRunningDynamicTracking = false
    var dynamicTrackingProgress: Double = 0
    var dynamicTrackingStatus: String = ""
    var dynamicTrackingError: String?
    var pexelsAPIKey: String = UserDefaults.standard.string(forKey: "VideoLingo.pexelsAPIKey") ?? ""
    var stockSearchResults: [StockMediaItem] = []
    var isSearchingStock = false
    var stockError: String?
    var previewingSFXID: String?
    var isAuditioningVoice = false
    var auditionVoiceError: String?
    @ObservationIgnored var dynamicTrackingTask: Task<Void, Never>?
    @ObservationIgnored var advancedColorRebuildTask: Task<Void, Never>?
    @ObservationIgnored var enhancementAudioPlayer: AVAudioPlayer?
    @ObservationIgnored var voiceAuditionTask: Task<Void, Never>?

    // 멀티모달 5축 분석 · 다중 테마 편집 에이전트 상태
    var isShowingMultimodalAgentSheet = false
    var isRunningMultimodalAgent = false
    var multimodalAgentProgress: Double = 0
    var multimodalAgentStatus: String = ""
    var multimodalAgentError: String?
    var multimodalReport: MultimodalAnalysisReport?
    var multimodalSuggestions: [MultimodalEditSuggestion] = []
    var themedEditVariants: [ThemedEditVariant] = []
    var activeThemedVariantID: UUID?
    var projectSnapshotBeforeThemeAgent: VideoEditProject?
    @ObservationIgnored var multimodalAgentTask: Task<Void, Never>?

    // 인라인 AI 자막 번역 상태
    var isTranslatingCue = false
    var pendingAppleCueTranslation: PendingAppleCueTranslation?
    @ObservationIgnored private var cueTranslationTask: Task<Void, Never>?

    // 프리뷰 재생 상태
    var currentTime: TimeInterval = 0 {
        didSet { updatePlayheadClip() }
    }
    private(set) var hasPreviewKeyframes = false
    private(set) var hasPreviewTransitions = false
    private(set) var playheadClipIndex: Int?
    private func updatePlayheadClip() {
        let index = EditTimelineEngine.locate(timelineTime: currentTime, placements: cachedClipPlacements)?.placement.clipIndex
        if index != playheadClipIndex { playheadClipIndex = index }
    }
    var playheadClip: VideoClipSegment? {
        guard let i = playheadClipIndex, project.clips.indices.contains(i) else { return nil }
        return project.clips[i]
    }
    var duration: TimeInterval = 0
    var isPlaying = false
    var isBuildingPreview = false
    /// 편집 프리뷰에서 libmpv 리얼 코덱 엔진(VideoToolbox 원본 하드웨어 디코딩)을 사용 중인지 여부입니다.
    private(set) var isUsingMPVEngine = false {
        didSet { syncAudioLayers(playing: isPlaying, at: currentTime, forceSeek: true) }
    }
    private(set) var mpvEngine: MPVPlayerEngine?
    @ObservationIgnored private var mpvForcedPreference: Bool?
    @ObservationIgnored private var activeMPVClipIndex: Int = 0
    @ObservationIgnored var activeMPVLoadedPath: String?
    @ObservationIgnored private var activeMPVAppliedVolume: Double = -1
    @ObservationIgnored private var activeMPVAppliedSpeed: Double = -1
    @ObservationIgnored private var activeMPVAppliedColor: VideoEditColorEffect?
    @ObservationIgnored private var activeMPVTransitioningClip = false
    @ObservationIgnored private var mpvRequirementCache: [String: Bool] = [:]
    var statusMessage = ""
    var errorMessage: String?

    // 내보내기 상태
    var isExporting = false
    var exportProgress: Double = 0
    var exportStatusMessage = ""
    var lastExportedURL: URL?

    // AI 자동 편집 상태 (Phase 1 · 2 · 3 · 4)
    var aiEditPreference: AIEditLLMPreference {
        get { EditingLLMSettings.shared.preference }
        set { EditingLLMSettings.shared.update(newValue) }
    }
    var aiSilenceThresholdDB: Double = -35
    var aiMinSilenceDuration: TimeInterval = 0.7
    var aiSummaryTargetSeconds: TimeInterval = 60
    var aiIncludeHookIntro: Bool = true
    var aiPromptText: String = ""
    var isRunningAIEdit = false
    /// 영상 샷 색인 · 단계별 AI 편집 상태.
    var isBuildingFootageIndex = false
    var sceneRun = UUID()
    var sceneCardsInProgress: [ShotCard] = []
    var binAnalysis: FootageIndex?
    var indexingBin = false
    var classifySceneSounds = false
    var storyDecisions: [StagedStoryEditor.Decision] = []
    var storySummary = ""
    var storyTargetSeconds: Double = 60
    /// 적용 전 단계별 편집 제안(검토·승인용).
    var pendingStory: StoryProposal?
    var storyReviewRounds: Int = UserDefaults.standard.object(forKey: "aiEdit.storyReviewRounds") as? Int ?? 2 {
        didSet { UserDefaults.standard.set(storyReviewRounds, forKey: "aiEdit.storyReviewRounds") }
    }
    /// 대화형 편집 조수.
    var chatTurns: [EditChatTurn] = []
    var chatInput = ""
    var isChatting = false
    var agentUsesVLMServer = UserDefaults.standard.bool(forKey: "editChat.useVLMServer") {
        didSet { UserDefaults.standard.set(agentUsesVLMServer, forKey: "editChat.useVLMServer") }
    }
    var aiUseVisionLLM: Bool = UserDefaults.standard.object(forKey: "aiEdit.useVisionLLM") as? Bool ?? true {
        didSet { UserDefaults.standard.set(aiUseVisionLLM, forKey: "aiEdit.useVisionLLM") }
    }
    var aiVisionModel: String = UserDefaults.standard.string(forKey: "aiEdit.visionModel") ?? "" {
        didSet { UserDefaults.standard.set(aiVisionModel, forKey: "aiEdit.visionModel") }
    }
    var aiTransitionOptions = AITransitionPlanner.Options()
    var aiTransitionsAfterPlan = false
    var aiTransitionReport = ""
    var aiEditStatusMessage = ""
    var aiEditErrorMessage: String?
    var aiSilencePadding = 0.14
    var aiProtectSpeech = true
    var aiTranscriptID: UUID?
    var aiBrief = ""
    var pendingAIPlan: AIEditPlan? {
        didSet {
            if pendingAIPlan == nil { pendingSource = nil; pendingTarget = nil; reviewCues = [] }
        }
    }
    private(set) var pendingSource: VideoEditProject?
    private(set) var pendingTarget: Double?
    private(set) var reviewCues: [EditableSubtitleCue] = []
    var aiPlanIsStale: Bool { pendingSource.map { !$0.matchesPreview(project) } ?? false }
    var aiTranscript: EditableSubtitleTrack? {
        project.subtitleTracks.first { $0.id == aiTranscriptID } ??
            project.subtitleTracks.first { $0.isVisible && !$0.cues.isEmpty } ??
            project.subtitleTracks.first { !$0.cues.isEmpty }
    }
    var lastSignalProfile: VideoEditSignalProfile?
    /// Phase 2: 메인 타임라인을 덮어쓰지 않고 보관·전환하는 편집 변형 목록입니다.
    var savedVariants: [VideoEditVariant] = []
    /// Phase 3: 시맨틱 비주얼 장면 검색어입니다.
    var visualSceneSearchQuery: String = ""
    /// Phase 4: 사용자가 직접 만든 커스텀 편집 스타일 프로필 목록입니다.
    var customStyleProfiles: [AIEditStyleProfile] = VideoEditorModel.loadCustomStyleProfiles() {
        didSet { VideoEditorModel.saveCustomStyleProfiles(customStyleProfiles) }
    }
    var selectedStyleProfileID: UUID = VideoEditorModel.loadSelectedStyleProfileID() {
        didSet { UserDefaults.standard.set(selectedStyleProfileID.uuidString, forKey: "aiEdit.selectedStyleProfileID") }
    }
    @ObservationIgnored var aiEditTask: Task<Void, Never>?

    // Undo / Redo
    private(set) var canUndo = false
    private(set) var canRedo = false
    @ObservationIgnored private var undoStack: [VideoEditProject] = []
    @ObservationIgnored private var redoStack: [VideoEditProject] = []
    @ObservationIgnored private let maxUndoCount = 50

    // 내부 리소스 관리
    @ObservationIgnored var primarySourceURL: URL?
    /// 이 프로젝트를 저장하는 파일입니다. 원본 영상과 따로 두어, 같은 영상으로 여러 프로젝트를 만들어도 섞이지 않습니다.
    private(set) var projectFile: URL?
    /// 다른 프로젝트로 바뀌어 더 이상 쓰지 않는 편집기입니다. 늦게 끝난 작업이 편집이나 저장을 하지 못하게 막습니다.
    private(set) var isRetired = false
    /// 이 프로젝트를 열었을 때 플레이어에 있던 영상입니다. 다시 켤 때 같은 상황인지 가리는 데 씁니다.
    @ObservationIgnored var sessionMediaPath: String?
    @ObservationIgnored private nonisolated(unsafe) var timeObserver: Any?
    @ObservationIgnored private nonisolated(unsafe) var endObserver: NSObjectProtocol?
    @ObservationIgnored private var compositionBuildTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// 아직 디스크에 쓰지 않은 자동 저장입니다. 종료·영상 전환 때 버리지 않고 바로 씁니다.
    @ObservationIgnored private var pendingSave: DeskSave?
    /// 디스크에 쓰고 있는 마지막 저장입니다. 전환하기 전에 끝나기를 기다립니다.
    @ObservationIgnored private var writeTask: Task<Void, any Error>?
    /// 새 프로젝트의 영상 길이를 재는 작업입니다. 임시 길이가 프로젝트로 저장되지 않게 저장 전에 기다립니다.
    @ObservationIgnored private var measureTask: Task<Void, Never>?
    /// 편집 기록에 마지막으로 남긴 상태이며, 다음 기록의 '편집 전'이 됩니다.
    @ObservationIgnored private var historyBase: VideoEditProject?
    var isShowingEditHistory = false
    @ObservationIgnored private var variantSave: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var activeExporter: VideoEditExporter?

    /// 편집 재생 화면에 자막을 보여 줄지입니다. 내보내는 영상에는 영향이 없습니다.
    var showsSubtitles = UserDefaults.standard.object(forKey: "editor.showsSubtitles") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsSubtitles, forKey: "editor.showsSubtitles") }
    }

    /// 편집 모드 프리뷰 모니터링 볼륨 (0.0 음소거 ~ 1.0, 기본값 0.0 = 묵음). 내보내기 오디오에는 영향 없음.
    var previewVolume: Double = 0.0 {
        didSet {
            let clamped = min(1.0, max(0.0, previewVolume.isFinite ? previewVolume : 0.0))
            if clamped != previewVolume {
                previewVolume = clamped
                return
            }
            // 앱을 다시 켜도 마지막 모니터링 볼륨을 이어 씁니다(매번 0%로 돌아가 소리가 안 나던 문제).
            UserDefaults.standard.set(clamped, forKey: Self.previewVolumeKey)
            applyPreviewVolume()
        }
    }

    var isPreviewMuted: Bool { previewVolume <= 0.001 }
    static let previewVolumeKey = "editor.previewVolume"

    init() {
        // 캐시 색인을 먼저 읽어 둡니다. 그래야 프로젝트를 열자마자 만드는 플레이어도 SSD/USB 사본을 씁니다.
        _ = MediaReadCache.shared
        if let saved = UserDefaults.standard.object(forKey: Self.previewVolumeKey) as? Double, saved.isFinite {
            previewVolume = min(1, max(0, saved))
        }
        loadSavedPersonSettingsDefaults()
        applyPreviewVolume()
        setupTimeObserver()
    }

    func applyPreviewVolume() {
        let muted = isPreviewMuted
        let master = Float(previewVolume)
        player.isMuted = muted
        player.volume = master

        if let engine = mpvEngine, isUsingMPVEngine {
            let clipVol: Double
            if let located = EditTimelineEngine.locate(timelineTime: currentTime, placements: clipPlacements) {
                clipVol = located.placement.clip.monitorGain(at: currentTime - located.placement.timelineStart) * upcomingDubbingGain(at: currentTime)
            } else {
                clipVol = 1.0
            }
            let effective = muted ? 0.0 : clipVol * previewVolume
            activeMPVAppliedVolume = effective
            engine.setVolume(effective)
        }

        for ov in project.overlayClips where !ov.isImage {
            guard let p = overlayPlayers[ov.id] else { continue }
            p.isMuted = ov.isMuted || muted
            p.volume = Float(ov.volume * previewVolume)
        }
        for (_, audioPlayer) in audioPlayers {
            audioPlayer.isMuted = muted
            if muted { audioPlayer.volume = 0 }
        }
        if isUsingMPVEngine && !audioPlayers.isEmpty {
            syncAudioLayers(playing: isPlaying, at: currentTime, forceSeek: false)
        }
    }

    // MARK: - 파생 속성

    var clipPlacements: [TimelineClipPlacement] {
        cachedClipPlacements
    }

    var videoLanes: [TimelineLane<VideoOverlayClip>] {
        cachedVideoLanes
    }

    var audioLanes: [TimelineLane<AudioBGMTrack>] {
        cachedAudioLanes
    }

    /// 타임라인에 항상 V2·A2 이상 멀티트랙을 올려두고 드래그&드롭·편집할 수 있도록 유지하는 빈 트랙 ID 목록입니다.
    var extraVideoLaneIDs: [UUID] = [UUID()]
    @ObservationIgnored var videoRowFrames: [UUID: CGRect] = [:]
    var hoveredVideoRow: UUID?

    func videoRow(at location: CGPoint) -> UUID? {
        videoRowFrames.first { $0.value.insetBy(dx: 0, dy: -0.5).contains(location) }?.key
    }
    var extraAudioLaneIDs: [UUID] = [UUID()]

    /// 실제 클립이 있는 영상 트랙(V2, V3…) + 빈 대기 트랙을 합쳐 타임라인에 표시할 전체 멀티 비디오 레인입니다.
    var displayedVideoLanes: [TimelineLane<VideoOverlayClip>] {
        var result = cachedVideoLanes
        let existingIDs = Set(result.map(\.id))
        // Keep an empty V2 below V3 even if the user fills V3 first.
        var nextIndex = result.count
        for id in extraVideoLaneIDs.reversed() {
            if existingIDs.contains(id), let row = result.firstIndex(where: { $0.id == id }) {
                nextIndex = row
            } else {
                result.insert(TimelineLane(id: id, items: []), at: nextIndex)
            }
        }
        return result
    }

    /// 실제 클립이 있는 오디오 트랙(A2, A3…) + 빈 대기 트랙을 합쳐 타임라인에 표시할 전체 멀티 오디오 레인입니다.
    var displayedAudioLanes: [TimelineLane<AudioBGMTrack>] {
        var result = cachedAudioLanes
        let existingIDs = Set(result.map(\.id))
        for extraID in extraAudioLaneIDs where !existingIDs.contains(extraID) {
            result.append(TimelineLane(id: extraID, items: []))
        }
        return result
    }

    /// 타임라인에 추가할 수 있는 최대 영상 수 설정입니다. 기본값 24개, 0이면 사실상 무제한(∞)입니다.
    var timelineMaxVideoLimit: Int = (UserDefaults.standard.object(forKey: "editor.timelineMaxVideoLimit") as? Int) ?? 24 {
        didSet {
            let normalized = max(0, timelineMaxVideoLimit)
            if normalized != timelineMaxVideoLimit {
                timelineMaxVideoLimit = normalized
                return
            }
            UserDefaults.standard.set(normalized, forKey: "editor.timelineMaxVideoLimit")
        }
    }

    var isTimelineVideoLimitUnlimited: Bool {
        timelineMaxVideoLimit == 0
    }

    /// 타임라인에 올라간 총 영상 개수 (V1 메인 클립 + V2 이상 멀티 영상 클립).
    var totalTimelineVideoCount: Int {
        project.clips.count + project.overlayClips.count
    }

    var remainingTimelineVideoSlots: Int? {
        guard timelineMaxVideoLimit > 0 else { return nil }
        return max(0, timelineMaxVideoLimit - totalTimelineVideoCount)
    }

    var timelineVideoLimitBadge: String {
        isTimelineVideoLimitUnlimited
            ? "영상 \(totalTimelineVideoCount) / ∞"
            : "영상 \(totalTimelineVideoCount) / \(timelineMaxVideoLimit)"
    }

    func canAddMoreTimelineVideos(adding count: Int = 1) -> Bool {
        guard timelineMaxVideoLimit > 0 else { return true }
        return totalTimelineVideoCount + count <= timelineMaxVideoLimit
    }

    func addEmptyVideoLane() {
        let totalVideoTracks = 1 + displayedVideoLanes.count
        if timelineMaxVideoLimit > 0 && totalVideoTracks >= timelineMaxVideoLimit {
            statusMessage = "현재 최대 영상 설정(\(timelineMaxVideoLimit)개)에 도달했습니다. 타임라인 상단 ‘\(timelineVideoLimitBadge)’ 또는 채널 관리에서 한도를 늘리거나 ‘무제한’으로 변경하세요."
            return
        }
        let newID = UUID()
        extraVideoLaneIDs.append(newID)
        focusedTrack = .videoOverlay(newID)
        let num = displayedVideoLanes.count + 1
        statusMessage = "영상 트랙 V\(num)을(를) 타임라인에 추가했습니다. 영상·이미지를 드래그하거나 더블클릭해 올리세요."
    }

    func addEmptyAudioLane() {
        let newID = UUID()
        extraAudioLaneIDs.append(newID)
        focusedTrack = .audioLane(newID)
        let num = displayedAudioLanes.count + 1
        statusMessage = "오디오 트랙 A\(num)을(를) 타임라인에 추가했습니다. 오디오·효과음을 드래그하거나 더블클릭해 올리세요."
    }

    func removeVideoLaneIncludingEmpty(_ laneID: UUID) {
        extraVideoLaneIDs.removeAll { $0 == laneID }
        if cachedVideoLanes.contains(where: { $0.id == laneID }) {
            deleteVideoLane(laneID)
        } else {
            statusMessage = "빈 영상 트랙을 제거했습니다."
        }
    }

    func removeAudioLaneIncludingEmpty(_ laneID: UUID) {
        extraAudioLaneIDs.removeAll { $0 == laneID }
        if cachedAudioLanes.contains(where: { $0.id == laneID }) {
            deleteAudioLane(laneID)
        } else {
            statusMessage = "빈 오디오 트랙을 제거했습니다."
        }
    }

    func duplicateOverlayClip(id: UUID) {
        guard canAddMoreTimelineVideos() else {
            statusMessage = "최대 영상 설정(\(timelineMaxVideoLimit)개)에 도달해 복제할 수 없습니다. ‘\(timelineVideoLimitBadge)’에서 무제한으로 변경할 수 있습니다."
            return
        }
        guard let original = project.overlayClips.first(where: { $0.id == id }) else { return }
        var copy = original
        copy.id = UUID()
        copy.detachedAudioID = nil
        copy.timelineStart = min(max(0, project.totalDuration - 0.5), original.timelineStart + original.duration + 0.1)
        commitProject(EditTimelineEngine.addOverlay(copy, to: original.lane, in: project), rebuildComposition: false)
        selectedOverlayID = copy.id
        statusMessage = "V2 오버레이 클립 '\(original.displayName)'을(를) 복제했습니다."
    }

    /// 사이드바 클립 목록에서 드래그 앤 드롭으로 V1 클립 순서를 재배치합니다 (⌘Z 복구 지원).
    func moveClips(fromOffsets source: IndexSet, toOffset destination: Int) {
        var next = project.clips
        next.move(fromOffsets: source, toOffset: destination)
        guard next != project.clips else { return }
        let ids = selectedClipIDs
        mutateProject(rebuildComposition: true) { $0.clips = next }
        if ids.count > 1 { selectClipRows(ids) }
        statusMessage = "클립 순서를 변경했습니다."
    }

    /// 드래그 앤 드롭으로 받은 SRT/VTT 자막 파일들을 새 자막 트랙으로 가져옵니다.
    @discardableResult
    func importSubtitleFiles(_ urls: [URL]) -> Bool {
        let subExts: Set<String> = ["srt", "vtt", "videolingo", "videllingo"]
        let subURLs = urls.filter { $0.isFileURL && subExts.contains($0.pathExtension.lowercased()) }
        guard !subURLs.isEmpty else { return false }
        for url in subURLs { importSubtitleFile(url) }
        return true
    }

    private func rebuildOverlapCache(previous: [EditableSubtitleTrack]) {
        let old = Dictionary(previous.map { ($0.id, $0.cues) }, uniquingKeysWith: { first, _ in first })
        var overlaps: [UUID: Set<UUID>] = [:]
        overlaps.reserveCapacity(project.subtitleTracks.count)
        for track in project.subtitleTracks {
            if let cached = cachedOverlapByTrack[track.id], old[track.id] == track.cues {
                overlaps[track.id] = cached
            } else {
                overlaps[track.id] = EditTimelineEngine.overlappingCueIDs(in: track)
            }
        }
        cachedOverlapByTrack = overlaps
    }

    var minPixelsPerSecond: Double {
        let dur = max(10.0, duration > 0 ? duration : project.totalDuration)
        return max(0.08, min(12.0, 760.0 / dur))
    }

    /// 현재 영상 길이가 타임라인 뷰포트(약 900~1600pt)에 쾌적하게 들어오도록 줌 배율을 자동 맞춤합니다.
    func fitTimelineToView(targetWidth: Double = 1100) {
        let dur = max(10.0, duration > 0 ? duration : project.totalDuration)
        let ideal = max(minPixelsPerSecond, min(48.0, targetWidth / dur))
        pixelsPerSecond = ideal
    }

    var selectedClip: VideoClipSegment? {
        guard let id = selectedClipID else { return nil }
        return project.clips.first { $0.id == id }
    }

    var selectedTrack: EditableSubtitleTrack? {
        if let id = selectedTrackID, let found = project.subtitleTracks.first(where: { $0.id == id }) {
            return found
        }
        return project.subtitleTracks.first
    }

    var selectedCue: EditableSubtitleCue? {
        guard let track = selectedTrack, let cueID = selectedCueID else { return nil }
        return track.cues.first { $0.id == cueID }
    }

    var activeCuesAtPlayhead: [(track: EditableSubtitleTrack, cue: EditableSubtitleCue)] {
        guard showsSubtitles, !project.subtitleTracks.isEmpty else { return [] }
        return EditTimelineEngine.activeCues(in: project.subtitleTracks, at: currentTime)
    }

    var activePrivacyBoxesAtPlayhead: [TimedPrivacyBox] {
        guard project.privacyBlur.isEnabled, !project.privacyBlur.boxes.isEmpty else { return [] }
        return EditTimelineEngine.activePrivacyBoxes(in: project.privacyBlur, at: currentTime)
    }

    // MARK: - 프로젝트 로드 / 연동

    /// 플레이어의 언어·모델 설정과 지금 영상의 자막을 받아 둡니다. 프로젝트는 바꾸지 않습니다.
    func readPreferences(from appModel: AppModel) {
        preferredSubtitleLanguage = appModel.selectedLanguage.isEmpty ? "ko" : appModel.selectedLanguage
        preferredTranslationModel = appModel.translationModel
        showOriginalSubtitlesPreferred = appModel.showOriginalWithTranslation
        if let currentPath = appModel.mediaURL?.standardizedFileURL.path(percentEncoded: false), !appModel.alignedSentences.isEmpty {
            let translated = appModel.alignedSentences.compactMap { item -> EditableSubtitleCue? in
                let text = (item.translatedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return EditableSubtitleCue(startTime: item.startTime, endTime: max(item.startTime + 0.2, item.endTime), text: text, speaker: item.speaker)
            }
            let original = appModel.alignedSentences.compactMap { item -> EditableSubtitleCue? in
                let text = item.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return EditableSubtitleCue(startTime: item.startTime, endTime: max(item.startTime + 0.2, item.endTime), text: text, speaker: item.speaker).speaking(item.words)
            }
            primarySourceSubtitleCache = (currentPath, translated, original)
        }
    }

    /// 현재 플레이어(AppModel)의 영상과 AI 번역 자막을 편집 프로젝트로 즉시 불러옵니다.
    func syncFromAppModel(_ appModel: AppModel, forceReload: Bool = false) {
        readPreferences(from: appModel)
        guard let mediaURL = appModel.mediaURL?.standardizedFileURL else { return }
        if !forceReload, primarySourceURL == mediaURL, !project.clips.isEmpty {
            return
        }
        sessionMediaPath = mediaURL.path(percentEncoded: false)
        flushPendingSave() // 같은 원본을 다시 불러올 때도 대기 중인 편집을 잃지 않게 합니다.
        if forceReload, let projectFile {
            // 지금 프로젝트(이름·채팅·기록)는 그대로 두고 내용만 이 영상으로 시작합니다.
            let before = project
            let title = before.title.hasPrefix(EditProjectLibrary.untitled) ? nil : before.title
            startProject(from: appModel, media: mediaURL, file: projectFile, id: before.id, title: title)
            historyBase = before
            scheduleAutoSave()
            return
        }
        let place = EditProjectLibrary.shared.place(for: mediaURL)
        if let saved = place.saved {
            openProject(saved.project, record: saved.record, source: mediaURL)
        } else {
            startProject(from: appModel, media: mediaURL, file: place.file, id: place.id, title: nil)
        }
        if let problem = place.problem { errorMessage = problem }
    }

    /// 다른 프로젝트를 담기 전에 이전 프로젝트의 상태를 비웁니다.
    private func prepareForProject(file: URL, source: URL?) {
        detachTask?.cancel()
        isMeasuring = false
        projectFile = file
        historyBase = nil
        primarySourceURL = source
        mpvForcedPreference = nil
        activeMPVLoadedPath = nil
        activeMPVClipIndex = 0
        aiEditTask?.cancel()
        aiEditTask = nil
        isRunningAIEdit = false
        aiEditStatusMessage = ""
        aiEditErrorMessage = nil
        pendingAIPlan = nil
        aiTranscriptID = nil
        aiBrief = ""
        aiTransitionReport = ""
        lastSignalProfile = nil
        savedVariants = loadSavedVariants()
        cancelPersonScanLoad()
        if let source {
            loadSavedPersonScanVersions(for: source, autoRestoreLatest: true)
            loadSavedClipStories(for: source)
        }
        visualSceneSearchQuery = ""
        undoStack.removeAll()
        redoStack.removeAll()
        updateUndoFlags()
    }

    /// 저장된 프로젝트를 마지막으로 보던 위치에서 엽니다.
    func openProject(_ saved: VideoEditProject, record: EditProjectRecord, source: URL?) {
        prepareForProject(file: record.fileURL, source: source)
        project = saved
        selectedClipID = saved.clips.first?.id
        selectedTrackID = saved.subtitleTracks.first?.id
        selectedCueID = saved.subtitleTracks.first?.cues.first?.id
        duration = saved.totalDuration
        fitTimelineToView()
        currentTime = min(max(0, record.playhead.isFinite ? record.playhead : 0), duration)
        statusMessage = saved.clips.isEmpty ? String(localized: "‘\(saved.title)’ 프로젝트를 열었습니다.") : "저장된 편집 프로젝트를 불러왔습니다."
        historyBase = project
        EditProjectLibrary.shared.opened(record.id, media: sessionMediaPath)
        ensurePrimaryClipInMediaBin()
        refreshOverlayPlayerPool()
        rebuildPreviewComposition(resumeAt: currentTime, autoPlay: false)
        importExistingSubtitlesIfNone()
    }

    /// 새 편집 프로젝트 생성: 현재 영상 + 기존 STT/번역 자막 자동 가져오기
    func startProject(from appModel: AppModel, media mediaURL: URL, file: URL, id: UUID, title: String?) {
        prepareForProject(file: file, source: mediaURL)
        let initialDuration = max(1.0, appModel.duration)
        let clip = VideoClipSegment(
            sourcePath: mediaURL.path(percentEncoded: false),
            sourceDuration: initialDuration
        )
        let tracks = buildInitialSubtitleTracks(from: appModel)
        let transcriptPreview = tracks.first?.cues.prefix(20).map(\.text).joined(separator: " ") ?? ""
        let initialBinAsset = MediaBinAsset(
            sourcePath: mediaURL.path(percentEncoded: false),
            role: .aRoll,
            duration: initialDuration,
            transcriptSummary: String(transcriptPreview.prefix(400))
        )
        project = VideoEditProject(
            id: id,
            title: title ?? mediaURL.deletingPathExtension().lastPathComponent,
            clips: [clip],
            mediaBin: [initialBinAsset],
            subtitleTracks: tracks
        )
        selectedClipID = clip.id
        selectedMediaBinAssetID = initialBinAsset.id
        selectedTrackID = tracks.first?.id
        selectedCueID = tracks.first?.cues.first?.id
        duration = clip.effectiveDuration
        fitTimelineToView()
        currentTime = 0
        statusMessage = tracks.flatMap(\.cues).isEmpty
            ? "영상을 편집 타임라인에 불러왔습니다."
            : "영상과 자막 \(project.totalCueCount)개를 불러왔습니다."
        historyBase = project
        EditProjectLibrary.shared.started(project.id, media: sessionMediaPath)
        ensurePrimaryClipInMediaBin()
        refreshOverlayPlayerPool()

        // 실제 정확한 영상 길이를 비동기로 확정해 클립에 반영합니다. (MKV/WebM 등은 ffprobe 폴백)
        isMeasuring = true
        measureTask = Task { [weak self] in
            var resolvedDuration: TimeInterval?
            let asset = AVURLAsset(url: mediaURL)
            if let loaded = try? await asset.load(.duration), loaded.seconds.isFinite, loaded.seconds > 0.2 {
                resolvedDuration = loaded.seconds
            } else if let inspected = await VideoCompatibilityInspector.shared.inspect(url: mediaURL),
                      inspected.info.duration.isFinite, inspected.info.duration > 0.2 {
                resolvedDuration = inspected.info.duration
            }
            if let resolvedDuration {
                guard let self, !self.isRetired, self.project.id == id, self.primarySourceURL == mediaURL else { return }
                if self.project.clips.count == 1,
                   self.project.clips[0].sourceURL.standardizedFileURL == mediaURL,
                   abs(self.project.clips[0].sourceDuration - resolvedDuration) > 0.1 {
                    var updated = self.project
                    updated.clips[0] = VideoClipSegment(
                        id: updated.clips[0].id,
                        sourcePath: mediaURL.path(percentEncoded: false),
                        sourceDuration: resolvedDuration,
                        sourceStart: 0,
                        sourceEnd: resolvedDuration
                    )
                    // 길이 확정은 편집이 아니므로, 아직 편집이 없으면 기록의 시작 상태로 삼습니다.
                    if self.pendingSave == nil, self.historyBase == self.project { self.historyBase = updated }
                    self.project = updated
                    self.duration = updated.totalDuration
                    self.fitTimelineToView()
                    // 이미 저장한 새 프로젝트라면 확정한 길이도 남깁니다.
                    if EditProjectLibrary.shared.record(id) != nil { self.scheduleAutoSave(kind: .checkpoint) }
                }
            }
            guard self?.isRetired == false, self?.project.id == id else { return }
            self?.isMeasuring = false
            if let self, self.project.clips.first?.id == clip.id, self.project.totalCueCount == 0 {
                self.importSubtitlesForClips(self.project.clips)
            }
            self?.rebuildPreviewComposition(resumeAt: 0, autoPlay: false)
        }
    }

    /// 자막이 없는 프로젝트면 영상에서 이미 뽑아 둔 자막을 찾아 넣습니다. 한 번이라도 자막이 있던 프로젝트는 지운 것으로 보고 두지 않습니다.
    func importExistingSubtitlesIfNone() {
        guard !project.clips.isEmpty, !isMeasuring else { return }
        if project.subtitleTracks.contains(where: { !$0.cues.isEmpty && !ScreenCaptionModel.owns($0) }) {
            projectWithSubtitles = project.id
        } else if projectWithSubtitles != project.id {
            importSubtitlesForClips(project.clips)
        }
    }

    /// 번역 모드의 최신 STT·번역 결과를 새 자막 트랙으로 다시 가져옵니다.
    func importSubtitlesFromAppModel(_ appModel: AppModel) {
        if let media = appModel.mediaURL?.standardizedFileURL, !project.clips.isEmpty, primarySourceURL?.standardizedFileURL != media,
           !project.clips.contains(where: { $0.sourceURL.standardizedFileURL == media }) {
            errorMessage = String(localized: "플레이어에 열린 ‘\(media.lastPathComponent)’은(는) 이 프로젝트의 영상이 아니어서 자막을 가져오지 않았습니다.")
            return
        }
        let importedTracks = buildInitialSubtitleTracks(from: appModel).filter { !$0.cues.isEmpty }
        guard !importedTracks.isEmpty else {
            errorMessage = "가져올 STT 또는 번역 자막이 아직 없습니다. 먼저 번역 모드에서 자막을 생성하거나 외부 SRT/VTT 파일을 불러오세요."
            return
        }
        mutateProject { proj in
            proj.subtitleTracks.append(contentsOf: importedTracks)
        }
        selectedTrackID = importedTracks.first?.id
        selectedCueID = importedTracks.first?.cues.first?.id
        statusMessage = "AI 자막 \(importedTracks.reduce(0) { $0 + $1.cues.count })개를 트랙으로 가져왔습니다."
    }

    private func buildInitialSubtitleTracks(from appModel: AppModel) -> [EditableSubtitleTrack] {
        let aligned = appModel.alignedSentences
        guard !aligned.isEmpty else {
            return [EditableSubtitleTrack(name: "자막 1", language: appModel.selectedLanguage)]
        }

        let translatedCues = aligned.compactMap { item -> EditableSubtitleCue? in
            let text = (item.translatedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return EditableSubtitleCue(
                startTime: item.startTime,
                endTime: max(item.startTime + 0.2, item.endTime),
                text: text,
                speaker: item.speaker
            )
        }
        let originalCues = aligned.compactMap { item -> EditableSubtitleCue? in
            let text = item.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return EditableSubtitleCue(
                startTime: item.startTime,
                endTime: max(item.startTime + 0.2, item.endTime),
                text: text,
                speaker: item.speaker
            ).speaking(item.words)
        }

        var tracks: [EditableSubtitleTrack] = []
        if !translatedCues.isEmpty {
            tracks.append(EditableSubtitleTrack(
                name: "\(appModel.selectedLanguage.uppercased()) 번역 자막",
                language: appModel.selectedLanguage,
                isVisible: true,
                style: SubtitleRenderStyle(),
                cues: translatedCues
            ))
        }
        if !originalCues.isEmpty {
            tracks.append(EditableSubtitleTrack(
                name: "원문 STT 자막",
                language: appModel.sourceLanguage.isEmpty ? "auto" : appModel.sourceLanguage,
                isVisible: translatedCues.isEmpty || appModel.showOriginalWithTranslation,
                style: translatedCues.isEmpty ? SubtitleRenderStyle() : .secondaryOriginal,
                cues: originalCues
            ))
        }
        return tracks.isEmpty ? [EditableSubtitleTrack(name: "자막 1", language: appModel.selectedLanguage)] : tracks
    }

    // MARK: - 재생 제어

    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        skimmer.stop()
        if duration > 0 && currentTime >= duration - 0.05 {
            seek(to: 0)
        }
        if isUsingMPVEngine {
            mpvEngine?.play()
            isPlaying = true
            syncSecondaryPlayers(playing: true, at: currentTime, forceSeek: true)
            return
        }
        player.play()
        isPlaying = true
        syncSecondaryPlayers(playing: true, at: currentTime, forceSeek: true)
    }

    func pause() {
        player.pause()
        mpvEngine?.pause()
        isPlaying = false
        syncSecondaryPlayers(playing: false, at: currentTime, forceSeek: false)
    }

    func seek(to time: TimeInterval, exact: Bool = true) {
        let clamped = duration > 0 ? min(duration, max(0, time)) : max(0, time)
        currentTime = clamped
        if isUsingMPVEngine {
            positionMPV(atTimelineTime: clamped, autoPlay: isPlaying, exactSeek: exact, updatePlayState: false)
            syncSecondaryPlayers(playing: isPlaying, at: clamped, forceSeek: true)
            return
        }
        let tol = exact ? CMTime.zero : CMTime(seconds: 0.12, preferredTimescale: 600)
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: tol,
            toleranceAfter: tol
        )
        syncSecondaryPlayers(playing: isPlaying, at: clamped, forceSeek: true)
    }

    /// 편집 프리뷰에서 libmpv 리얼 코덱 엔진을 수동으로 켜거나 끕니다.
    func setMPVEngineEnabled(_ enabled: Bool) {
        guard MPVLibrary.isAvailable || !enabled else { return }
        mpvForcedPreference = enabled
        rebuildPreviewComposition(resumeAt: currentTime, autoPlay: isPlaying)
    }

    func stepFrame(forward: Bool) {
        pause()
        let step = 1.0 / editFPS
        seek(to: currentTime + (forward ? step : -step))
    }

    var cacheEpoch=0
    func purgeDeskImages(){
        for t in thumbnailTasks.values { t.cancel() }
        for t in waveformTasks.values { t.cancel() }
        thumbnailTasks.removeAll();waveformTasks.removeAll()
        thumbnailKeys.removeAll();thumbnailOrder.removeAll();waveformKeys.removeAll()
        clipThumbnails.removeAll();clipWaveforms.removeAll()
        cacheEpoch += 1
    }

    /// 편집 화면은 다른 모드로 가도 숨긴 채 남습니다. 다시 들어올 때마다 늘어나, 들어올 때 할 일을 화면에 알립니다.
    private(set) var screenEntries = 0
    /// 숨은 편집 화면이 다른 모드의 키 입력을 가로채지 않게 합니다.
    private(set) var isOffScreen = false

    func didEnterScreen() {
        isOffScreen = false
        screenEntries += 1
        importExistingSubtitlesIfNone()
    }

    func didLeaveScreen() {
        isOffScreen = true
        pause()
        skimmer.stop()
        multiViewController.stopPollingAndPauseAll()
    }

    /// 다른 프로젝트로 바꿀 때 이 편집기를 완전히 멈춥니다. 저장은 부르는 쪽에서 먼저 끝냅니다.
    func retire() {
        for job in EditorJob.allCases where job.state(self).running { job.cancel(self) }
        for task in [directorTask, binIndexTask, multiClipTask, multicamSyncTask, personStoryTask, personReclusterTask,
                     voiceAuditionTask, advancedColorRebuildTask] { task?.cancel() }
        isRetired = true
        multiViewController.stopPollingAndPauseAll()
        teardown()
        saveTask?.cancel()
        pendingSave = nil
    }

    /// 프로젝트를 바꿔도 창의 화면 구성은 그대로 이어 씁니다.
    func adoptLayout(from other: VideoEditorModel) {
        didApplyDefaultLayout = other.didApplyDefaultLayout
        showsTrackMonitor = other.showsTrackMonitor
        desk = other.desk
        showInspector = other.showInspector
        timelineOnly = other.timelineOnly
        rippleSubtitles = other.rippleSubtitles
    }

    func teardown() {
        stopBackgroundAnalysis()
        stopMatchingVoices()
        cancelPersonScanLoad()
        proxyBatchTask?.cancel()
        personAutoFill.cancel(reset: true)
        faceFinder.reset()
        editChat.reset()
        deskMedia.reset()
        skimmer.stop()
        detachTask?.cancel()
        pause()
        compositionBuildTask?.cancel()
        flushPendingSave()
        exportTask?.cancel()
        cueTranslationTask?.cancel()
        aiEditTask?.cancel()
        aiEditTask = nil
        dubbingTask?.cancel()
        dubbingTask = nil
        privacyTask?.cancel()
        privacyTask = nil
        for task in thumbnailTasks.values { task.cancel() }
        thumbnailTasks.removeAll()
        thumbnailOrder.removeAll()
        thumbnailKeys.removeAll()
        clipThumbnails.removeAll()
        for task in waveformTasks.values { task.cancel() }
        waveformTasks.removeAll()
        waveformKeys.removeAll()
        clipWaveforms.removeAll()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player.replaceCurrentItem(with: nil)
        mpvEngine?.onStateChange = nil
        mpvEngine?.shutdown()
        mpvEngine = nil
        isUsingMPVEngine = false
        activeMPVLoadedPath = nil
    }

    func zoomTimeline(byFactor factor: Double) {
        pixelsPerSecond = min(140, max(minPixelsPerSecond, pixelsPerSecond * factor))
    }

    /// 현재 선택한 자막(우선), 오버레이, 오디오 클립, 전환 효과, 또는 V1 클립을 삭제합니다 (`⌫` / `⌘⌫`).
    func deleteSelectedItem() {
        if focusedTrack == .transitionTrack, let clipID = selectedClipID,
           let clip = project.clips.first(where: { $0.id == clipID }), clip.transitionIn.isActive {
            updateClip(id: clipID) { $0.transitionIn.type = .none }
            statusMessage = "선택한 클립의 전환 효과를 제거했습니다."
            return
        }
        if selectedCueID != nil {
            deleteSelectedCue()
        } else if let ovID = selectedOverlayID {
            deleteOverlay(id: ovID)
        } else if let audioID = selectedAudioTrackID {
            removeAudio(audioID)
            statusMessage = "선택한 오디오 클립을 삭제했습니다."
        } else if selectedClipIDs.count > 1 {
            deleteClipSelection()
        } else if let clipID = selectedClipID, project.clips.count > 1 {
            deleteClip(id: clipID)
        }
    }

    var isAllV1Muted: Bool {
        !project.clips.isEmpty && project.clips.allSatisfy(\.isMuted)
    }

    func toggleAllV1Mute() {
        guard !project.clips.isEmpty else { return }
        let nextMuted = !isAllV1Muted
        mutateProject(rebuildComposition: true) { proj in
            for idx in proj.clips.indices {
                proj.clips[idx].isMuted = nextMuted
            }
        }
        statusMessage = nextMuted ? "V1 원본 오디오 전체 음소거" : "V1 원본 오디오 음소거 해제"
    }

    func duplicateSubtitleTrack(id: UUID) {
        guard let track = project.subtitleTracks.first(where: { $0.id == id }) else { return }
        let copiedCues = track.cues.map {
            EditableSubtitleCue(
                startTime: $0.startTime,
                endTime: $0.endTime,
                text: $0.text,
                speaker: $0.speaker,
                highlightedKeywords: $0.highlightedKeywords
            ).speaking($0.spokenWords)
        }
        let copy = EditableSubtitleTrack(
            name: "\(track.name) 복사본",
            language: track.language,
            isVisible: track.isVisible,
            style: track.style,
            cues: copiedCues
        )
        mutateProject(rebuildComposition: false) { proj in
            proj.subtitleTracks.append(copy)
        }
        selectedTrackID = copy.id
        focusedTrack = .subtitleTrack(copy.id)
        statusMessage = "자막 트랙 '\(copy.name)'을(를) 복제했습니다."
    }

    /// 타임라인의 모든 트랙 행 순서를 위에서 아래로 반환합니다 (`↑` / `↓` 키보드 탐색용).
    var orderedTimelineTracks: [EditorFocusedTrack] {
        var list: [EditorFocusedTrack] = []
        for layer in project.videoLanes.reversed() {
            list.append(.videoOverlay(layer.id))
        }
        list.append(.transitionTrack)
        list.append(.mainVideo)
        for lane in project.audioLanes {
            list.append(.audioLane(lane.id))
        }
        for track in project.subtitleTracks {
            list.append(.subtitleTrack(track.id))
        }
        list.append(.bgm)
        return list
    }

    func selectAdjacentTrack(direction: Int) {
        let tracks = orderedTimelineTracks
        guard !tracks.isEmpty else { return }
        let currentIdx = tracks.firstIndex(of: focusedTrack) ?? 0
        let nextIdx = max(0, min(tracks.count - 1, currentIdx + direction))
        let target = tracks[nextIdx]
        focusedTrack = target

        switch target {
        case .videoOverlay(let laneID):
            selectedCueID = nil
            selectedAudioTrackID = nil
            if let lane = project.videoLanes.first(where: { $0.id == laneID }) {
                selectedOverlayID = lane.items.first?.id
            }
            statusMessage = "포커스: V2+ 오버레이 트랙"
        case .transitionTrack:
            selectedCueID = nil
            selectedOverlayID = nil
            selectedAudioTrackID = nil
            if selectedClipID == nil {
                selectedClipID = project.clips.first(where: { $0.transitionIn.isActive })?.id ?? project.clips.first?.id
            }
            statusMessage = "포커스: FX · 전환 효과 트랙"
        case .mainVideo:
            selectedCueID = nil
            selectedOverlayID = nil
            selectedAudioTrackID = nil
            if selectedClipID == nil { selectedClipID = project.clips.first?.id }
            statusMessage = "포커스: V1 · A1 메인 트랙"
        case .audioLane(let laneID):
            selectedCueID = nil
            selectedOverlayID = nil
            if let lane = project.audioLanes.first(where: { $0.id == laneID }) {
                selectedAudioTrackID = lane.items.first?.id
            }
            statusMessage = "포커스: 오디오 트랙"
        case .subtitleTrack(let trackID):
            selectedOverlayID = nil
            selectedAudioTrackID = nil
            selectedTrackID = trackID
            if let track = project.subtitleTracks.first(where: { $0.id == trackID }) {
                selectedCueID = track.cues.first(where: { $0.endTime >= currentTime })?.id ?? track.cues.first?.id
                statusMessage = "포커스: \(track.name)"
            }
        case .bgm:
            selectedCueID = nil
            selectedOverlayID = nil
            selectedAudioTrackID = nil
            statusMessage = "포커스: BGM 트랙"
        }
    }

    /// 현재 포커스된 트랙에서 이전/다음 항목(클립 · 자막 큐 · 오버레이 · 오디오 클립)으로 이동하고 플레이헤드를 맞춥니다 (`[` / `]`).
    func selectAdjacentItem(direction: Int) {
        switch focusedTrack {
        case .subtitleTrack(let trackID):
            guard let track = project.subtitleTracks.first(where: { $0.id == trackID }), !track.cues.isEmpty else { return }
            let idx = selectedCueID.flatMap { id in track.cues.firstIndex(where: { $0.id == id }) } ?? (direction > 0 ? -1 : track.cues.count)
            let nextIdx = max(0, min(track.cues.count - 1, idx + direction))
            let cue = track.cues[nextIdx]
            selectedTrackID = track.id
            selectedCueID = cue.id
            seek(to: cue.startTime)
        case .videoOverlay(let laneID):
            guard let lane = project.videoLanes.first(where: { $0.id == laneID }), !lane.items.isEmpty else { return }
            let idx = selectedOverlayID.flatMap { id in lane.items.firstIndex(where: { $0.id == id }) } ?? 0
            let nextIdx = max(0, min(lane.items.count - 1, idx + direction))
            let ov = lane.items[nextIdx]
            selectedOverlayID = ov.id
            seek(to: ov.timelineStart)
        case .audioLane(let laneID):
            guard let lane = project.audioLanes.first(where: { $0.id == laneID }), !lane.items.isEmpty else { return }
            let idx = selectedAudioTrackID.flatMap { id in lane.items.firstIndex(where: { $0.id == id }) } ?? 0
            let nextIdx = max(0, min(lane.items.count - 1, idx + direction))
            let item = lane.items[nextIdx]
            selectedAudioTrackID = item.id
            seek(to: item.timelineStart)
        case .transitionTrack, .mainVideo, .bgm:
            let placements = clipPlacements
            guard !placements.isEmpty else { return }
            let idx = selectedClipID.flatMap { id in placements.firstIndex(where: { $0.clip.id == id }) } ?? 0
            let nextIdx = max(0, min(placements.count - 1, idx + direction))
            let p = placements[nextIdx]
            selectedClipID = p.clip.id
            seek(to: p.timelineStart)
        }
    }

    /// 현재 선택한 자막 큐 · 오버레이 · 오디오 클립 · 전환 길이를 `deltaSeconds`만큼 미세 이동/조정합니다 (`⌥←` / `⌥→`).
    func nudgeSelectedItem(by deltaSeconds: Double) {
        if focusedTrack == .transitionTrack, let clipID = selectedClipID,
           let clip = project.clips.first(where: { $0.id == clipID }), clip.transitionIn.isActive {
            let nextDur = min(2.0, max(0.2, ((clip.transitionIn.duration + deltaSeconds) * 10).rounded() / 10))
            updateClip(id: clipID) { $0.transitionIn.duration = nextDur }
            statusMessage = String(format: "전환 길이 조정: %.1f초", nextDur)
            return
        }
        if let cueID = selectedCueID, let track = selectedTrack,
           let cue = track.cues.first(where: { $0.id == cueID }) {
            let newStart = max(0, cue.startTime + deltaSeconds)
            let dur = cue.duration
            updateCue(trackID: track.id, cueID: cueID, startTime: newStart, endTime: newStart + dur)
            statusMessage = String(format: "자막 미세 이동 (%+.1fs → %@)", deltaSeconds, Self.formatTimestamp(newStart))
        } else if let ovID = selectedOverlayID,
                  let ov = project.overlayClips.first(where: { $0.id == ovID }) {
            let newStart = max(0, ov.timelineStart + deltaSeconds)
            moveLayer(ovID, to: newStart, by: 0)
            statusMessage = String(format: "오버레이 미세 이동 (%+.1fs)", deltaSeconds)
        } else if let audioID = selectedAudioTrackID,
                  let audio = project.audioTracks.first(where: { $0.id == audioID }) {
            let newStart = max(0, audio.timelineStart + deltaSeconds)
            moveAudio(audioID, to: newStart, by: 0)
            statusMessage = String(format: "오디오 클립 미세 이동 (%+.1fs)", deltaSeconds)
        } else if let clipID = selectedClipID {
            let dir = deltaSeconds < 0 ? -1 : 1
            moveClip(id: clipID, by: dir)
        }
    }

    /// 현재 포커스된 트랙의 음소거를 토글합니다 (`M`).
    func toggleMuteSelectedTrack() {
        switch focusedTrack {
        case .transitionTrack:
            if let clipID = selectedClipID,
               let clip = project.clips.first(where: { $0.id == clipID }) {
                if clip.transitionIn.isActive {
                    updateClip(id: clipID) { $0.transitionIn.type = .none }
                    statusMessage = "선택 클립 전환 효과 해제"
                } else {
                    updateClip(id: clipID) { $0.transitionIn = VideoClipTransition(type: .crossDissolve, duration: 0.6) }
                    statusMessage = "선택 클립에 크로스 디졸브 적용"
                }
            }
        case .mainVideo:
            toggleAllV1Mute()
        case .audioLane(let laneID):
            guard let lane = project.audioLanes.first(where: { $0.id == laneID }) else { return }
            let nextMuted = !lane.items.allSatisfy(\.isMuted)
            editAudioLane(laneID) { $0.isMuted = nextMuted }
            statusMessage = nextMuted ? "오디오 트랙 음소거" : "오디오 트랙 음소거 해제"
        case .videoOverlay(let laneID):
            guard let lane = project.videoLanes.first(where: { $0.id == laneID }) else { return }
            let nextMuted = !lane.items.allSatisfy(\.isMuted)
            mutateProject(rebuildComposition: false) { proj in
                for i in proj.overlayClips.indices where proj.overlayClips[i].lane == laneID {
                    proj.overlayClips[i].isMuted = nextMuted
                }
            }
            statusMessage = nextMuted ? "V2 트랙 음소거" : "V2 트랙 음소거 해제"
        case .bgm:
            guard project.bgmTrack != nil else { return }
            mutateProject(rebuildComposition: true) { proj in
                proj.bgmTrack?.isMuted.toggle()
            }
            statusMessage = (project.bgmTrack?.isMuted == true) ? "BGM 음소거" : "BGM 음소거 해제"
        case .subtitleTrack(let trackID):
            updateTrack(id: trackID) { $0.isVisible.toggle() }
        }
    }

    /// 현재 포커스된 자막 트랙 또는 V2 오버레이 트랙의 표시/숨김을 토글합니다 (`V`).
    func toggleVisibilitySelectedTrack() {
        switch focusedTrack {
        case .subtitleTrack(let trackID):
            updateTrack(id: trackID) { $0.isVisible.toggle() }
            if let t = project.subtitleTracks.first(where: { $0.id == trackID }) {
                statusMessage = t.isVisible ? "'\(t.name)' 표시" : "'\(t.name)' 숨김"
            }
        case .videoOverlay(let laneID):
            if let lane = project.videoLanes.first(where: { $0.id == laneID }) {
                toggleVideoLane(lane)
            }
        default:
            if let track = selectedTrack {
                updateTrack(id: track.id) { $0.isVisible.toggle() }
            }
        }
    }

    func clearSelection() {
        skimmer.stop()
        selectionIn = nil
        selectionOut = nil
        selectedClipID = nil
        selectedCueID = nil
        selectedOverlayID = nil
        selectedAudioTrackID = nil
    }

    // MARK: - 타임라인 스냅 · 겹침 정리 · 썸네일 스트립

    func snapTimelineTime(
        _ candidate: TimeInterval,
        excludingCueID: UUID? = nil,
        includePlayhead: Bool = true
    ) -> TimeInterval {
        guard snapEnabled else {
            activeSnapGuideTime = nil
            return max(0, candidate)
        }
        var targets: [TimeInterval] = [0, duration]
        if includePlayhead {targets.append(currentTime)}
        let window = max(0,candidate-0.36)...max(0,candidate+0.36)
        for placement in EditTimelineEngine.visiblePlacements(clipPlacements,in:window) {
            targets.append(placement.timelineStart)
            targets.append(placement.timelineEnd)
            if snapToAnalysis {
                for mark in project.sourceMarks {
                    if let span=mark.interval(in:placement) {targets += [span.lowerBound,span.upperBound]}
                }
                let clip=placement.clip
                if let profile=lastSignalProfile,profile.sourcePath==clip.sourcePath,
                   !clip.isReversed,clip.freezeFrame==nil,clip.speedCurve?.isActive != true {
                    let local=clip.sourceStart+(candidate-placement.timelineStart)*clip.playbackRate
                    for beat in profile.audioBeats where abs(beat-local)<0.36*clip.playbackRate && beat>=clip.sourceStart && beat<=clip.sourceEnd {
                        targets.append(placement.timelineStart+(beat-clip.sourceStart)/clip.playbackRate)
                    }
                }
            }
        }
        if let track = selectedTrack {
            for cue in track.cues where cue.id != excludingCueID {
                targets.append(cue.startTime)
                targets.append(cue.endTime)
            }
        }
        // 화면상 약 9pt 이내를 자석 임계값으로 환산합니다.
        let threshold = min(0.35, max(0.08, 9.0 / max(12.0, pixelsPerSecond)))
        let snapped = EditTimelineEngine.snapTime(candidate, targets: targets, threshold: threshold)
        activeSnapGuideTime = snapped.snappedTo
        return snapped.time
    }

    func clearSnapGuide() {
        if activeSnapGuideTime != nil {
            activeSnapGuideTime = nil
        }
    }

    func overlappingCueIDs(for track: EditableSubtitleTrack) -> Set<UUID> {
        cachedOverlapByTrack[track.id] ?? []
    }

    func resolveOverlapsInSelectedTrack() {
        guard let trackID = selectedTrack?.id else { return }
        let updated = EditTimelineEngine.resolveOverlaps(in: project, trackID: trackID)
        guard updated != project else {
            statusMessage = "겹치는 자막이 없습니다."
            return
        }
        commitProject(updated, rebuildComposition: false)
        statusMessage = "겹치는 자막 구간을 자동으로 정리했습니다."
    }

    func ensureThumbnails(for clip: VideoClipSegment, desiredCount: Int) {
        let clampedCount = min(12, max(1, desiredCount))
        let key = "\(clip.sourcePath)|\(Int((clip.sourceStart * 10).rounded()))|\(Int((clip.sourceEnd * 10).rounded()))|\(clampedCount)"
        if thumbnailKeys[clip.id] == key { return }
        thumbnailOrder.removeAll { $0 == clip.id }
        thumbnailOrder.append(clip.id)
        if thumbnailOrder.count > 192 {
            let stale = thumbnailOrder.removeFirst()
            thumbnailTasks.removeValue(forKey: stale)?.cancel()
            thumbnailKeys[stale] = nil
            clipThumbnails[stale] = nil
        }
        thumbnailKeys[clip.id] = key
        thumbnailTasks[clip.id]?.cancel()

        let url = clip.sourceURL
        let start = clip.sourceStart
        let span = max(0.1, clip.sourceEnd - clip.sourceStart)
        let clipID = clip.id
        thumbnailTasks[clipID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let generatorTask = Task.detached(priority: .utility) { () -> [CGImage] in
                guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return [] }
                let asset = AVURLAsset(url: url)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 144, height: 84)
                generator.requestedTimeToleranceBefore = CMTime(seconds: 0.4, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = CMTime(seconds: 0.4, preferredTimescale: 600)

                var frames: [CGImage] = []
                frames.reserveCapacity(clampedCount)
                for idx in 0..<clampedCount {
                    if Task.isCancelled { return [] }
                    let fraction = (Double(idx) + 0.5) / Double(clampedCount)
                    let t = CMTime(seconds: start + span * fraction, preferredTimescale: 600)
                    if let result = try? await generator.image(at: t) {
                        frames.append(result.image)
                    } else if idx == 0 {
                        // AVFoundation 미지원 코덱(hev1·MKV 등)은 첫 프레임 실패 시 반복 디코딩 시도를 즉시 중단해
                        // libmpv VideoToolbox 하드웨어 디코더와의 경합·버벅임을 방지합니다.
                        return []
                    }
                }
                return frames
            }
            let cgImages = await withTaskCancellationHandler {
                await generatorTask.value
            } onCancel: {
                generatorTask.cancel()
            }
            guard let self, !Task.isCancelled, self.thumbnailKeys[clipID] == key else { return }
            self.clipThumbnails[clipID] = cgImages.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        }
    }

    // MARK: - 기능 #2: 오디오 파형(Waveform) 추출 & 텍스트 기반 컷 편집

    func ensureWaveform(for clip: VideoClipSegment, desiredBuckets: Int) {
        let clamped = min(280, max(24, desiredBuckets))
        let key = "\(clip.sourcePath)|\(Int((clip.sourceStart * 10).rounded()))|\(Int((clip.sourceEnd * 10).rounded()))|\(clamped)"
        if waveformKeys[clip.id] == key { return }
        waveformKeys[clip.id] = key
        waveformTasks[clip.id]?.cancel()

        let clipID = clip.id
        waveformTasks[clipID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let peaks = await EditorWaveformExtractor.shared.extractWaveform(for: clip, bucketCount: clamped)
            guard let self, !Task.isCancelled, self.waveformKeys[clipID] == key else { return }
            self.clipWaveforms[clipID] = peaks
        }
    }

    /// Descript 스타일 텍스트 기반 컷 편집: 선택한 자막 문장에 해당하는 영상 구간을 잘라내고 뒤쪽을 자연스럽게 이어 붙입니다.
    func cutVideoForCue(trackID: UUID, cueID: UUID) {
        let updated = EditTimelineEngine.cutVideoForCue(
            in: project,
            trackID: trackID,
            cueID: cueID,
            rippleSubtitles: rippleSubtitles
        )
        guard updated.clips != project.clips else {
            statusMessage = "이 문장 구간은 너무 짧거나 전체 영상과 같아 잘라낼 수 없습니다."
            return
        }
        commitProject(updated, rebuildComposition: true)
        selectedClipID = project.clips.first?.id
        selectedCueID = selectedTrack?.cues.first?.id
        statusMessage = "선택한 대사 구간의 영상을 잘라냈습니다 (⌘Z로 즉시 되돌리기)."
    }

    // MARK: - 기능 #1: AI 다국어 더빙 트랙 생성 및 관리

    func loadAvailableDubbingVoices() {
        guard availableDubbingVoices.isEmpty else { return }
        Task { [weak self] in
            let voices = await AIDubbingSynthesizer.shared.availableVoices()
            guard let self else { return }
            self.availableDubbingVoices = voices
            if self.selectedDubbingVoice.isEmpty,
               let lang = self.selectedTrack?.language,
               let rec = await AIDubbingSynthesizer.shared.recommendedVoice(for: lang, voices: voices) {
                self.selectedDubbingVoice = rec
            }
        }
    }

    func generateDubbingFromSelectedTrack() {
        guard !isSynthesizingDubbing else { return }
        guard let track = selectedTrack, !track.cues.isEmpty else {
            errorMessage = "더빙할 자막 트랙이 비어 있습니다. 먼저 번역 자막을 생성하거나 불러오세요."
            return
        }
        guard let mediaURL = primarySourceURL ?? project.clips.first?.sourceURL else {
            errorMessage = "먼저 편집할 영상을 열어주세요."
            return
        }

        let sidecarDir = MediaSidecarStore.existingResultsDirectoryURL(for: mediaURL)
            ?? MediaSidecarStore.directoryURL(for: mediaURL)
        let voice = selectedDubbingVoice.isEmpty ? nil : selectedDubbingVoice
        let ducking = project.dubbingTrack?.originalAudioDuckingFactor ?? 0.15
        let muteOrig = project.dubbingTrack?.muteOriginalDuringDub ?? false

        let snapshot = project
        let run = UUID()
        jobRuns[.dubbing] = run
        dubbingTask?.cancel()
        isSynthesizingDubbing = true
        dubbingProgress = 0
        dubbingStatusMessage = "AI 다국어 더빙 준비 중…"
        errorMessage = nil

        dubbingTask = Task(priority: .utility) { [weak self] in
            do {
                let dubTrack = try await AIDubbingSynthesizer.shared.synthesizeDubbingTrack(
                    from: track,
                    outputDirectory: sidecarDir,
                    voiceName: voice,
                    originalDuckingFactor: ducking,
                    muteOriginalDuringDub: muteOrig
                ) { [weak self] prog, msg in
                    Task { @MainActor [weak self] in
                        guard let self, self.jobRuns[.dubbing] == run, self.isSynthesizingDubbing else { return }
                        self.dubbingProgress = prog
                        self.dubbingStatusMessage = msg
                    }
                }
                guard let self, self.jobRuns[.dubbing] == run, !Task.isCancelled else { return }
                self.isSynthesizingDubbing = false
                self.dubbingProgress = 1.0
                self.dubbingStatusMessage = ""
                guard self.project.id == snapshot.id, Self.sameTiming(snapshot.clips, self.project.clips),
                      self.project.dubbingTrack == snapshot.dubbingTrack,
                      self.project.subtitleTracks.first(where: { $0.id == track.id }) == track else {
                    self.errorMessage = "영상 구간, 자막 또는 더빙 설정이 변경되어 더빙을 적용하지 않았습니다."
                    return
                }
                self.mutateProject(rebuildComposition: true) { proj in
                    proj.dubbingTrack = dubTrack
                }
                self.statusMessage = "\(dubTrack.name) (\(dubTrack.segments.count)문장) 생성 완료"
            } catch is CancellationError {
                guard let self, self.jobRuns[.dubbing] == run, !Task.isCancelled else { return }
                self.isSynthesizingDubbing = false
                self.dubbingStatusMessage = ""
            } catch {
                guard let self, self.jobRuns[.dubbing] == run, !Task.isCancelled else { return }
                self.isSynthesizingDubbing = false
                self.dubbingStatusMessage = ""
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelDubbingSynthesis() {
        jobRuns[.dubbing] = nil
        dubbingTask?.cancel()
        dubbingTask = nil
        isSynthesizingDubbing = false
        dubbingStatusMessage = ""
    }

    func removeDubbingTrack() {
        guard project.dubbingTrack != nil else { return }
        mutateProject(rebuildComposition: true) { proj in
            proj.dubbingTrack = nil
        }
        statusMessage = "AI 더빙 트랙을 제거했습니다."
    }

    func updateDubbingTrack(_ transform: (inout AudioDubbingTrack) -> Void) {
        guard project.dubbingTrack != nil else { return }
        mutateProject(rebuildComposition: true) { proj in
            if var dub = proj.dubbingTrack {
                transform(&dub)
                proj.dubbingTrack = dub
            }
        }
    }

    // MARK: - 기능 #3: Apple Vision 프라이버시 블러 / 모자이크 자동 추적

    func updatePrivacyBlur(_ transform: (inout PrivacyBlurConfig) -> Void) {
        mutateProject(rebuildComposition: !isUsingMPVEngine) { proj in
            transform(&proj.privacyBlur)
        }
    }

    func runPrivacyTracking() {
        guard !isTrackingPrivacy, !project.clips.isEmpty else { return }
        let snapshot = project
        let blurFaces = snapshot.privacyBlur.blurFaces
        let blurText = snapshot.privacyBlur.blurScreenText
        let excludePrimary = snapshot.privacyBlur.excludePrimarySpeaker
        guard blurFaces || blurText else {
            errorMessage = "얼굴 가리기 또는 개인정보 텍스트 가리기 중 하나 이상을 선택해주세요."
            return
        }

        let run = UUID()
        jobRuns[.privacy] = run
        privacyTask?.cancel()
        isTrackingPrivacy = true
        privacyProgress = 0
        privacyStatusMessage = "Apple Vision 프라이버시 추적 시작…"
        errorMessage = nil

        privacyTask = Task(priority: .utility) { [weak self] in
            let boxes = await VisionPrivacyTracker.shared.trackPrivacyRegions(
                project: snapshot,
                blurFaces: blurFaces,
                blurScreenText: blurText,
                excludePrimarySpeaker: excludePrimary
            ) { [weak self] prog, msg in
                Task { @MainActor [weak self] in
                    guard let self, self.jobRuns[.privacy] == run, self.isTrackingPrivacy else { return }
                    self.privacyProgress = prog
                    self.privacyStatusMessage = msg
                }
            }
            guard let self, self.jobRuns[.privacy] == run, !Task.isCancelled else { return }
            self.isTrackingPrivacy = false
            self.privacyProgress = 1.0
            self.privacyStatusMessage = ""
            guard self.project.id == snapshot.id, Self.sameTiming(snapshot.clips, self.project.clips),
                  self.project.privacyBlur == snapshot.privacyBlur else {
                self.errorMessage = "영상 구간 또는 가리기 설정이 변경되어 추적 결과를 적용하지 않았습니다."
                return
            }
            self.mutateProject(rebuildComposition: !self.isUsingMPVEngine) { proj in
                proj.privacyBlur.isEnabled = !boxes.isEmpty
                proj.privacyBlur.boxes = boxes
            }
            self.statusMessage = boxes.isEmpty
                ? "가릴 대상(행인 얼굴·민감 텍스트)이 감지되지 않았습니다."
                : "프라이버시 영역 \(boxes.count)개 추적 및 마스킹 적용 완료"
        }
    }

    func cancelPrivacyTracking() {
        jobRuns[.privacy] = nil
        privacyTask?.cancel()
        privacyTask = nil
        isTrackingPrivacy = false
        privacyStatusMessage = ""
    }

    func clearPrivacyBoxes() {
        mutateProject(rebuildComposition: !isUsingMPVEngine) { proj in
            proj.privacyBlur.boxes.removeAll()
            proj.privacyBlur.isEnabled = false
        }
        statusMessage = "프라이버시 블러 영역을 초기화했습니다."
    }

    // MARK: - 선택 자막 즉시 AI 번역

    enum CueTranslationApplyMode: Sendable {
        case replaceText
        case addToTranslationTrack
    }

    struct PendingAppleCueTranslation: Equatable, Sendable {
        let id: UUID
        let trackID: UUID
        let cueID: UUID
        let text: String
        let startTime: TimeInterval
        let endTime: TimeInterval
        let sourceLanguageCode: String?
        let targetLanguageCode: String
        let applyMode: CueTranslationApplyMode
    }

    func translateSelectedCue(using appModel: AppModel, applyMode: CueTranslationApplyMode = .replaceText) {
        guard !isTranslatingCue else { return }
        guard let track = selectedTrack, let cue = selectedCue else { return }
        let sourceText = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceText.isEmpty else {
            errorMessage = "번역할 자막 내용이 비어 있습니다."
            return
        }

        let targetLanguage = appModel.selectedLanguage.isEmpty ? "ko" : appModel.selectedLanguage
        let sourceLanguage = appModel.sourceLanguage.isEmpty ? nil : appModel.sourceLanguage
        let options = appModel.currentProcessingOptions()
        let request = PendingAppleCueTranslation(
            id: UUID(),
            trackID: track.id,
            cueID: cue.id,
            text: sourceText,
            startTime: cue.startTime,
            endTime: cue.endTime,
            sourceLanguageCode: sourceLanguage,
            targetLanguageCode: targetLanguage,
            applyMode: applyMode
        )

        isTranslatingCue = true
        statusMessage = "자막 번역 중…"
        cueTranslationTask?.cancel()

        let activeEngine = appModel.translationEngine
        switch activeEngine {
        case .managedLlama:
            cueTranslationTask = Task { [weak self] in
                do {
                    try await ManagedRuntimeManager.shared.ensureReady(.translation)
                    let endpoint = ManagedRuntimeRole.translation.baseURL.appendingPathComponent("v1/chat/completions").absoluteString
                    let apiKey = ManagedRuntimeManager.shared.authorization(for: .translation)
                    let modelName = ManagedRuntimeManager.shared.selected(.translation)?.filename ?? "local-model"
                    let translated = try await Self.translateViaOpenAICompatible(
                        text: sourceText,
                        targetLanguage: targetLanguage,
                        endpoint: endpoint,
                        model: modelName,
                        apiKey: apiKey
                    )
                    guard let self, !Task.isCancelled else { return }
                    self.applyTranslatedCueResult(request: request, translatedText: translated)
                } catch is CancellationError {
                    self?.isTranslatingCue = false
                } catch {
                    self?.isTranslatingCue = false
                    self?.errorMessage = "로컬 번역 실패: \(error.localizedDescription)"
                }
            }

        case .externalOpenAI:
            let endpoint = options.externalServerEndpoint ?? ""
            let model = options.externalServerModel ?? ""
            let apiKey = options.externalServerAPIKey ?? ""
            cueTranslationTask = Task { [weak self] in
                do {
                    let translated = try await Self.translateViaOpenAICompatible(
                        text: sourceText,
                        targetLanguage: targetLanguage,
                        endpoint: endpoint,
                        model: model,
                        apiKey: apiKey
                    )
                    guard let self, !Task.isCancelled else { return }
                    self.applyTranslatedCueResult(request: request, translatedText: translated)
                } catch is CancellationError {
                    self?.isTranslatingCue = false
                } catch {
                    self?.isTranslatingCue = false
                    self?.errorMessage = "외부 LLM 번역 실패: \(error.localizedDescription)"
                }
            }

        case .azure:
            let azureKey = options.azureAPIKey ?? ""
            let azureReg = options.azureRegion ?? ""
            cueTranslationTask = Task { [weak self] in
                do {
                    let client = AzureTranslatorClient(apiKey: azureKey, region: azureReg)
                    let translated = try await client.translate(sourceText, targetLanguage: targetLanguage)
                    guard let self, !Task.isCancelled else { return }
                    self.applyTranslatedCueResult(request: request, translatedText: translated)
                } catch is CancellationError {
                    self?.isTranslatingCue = false
                } catch {
                    self?.isTranslatingCue = false
                    self?.errorMessage = "Azure 번역 실패: \(error.localizedDescription)"
                }
            }

        case .localAPI:
            let localSettings = options.localTranslationAPI ?? appModel.localTranslationAPI
            let localKey = options.localTranslationAPIKey ?? ""
            cueTranslationTask = Task { [weak self] in
                do {
                    let client = CustomLocalTranslatorClient(
                        settings: localSettings,
                        apiKey: localKey
                    )
                    let translated = try await client.translate(
                        sourceText,
                        source: sourceLanguage ?? "auto",
                        target: targetLanguage
                    )
                    guard let self, !Task.isCancelled else { return }
                    self.applyTranslatedCueResult(request: request, translatedText: translated)
                } catch is CancellationError {
                    self?.isTranslatingCue = false
                } catch {
                    self?.isTranslatingCue = false
                    self?.errorMessage = "로컬 API 번역 실패: \(error.localizedDescription)"
                }
            }

        case .appleTranslation, .mlx, .appleFoundation:
            // 내장 Apple Translation 프레임워크(.translationTask)로 즉시 온디바이스 번역합니다.
            pendingAppleCueTranslation = request
        }
    }

    func applyTranslatedCueResult(request: PendingAppleCueTranslation, translatedText: String) {
        let cleaned = translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        isTranslatingCue = false
        pendingAppleCueTranslation = nil
        guard !cleaned.isEmpty else {
            errorMessage = "번역 결과가 비어 있습니다."
            return
        }

        switch request.applyMode {
        case .replaceText:
            let updated = EditTimelineEngine.updateCue(
                in: project,
                trackID: request.trackID,
                cueID: request.cueID,
                text: cleaned
            )
            commitProject(updated, rebuildComposition: false)
            statusMessage = "선택한 자막을 번역해 반영했습니다."

        case .addToTranslationTrack:
            var copy = project
            let targetTrackID: UUID
            if let existing = copy.subtitleTracks.first(where: { $0.id != request.trackID && $0.language == request.targetLanguageCode }) {
                targetTrackID = existing.id
            } else {
                let newTrack = EditableSubtitleTrack(
                    name: "번역 자막 (\(request.targetLanguageCode))",
                    language: request.targetLanguageCode,
                    isVisible: true,
                    style: SubtitleRenderStyle(),
                    cues: []
                )
                copy.subtitleTracks.insert(newTrack, at: 0)
                targetTrackID = newTrack.id
            }
            let result = EditTimelineEngine.addCue(
                in: copy,
                trackID: targetTrackID,
                startTime: request.startTime,
                duration: max(EditTimelineEngine.minimumCueDuration, request.endTime - request.startTime),
                text: cleaned
            )
            commitProject(result.project, rebuildComposition: false)
            selectedTrackID = targetTrackID
            selectedCueID = result.cueID
            statusMessage = "번역 자막 트랙에 추가했습니다."
        }
    }

    func failAppleCueTranslation(_ message: String) {
        isTranslatingCue = false
        pendingAppleCueTranslation = nil
        errorMessage = message
    }

    private static func translateViaOpenAICompatible(
        text: String,
        targetLanguage: String,
        endpoint: String,
        model: String,
        apiKey: String
    ) async throws -> String {
        guard let config = ExternalLLMClient.Configuration(
            endpoint: endpoint,
            model: model,
            apiKey: apiKey
        ) else {
            throw VideoLingoError.modelUnavailable("번역 서버 주소와 모델 설정을 확인해주세요.")
        }
        let targetName = VideoLingoLanguageCatalog.englishName(for: targetLanguage)
        let client = ExternalLLMClient(configuration: config, timeout: 45, maxAttempts: 2)
        return try await client.complete(
            instructions: "You are a concise subtitle translator. Translate the user's subtitle into natural \(targetName). Output only the translated subtitle text with no quotes or explanations.",
            prompt: text,
            maximumTokens: 512
        )
    }

    // MARK: - 클립 편집

    func addClipsWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "타임라인에 추가할 영상을 선택하세요"
        panel.allowedContentTypes = [.mpeg4Movie, .movie, .audiovisualContent]
        panel.allowsMultipleSelection = true
        PanelLocationMemory.restore(into: panel, purpose: .video)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        PanelLocationMemory.remember(first: panel.urls, purpose: .video)
        addClips(panel.urls)
    }

    func addClips(_ urls: [URL], at time: Double? = nil) {
        let targetURLs: [URL]
        if let remaining = remainingTimelineVideoSlots {
            guard remaining > 0 else {
                statusMessage = "현재 최대 영상 설정(\(timelineMaxVideoLimit)개)에 도달했습니다. 타임라인 상단 ‘\(timelineVideoLimitBadge)’에서 한도를 늘리거나 ‘무제한’으로 변경하세요."
                return
            }
            targetURLs = Array(urls.prefix(remaining))
            if targetURLs.count < urls.count {
                statusMessage = "최대 영상 설정(\(timelineMaxVideoLimit)개)에 맞춰 \(targetURLs.count)개만 추가합니다. 무제한 설정으로 변경할 수 있습니다."
            }
        } else {
            targetURLs = urls
        }
        let projectID = project.id
        Task { [weak self] in
            var newSegments: [VideoClipSegment] = []
            for rawURL in targetURLs {
                let std = rawURL.standardizedFileURL
                let asset = AVURLAsset(url: std)
                var dur = (try? await asset.load(.duration).seconds) ?? 0
                let hasVideo = (try? await asset.loadTracks(withMediaType: .video).isEmpty) == false
                if !dur.isFinite || dur <= 0.2 || !hasVideo {
                    guard let info = await VideoCompatibilityInspector.shared.inspect(url: std)?.info,
                          info.width > 0, info.duration.isFinite, info.duration > 0.2 else { continue }
                    dur = info.duration
                }
                let bin = self?.project.mediaBin.first { $0.sourcePath == std.path }
                newSegments.append(VideoClipSegment(
                    sourcePath: std.path(percentEncoded: false),
                    sourceDuration: dur, sourceStart: bin?.inPoint ?? 0, sourceEnd: bin?.outPoint
                ))
            }
            guard let self, self.project.id == projectID else { return }
            if newSegments.count != urls.count { self.errorMessage = "일부 영상 파일을 읽을 수 없습니다." }
            guard !newSegments.isEmpty else { return }
            if self.primarySourceURL == nil {
                self.primarySourceURL = newSegments[0].sourceURL
            }
            self.mutateProject(rebuildComposition: true) { proj in
                let oldPlacements = EditTimelineEngine.clipPlacements(in: proj.clips)
                let insertIdx = self.insertionIndex(at: time ?? .infinity)
                if insertIdx < oldPlacements.count {
                    let insertAt = oldPlacements[insertIdx].timelineStart
                    let shift = newSegments.reduce(0) { $0 + $1.effectiveDuration }
                    Self.shiftSubtitleCues(in: &proj, from: insertAt, by: shift)
                }
                proj.clips.insert(contentsOf: newSegments, at: insertIdx)
                if proj.subtitleTracks.isEmpty {
                    proj.subtitleTracks.append(EditableSubtitleTrack(name: "자막 1", language: self.preferredSubtitleLanguage))
                }
            }
            self.selectedClipID = newSegments.last?.id
            if self.selectedTrackID == nil {
                self.selectedTrackID = self.project.subtitleTracks.first?.id
            }
            self.statusMessage = "클립 \(newSegments.count)개를 타임라인에 추가했습니다."
            self.importSubtitlesForClips(newSegments)
        }
    }

    /// 타임라인 중간에 클립을 삽입할 때 이후 구간의 자막 큐를 삽입 길이만큼 뒤로 밀어 싱크를 유지합니다.
    static func shiftSubtitleCues(in project: inout VideoEditProject, from insertTime: Double, by delta: Double) {
        guard delta > 0.01 else { return }
        for tIdx in project.subtitleTracks.indices {
            for cIdx in project.subtitleTracks[tIdx].cues.indices {
                if project.subtitleTracks[tIdx].cues[cIdx].startTime >= insertTime - 0.05 {
                    project.subtitleTracks[tIdx].cues[cIdx].startTime += delta
                    project.subtitleTracks[tIdx].cues[cIdx].endTime += delta
                } else if project.subtitleTracks[tIdx].cues[cIdx].endTime > insertTime {
                    project.subtitleTracks[tIdx].cues[cIdx].endTime = max(
                        project.subtitleTracks[tIdx].cues[cIdx].startTime + 0.2,
                        insertTime
                    )
                }
            }
        }
    }

    /// 새로 추가된 클립들의 원본 자막(.videolingo 사이드카 · 같은 이름 .srt/.vtt · 현재 세션 자막)을 찾아
    /// 클립의 [sourceStart...sourceEnd] 구간만 타임라인 시각에 맞춰 자동으로 자막 트랙에 추가합니다.
    func importSubtitlesForClips(_ clips: [VideoClipSegment], translationOnly: Bool = false) {
        guard !clips.isEmpty else { return }
        let projectID = project.id
        let preferredLang = preferredSubtitleLanguage.isEmpty ? "ko" : preferredSubtitleLanguage
        let preferredModel = preferredTranslationModel
        let showOriginal = showOriginalSubtitlesPreferred
        let cachedPrimary = primarySourceSubtitleCache
        let clipSnapshots = clips

        Task.detached(priority: .utility) { [weak self] in
            var discoveredByPath: [String: (translated: [EditableSubtitleCue], original: [EditableSubtitleCue])] = [:]
            let uniquePaths = Array(Set(clipSnapshots.map(\.sourcePath)))

            for path in uniquePaths {
                let url = URL(fileURLWithPath: path)
                let loaded = Self.discoverSourceSubtitleCues(
                    for: url,
                    preferredLanguage: preferredLang,
                    preferredTranslationModel: preferredModel
                )
                if !loaded.translated.isEmpty || !loaded.original.isEmpty {
                    discoveredByPath[path] = loaded
                } else if let cached = cachedPrimary, cached.path == path {
                    discoveredByPath[path] = (cached.translated, cached.original)
                }
            }

            guard translationOnly || !discoveredByPath.isEmpty else { return }

            await MainActor.run { [weak self] in
                guard let self, self.project.id == projectID else { return }
                let placements = EditTimelineEngine.clipPlacements(in: self.project.clips)
                let placementByID = Dictionary(uniqueKeysWithValues: placements.map { ($0.clip.id, $0) })

                var mappedTranslated: [EditableSubtitleCue] = []
                var mappedOriginal: [EditableSubtitleCue] = []

                for clip in clipSnapshots {
                    guard let placement = placementByID[clip.id],
                          let sourceCues = discoveredByPath[clip.sourcePath] else { continue }
                    let current = placement.clip
                    guard current.sourcePath == clip.sourcePath else { continue }

                    func remap(_ cues: [EditableSubtitleCue]) -> [EditableSubtitleCue] {
                        cues.compactMap { cue in
                            guard let span = current.sceneInterval(start: cue.startTime, end: cue.endTime) else { return nil }
                            let tlStart = placement.timelineStart + span.lowerBound
                            let tlEnd = placement.timelineStart + span.upperBound
                            return EditableSubtitleCue(
                                startTime: tlStart,
                                endTime: tlEnd,
                                text: cue.text,
                                speaker: cue.speaker
                            ).speaking(current.words(of: cue, from: tlStart, to: tlEnd))
                        }
                    }

                    mappedTranslated.append(contentsOf: remap(sourceCues.translated))
                    mappedOriginal.append(contentsOf: remap(sourceCues.original))
                }

                if translationOnly {
                    guard !mappedTranslated.isEmpty else {
                        self.errorMessage = "V1 클립에서 \(preferredLang.uppercased()) 번역 결과를 찾지 못했습니다. 번역 언어와 .videolingo 폴더를 확인하세요."
                        return
                    }
                    mappedTranslated.sort { $0.startTime < $1.startTime }
                    let existing = self.project.subtitleTracks.first { track in
                        track.cues.count == mappedTranslated.count && zip(track.cues, mappedTranslated).allSatisfy {
                            $0.text == $1.text && abs($0.startTime - $1.startTime) < 0.001 && abs($0.endTime - $1.endTime) < 0.001
                        }
                    }
                    let track = existing ?? EditableSubtitleTrack(name: "\(preferredLang.uppercased()) 번역 자막",
                        language: preferredLang, isVisible: true, cues: mappedTranslated)
                    if self.project.subtitleTracks.first?.id != track.id || !track.isVisible {
                        self.mutateProject { project in
                            project.subtitleTracks.removeAll { $0.id == track.id }
                            var primary = track
                            primary.isVisible = true
                            project.subtitleTracks.insert(primary, at: 0)
                        }
                    }
                    self.selectedTrackID = track.id
                    self.selectedCueID = track.cues.first?.id
                    self.statusMessage = "번역 \(track.cues.count)줄을 편집 대사로 선택했습니다."
                    return
                }
                guard !mappedTranslated.isEmpty || !mappedOriginal.isEmpty else { return }

                var addedCount = 0
                @MainActor func appendUnique(_ incoming: [EditableSubtitleCue], to trackIndex: Int) {
                    var existing = self.project.subtitleTracks[trackIndex].cues
                    for cue in incoming {
                        let dup = existing.contains {
                            abs($0.startTime - cue.startTime) < 0.15 &&
                            abs($0.endTime - cue.endTime) < 0.15 &&
                            $0.text == cue.text
                        }
                        if !dup {
                            existing.append(cue)
                            addedCount += 1
                        }
                    }
                    existing.sort { lhs, rhs in
                        if abs(lhs.startTime - rhs.startTime) > 0.001 { return lhs.startTime < rhs.startTime }
                        return lhs.endTime < rhs.endTime
                    }
                    self.project.subtitleTracks[trackIndex].cues = existing
                }

                if !mappedTranslated.isEmpty {
                    let primaryIdx: Int
                    let own = self.project.subtitleTracks.indices.filter { !ScreenCaptionModel.owns(self.project.subtitleTracks[$0]) }
                    if let idx = own.first(where: { self.project.subtitleTracks[$0].language.lowercased() == preferredLang.lowercased() }) ?? own.first {
                        primaryIdx = idx
                    } else {
                        self.project.subtitleTracks.append(EditableSubtitleTrack(
                            name: "\(preferredLang.uppercased()) 번역 자막",
                            language: preferredLang,
                            isVisible: true,
                            style: SubtitleRenderStyle()
                        ))
                        primaryIdx = self.project.subtitleTracks.count - 1
                    }
                    appendUnique(mappedTranslated, to: primaryIdx)

                    if !mappedOriginal.isEmpty {
                        let originalIdx: Int
                        if let idx = self.project.subtitleTracks.indices.first(where: { $0 != primaryIdx && !ScreenCaptionModel.owns(self.project.subtitleTracks[$0]) }) {
                            originalIdx = idx
                        } else {
                            self.project.subtitleTracks.append(EditableSubtitleTrack(
                                name: "원문 STT 자막",
                                language: "auto",
                                isVisible: showOriginal,
                                style: .secondaryOriginal
                            ))
                            originalIdx = self.project.subtitleTracks.count - 1
                        }
                        appendUnique(mappedOriginal, to: originalIdx)
                    }
                } else if !mappedOriginal.isEmpty {
                    let targetIdx: Int
                    if let idx = self.project.subtitleTracks.firstIndex(where: { !ScreenCaptionModel.owns($0) }) {
                        targetIdx = idx
                    } else {
                        self.project.subtitleTracks.append(EditableSubtitleTrack(
                            name: "자막 1",
                            language: preferredLang,
                            isVisible: true,
                            style: SubtitleRenderStyle()
                        ))
                        targetIdx = self.project.subtitleTracks.count - 1
                    }
                    appendUnique(mappedOriginal, to: targetIdx)
                }

                guard addedCount > 0 else { return }
                if self.selectedTrackID == nil {
                    self.selectedTrackID = self.project.subtitleTracks.first?.id
                }
                self.scheduleAutoSave()
                self.statusMessage = "\(self.statusMessage) (자막 \(addedCount)줄 자동 추가)"
            }
        }
    }

    nonisolated static func discoverSourceSubtitleCues(
        for mediaURL: URL,
        preferredLanguage: String,
        preferredTranslationModel: String
    ) -> (translated: [EditableSubtitleCue], original: [EditableSubtitleCue]) {
        let lang = preferredLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        func exported(_ language: String?) -> [EditableSubtitleCue] {
            MediaSidecarStore.exportedCues(for: mediaURL, language: language, model: preferredTranslationModel).map {
                EditableSubtitleCue(startTime: $0.startTime, endTime: $0.endTime, text: $0.text)
            }
        }
        let target = lang.isEmpty ? "ko" : lang
        // 1) .videolingo 사이드카(번역 + 원문 STT) 우선 탐색
        if let sidecar = try? MediaSidecarStore.discoverResults(
            for: mediaURL,
            preferredLanguage: lang.isEmpty ? "ko" : lang,
            preferredTranslationModel: preferredTranslationModel
        ), !sidecar.transcripts.isEmpty {
            let translationMap = Dictionary(sidecar.translations.map { ($0.transcriptID, $0) }, uniquingKeysWith: { _, latest in latest })
            let aligned = SentenceAlignmentGrouper.group(
                transcript: sidecar.transcripts,
                translations: translationMap
            )
            let translated = aligned.compactMap { item -> EditableSubtitleCue? in
                let text = (item.translatedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return EditableSubtitleCue(
                    startTime: item.startTime,
                    endTime: max(item.startTime + 0.2, item.endTime),
                    text: text,
                    speaker: item.speaker
                )
            }
            let original = aligned.compactMap { item -> EditableSubtitleCue? in
                let text = item.originalText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return EditableSubtitleCue(
                    startTime: item.startTime,
                    endTime: max(item.startTime + 0.2, item.endTime),
                    text: text,
                    speaker: item.speaker
                ).speaking(item.words)
            }
            return (translated.isEmpty ? exported(target) : translated, original)
        }
        let saved = (exported(target), exported(nil))
        if !saved.0.isEmpty || !saved.1.isEmpty { return saved }

        // 2) 영상 옆 같은 이름의 .srt / .vtt 파일 자동 감지
        let base = mediaURL.deletingPathExtension()
        let fm = FileManager.default
        var candidates: [URL] = []
        if !lang.isEmpty {
            candidates.append(URL(fileURLWithPath: "\(base.path).\(lang).srt"))
            candidates.append(URL(fileURLWithPath: "\(base.path).\(lang).vtt"))
        }
        candidates.append(base.appendingPathExtension("srt"))
        candidates.append(base.appendingPathExtension("vtt"))

        for fileURL in candidates where fm.fileExists(atPath: fileURL.path) {
            if let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                let parsed = SubtitleParser.parse(text)
                if !parsed.isEmpty {
                    let cues = parsed.map { cue in
                        EditableSubtitleCue(
                            startTime: cue.startTime,
                            endTime: max(cue.startTime + 0.2, cue.endTime),
                            text: cue.text
                        )
                    }
                    return ([], cues)
                }
            }
        }
        return ([], [])
    }

    // MARK: - AI 클립 소개 자막 (화면 분석 + 테마별 생성)

    func cancelClipIntroSubtitleGeneration() {
        introRun = UUID()
        clipIntroTask?.cancel()
        clipIntroTask = nil
        isGeneratingClipIntroSubtitles = false
        clipIntroSubtitleStatus = "취소되었습니다."
    }

    func generateClipIntroSubtitles(
        appModel: AppModel,
        replaceExistingIntroTrack: Bool = true
    ) {
        guard !project.clips.isEmpty else {
            clipIntroSubtitleError = "소개 자막을 생성할 타임라인 클립이 없습니다."
            return
        }
        introRun = UUID()
        clipIntroTask?.cancel()
        isGeneratingClipIntroSubtitles = true
        clipIntroSubtitleError = nil
        clipIntroSubtitleStatus = "클립 화면 분석 준비 중…"

        let projectSnapshot = project
        let theme = selectedClipIntroTheme
        let displayDur = clipIntroDisplayDuration
        let zone = clipIntroPositionZone
        let customNote = clipIntroCustomInstruction
        let lang = preferredSubtitleLanguage.isEmpty ? "ko" : preferredSubtitleLanguage

        let token = introRun
        clipIntroTask = Task(priority: .utility) { [weak self] in
            guard let self, self.introRun == token else { return }
            defer { if self.introRun == token { self.clipIntroTask = nil; self.isGeneratingClipIntroSubtitles = false } }
            let llm = try? await AIEditPlannerService.resolveLLM(
                preference: EditingLLMSettings.shared.preference,
                appModel: appModel
            )
            do {
                let outcome = try await ClipIntroSubtitleService.shared.generate(
                    project: projectSnapshot,
                    theme: theme,
                    displayDuration: displayDur,
                    positionZone: zone,
                    customInstruction: customNote,
                    language: lang,
                    llm: llm,
                    onProgress: { [weak self] msg in
                        Task { @MainActor [weak self] in
                            guard self?.introRun == token, self?.isGeneratingClipIntroSubtitles == true else { return }
                            self?.clipIntroSubtitleStatus = msg
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                guard self.project.id == projectSnapshot.id else { return }
                guard Self.sameTiming(projectSnapshot.clips, self.project.clips) else {
                    self.clipIntroSubtitleError = "영상 구간이 바뀌어 소개 자막을 적용하지 않았습니다. 다시 생성하세요."
                    return
                }
                let existing = self.project.subtitleTracks.filter { $0.name.hasPrefix(ClipIntroSubtitleEngine.trackNamePrefix) }
                let previous = projectSnapshot.subtitleTracks.filter { $0.name.hasPrefix(ClipIntroSubtitleEngine.trackNamePrefix) }
                self.mutateProject(rebuildComposition: false) { proj in
                    if replaceExistingIntroTrack && existing == previous {
                        proj.subtitleTracks.removeAll { $0.name.hasPrefix(ClipIntroSubtitleEngine.trackNamePrefix) }
                    }
                    proj.subtitleTracks.insert(outcome.track, at: 0)
                }
                self.selectedTrackID = outcome.track.id
                self.selectedCueID = outcome.track.cues.first?.id
                self.isGeneratingClipIntroSubtitles = false
                self.clipIntroSubtitleStatus = "\(theme.title) 테마 소개 자막 \(outcome.track.cues.count)개 생성 완료 (\(outcome.engineLabel))"
                if let reason = outcome.fallbackReason, !outcome.usedLLM {
                    self.clipIntroSubtitleError = "LLM 대신 화면 분석 기본 문구로 생성됨: \(reason)"
                } else {
                    self.clipIntroSubtitleError = nil
                }
                self.statusMessage = "✨ '\(theme.title)' 테마 클립 소개 자막 \(outcome.track.cues.count)개를 생성했습니다 (⌘Z 되돌리기)."
            } catch is CancellationError {
                guard self.introRun == token else { return }
                self.isGeneratingClipIntroSubtitles = false
            } catch {
                guard self.introRun == token else { return }
                self.isGeneratingClipIntroSubtitles = false
                self.clipIntroSubtitleError = error.localizedDescription
                self.clipIntroSubtitleStatus = ""
            }
        }
    }

    // MARK: - 편집 클립용 새 STT 및 번역 자막 생성

    func cancelClipSTTGeneration() {
        speechRun = UUID()
        clipSTTTask?.cancel()
        clipSTTTask = nil
        isGeneratingClipSTT = false
        clipSTTStatus = "STT 생성이 취소되었습니다."
    }

    /// 현재 타임라인에 생성된 모든 클립 전체에 대해 원클릭으로 새 STT 원문 및 번역 자막을 즉시 생성합니다.
    func generateFullSubtitlesForAllClips(appModel: AppModel) {
        guard !isGeneratingClipSTT else { return }
        clipSTTScope = .allClips
        clipSTTReplaceExisting = true
        clipSTTIncludeTranslation = true
        if !preferredSubtitleLanguage.isEmpty {
            clipSTTTargetLanguage = preferredSubtitleLanguage
        }
        generateSTTForEditedClips(appModel: appModel)
    }

    func generateSTTForEditedClips(appModel: AppModel) {
        let allPlacements = EditTimelineEngine.clipPlacements(in: project.clips)
        guard !allPlacements.isEmpty else {
            clipSTTError = "음성 인식을 실행할 타임라인 클립이 없습니다."
            return
        }

        let targetPlacements: [TimelineClipPlacement]
        if clipSTTScope == .selectedClip {
            if let selID = selectedClipID, let match = allPlacements.first(where: { $0.clip.id == selID }) {
                targetPlacements = [match]
            } else {
                targetPlacements = [allPlacements[0]]
            }
        } else {
            targetPlacements = allPlacements
        }

        speechRun = UUID()
        clipSTTTask?.cancel()
        isGeneratingClipSTT = true
        clipSTTProgress = 0.02
        clipSTTError = nil
        clipSTTStatus = "STT 엔진 준비 중…"

        let projectID = project.id
        let scope = clipSTTScope
        let srcLang = clipSTTSourceLanguage
        let includeTrans = clipSTTIncludeTranslation
        let targetLang = clipSTTTargetLanguage.isEmpty ? (preferredSubtitleLanguage.isEmpty ? "ko" : preferredSubtitleLanguage) : clipSTTTargetLanguage
        let requestedReplace = clipSTTReplaceExisting
        let inputTracks = project.subtitleTracks
        let inputClips = project.clips
        let whisperModelID = appModel.sttModel
        let modelsURL = (try? AppPaths().models) ?? FileManager.default.temporaryDirectory

        let token = speechRun
        clipSTTTask = Task(priority: .utility) { [weak self] in
            guard let self, self.speechRun == token else { return }
            defer { if self.speechRun == token { self.clipSTTTask = nil; self.isGeneratingClipSTT = false } }

            // 1) 자체 whisper.cpp 서버가 설치되어 있으면 우선 준비, 없으면 XPC WhisperKit 자동 폴백
            var managedSTTKey: String? = nil
            let runtime = ManagedRuntimeManager.shared
            runtime.refreshInstalled()
            if let sttModel = runtime.selected(.stt), runtime.installed.contains(sttModel.id) {
                self.clipSTTStatus = "자체 whisper.cpp 서버(\(sttModel.name)) 준비 중…"
                if (try? await runtime.ensureReady(.stt)) != nil {
                    managedSTTKey = runtime.authorization(for: .stt)
                }
            }

            // 2) 번역 자막 함께 생성 옵션이면 LLM 미리 확보
            var translationLLM: ResolvedAIEditLLM? = nil
            if includeTrans {
                translationLLM = try? await AIEditPlannerService.resolveLLM(
                    preference: EditingLLMSettings.shared.preference,
                    appModel: appModel
                )
            }

            do {
                let outcome = try await EditorClipSTTService.shared.generate(
                    placements: targetPlacements,
                    sourceLanguage: srcLang,
                    includeTranslation: includeTrans,
                    targetLanguage: targetLang,
                    whisperModelID: whisperModelID,
                    modelsURL: modelsURL,
                    managedSTTAPIKey: managedSTTKey,
                    translationLLM: translationLLM,
                    onProgress: { [weak self] prog, msg in
                        Task { @MainActor [weak self] in
                            guard self?.speechRun == token, self?.isGeneratingClipSTT == true else { return }
                            self?.clipSTTProgress = prog
                            self?.clipSTTStatus = msg
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                guard self.project.id == projectID else { return }

                guard Self.sameTiming(inputClips, self.project.clips) else {
                    self.clipSTTError = "영상 구간이 바뀌어 자막을 적용하지 않았습니다. 다시 생성하세요."
                    return
                }
                let replaceExisting = requestedReplace && inputTracks == self.project.subtitleTracks
                let hasTranslation = !outcome.translatedCues.isEmpty
                var primaryTrackID: UUID?

                self.mutateProject(rebuildComposition: false) { proj in
                    func overlapsCovered(_ cue: EditableSubtitleCue) -> Bool {
                        outcome.coveredRanges.contains { range in
                            cue.endTime > range.lowerBound + 0.05 && cue.startTime < range.upperBound - 0.05
                        }
                    }

                    let originalTrackName = "클립 STT 원문 자막"
                    let translatedTrackName = "\(targetLang.uppercased()) 클립 번역 자막"

                    if replaceExisting && scope == .selectedClip {
                        // 선택 클립 구간만 기존 트랙에서 교체하고 나머지 클립 자막은 보존
                        if hasTranslation {
                            let tIdx: Int
                            if let existing = proj.subtitleTracks.firstIndex(where: {
                                !$0.name.hasPrefix(ClipIntroSubtitleEngine.trackNamePrefix) && !ScreenCaptionModel.owns($0) && $0.language.lowercased() == targetLang.lowercased()
                            }) {
                                tIdx = existing
                            } else {
                                proj.subtitleTracks.insert(EditableSubtitleTrack(
                                    name: translatedTrackName,
                                    language: targetLang,
                                    isVisible: true,
                                    style: SubtitleRenderStyle()
                                ), at: 0)
                                tIdx = 0
                            }
                            proj.subtitleTracks[tIdx].cues.removeAll(where: overlapsCovered)
                            proj.subtitleTracks[tIdx].cues.append(contentsOf: outcome.translatedCues)
                            proj.subtitleTracks[tIdx].cues.sort { $0.startTime < $1.startTime }
                            primaryTrackID = proj.subtitleTracks[tIdx].id

                            let oIdx: Int
                            if let existing = proj.subtitleTracks.indices.first(where: {
                                $0 != tIdx && !proj.subtitleTracks[$0].name.hasPrefix(ClipIntroSubtitleEngine.trackNamePrefix)
                                    && !ScreenCaptionModel.owns(proj.subtitleTracks[$0])
                            }) {
                                oIdx = existing
                            } else {
                                proj.subtitleTracks.append(EditableSubtitleTrack(
                                    name: originalTrackName,
                                    language: outcome.detectedLanguage,
                                    isVisible: false,
                                    style: .secondaryOriginal
                                ))
                                oIdx = proj.subtitleTracks.count - 1
                            }
                            proj.subtitleTracks[oIdx].cues.removeAll(where: overlapsCovered)
                            proj.subtitleTracks[oIdx].cues.append(contentsOf: outcome.originalCues)
                            proj.subtitleTracks[oIdx].cues.sort { $0.startTime < $1.startTime }
                        } else {
                            let oIdx: Int
                            if let existing = proj.subtitleTracks.firstIndex(where: {
                                !$0.name.hasPrefix(ClipIntroSubtitleEngine.trackNamePrefix) && !ScreenCaptionModel.owns($0)
                            }) {
                                oIdx = existing
                            } else {
                                proj.subtitleTracks.insert(EditableSubtitleTrack(
                                    name: originalTrackName,
                                    language: outcome.detectedLanguage,
                                    isVisible: true,
                                    style: SubtitleRenderStyle()
                                ), at: 0)
                                oIdx = 0
                            }
                            proj.subtitleTracks[oIdx].cues.removeAll(where: overlapsCovered)
                            proj.subtitleTracks[oIdx].cues.append(contentsOf: outcome.originalCues)
                            proj.subtitleTracks[oIdx].cues.sort { $0.startTime < $1.startTime }
                            primaryTrackID = proj.subtitleTracks[oIdx].id
                        }
                    } else {
                        // 전체 클립 교체 또는 새 트랙 추가
                        if replaceExisting {
                            proj.subtitleTracks.removeAll {
                                $0.name == originalTrackName || $0.name == translatedTrackName
                            }
                        }
                        let origTrack = EditableSubtitleTrack(
                            name: originalTrackName,
                            language: outcome.detectedLanguage,
                            isVisible: !hasTranslation || self.showOriginalSubtitlesPreferred,
                            style: hasTranslation ? .secondaryOriginal : SubtitleRenderStyle(),
                            cues: outcome.originalCues
                        )
                        if hasTranslation {
                            let transTrack = EditableSubtitleTrack(
                                name: translatedTrackName,
                                language: targetLang,
                                isVisible: true,
                                style: SubtitleRenderStyle(),
                                cues: outcome.translatedCues
                            )
                            proj.subtitleTracks.insert(origTrack, at: 0)
                            proj.subtitleTracks.insert(transTrack, at: 0)
                            primaryTrackID = transTrack.id
                        } else {
                            proj.subtitleTracks.insert(origTrack, at: 0)
                            primaryTrackID = origTrack.id
                        }
                    }
                }

                if let primaryTrackID {
                    self.selectedTrackID = primaryTrackID
                    self.selectedCueID = self.project.subtitleTracks.first(where: { $0.id == primaryTrackID })?.cues.first?.id
                }
                self.isGeneratingClipSTT = false
                self.clipSTTProgress = 1.0
                let summary = hasTranslation
                    ? "원문 STT \(outcome.originalCues.count)줄 + \(targetLang.uppercased()) 번역 \(outcome.translatedCues.count)줄 생성 완료 (\(outcome.sttEngineLabel))"
                    : "클립 STT 자막 \(outcome.originalCues.count)줄 생성 완료 (\(outcome.sttEngineLabel))"
                self.clipSTTStatus = summary + (requestedReplace && !replaceExisting ? " · 수정한 자막을 보존하고 새 트랙에 추가했습니다." : "")
                self.clipSTTError = outcome.translationWarning
                self.statusMessage = "🎙️ \(summary) (⌘Z 되돌리기)"
            } catch is CancellationError {
                guard self.speechRun == token else { return }
                self.isGeneratingClipSTT = false
            } catch {
                guard self.speechRun == token else { return }
                self.isGeneratingClipSTT = false
                self.clipSTTError = error.localizedDescription
                self.clipSTTStatus = ""
            }
        }
    }

    private func stopBackgroundAnalysis() {
        if isBuildingFootageIndex { cancelAIEdit() }
        binAnalysis = nil
        sceneCardsInProgress = []
        if isSynthesizingDubbing { cancelDubbingSynthesis() }
        if isTrackingPrivacy { cancelPrivacyTracking() }
        if isDetectingSceneCuts { cancelSceneCutDetection() }
        if isGeneratingClipSTT { cancelClipSTTGeneration() }
        screenCaptions.cancel()
        if isGeneratingClipIntroSubtitles { cancelClipIntroSubtitleGeneration() }
        if isRunningMultimodalAgent { cancelMultimodalAgent() }
        if isRunningVLMVerification { cancelVLMVerification() }
        if isRunningVLMSearch { cancelVLMSearch() }
        if isSeparatingSpeakerAudio { cancelSpeakerAudioSeparation() }
        if isRunningDynamicTracking { cancelDynamicTracking() }
        if isScanningPeople { cancelPersonScan() }
    }

    // MARK: - 화면 분석 자동 컷 인식 (Scene Cut Detection)

    func cancelSceneCutDetection() {
        cutRun = UUID()
        sceneCutTask?.cancel()
        sceneCutTask = nil
        isDetectingSceneCuts = false
        sceneCutStatus = "자동 컷 분석이 취소되었습니다."
    }

    func detectSceneCutsInTimeline() {
        let placements = clipPlacements
        guard !placements.isEmpty else {
            sceneCutError = "화면을 분석할 클립이 타임라인에 없습니다."
            return
        }
        cutRun = UUID()
        sceneCutTask?.cancel()
        isDetectingSceneCuts = true
        sceneCutProgress = 0.02
        sceneCutError = nil
        sceneCutStatus = "영상 화면 프레임 분석 준비 중…"
        detectedSceneCuts = []
        sceneCutThumbnails = [:]

        let projectID = project.id
        let inputClips = project.clips
        let sensitivity = sceneCutSensitivity
        let minGap = sceneCutMinGapSeconds

        let token = cutRun
        sceneCutTask = Task(priority: .utility) { [weak self] in
            guard let self, self.cutRun == token else { return }
            defer { if self.cutRun == token { self.sceneCutTask = nil; self.isDetectingSceneCuts = false } }
            do {
                try await AnalysisWorkerCenter.prepareCuts(placements: placements, sensitivity: sensitivity, minCutGap: minGap) { [weak self] value, message in
                    guard self?.cutRun == token, self?.isDetectingSceneCuts == true else { return }
                    self?.sceneCutProgress = 0.02 + value * 0.68
                    self?.sceneCutStatus = message
                }
                let result = try await SceneCutDetectionService.shared.detectCuts(
                    placements: placements,
                    sensitivity: sensitivity,
                    minCutGap: minGap,
                    onProgress: { [weak self] prog, msg in
                        Task { @MainActor [weak self] in
                            guard self?.cutRun == token, self?.isDetectingSceneCuts == true else { return }
                            self?.sceneCutProgress = prog
                            self?.sceneCutStatus = msg
                        }
                    }
                )
                guard !Task.isCancelled, self.project.id == projectID else { return }
                guard Self.sameTiming(inputClips, self.project.clips) else {
                    self.sceneCutError = "분석 중 영상 구간이 변경되었습니다. 현재 타임라인을 다시 분석하세요."
                    self.sceneCutStatus = ""
                    return
                }
                self.analyzedClips = inputClips
                self.detectedSceneCuts = result.cuts
                var decodedThumbs: [UUID: NSImage] = [:]
                for (id, data) in result.thumbnailJPEGByCutID {
                    if let img = NSImage(data: data) {
                        decodedThumbs[id] = img
                    }
                }
                self.sceneCutThumbnails = decodedThumbs
                self.isDetectingSceneCuts = false
                self.sceneCutProgress = 1.0
                if result.cuts.isEmpty {
                    self.sceneCutStatus = "감지된 장면 전환 컷이 없습니다. 민감도를 '미세 컷 포함'으로 높여보세요."
                } else {
                    self.sceneCutStatus = "\(result.cuts.count)개의 장면 전환 컷을 감지했습니다 (\(result.engineLabel))."
                }
            } catch is CancellationError {
                guard self.cutRun == token else { return }
                self.isDetectingSceneCuts = false
            } catch {
                guard self.cutRun == token else { return }
                self.isDetectingSceneCuts = false
                self.sceneCutError = error.localizedDescription
                self.sceneCutStatus = ""
            }
        }
    }

    func toggleDetectedSceneCut(id: UUID) {
        guard let idx = detectedSceneCuts.firstIndex(where: { $0.id == id }) else { return }
        detectedSceneCuts[idx].isSelected.toggle()
    }

    func setAllDetectedSceneCutsSelected(_ selected: Bool) {
        for idx in detectedSceneCuts.indices {
            detectedSceneCuts[idx].isSelected = selected
        }
    }

    /// 선택한 자동 컷 지점들로 V1 타임라인 클립을 한 번에 분할합니다 (`⌘Z` 되돌리기 지원).
    func applySelectedSceneCutsToTimeline() {
        guard !isDetectingSceneCuts, !sceneCutsAreStale else {
            sceneCutError = "현재 타임라인을 다시 분석하세요."
            return
        }
        let selectedCount = detectedSceneCuts.filter(\.isSelected).count
        guard selectedCount > 0 else {
            sceneCutError = "타임라인에 적용할 컷을 1개 이상 선택하세요."
            return
        }
        let applied = SceneCutDetectionEngine.applyCuts(
            detectedSceneCuts,
            to: project,
            autoTransition: sceneCutAutoTransition,
            transitionDuration: 0.5
        )
        guard applied.splitCount > 0 else {
            sceneCutError = "클립 양 끝과 너무 가까운 컷 외에 분할 가능한 지점이 없습니다."
            return
        }
        guard commitProject(applied.project, rebuildComposition: true) else {
            sceneCutError = "트랙 잠금 및 연결 음성 범위를 확인하세요."
            return
        }
        detectedSceneCuts = []
        sceneCutThumbnails = [:]
        analyzedClips = []
        sceneCutError = nil
        let transNote = sceneCutAutoTransition != .none ? " · '\(sceneCutAutoTransition.shortTitle)' 전환 자동 적용" : ""
        statusMessage = "✂️ 화면 분석 자동 컷 \(applied.splitCount)곳을 타임라인에 일괄 분할했습니다\(transNote) (⌘Z 되돌리기)."
        sceneCutStatus = "\(applied.splitCount)개 컷 분할 적용 완료!"
        isShowingSceneCutSheet = false
    }

    func rejoinCuts(_ scope: EditTimelineEngine.JoinScope) {
        let joined = EditTimelineEngine.joining(project.clips, scope: scope)
        let count = project.clips.count - joined.count
        guard count > 0 else {
            statusMessage = "붙일 수 있는 컷이 없습니다. 같은 원본의 연속 구간과 배속·음향·전환 설정을 확인하세요."
            return
        }
        let reference: UUID?
        if case .before(let id) = scope { reference = id } else { reference = selectedClipID }
        let time = clipPlacements.first(where: { $0.clip.id == reference })?.timelineStart ?? currentTime
        mutateProject(rebuildComposition: true) { $0.clips = joined }
        selectedClipID = EditTimelineEngine.locate(timelineTime: time, in: joined)?.placement.clip.id
        focusedTrack = .mainVideo
        selectedOverlayID = nil
        selectedAudioTrackID = nil
        statusMessage = "컷 \(count)곳을 다시 붙였습니다. ⌘Z로 되돌릴 수 있습니다."
    }

    func splitAtPlayhead() {
        let result = EditTimelineEngine.splitClip(in: project, at: currentTime)
        guard let rightID = result.rightClipID else {
            statusMessage = "클립 양 끝에서 최소 0.2초 이상 떨어진 위치에서만 분할할 수 있습니다."
            return
        }
        guard commitProject(result.project, rebuildComposition: true) else {return}
        selectedClipID = rightID
        statusMessage = "현재 위치(\(Self.formatTimestamp(currentTime)))에서 클립을 분할했습니다."
    }

    /// 현재 재생 위치를 선택 클립의 시작점(In)으로 설정해 앞부분을 잘라냅니다.
    func trimStartToPlayhead() {
        guard let located = EditTimelineEngine.locate(timelineTime: currentTime, placements: clipPlacements) else { return }
        let clip = located.placement.clip
        guard located.sourceTime > clip.sourceStart + EditTimelineEngine.minimumClipDuration else { return }
        let updated = EditTimelineEngine.trimClip(
            in: project,
            clipID: clip.id,
            newSourceStart: located.sourceTime,
            newSourceEnd: clip.sourceEnd,
            rippleSubtitles: rippleSubtitles
        )
        commitProject(updated, rebuildComposition: true, targetTime: located.placement.timelineStart)
        selectedClipID = clip.id
        statusMessage = "클립 시작점을 현재 위치로 트림했습니다."
    }

    /// 현재 재생 위치를 선택 클립의 종료점(Out)으로 설정해 뒷부분을 잘라냅니다.
    func trimEndToPlayhead() {
        guard let located = EditTimelineEngine.locate(timelineTime: currentTime, placements: clipPlacements) else { return }
        let clip = located.placement.clip
        guard located.sourceTime < clip.sourceEnd - EditTimelineEngine.minimumClipDuration else { return }
        let updated = EditTimelineEngine.trimClip(
            in: project,
            clipID: clip.id,
            newSourceStart: clip.sourceStart,
            newSourceEnd: located.sourceTime,
            rippleSubtitles: rippleSubtitles
        )
        commitProject(updated, rebuildComposition: true, targetTime: min(currentTime, updated.totalDuration))
        selectedClipID = clip.id
        statusMessage = "클립 끝점을 현재 위치로 트림했습니다."
    }

    func trimClip(id: UUID, newSourceStart: TimeInterval, newSourceEnd: TimeInterval) {
        let updated = EditTimelineEngine.trimClip(
            in: project,
            clipID: id,
            newSourceStart: newSourceStart,
            newSourceEnd: newSourceEnd,
            rippleSubtitles: rippleSubtitles
        )
        guard updated != project else { return }
        commitProject(updated, rebuildComposition: true)
    }

    func setAudioLink(videoID: UUID, audioID: UUID, linked: Bool) {
        guard let next = EditTimelineEngine.settingLink(in: project, videoID: videoID, audioID: audioID, linked: linked) else {
            errorMessage = "영상과 분리 음성의 원본 구간과 배속이 일치해야 연결할 수 있습니다. 반복 설정도 확인하세요."
            return
        }
        commitProject(next, rebuildComposition: true)
        statusMessage = linked ? "영상·음성 연결 완료 · 함께 분할, 이동, 삭제됩니다." : "연결 해제 · 음성을 독립적으로 편집할 수 있습니다."
    }

    func detachAudio(from id: UUID, linked: Bool = true) {
        guard detachingClipID == nil else { return }
        let snapshot = project
        let candidate = EditTimelineEngine.detachAudio(in: snapshot, clipID: id)
        guard candidate.audioTracks.count > snapshot.audioTracks.count,
              let source = candidate.audioTracks.last else { return }
        let root = projectFileURL(for: primarySourceURL ?? source.sourceURL).deletingLastPathComponent()
        detachingClipID = id
        statusMessage = "음성 트랙 준비 중…"
        let exporter = VideoEditExporter()
        detachTask = Task {
            defer { detachingClipID = nil; detachTask = nil }
            do {
                let prepared = try await withTaskCancellationHandler {
                    try await exporter.prepareAudio(source, directory: root.appending(path: "Audio"))
                } onCancel: { Task { await exporter.cancel() } }
                guard !Task.isCancelled, project.id == snapshot.id,
                      project.clips.first(where: { $0.id == id }) == snapshot.clips.first(where: { $0.id == id }),
                      project.overlayClips.first(where: { $0.id == id }) == snapshot.overlayClips.first(where: { $0.id == id }) else {
                    if prepared.sourcePath != source.sourcePath { try? FileManager.default.removeItem(at: prepared.sourceURL) }
                    throw CancellationError()
                }
                // 준비 중 다른 트랙에 적용한 변경은 그대로 둡니다.
                var next = EditTimelineEngine.detachAudio(in: project, clipID: id)
                let index = next.audioTracks.count - 1
                var audio = prepared
                audio.timelineStart = next.audioTracks[index].timelineStart
                audio.segment?.detachedID = next.audioTracks[index].segment?.detachedID
                audio.laneID = next.audioTracks[index].laneID
                audio.isSolo = next.audioTracks[index].isSolo
                audio.linkedVideoID = linked ? id : nil
                next.audioTracks[index] = audio
                let row = next.audioLanes.firstIndex { $0.id == audio.lane } ?? index
                commitProject(next, rebuildComposition: true)
                statusMessage = "A\(row + 2) 음성 분리 완료" + (linked ? " · 영상 연결됨" : "") + (audio.isMuted ? " · 음소거 상태" : "")
            } catch is CancellationError {
                statusMessage = "음성 분리 취소"
            } catch {
                statusMessage = ""
                errorMessage = "음성을 분리할 수 없습니다. \(error.localizedDescription)"
            }
        }
    }

    func cancelAudioSeparation() { detachTask?.cancel() }

    func cutAudio(_ id: UUID, action: EditTimelineEngine.AudioCut) {
        if let audio = project.audioTracks.first(where: { $0.id == id }), let videoID = audio.linkedVideoID {
            guard audio.canCut(at: currentTime) else { return }
            if project.overlayClips.contains(where: { $0.id == videoID }) {
                let next = EditTimelineEngine.cutOverlay(in: project, id: videoID, at: currentTime, action: action)
                if next != project { commitProject(next, rebuildComposition: true) }
                return
            }
            guard project.clips.contains(where: { $0.id == videoID }) else { return }
            switch action {
            case .split: splitAtPlayhead()
            case .trimStart: trimStartToPlayhead()
            case .trimEnd: trimEndToPlayhead()
            }
            selectedAudioTrackID = nil
            return
        }
        let next = EditTimelineEngine.cutAudio(in: project, trackID: id, at: currentTime, action: action)
        guard next != project else { return }
        commitProject(next, rebuildComposition: !isUsingMPVEngine)
        statusMessage = action == .split ? "음성 클립 분할 완료" : "음성 클립 자르기 완료"
    }

    func removeAudio(_ id: UUID, restoreOriginal: Bool = false) {
        if !restoreOriginal, let videoID = project.audioTracks.first(where: { $0.id == id })?.linkedVideoID {
            if project.overlayClips.contains(where: { $0.id == videoID }) {
                deleteOverlay(id: videoID)
            } else {
                deleteClip(id: videoID)
            }
            return
        }
        let next = EditTimelineEngine.removeAudio(in: project, trackID: id, restoreOriginal: restoreOriginal)
        guard next != project else { return }
        commitProject(next, rebuildComposition: true)
        statusMessage = restoreOriginal ? "영상의 원본 음성을 복원했습니다." : "오디오 클립을 삭제했습니다."
    }

    func deleteClip(id: UUID) {
        guard project.clips.count > 1 else {
            statusMessage = "마지막 남은 클립은 삭제할 수 없습니다."
            return
        }
        let updated = EditTimelineEngine.deleteClip(in: project, clipID: id, rippleSubtitles: rippleSubtitles)
        let wasSelected = selectedClipID == id
        commitProject(updated, rebuildComposition: true)
        if wasSelected {
            selectedClipID = updated.clips.first?.id
        }
        statusMessage = "선택한 클립을 삭제했습니다."
    }

    func moveClip(id: UUID, by offset: Int) {
        let updated = EditTimelineEngine.moveClip(in: project, clipID: id, by: offset)
        guard updated != project else { return }
        commitProject(updated, rebuildComposition: true)
    }

    func updateClip(id: UUID, _ transform: (inout VideoClipSegment) -> Void) {
        guard let idx = project.clips.firstIndex(where: { $0.id == id }) else { return }
        mutateProject(rebuildComposition: true) { proj in
            transform(&proj.clips[idx])
        }
    }

    // MARK: - 자막 트랙 & 큐 편집

    func ensureActiveTrackID() -> UUID {
        if let id = selectedTrackID, project.subtitleTracks.contains(where: { $0.id == id }) {
            return id
        }
        if let first = project.subtitleTracks.first {
            selectedTrackID = first.id
            return first.id
        }
        let newTrack = EditableSubtitleTrack(name: "자막 1", language: "ko")
        mutateProject { proj in
            proj.subtitleTracks.append(newTrack)
        }
        selectedTrackID = newTrack.id
        return newTrack.id
    }

    func addSubtitleTrack(name: String? = nil) {
        let count = project.subtitleTracks.count + 1
        let style: SubtitleRenderStyle = count == 1 ? SubtitleRenderStyle() : .secondaryOriginal
        let track = EditableSubtitleTrack(name: name ?? "자막 트랙 \(count)", language: "ko", style: style)
        mutateProject { proj in
            proj.subtitleTracks.append(track)
        }
        selectedTrackID = track.id
        selectedCueID = nil
    }

    func deleteSubtitleTrack(id: UUID) {
        mutateProject { proj in
            proj.subtitleTracks.removeAll { $0.id == id }
        }
        if selectedTrackID == id {
            selectedTrackID = project.subtitleTracks.first?.id
            selectedCueID = nil
        }
    }

    func updateTrack(id: UUID, recordUndo: Bool = true, _ transform: (inout EditableSubtitleTrack) -> Void) {
        guard let idx = project.subtitleTracks.firstIndex(where: { $0.id == id }) else { return }
        if recordUndo {
            mutateProject { proj in
                transform(&proj.subtitleTracks[idx])
            }
        } else {
            var copy = project
            transform(&copy.subtitleTracks[idx])
            copy.updatedAt = .now
            guard permitsEdit(copy) else { return }
            project = copy
            scheduleAutoSave()
        }
    }

    func addCueAtPlayhead(text: String = "새 자막을 입력하세요") {
        let trackID = ensureActiveTrackID()
        let result = EditTimelineEngine.addCue(
            in: project,
            trackID: trackID,
            startTime: currentTime,
            duration: 2.5,
            text: text
        )
        guard let cueID = result.cueID else { return }
        commitProject(result.project, rebuildComposition: false)
        selectedCueID = cueID
        statusMessage = "자막을 추가했습니다 (\(Self.formatTimestamp(currentTime)))."
    }

    func updateCue(
        trackID: UUID,
        cueID: UUID,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        text: String? = nil,
        recordUndo: Bool = true
    ) {
        let updated = EditTimelineEngine.updateCue(
            in: project,
            trackID: trackID,
            cueID: cueID,
            startTime: startTime,
            endTime: endTime,
            text: text
        )
        guard updated != project else { return }
        if recordUndo {
            commitProject(updated, rebuildComposition: false)
        } else {
            guard permitsEdit(updated) else { return }
            project = updated
            scheduleAutoSave()
        }
    }

    func pushUndoSnapshotBeforeDrag() {
        undoStack.append(project)
        if undoStack.count > maxUndoCount {
            undoStack.removeFirst(undoStack.count - maxUndoCount)
        }
        redoStack.removeAll()
        updateUndoFlags()
    }

    func splitSelectedCue() {
        guard let trackID = selectedTrack?.id, let cueID = selectedCueID else { return }
        let result = EditTimelineEngine.splitCue(
            in: project,
            trackID: trackID,
            cueID: cueID,
            at: currentTime
        )
        guard let rightID = result.rightCueID else { return }
        commitProject(result.project, rebuildComposition: false)
        selectedCueID = rightID
        statusMessage = "자막을 2개로 분할했습니다."
    }

    func mergeSelectedCueWithNext() {
        guard let trackID = selectedTrack?.id, let cueID = selectedCueID else { return }
        let updated = EditTimelineEngine.mergeCueWithNext(in: project, trackID: trackID, cueID: cueID)
        guard updated != project else { return }
        commitProject(updated, rebuildComposition: false)
        statusMessage = "다음 자막과 병합했습니다."
    }

    func deleteSelectedCue() {
        guard let trackID = selectedTrack?.id, let cueID = selectedCueID else { return }
        let updated = EditTimelineEngine.deleteCue(in: project, trackID: trackID, cueID: cueID)
        commitProject(updated, rebuildComposition: false)
        selectedCueID = nil
        statusMessage = "선택한 자막을 삭제했습니다."
    }

    func shiftSelectedTrack(by deltaSeconds: TimeInterval) {
        guard let trackID = selectedTrack?.id else { return }
        let updated = EditTimelineEngine.shiftTrackCues(in: project, trackID: trackID, by: deltaSeconds)
        guard updated != project else { return }
        commitProject(updated, rebuildComposition: false)
        let sign = deltaSeconds >= 0 ? "+" : ""
        statusMessage = "트랙 자막을 \(sign)\(String(format: "%.1f", deltaSeconds))초 이동했습니다."
    }

    func exportSelectedTrackSRT() {
        guard let track = selectedTrack else { return }
        let content = SubtitleExporter.srt(cues: track.cues)
        guard !content.isEmpty else { errorMessage = "내보낼 자막이 없습니다."; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        panel.nameFieldStringValue = "\(project.title).\(track.name).srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            statusMessage = "\(url.lastPathComponent) 저장 완료"
        } catch { errorMessage = error.localizedDescription }
    }

    func importSubtitleFileWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "자막 파일 또는 .videolingo 결과 폴더 선택"
        panel.allowedContentTypes = [
            UTType(filenameExtension: "srt") ?? .plainText,
            UTType(filenameExtension: "vtt") ?? .plainText,
            UTType(filenameExtension: "videolingo") ?? .data,
            UTType(filenameExtension: "videllingo") ?? .data,
            .plainText
        ]
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importSubtitleFile(url)
    }

    func importSubtitleFile(_ url: URL) {
        let projectID = project.id
        let language = preferredSubtitleLanguage, model = preferredTranslationModel
        Task {
            let cues = await Task.detached(priority: .userInitiated) { () -> [EditableSubtitleCue] in
                return MediaSidecarStore.subtitleCues(from: url, language: language, model: model).map {
                    EditableSubtitleCue(startTime: $0.startTime, endTime: $0.endTime, text: $0.text)
                }
            }.value
            guard project.id == projectID else { return }
            guard !cues.isEmpty else {
                errorMessage = "유효한 타임코드 자막을 읽을 수 없습니다: \(url.lastPathComponent)"
                return
            }
            appendSubtitles(cues, from: url)
        }
    }

    private func appendSubtitles(_ cues: [EditableSubtitleCue], from url: URL) {
        let track = EditableSubtitleTrack(
            name: url.deletingPathExtension().lastPathComponent,
            language: "ko",
            isVisible: true,
            style: project.subtitleTracks.isEmpty ? SubtitleRenderStyle() : .secondaryOriginal,
            cues: cues
        )
        mutateProject { proj in
            proj.subtitleTracks.append(track)
        }
        selectedTrackID = track.id
        selectedCueID = cues.first?.id
        statusMessage = "외부 자막 \(cues.count)개를 불러왔습니다."
    }

    // MARK: - BGM · 화면 효과 · 비율/크롭

    func chooseBGMTrackWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "배경 음악(BGM) 오디오 파일을 선택하세요"
        panel.allowedContentTypes = [.audio, .mp3, .mpeg4Audio, .wav, .aiff]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setBGMTrack(url: url)
    }

    func setBGMTrack(url: URL) {
        let std = url.standardizedFileURL
        Task { [weak self] in
            let asset = AVURLAsset(url: std)
            let dur = (try? await asset.load(.duration).seconds) ?? 30
            let safeDur = (dur.isFinite && dur > 0.2) ? dur : 30
            guard let self else { return }
            let bgm = AudioBGMTrack(
                sourcePath: std.path(percentEncoded: false),
                sourceDuration: safeDur
            )
            self.mutateProject(rebuildComposition: true) { proj in
                proj.bgmTrack = bgm
            }
            self.statusMessage = "BGM 트랙을 추가했습니다: \(bgm.displayName)"
        }
    }

    func removeBGMTrack() {
        guard project.bgmTrack != nil else { return }
        mutateProject(rebuildComposition: true) { proj in
            proj.bgmTrack = nil
        }
        statusMessage = "BGM 트랙을 제거했습니다."
    }

    func updateBGMTrack(_ transform: (inout AudioBGMTrack) -> Void) {
        guard project.bgmTrack != nil else { return }
        mutateProject(rebuildComposition: true) { proj in
            if var bgm = proj.bgmTrack {
                transform(&bgm)
                proj.bgmTrack = bgm
            }
        }
    }

    func updateColorEffect(_ transform: (inout VideoEditColorEffect) -> Void) {
        if isUsingMPVEngine {
            mutateProject(rebuildComposition: false) { proj in
                transform(&proj.colorEffect)
            }
            let effect = project.colorEffect
            activeMPVAppliedColor = effect
            mpvEngine?.setVideoAppearance(
                enabled: effect.isEnabled,
                brightness: effect.brightness,
                contrast: effect.contrast,
                saturation: effect.saturation
            )
            return
        }
        mutateProject(rebuildComposition: true) { proj in
            transform(&proj.colorEffect)
        }
    }

    func importColorEffectFromAppModel(_ appModel: AppModel) {
        let a = appModel.videoAppearance
        updateColorEffect { effect in
            effect.isEnabled = appModel.videoAppearanceEnabled
            effect.brightness = a.brightness
            effect.contrast = a.contrast
            effect.saturation = a.saturation
            effect.warmth = a.warmth
            effect.sharpness = a.sharpness
        }
        statusMessage = "플레이어 화면 조정값을 편집 효과로 가져왔습니다."
    }

    func updateAspectPreset(_ preset: VideoEditAspectPreset) {
        guard project.aspectPreset != preset else { return }
        mutateProject(rebuildComposition: true) { proj in
            proj.aspectPreset = preset
        }
        statusMessage = "화면 비율을 '\(preset.title)'(으)로 변경했습니다."
    }

    func updateCropFocusX(_ focusX: Double) {
        let clamped = min(1, max(0, focusX))
        guard abs(project.cropFocusX - clamped) > 0.005 else { return }
        mutateProject(rebuildComposition: true) { proj in
            proj.cropFocusX = clamped
        }
    }

    func updateResolutionPreset(_ preset: VideoEditResolutionPreset) {
        guard project.resolutionPreset != preset else { return }
        mutateProject(rebuildComposition: true) { proj in
            proj.resolutionPreset = preset
        }
    }

    // MARK: - Undo / Redo

    func undo() {
        if let candidate = undoStack.last, !permitsEdit(candidate) { return }
        guard let previous = undoStack.popLast() else { return }
        let needsRebuild = needsPreviewRebuild(from: project, to: previous)
        redoStack.append(project)
        project = previous
        duration = previous.totalDuration
        updateUndoFlags()
        scheduleAutoSave(kind: .undo)
        if needsRebuild {
            rebuildPreviewComposition(resumeAt: min(currentTime, duration), autoPlay: isPlaying)
        }
        statusMessage = "실행 취소"
    }

    func redo() {
        if let candidate = redoStack.last, !permitsEdit(candidate) { return }
        guard let next = redoStack.popLast() else { return }
        let needsRebuild = needsPreviewRebuild(from: project, to: next)
        undoStack.append(project)
        project = next
        duration = next.totalDuration
        updateUndoFlags()
        scheduleAutoSave(kind: .redo)
        if needsRebuild {
            rebuildPreviewComposition(resumeAt: min(currentTime, duration), autoPlay: isPlaying)
        }
        statusMessage = "다시 실행"
    }

    // MARK: - 편집 기록

    /// 편집 기록의 한 시점으로 되돌립니다. 되돌리기 자체도 기록되고 ⌘Z로 취소할 수 있습니다.
    func restoreHistory(_ entry: EditHistoryEntry, side: EditHistoryStore.Side) async throws {
        guard let file = projectFile else { return }
        let current = project
        var saved = try await DeskHistory.shared.project(for: entry.id, side: side, file: file)
        guard !isRetired, projectFile == file, project == current else {
            throw DeskHistoryError.changedWhileLoading
        }
        saved.id = project.id
        guard !EditHistoryStore.sameContent(saved, project) else {
            statusMessage = "이미 선택한 시점과 같은 상태입니다."
            return
        }
        guard permitsEdit(saved) else { throw DeskHistoryError.lockedTrack }
        // 아직 저장 대기 중인 편집을 먼저 따로 기록해, 복원 전 상태도 다시 고를 수 있게 합니다.
        try await savePendingNow()
        guard !isRetired, projectFile == file, project == current else {
            throw DeskHistoryError.changedWhileLoading
        }
        pushUndoSnapshotBeforeDrag()
        var next = saved
        next.updatedAt = .now
        project = next
        duration = next.totalDuration
        selectedClipID = next.clips.first?.id
        selectedTrackID = next.subtitleTracks.first?.id
        selectedCueID = next.subtitleTracks.first?.cues.first?.id
        let time = entry.date.formatted(date: .abbreviated, time: .standard)
        scheduleAutoSave(kind: .restore, note: side == .after ? "\(time) 시점으로 복원" : "\(time) 편집 직전으로 복원")
        rebuildPreviewComposition(resumeAt: min(currentTime, duration), autoPlay: false)
        statusMessage = "편집 기록에서 복원했습니다 (⌘Z로 취소)."
        try await savePendingNow()
    }

    func editHistory() async throws -> [EditHistoryEntry] {
        guard let file = projectFile else { return [] }
        try await savePendingNow()
        return try await DeskHistory.shared.entries(file: file)
    }

    func needsPreviewRebuild(from old: VideoEditProject, to new: VideoEditProject) -> Bool {
        old.clips != new.clips
            || old.useProxiesForPreview != new.useProxiesForPreview
            || old.audioTracks != new.audioTracks
            || old.bgmTrack != new.bgmTrack
            || old.dubbingTrack != new.dubbingTrack
            || old.dubbing?.originalVolume != new.dubbing?.originalVolume
            || old.privacyBlur != new.privacyBlur
            || old.colorEffect != new.colorEffect
            || old.colorLayers != new.colorLayers
            || old.aspectPreset != new.aspectPreset
            || abs(old.cropFocusX - new.cropFocusX) > 0.001
            || old.resolutionPreset != new.resolutionPreset
    }

    // MARK: - 내보내기

    func exportWithSavePanel() {
        guard !isExporting else { return }
        let options = project.exportOptions
        let panel = NSSavePanel()
        panel.title = "편집 결과 내보내기"
        let baseName = project.title.isEmpty ? "edited-video" : "\(project.title)-edited"
        if options.mode == .subtitleOnly {
            let ext = options.subtitleFileFormat.fileExtension
            panel.nameFieldStringValue = "\(baseName).\(ext)"
            panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .plainText]
        } else if options.broadcast.isEnabled {
            let ext = options.broadcast.format.fileExtension
            panel.title = "방송 납품 마스터 저장"
            panel.nameFieldStringValue = "\(baseName)-master.\(ext)"
            panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .movie]
        } else {
            panel.nameFieldStringValue = "\(baseName).mp4"
            panel.allowedContentTypes = [.mpeg4Movie]
        }
        if let dir = primarySourceURL?.deletingLastPathComponent() {
            panel.directoryURL = dir
        }
        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }
        startExport(to: destinationURL)
    }

    func saveAudio(_ track: AudioBGMTrack) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Audio]
        let name = (track.displayName as NSString).deletingPathExtension
        panel.nameFieldStringValue = "\(name)-audio.m4a"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        startExport(to: url, audioOnly: track)
    }

    func startExport(to destinationURL: URL, audioOnly: AudioBGMTrack? = nil, draft: VideoEditProject? = nil) {
        guard !isExporting else { return }
        let snapshotProject = draft ?? project
        let exporter = VideoEditExporter()
        activeExporter = exporter
        isExporting = true
        exportProgress = 0
        exportStatusMessage = "내보내기 준비 중…"
        errorMessage = nil
        lastExportedURL = nil

        let progressHandler: @Sendable (Double, String) -> Void = { [weak self] progress, message in
            Task { @MainActor [weak self] in
                self?.exportProgress = progress
                self?.exportStatusMessage = message
            }
        }
        exportTask = Task { [weak self] in
            do {
                let output: URL
                if let audioOnly {
                    output = try await exporter.exportAudio(audioOnly, to: destinationURL, onProgress: progressHandler)
                } else {
                    output = try await exporter.export(project: snapshotProject, to: destinationURL, onProgress: progressHandler)
                }
                let broadcast = await exporter.lastBroadcastOutput
                guard let self else { return }
                self.isExporting = false
                self.exportProgress = 1.0
                self.lastExportedURL = output
                if let broadcast {
                    self.broadcastQCReport = snapshotProject.exportOptions.broadcast.writeQCReport ? broadcast.report : nil
                    self.broadcastQCReportURL = broadcast.reportURL
                    self.broadcastSideFiles = broadcast.sideFiles
                    self.showsBroadcastQC = snapshotProject.exportOptions.broadcast.writeQCReport
                }
                self.exportStatusMessage = "내보내기 완료: \(output.lastPathComponent)"
                self.statusMessage = "저장 완료: \(output.lastPathComponent)"
            } catch is CancellationError {
                guard let self else { return }
                self.isExporting = false
                self.exportStatusMessage = "내보내기를 취소했습니다."
            } catch {
                guard let self else { return }
                self.isExporting = false
                self.exportStatusMessage = ""
                self.errorMessage = error.localizedDescription
            }
            self?.activeExporter = nil
        }
    }

    func cancelExport() {
        let exporter = activeExporter
        Task { await exporter?.cancel() }
        exportTask?.cancel()
    }

    // MARK: - 내부 구현

    func mutateProject(
        rebuildComposition: Bool = false,
        channelEQOnly: Bool = false,
        _ block: (inout VideoEditProject) -> Void
    ) {
        var copy = project
        block(&copy)
        copy.updatedAt = .now
        commitProject(copy, rebuildComposition: rebuildComposition, channelEQOnly: channelEQOnly)
    }

    @discardableResult func commitProject(
        _ next: VideoEditProject,
        rebuildComposition: Bool,
        channelEQOnly: Bool = false,
        targetTime: TimeInterval? = nil
    ) -> Bool {
        guard !isRetired else { return false }
        guard var next = EditTimelineEngine.syncingLinkedAudio(from: project, to: next) else {
            errorMessage = "연결 음성의 원본 범위를 벗어납니다. 연결을 해제한 뒤 다시 편집하세요."
            return false
        }
        // 변형이나 제안을 적용해도 프로젝트는 그대로입니다. ID가 바뀌면 채팅과 기록이 갈라집니다.
        next.id = project.id
        guard permitsEdit(next) else { return false }
        let audioChanged = next.audioTracks != project.audioTracks
        let rebuildComposition = rebuildComposition || next.colorLayers != project.colorLayers
        undoStack.append(project)
        if undoStack.count > maxUndoCount {
            undoStack.removeFirst(undoStack.count - maxUndoCount)
        }
        redoStack.removeAll()
        project = next
        duration = next.totalDuration
        updateUndoFlags()
        scheduleAutoSave()
        if rebuildComposition || (audioChanged && !channelEQOnly && !isUsingMPVEngine) {
            let resume = min(targetTime ?? currentTime, max(0, duration))
            rebuildPreviewComposition(resumeAt: resume, autoPlay: isPlaying)
        }
        return true
    }

    private func updateUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    func rebuildPreviewComposition(resumeAt time: TimeInterval, autoPlay: Bool) {
        compositionBuildTask?.cancel()
        guard !isRetired else { return }
        let snapshotProject = project
        // 느린 저장장치의 원본을 SSD 캐시로 미리 복사해 둡니다(재생 위치 가까운 것부터).
        MediaReadCache.shared.prepare(project: snapshotProject, playhead: time, editor: self)
        // 역재생 클립은 미리보기용 역방향 영상이 준비되면 다시 짭니다(없는 동안은 정방향으로 보임).
        if snapshotProject.clips.contains(where: \.isReversed) {
            for clip in snapshotProject.clips where clip.isReversed && ReversedPreviewCache.existing(for: clip) == nil {
                prepareReversedPreview(for: clip)
            }
        }
        guard !snapshotProject.clips.isEmpty else {
            player.pause()
            player.replaceCurrentItem(with: nil)
            mpvEngine?.stop()
            activeMPVLoadedPath = nil
            isUsingMPVEngine = false
            isPlaying = false
            duration = 0
            return
        }
        isBuildingPreview = true
        let forcedPref = mpvForcedPreference
        let globalAlwaysMPV = UserDefaults.standard.bool(forKey: "alwaysUseMPVEngine")

        compositionBuildTask = Task { [weak self] in
            guard let self else { return }
            // 1) 리얼 코덱(libmpv) 자동 판정: hev1 10-bit HEVC · MKV · WebM · VP9 · AV1 · 손상 B-프레임 등
            var useMPV = false
            if MPVLibrary.isAvailable {
                if let forcedPref {
                    useMPV = forcedPref
                } else if snapshotProject.clips.contains(where: \.hasAudioEnvelope) {
                    useMPV = await self.clipsRequireMPVEngineCached(snapshotProject.clips)
                } else if globalAlwaysMPV {
                    useMPV = true
                } else {
                    useMPV = await self.clipsRequireMPVEngineCached(snapshotProject.clips)
                }
            }
            guard !Task.isCancelled else { return }

            if useMPV, self.activateMPVPreview(for: snapshotProject, resumeAt: time, autoPlay: autoPlay) {
                self.isBuildingPreview = false
                return
            }

            // 2) 네이티브 AVMutableComposition 프리뷰 (프록시 모드 활성화 시 720p 경량 프록시 우선 사용)
            self.deactivateMPVPreview()
            do {
                let built = try await VideoEditCompositionBuilder.build(project: snapshotProject, useProxies: true, bus: self.channelBus)
                guard !Task.isCancelled else { return }
                let effects = VideoEditCompositionBuilder.makeVideoComposition(
                    for: built, project: snapshotProject, burnInSubtitles: false,
                    previewHeight: self.deskMedia.quality
                )
                let item: AVPlayerItem
                if effects == nil, let original = built.directPreviewAsset {
                    item = AVPlayerItem(asset: original)
                } else {
                    item = AVPlayerItem(asset: built.composition)
                    item.audioTimePitchAlgorithm = .spectral
                    item.audioMix = built.audioMix
                    item.videoComposition = effects
                }
                self.deskMedia.tune(item)
                MediaReadCache.tuneForSlowSource(item, sources: snapshotProject.clips.map(\.sourceURL))
                self.previewNominalFPS = Double(built.nominalFrameRate)
                self.installEndObserver(for: item)
                self.player.replaceCurrentItem(with: item)
                self.applyPreviewVolume()
                let total = built.composition.duration.seconds
                if total.isFinite, total > 0 {
                    self.duration = total
                }
                let clamped = min(max(0, time), max(0, self.duration))
                self.currentTime = clamped
                if clamped > 0.01 {
                    await self.player.seek(
                        to: CMTime(seconds: clamped, preferredTimescale: 600),
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                }
                guard !Task.isCancelled, self.player.currentItem === item else { return }
                if autoPlay {
                    self.player.play()
                    self.isPlaying = true
                }
            } catch is CancellationError {
                return
            } catch {
                // AVFoundation 구성 실패 시 libmpv가 있으면 자동 폴백합니다.
                if MPVLibrary.isAvailable && forcedPref != false && self.activateMPVPreview(for: snapshotProject, resumeAt: time, autoPlay: autoPlay) {
                    self.errorMessage = nil
                } else {
                    self.errorMessage = "프리뷰 구성 실패: \(error.localizedDescription)"
                }
            }
            self.isBuildingPreview = false
        }
    }

    private func clipsRequireMPVEngineCached(_ clips: [VideoClipSegment]) async -> Bool {
        var seen = Set<String>()
        for clip in clips {
            let path = clip.sourcePath
            guard seen.insert(path).inserted else { continue }
            if let cached = mpvRequirementCache[path] {
                if cached { return true }
                continue
            }
            let url = clip.sourceURL
            var needs = false
            if let assessment = await VideoCompatibilityInspector.shared.inspect(url: url),
               assessment.needsCompatibilityProxy {
                needs = true
            } else {
                let asset = AVURLAsset(url: url)
                if let videoTrack = try? await asset.loadTracks(withMediaType: .video).first {
                    let decodable = (try? await videoTrack.load(.isDecodable)) ?? false
                    needs = !decodable
                } else {
                    needs = true
                }
            }
            mpvRequirementCache[path] = needs
            if needs { return true }
        }
        return false
    }

    @discardableResult
    private func activateMPVPreview(for snapshotProject: VideoEditProject, resumeAt time: TimeInterval, autoPlay: Bool) -> Bool {
        let engine: MPVPlayerEngine
        if let existing = mpvEngine {
            engine = existing
        } else if let created = MPVPlayerEngine(displayDriven: true) {
            mpvEngine = created
            engine = created
        } else {
            return false
        }

        player.pause()
        player.replaceCurrentItem(with: nil)
        isUsingMPVEngine = true
        duration = snapshotProject.totalDuration
        errorMessage = nil

        engine.onStateChange = { [weak self] sourceTime, _, playing in
            guard let self, self.isUsingMPVEngine, !self.activeMPVTransitioningClip else { return }
            let placements = self.clipPlacements
            guard placements.indices.contains(self.activeMPVClipIndex) else { return }
            var placement = placements[self.activeMPVClipIndex]
            // 같은 파일에서 연속된 컷은 디코더를 되감지 않고 재생 좌표만 넘깁니다.
            while playing, sourceTime >= placement.clip.sourceEnd - 0.04,
                  self.activeMPVClipIndex + 1 < placements.count {
                let next = placements[self.activeMPVClipIndex + 1]
                guard EditTimelineEngine.isContinuous(placement.clip, next.clip) else { break }
                if sourceTime < placement.clip.sourceEnd { break }
                self.activeMPVClipIndex += 1
                placement = next
            }
            let continuousNext = self.activeMPVClipIndex + 1 < placements.count &&
                EditTimelineEngine.isContinuous(placement.clip, placements[self.activeMPVClipIndex + 1].clip)
            let ended = self.mpvEngine?.reachedEnd == true && self.isPlaying
            if (playing || ended) && !continuousNext && sourceTime >= placement.clip.sourceEnd - 0.04 {
                if self.activeMPVClipIndex + 1 < placements.count {
                    self.activeMPVTransitioningClip = true
                    let nextPlacement = placements[self.activeMPVClipIndex + 1]
                    self.positionMPV(atTimelineTime: nextPlacement.timelineStart, autoPlay: true)
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(90))
                        self?.activeMPVTransitioningClip = false
                    }
                } else {
                    self.mpvEngine?.pause()
                    self.isPlaying = false
                    self.currentTime = self.duration
                    self.syncSecondaryPlayers(playing: false, at: self.duration, forceSeek: true)
                }
                return
            }

            if sourceTime.isFinite, sourceTime >= placement.clip.sourceStart - 0.5 {
                let offset = max(0, sourceTime - placement.clip.sourceStart) / max(0.1, placement.clip.playbackRate)
                let mapped = min(self.duration, max(0, placement.timelineStart + offset))
                if placement.clip.hasAudioEnvelope || !self.dubbingQuiet.isEmpty {
                    let volume = self.isPreviewMuted ? 0 : placement.clip.monitorGain(at: offset) * self.upcomingDubbingGain(at: mapped) * self.previewVolume
                    if abs(volume - self.activeMPVAppliedVolume) > 0.005 {
                        self.activeMPVAppliedVolume = volume
                        self.mpvEngine?.setVolume(volume)
                    }
                }
                self.applyMPVColor(at: mapped)
                if abs(self.currentTime - mapped) > 0.01 {
                    self.currentTime = mapped
                    self.syncSecondaryPlayers(playing: playing, at: mapped, forceSeek: false)
                }
            }
            if self.isPlaying != playing {
                self.isPlaying = playing
            }
        }

        let clamped = min(max(0, time), max(0, duration))
        currentTime = clamped
        positionMPV(atTimelineTime: clamped, autoPlay: autoPlay)
        return true
    }

    private func deactivateMPVPreview() {
        if isUsingMPVEngine {
            mpvEngine?.stop()
            activeMPVLoadedPath = nil
            isUsingMPVEngine = false
        }
    }

    /// 전체 색에 지금 위치의 구간별 색을 더해 보여 줍니다(이 재생기는 색온도와 흐림을 그리지 못합니다).
    private func applyMPVColor(at time: Double) {
        var effect = project.colorEffect
        for layer in project.graphicLayers where layer.kind == .adjust && layer.active(time) && layer.opacity > 0 {
            if !effect.isEnabled { effect = VideoEditColorEffect() }
            effect.brightness += layer.brightness * layer.opacity
            effect.contrast *= 1 + ((layer.contrast ?? 1) - 1) * layer.opacity
            effect.saturation *= 1 + (layer.saturation - 1) * layer.opacity
        }
        guard activeMPVAppliedColor != effect else { return }
        activeMPVAppliedColor = effect
        mpvEngine?.setVideoAppearance(enabled: effect.isEnabled, brightness: effect.brightness, contrast: effect.contrast, saturation: effect.saturation)
    }

    private func positionMPV(
        atTimelineTime timelineTime: TimeInterval,
        autoPlay: Bool,
        exactSeek: Bool = true,
        updatePlayState: Bool = true
    ) {
        guard let engine = mpvEngine else { return }
        guard let located = EditTimelineEngine.locate(timelineTime: timelineTime, placements: clipPlacements) else { return }
        let placement = located.placement
        let sourceTime = located.sourceTime
        activeMPVClipIndex = placement.clipIndex

        applyMPVColor(at: timelineTime)
        let rawClipVolume = placement.clip.monitorGain(at: timelineTime - placement.timelineStart) * upcomingDubbingGain(at: timelineTime)
        let clipVolume = isPreviewMuted ? 0.0 : rawClipVolume * previewVolume
        let clipSpeed = min(3.0, max(0.1, placement.clip.playbackRate))

        if activeMPVLoadedPath == placement.clip.sourcePath {
            if abs(activeMPVAppliedVolume - clipVolume) > 0.005 {
                activeMPVAppliedVolume = clipVolume
                engine.setVolume(clipVolume)
            }
            if abs(activeMPVAppliedSpeed - clipSpeed) > 0.005 {
                activeMPVAppliedSpeed = clipSpeed
                engine.setSpeed(clipSpeed)
            }
            engine.seek(to: sourceTime, exact: exactSeek)
            if updatePlayState {
                if autoPlay {
                    engine.play()
                } else {
                    engine.pause()
                }
                isPlaying = autoPlay
            }
        } else {
            activeMPVLoadedPath = placement.clip.sourcePath
            activeMPVAppliedVolume = clipVolume
            activeMPVAppliedSpeed = clipSpeed
            engine.load(
                url: MediaReadCache.resolvedURL(for: placement.clip.sourceURL),
                startTime: sourceTime,
                autoPlay: autoPlay,
                volume: clipVolume,
                speed: clipSpeed
            )
            isPlaying = autoPlay
        }
    }

    @ObservationIgnored private var previewWasRunning = false

    private func setupTimeObserver() {
        // 12.5Hz(0.08s)로 UI 타임라인/오버레이 갱신 주기를 최적화해 재생 중 SwiftUI 재평가 부하를 약 40% 절감합니다.
        let interval = CMTime(seconds: 0.08, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isUsingMPVEngine else { return }
                let sec = time.seconds
                let state = self.player.timeControlStatus
                let running = state == .playing
                let changed = self.previewWasRunning != running
                self.previewWasRunning = running
                if sec.isFinite {
                    let clamped = max(0, sec)
                    if changed || abs(self.currentTime - clamped) > 0.015 {
                        self.currentTime = clamped
                        if !self.project.overlayClips.isEmpty
                            || !self.project.audioTracks.isEmpty
                            || self.previewLayoutMode != .single {
                            self.syncSecondaryPlayers(playing: running, at: clamped, forceSeek: false)
                        }
                    }
                }
                // Buffering still represents a play request. Keep Pause available.
                let requested = state != .paused
                if self.isPlaying != requested { self.isPlaying = requested }
            }
        }
    }

    private func installEndObserver(for item: AVPlayerItem) {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPlaying = false
                self.syncSecondaryPlayers(playing: false, at: self.duration, forceSeek: true)
            }
        }
    }

    // MARK: - 프로젝트 자동 저장 / 복원

    func projectFileURL(for mediaURL: URL) -> URL {
        let dir = MediaSidecarStore.existingResultsDirectoryURL(for: mediaURL)
            ?? MediaSidecarStore.directoryURL(for: mediaURL)
        return dir.appending(path: "edit-project.json")
    }

    func scheduleAutoSave(kind: EditHistoryKind = .edit, note: String? = nil) {
        saveTask?.cancel()
        guard !isRetired else { return }
        let file = projectFile ?? claimProjectFile()
        pendingSave = DeskSave(
            project: project, before: historyBase, kind: kind, note: note,
            file: file, serial: DeskSave.nextSerial()
        )
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            do { try await self.savePendingNow() }
            catch { self.statusMessage = "자동 저장 실패 · " + error.localizedDescription }
        }
    }

    /// 영상도 프로젝트도 열지 않고 편집을 시작했으면 새 프로젝트로 저장합니다.
    private func claimProjectFile() -> URL {
        let library = EditProjectLibrary.shared
        if project.title == VideoEditProject().title {
            project.title = library.uniqueTitle(project.clips.first?.displayName ?? EditProjectLibrary.untitled)
        }
        let file = library.store.file(for: project.id)
        projectFile = file
        return file
    }

    private func takePendingSave() -> DeskSave? {
        guard let save = pendingSave else { return nil }
        pendingSave = nil
        historyBase = save.project
        return save
    }

    private func savePendingNow() async throws {
        guard let save = takePendingSave() else {
            try await writeTask?.value
            return
        }
        let previous = writeTask
        let task = Task {
            _ = await previous?.result
            try await DeskHistory.shared.write(save)
        }
        writeTask = task
        do {
            try await task.value
            noteSaved(save)
        } catch {
            saveFailed(save, error)
            throw error
        }
    }

    private func noteSaved(_ save: DeskSave) {
        EditProjectLibrary.shared.saved(save.project, file: save.file, source: primarySourceURL, playhead: currentTime, media: sessionMediaPath)
    }

    /// 쓰지 못한 편집은 버리지 않고 다시 대기시켜, 다음 저장이나 전환 때 한 번 더 씁니다.
    private func saveFailed(_ save: DeskSave, _ error: any Error) {
        writeTask = nil
        if case DeskHistoryError.historyNotSaved = error { noteSaved(save); return }
        guard !isRetired else { return }
        if pendingSave == nil {
            pendingSave = save
            pendingSave?.serial = DeskSave.nextSerial()
        } else {
            pendingSave?.before = save.before
        }
        historyBase = save.before
    }

    /// 프로젝트를 바꾸기 전에 쓰던 저장과 대기 중인 저장을 모두 끝냅니다. 아직 파일이 없는 프로젝트도 이때 만듭니다.
    func finishSaving() async throws {
        await measureTask?.value
        saveTask?.cancel()
        if pendingSave == nil, EditProjectLibrary.shared.record(project.id) == nil, !project.clips.isEmpty {
            historyBase = nil
            scheduleAutoSave(kind: .checkpoint)
            saveTask?.cancel()
        }
        repeat {
            do { try await savePendingNow() }
            catch DeskHistoryError.historyNotSaved(let reason) {
                statusMessage = DeskHistoryError.historyNotSaved(reason).localizedDescription
            }
        } while pendingSave != nil
        await variantSave?.value
        await savedClipStoriesSaveTask?.value
        await personScanVersionSaveTask?.value
        rememberPlayhead()
    }

    private func rememberPlayhead() {
        guard !isRetired, projectFile != nil else { return }
        EditProjectLibrary.shared.setPlayhead(currentTime, for: project.id)
    }

    /// 대기 중인 저장을 그 자리에서 끝냅니다.
    func flushNow() throws {
        saveTask?.cancel()
        defer { rememberPlayhead() }
        guard let save = takePendingSave() else { return }
        do {
            try DeskHistory.save(save)
            noteSaved(save)
        } catch {
            saveFailed(save, error)
            if case DeskHistoryError.historyNotSaved = error { return }
            throw error
        }
    }

    /// 앱 종료나 영상 전환 직전에 대기 중인 자동 저장을 바로 끝냅니다.
    func flushPendingSave() {
        do { try flushNow() }
        catch { statusMessage = "자동 저장 실패 · " + error.localizedDescription }
    }

    // MARK: - LLM 기반 AI 자동 편집 (Phase 1 · Phase 2)

    func runAIEditRecipe(_ recipe: AIEditRecipe, appModel: AppModel) {
        if recipe != .removeSilences && recipe != .audioMastering && aiTranscript?.cues.isEmpty != false {
            aiEditErrorMessage = "'\(recipe.title)'에는 대본이 필요합니다. 자막 트랙을 선택하거나 SRT/VTT를 불러오세요."
            return
        }
        requestAIPlan(recipe: recipe, prompt: "", appModel: appModel)
    }

    func runCustomAIEditPrompt(_ instruction: String, appModel: AppModel) {
        let prompt = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty { requestAIPlan(recipe: nil, prompt: prompt, appModel: appModel) }
    }

    private func requestAIPlan(recipe: AIEditRecipe?, prompt: String, appModel: AppModel) {
        guard !isRunningAIEdit else { return }
        guard let first = project.clips.first else {
            aiEditErrorMessage = "먼저 편집할 영상을 열어주세요."
            return
        }
        let snapshot = project
        let track = aiTranscript
        let padding = aiSilencePadding
        let protect = aiProtectSpeech
        let minimum = recipe == .removeSilences ? aiMinSilenceDuration : 0.7
        let noiseDB = aiSilenceThresholdDB
        let style = selectedStyleProfile
        let preference = aiEditPreference
        let target = recipe == .summaryRoughCut ? aiSummaryTargetSeconds : nil
        if let target, !target.isFinite || target < 0.2 || target > snapshot.totalDuration {
            aiEditErrorMessage = String(format: "목표 길이를 0.2초에서 %.2f초 사이로 입력하세요.", snapshot.totalDuration)
            return
        }
        let brief = aiBrief.trimmingCharacters(in: .whitespacesAndNewlines)
        let instruction = [prompt, brief.isEmpty ? "" : "편집 브리프 · " + brief].filter { !$0.isEmpty }.joined(separator: "\n")
        let needsFace = recipe == .shortFormHighlights || ["숏폼","쇼츠","9:16","세로"].contains(where: instruction.contains)
        let existing = lastSignalProfile
        aiEditTask?.cancel()
        isRunningAIEdit = true
        aiEditErrorMessage = nil
        aiEditStatusMessage = "편집 계획 준비 중…"
        aiEditTask = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.isRunningAIEdit = false
                    self?.aiEditStatusMessage = ""
                    self?.aiEditTask = nil
                }
            }
            do {
                var plan: AIEditPlan
                if recipe == .audioMastering {
                    plan = AIEditAudioAdvisor.buildMasteringPlan(project: snapshot, signals: existing)
                } else {
                    var profiles: [String: VideoEditSignalProfile] = [:]
                    var visited = Set<String>()
                    let unique = snapshot.clips.filter { visited.insert($0.sourcePath).inserted }
                    if recipe != .polishSubtitles && recipe != .highlightKeywords {
                        for (index, source) in unique.enumerated() {
                            try Task.checkCancellation()
                            self?.aiEditStatusMessage = "원본 분석 \(index + 1)/\(unique.count) · \(source.displayName)"
                            do {
                                let shortest = snapshot.clips.filter { $0.sourcePath == source.sourcePath }.map(\.playbackRate).min() ?? 1
                                var profile = try await VideoEditSignalAnalyzer.shared.analyze(
                                    url: source.sourceURL, duration: source.sourceDuration, noiseDB: noiseDB,
                                    minSilenceDuration: minimum * shortest,
                                    includeFaceFraming: needsFace && unique.count == 1)
                                if let existing, existing.sourcePath == profile.sourcePath {
                                    profile.visualScenes = existing.visualScenes
                                    profile.sceneCuts = existing.sceneCuts
                                }
                                profiles[source.sourcePath] = profile
                            } catch {
                                try Task.checkCancellation()
                                if recipe == .removeSilences {
                                    throw VideoLingoError.modelUnavailable("\(source.displayName) 분석 실패 · \(error.localizedDescription)")
                                }
                            }
                        }
                    }
                    try Task.checkCancellation()
                    if let profile = profiles[first.sourcePath] { self?.lastSignalProfile = profile }
                    let timeline = AIEditPlanBuilder.timelineSignals(for: snapshot, profiles: profiles)
                    if recipe == .removeSilences {
                        plan = AIEditPlanBuilder.silencePlan(signals: timeline, minimum: minimum, padding: padding,
                            protectedCues: protect ? track?.cues ?? [] : [])
                    } else {
                        self?.aiEditStatusMessage = "편집용 LLM 연결 중…"
                        let llm = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel)
                        try Task.checkCancellation()
                        self?.aiEditStatusMessage = "\(llm.displayLabel) 편집 계획 생성 중…"
                        // 자막 번호가 응답의 cueIndex와 일치하도록 선택한 대본만 전송합니다.
                        var input = snapshot
                        input.subtitleTracks = [track].compactMap { $0 }
                        plan = try await AIEditPlannerService.shared.generatePlan(
                            project: input, signals: timeline, recipe: recipe, userInstruction: instruction,
                            targetDurationSeconds: target, styleProfile: style, llm: llm)
                        if recipe != .polishSubtitles && recipe != .highlightKeywords && profiles.count < unique.count {
                            plan.summary += " · 원본 \(unique.count - profiles.count)개의 음성 분석이 누락되어 해당 구간은 대본을 기준으로 제안했습니다."
                        }
                    }
                }
                try Task.checkCancellation()
                guard let self else { return }
                self.stageAIPlan(plan, for: snapshot, target: target, cues: track?.cues)
            } catch {
                if !Task.isCancelled { self?.aiEditErrorMessage = error.localizedDescription }
            }
        }
    }

    func stageAIPlan(_ plan: AIEditPlan, for source: VideoEditProject, target: Double? = nil, cues: [EditableSubtitleCue]? = nil) {
        reviewCues = cues ?? source.subtitleTracks.first?.cues ?? []
        pendingSource = source
        aiEditErrorMessage = nil
        pendingTarget = target
        pendingAIPlan = plan.reviewable
    }

    func saveAIReviewVariant(_ plan: AIEditPlan, name: String) {
        guard !aiPlanIsStale, pendingAIPlan != nil else { return }
        let result = AIEditPlanExecutor.apply(plan, to: project, rippleSubtitles: rippleSubtitles)
        guard result.appliedCount > 0 else { aiEditErrorMessage = "저장할 변경이 없습니다."; return }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let variant = VideoEditVariant(name: label.isEmpty ? "AI 가편집 #\(savedVariants.count + 1)" : label, project: result.project)
        savedVariants.insert(variant, at: 0)
        persistVariants()
        statusMessage = "원본을 유지하고 ‘\(variant.name)’ 변형을 저장했습니다."
    }

    func applyAITransitions(appModel: AppModel, selectedOnly: Bool = false) {
        guard !isRunningAIEdit else { return }
        let snapshot = project
        let options = aiTransitionOptions
        let ids = selectedClipIDs
        let cuts = snapshot.clips.indices.dropFirst().filter { i in
            let a = snapshot.clips[i-1], b = snapshot.clips[i]
            if selectedOnly && (!ids.contains(a.id) || !ids.contains(b.id)) { return false }
            let available = AITransitionPlanner.available(a, b, options: options)
            return available.video || available.audio
        }
        aiEditErrorMessage = nil
        guard !cuts.isEmpty else {
            aiTransitionReport = "적용할 경계가 없습니다. 클립 길이와 기존 전환 유지 설정을 확인하세요."
            statusMessage = aiTransitionReport
            return
        }
        let preference = aiEditPreference
        let profile = lastSignalProfile
        let cues = aiTranscript?.cues ?? []
        let brief = String(aiBrief.prefix(300)) + "\nStyle " + selectedStyleProfile.instructions
        aiTransitionReport = ""
        isRunningAIEdit = true
        aiEditStatusMessage = "편집용 LLM 연결 중…"
        aiEditTask = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.isRunningAIEdit = false
                    self?.aiEditStatusMessage = ""
                    self?.aiEditTask = nil
                }
            }
            do {
                let llm = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: appModel)
                try Task.checkCancellation()
                let result = try await AITransitionService.generate(project: snapshot, cuts: cuts, options: options,
                    cues: cues, profile: profile, brief: brief, llm: llm) { [weak self] done, total in
                    await MainActor.run {
                        if !Task.isCancelled { self?.aiEditStatusMessage = "전환 분석 중 · \(done)/\(total)곳" }
                    }
                }
                try Task.checkCancellation()
                guard let self else { return }
                guard self.project == snapshot else {
                    self.aiEditErrorMessage = "분석 중 타임라인이 바뀌어 전환을 적용하지 않았습니다. 다시 실행하세요."
                    return
                }
                if result.clips != snapshot.clips {
                    self.mutateProject(rebuildComposition: true) { $0.clips = result.clips }
                    self.aiTransitionReport = "영상 FX \(result.videoCount)곳 · 음향 \(result.audioCount)곳 변경" +
                        (result.fallbackCount > 0 ? " · 원본 여유 부족으로 \(result.fallbackCount)곳 페이드 대체" : "") + " · ⌘Z 되돌리기"
                } else {
                    self.aiTransitionReport = "\(cuts.count)곳 분석 완료 · LLM이 기존 컷 유지를 선택했습니다."
                }
                self.statusMessage = self.aiTransitionReport
            } catch {
                if !Task.isCancelled { self?.aiEditErrorMessage = "자동 전환 실패 · " + error.localizedDescription }
            }
        }
    }

    func cancelAIEdit() {
        sceneRun = UUID()
        isBuildingFootageIndex = false
        sceneCardsInProgress = []
        aiEditTask?.cancel()
        aiEditTask = nil
        isRunningAIEdit = false
        aiEditStatusMessage = ""
    }

    func toggleAIOperation(id: UUID) {
        guard var plan = pendingAIPlan,
              let idx = plan.operations.firstIndex(where: { $0.id == id }) else { return }
        plan.operations[idx].isEnabled.toggle()
        pendingAIPlan = plan
    }

    func setAllAIOperationsEnabled(_ enabled: Bool) {
        guard var plan = pendingAIPlan else { return }
        for idx in plan.operations.indices {
            plan.operations[idx].isEnabled = enabled
        }
        pendingAIPlan = plan
    }

    func estimatedPendingPlanDuration() -> TimeInterval {
        guard let plan = pendingAIPlan else { return project.totalDuration }
        return AIEditPlanExecutor.estimateResultDuration(for: plan, on: project)
    }

    /// 검토 완료된 AI 편집 계획을 단일 Undo 트랜잭션으로 타임라인에 적용합니다.
    func applyPendingAIPlan(appModel: AppModel) {
        guard let plan = pendingAIPlan else { return }
        guard !aiPlanIsStale else { aiEditErrorMessage = "계획 생성 후 편집 내용이 바뀌었습니다. 다시 생성하세요."; return }
        if let issue = AIEditConform(plan, project: project).issue { aiEditErrorMessage = issue; return }
        let result = AIEditPlanExecutor.apply(plan, to: project, rippleSubtitles: rippleSubtitles)
        guard result.appliedCount > 0 else {
            aiEditErrorMessage = "적용할 활성 편집 항목이 없습니다."
            return
        }
        let needsRebuild = needsPreviewRebuild(from: project, to: result.project)
        guard commitProject(result.project, rebuildComposition: needsRebuild, targetTime: 0) else {return}
        selectedClipID = project.clips.first?.id
        selectedOverlayID = project.videoLayers.first?.id
        selectedCueID = selectedTrack?.cues.first?.id
        pendingAIPlan = nil
        aiEditErrorMessage = nil
        statusMessage = "AI 편집 적용 완료 (\(result.appliedCount)건 · ⌘Z로 즉시 되돌리기 가능)"
        if aiTransitionsAfterPlan, project.clips.count > 1, aiTransitionOptions.video || aiTransitionOptions.audio {
            applyAITransitions(appModel: appModel)
        }
    }

    func discardPendingAIPlan() {
        pendingAIPlan = nil
        aiEditErrorMessage = nil
    }

    /// 제안된 숏폼 하이라이트 후보 중 하나를 선택해 Apple Vision 얼굴 프레이밍 후 타임라인에 즉시 적용합니다.
    func applyHighlightCandidate(
        _ candidate: AIHighlightCandidate,
        aspectPreset: VideoEditAspectPreset = .shortForm9x16
    ) {
        guard !isRunningAIEdit else { return }
        let includeHook = aiIncludeHookIntro
        let sourceURL = project.clips.first?.sourceURL ?? primarySourceURL
        let snapshotProject = project

        aiEditTask?.cancel()
        isRunningAIEdit = true
        aiEditErrorMessage = nil
        aiEditStatusMessage = aspectPreset == .shortForm9x16
            ? "하이라이트 구간 화자 얼굴 자동 프레이밍 분석 중…"
            : "하이라이트 구간을 타임라인에 적용하는 중…"

        aiEditTask = Task { [weak self] in
            var faceFocusX: Double? = nil
            if aspectPreset == .shortForm9x16, let sourceURL {
                faceFocusX = await VideoEditSignalAnalyzer.shared.detectFaceFocusX(
                    url: sourceURL,
                    range: candidate.start...max(candidate.start + 0.5, candidate.end)
                )
            }
            guard !Task.isCancelled, let self else { return }
            let plan = AIEditPlanBuilder.buildHighlightPlan(
                candidate: candidate,
                aspectPreset: aspectPreset,
                faceFocusX: faceFocusX ?? self.lastSignalProfile?.detectedFaceFocusX,
                includeHookIntro: includeHook
            )
            let result = AIEditPlanExecutor.apply(plan, to: snapshotProject, rippleSubtitles: self.rippleSubtitles)
            self.isRunningAIEdit = false
            self.aiEditStatusMessage = ""
            guard result.appliedCount > 0 else { return }
            let needsRebuild = self.needsPreviewRebuild(from: self.project, to: result.project)
            self.commitProject(result.project, rebuildComposition: needsRebuild, targetTime: 0)
            self.selectedClipID = self.project.clips.first?.id
            self.selectedCueID = self.selectedTrack?.cues.first?.id
            self.statusMessage = "하이라이트 '\(candidate.title)' 적용 완료 (⌘Z로 복원 가능)"
        }
    }

    /// Diff 카드나 하이라이트 후보 클릭 시 해당 시점으로 즉시 이동해 프리뷰 재생합니다.
    func previewTimeRange(start: TimeInterval) {
        seek(to: start)
        play()
    }

    /// Apple Vision으로 현재 타임라인 영상의 대표 화자 얼굴을 찾아 `cropFocusX`에 즉시 적용합니다.
    func autoFrameFaceForCurrentProject() {
        guard !isRunningAIEdit, let sourceURL = project.clips.first?.sourceURL ?? primarySourceURL else { return }
        aiEditTask?.cancel()
        isRunningAIEdit = true
        aiEditErrorMessage = nil
        aiEditStatusMessage = "Apple Vision으로 화자 얼굴 중심을 감지하는 중…"
        let rangeEnd = max(1, project.clips.first?.sourceEnd ?? project.totalDuration)
        let rangeStart = min(rangeEnd - 0.5, project.clips.first?.sourceStart ?? 0)

        aiEditTask = Task { [weak self] in
            let focusX = await VideoEditSignalAnalyzer.shared.detectFaceFocusX(
                url: sourceURL,
                range: max(0, rangeStart)...rangeEnd
            )
            guard !Task.isCancelled, let self else { return }
            self.isRunningAIEdit = false
            self.aiEditStatusMessage = ""
            guard let focusX else {
                self.aiEditErrorMessage = "영상에서 얼굴을 감지하지 못해 중앙(50%) 프레이밍을 유지합니다."
                return
            }
            self.mutateProject(rebuildComposition: true) { proj in
                if proj.aspectPreset == .original {
                    proj.aspectPreset = .shortForm9x16
                }
                proj.cropFocusX = focusX
            }
            self.statusMessage = String(format: "화자 얼굴 중심(%.0f%%)으로 자동 프레이밍했습니다.", focusX * 100)
        }
    }

    // MARK: - Phase 2: 숏폼 변형 프로젝트 관리 & 하이라이트 일괄 내보내기

    func saveCurrentAsVariant(name: String? = nil) {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? "변형 #\(savedVariants.count + 1) (\(project.aspectPreset.title))" : trimmed
        let variant = VideoEditVariant(name: title, project: project)
        savedVariants.insert(variant, at: 0)
        persistVariants()
        statusMessage = "편집 변형 '\(title)'을(를) 저장했습니다."
    }

    /// 메인 타임라인을 덮어쓰지 않고 선택한 하이라이트 후보를 독립된 변형 프로젝트로 복제 저장합니다.
    func saveHighlightAsVariant(
        _ candidate: AIHighlightCandidate,
        aspectPreset: VideoEditAspectPreset = .shortForm9x16
    ) {
        guard !isRunningAIEdit else { return }
        let includeHook = aiIncludeHookIntro
        let sourceURL = project.clips.first?.sourceURL ?? primarySourceURL
        let snapshotProject = project

        aiEditTask?.cancel()
        isRunningAIEdit = true
        aiEditErrorMessage = nil
        aiEditStatusMessage = "하이라이트 변형 생성 중 (얼굴 프레이밍 분석)…"

        aiEditTask = Task { [weak self] in
            var faceFocusX: Double? = nil
            if aspectPreset == .shortForm9x16, let sourceURL {
                faceFocusX = await VideoEditSignalAnalyzer.shared.detectFaceFocusX(
                    url: sourceURL,
                    range: candidate.start...max(candidate.start + 0.5, candidate.end)
                )
            }
            guard !Task.isCancelled, let self else { return }
            let plan = AIEditPlanBuilder.buildHighlightPlan(
                candidate: candidate,
                aspectPreset: aspectPreset,
                faceFocusX: faceFocusX ?? self.lastSignalProfile?.detectedFaceFocusX,
                includeHookIntro: includeHook
            )
            var variantProj = AIEditPlanExecutor.apply(plan, to: snapshotProject, rippleSubtitles: self.rippleSubtitles).project
            variantProj.title = candidate.title
            let variant = VideoEditVariant(
                name: candidate.title,
                hookScore: candidate.hookScore,
                project: variantProj
            )
            self.savedVariants.insert(variant, at: 0)
            self.persistVariants()
            self.isRunningAIEdit = false
            self.aiEditStatusMessage = ""
            self.statusMessage = "숏폼 변형 '\(candidate.title)'을(를) 별도 저장했습니다."
        }
    }

    func loadVariant(_ variant: VideoEditVariant) {
        let needsRebuild = needsPreviewRebuild(from: project, to: variant.project)
        var next = variant.project
        next.title = project.title // 변형을 불러와도 프로젝트 이름은 그대로 둡니다.
        commitProject(next, rebuildComposition: needsRebuild, targetTime: 0)
        selectedClipID = project.clips.first?.id
        selectedTrackID = project.subtitleTracks.first?.id
        selectedCueID = selectedTrack?.cues.first?.id
        statusMessage = "변형 '\(variant.name)'을(를) 불러왔습니다 (⌘Z로 직전 타임라인 복귀)."
    }

    func deleteVariant(id: UUID) {
        savedVariants.removeAll { $0.id == id }
        persistVariants()
    }

    /// 제안된 모든 하이라이트 후보를 선택한 폴더에 9:16 숏폼 MP4(+번인 자막)로 일괄 배치 내보내기합니다.
    func batchExportHighlights(
        _ candidates: [AIHighlightCandidate],
        aspectPreset: VideoEditAspectPreset = .shortForm9x16
    ) {
        guard !isExporting, !candidates.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = "숏폼 하이라이트 \(candidates.count)개를 저장할 폴더를 선택하세요"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }

        let snapshotProject = project
        let includeHook = aiIncludeHookIntro
        let sourceURL = project.clips.first?.sourceURL ?? primarySourceURL
        let ripple = rippleSubtitles
        let exporter = VideoEditExporter()
        activeExporter = exporter
        isExporting = true
        exportProgress = 0
        exportStatusMessage = "숏폼 일괄 내보내기 준비 중…"
        errorMessage = nil
        lastExportedURL = nil

        exportTask = Task { [weak self] in
            var exportedCount = 0
            var lastURL: URL?
            let total = Double(candidates.count)

            do {
                for (idx, candidate) in candidates.enumerated() {
                    try Task.checkCancellation()
                    await MainActor.run {
                        self?.exportStatusMessage = "숏폼 \(idx + 1)/\(candidates.count) 화자 프레이밍: \(candidate.title)"
                    }
                    var faceX: Double? = nil
                    if aspectPreset == .shortForm9x16, let sourceURL {
                        faceX = await VideoEditSignalAnalyzer.shared.detectFaceFocusX(
                            url: sourceURL,
                            range: candidate.start...max(candidate.start + 0.5, candidate.end)
                        )
                    }
                    let plan = AIEditPlanBuilder.buildHighlightPlan(
                        candidate: candidate,
                        aspectPreset: aspectPreset,
                        faceFocusX: faceX ?? self?.lastSignalProfile?.detectedFaceFocusX,
                        includeHookIntro: includeHook
                    )
                    var shortProj = AIEditPlanExecutor.apply(plan, to: snapshotProject, rippleSubtitles: ripple).project
                    shortProj.exportOptions.mode = .burnInMP4

                    let sanitizedName = candidate.title
                        .replacingOccurrences(of: "/", with: "-")
                        .replacingOccurrences(of: ":", with: "-")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let fileName = String(format: "%02d_%@.mp4", idx + 1, sanitizedName.isEmpty ? "short" : sanitizedName)
                    let destURL = folderURL.appending(path: fileName)

                    let out = try await exporter.export(project: shortProj, to: destURL) { [weak self] prog, msg in
                        Task { @MainActor [weak self] in
                            self?.exportProgress = (Double(idx) + prog) / total
                            self?.exportStatusMessage = "숏폼 \(idx + 1)/\(candidates.count): \(msg)"
                        }
                    }
                    exportedCount += 1
                    lastURL = out
                }

                guard let self else { return }
                self.isExporting = false
                self.exportProgress = 1.0
                self.lastExportedURL = lastURL
                self.exportStatusMessage = "숏폼 \(exportedCount)개 일괄 내보내기 완료"
                self.statusMessage = "숏폼 \(exportedCount)개 저장 완료"
            } catch is CancellationError {
                guard let self else { return }
                self.isExporting = false
                self.exportStatusMessage = "숏폼 일괄 내보내기를 취소했습니다 (\(exportedCount)개 완료)."
            } catch {
                guard let self else { return }
                self.isExporting = false
                self.exportStatusMessage = ""
                self.errorMessage = error.localizedDescription
            }
            self?.activeExporter = nil
        }
    }

    // MARK: - Phase 3: 시맨틱 비주얼 장면 인덱싱 (Premiere Media Intelligence 스타일)

    var visualScenes: [VisualSceneIndexEntry] {
        lastSignalProfile?.visualScenes ?? []
    }

    var filteredVisualScenes: [VisualSceneIndexEntry] {
        AIEditVisualSearch.search(visualSceneSearchQuery, in: visualScenes)
    }

    func runVisualSceneIndexing() {
        guard !isRunningAIEdit, let sourceURL = project.clips.first?.sourceURL ?? primarySourceURL else { return }
        aiEditTask?.cancel()
        isRunningAIEdit = true
        aiEditErrorMessage = nil
        aiEditStatusMessage = "Apple Vision 시맨틱 장면 인덱싱 준비 중…"
        let dur = max(1, project.clips.first?.sourceDuration ?? project.totalDuration)
        let existing = lastSignalProfile

        aiEditTask = Task { [weak self] in
            let scenes = await VideoEditSignalAnalyzer.shared.indexVisualScenes(
                url: sourceURL,
                duration: dur,
                maxSamples: 16
            ) { [weak self] msg in
                Task { @MainActor [weak self] in
                    self?.aiEditStatusMessage = msg
                }
            }
            guard !Task.isCancelled, let self else { return }
            var updatedProfile = existing ?? VideoEditSignalProfile(
                sourcePath: sourceURL.path(percentEncoded: false),
                duration: dur
            )
            updatedProfile.visualScenes = scenes
            self.lastSignalProfile = updatedProfile
            self.isRunningAIEdit = false
            self.aiEditStatusMessage = ""
            self.statusMessage = "시맨틱 장면 \(scenes.count)개 인덱싱 완료 (자연어 편집·장면 검색에 자동 반영)"
        }
    }

    // MARK: - Phase 4: 커스텀 편집 스타일 프로필 & 외부 MCP/REST API 연동

    var allStyleProfiles: [AIEditStyleProfile] {
        AIEditStyleProfile.builtInProfiles + customStyleProfiles
    }

    var selectedStyleProfile: AIEditStyleProfile {
        allStyleProfiles.first(where: { $0.id == selectedStyleProfileID }) ?? AIEditStyleProfile.builtInProfiles[0]
    }

    func addCustomStyleProfile(
        name: String,
        instructions: String,
        preferredAspect: VideoEditAspectPreset,
        preferredColorPreset: String,
        maxCharsPerLine: Int,
        normalizeLoudness: Bool
    ) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInst = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedInst.isEmpty else { return }
        let profile = AIEditStyleProfile(
            name: trimmedName,
            instructions: trimmedInst,
            preferredAspect: preferredAspect,
            preferredColorPreset: preferredColorPreset,
            maxCharsPerLine: maxCharsPerLine,
            normalizeLoudness: normalizeLoudness,
            isBuiltIn: false
        )
        customStyleProfiles.append(profile)
        selectedStyleProfileID = profile.id
        statusMessage = "편집 스타일 '\(profile.name)'을(를) 저장했습니다."
    }

    func deleteCustomStyleProfile(id: UUID) {
        customStyleProfiles.removeAll { $0.id == id }
        if selectedStyleProfileID == id {
            selectedStyleProfileID = AIEditStyleProfile.builtInProfiles[0].id
        }
    }

    /// 외부 REST/MCP 클라이언트가 보낸 JSON 편집 계획을 검증·적용합니다 (단일 Undo 기록).
    func applyExternalPlanJSON(_ data: Data) throws -> (appliedCount: Int, totalDuration: TimeInterval) {
        let rawText = String(data: data, encoding: .utf8) ?? ""
        let plan: AIEditPlan
        if let direct = try? JSONDecoder().decode(AIEditPlan.self, from: data),
           (!direct.operations.isEmpty || !direct.highlights.isEmpty) {
            plan = direct
        } else {
            plan = try AIEditPlanParser.parse(
                rawOutput: rawText,
                project: project,
                detectedFaceFocusX: lastSignalProfile?.detectedFaceFocusX,
                engineLabel: "MCP/API"
            )
        }
        let result = AIEditPlanExecutor.apply(plan, to: project, rippleSubtitles: rippleSubtitles)
        guard result.appliedCount > 0 else {
            throw VideoLingoError.invalidPayload
        }
        let needsRebuild = needsPreviewRebuild(from: project, to: result.project)
        guard commitProject(result.project, rebuildComposition: needsRebuild, targetTime: 0) else {throw VideoLingoError.invalidPayload}
        selectedClipID = project.clips.first?.id
        selectedCueID = selectedTrack?.cues.first?.id
        statusMessage = "외부 에이전트(MCP/API) 편집 적용 완료 (\(result.appliedCount)건)"
        return (result.appliedCount, project.totalDuration)
    }

    /// 편집 변형은 프로젝트 파일 옆에 둡니다.
    private var variantsFileURL: URL? {
        projectFile?.deletingLastPathComponent().appending(path: EditProjectStore.variantsFilename)
    }

    private func loadSavedVariants() -> [VideoEditVariant] {
        variantsFileURL.flatMap { SafeFile.load([VideoEditVariant].self, from: $0) } ?? []
    }

    func persistVariants() {
        guard !isRetired, !project.clips.isEmpty || projectFile != nil else { return }
        if projectFile == nil { scheduleAutoSave() }
        guard let fileURL = variantsFileURL else { return }
        let snapshot = savedVariants
        let previous = variantSave
        variantSave = Task { [weak self] in
            await previous?.value
            do {
                try await Task.detached(priority: .utility) {
                    let dir = fileURL.deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
                }.value
            } catch {
                guard let self, self.variantsFileURL == fileURL else { return }
                self.aiEditErrorMessage = "변형이 메모리에만 남아 있습니다. 파일 저장 실패 · " + error.localizedDescription
                self.statusMessage = "변형 파일 저장 실패"
            }
        }
    }

    private static func loadCustomStyleProfiles() -> [AIEditStyleProfile] {
        guard let data = UserDefaults.standard.data(forKey: "aiEdit.customStyleProfiles"),
              let decoded = try? JSONDecoder().decode([AIEditStyleProfile].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func saveCustomStyleProfiles(_ profiles: [AIEditStyleProfile]) {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: "aiEdit.customStyleProfiles")
        }
    }

    private static func loadSelectedStyleProfileID() -> UUID {
        if let raw = UserDefaults.standard.string(forKey: "aiEdit.selectedStyleProfileID"),
           let id = UUID(uuidString: raw) {
            return id
        }
        return AIEditStyleProfile.builtInProfiles[0].id
    }

    static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        let totalTenths = Int((safe * 10).rounded(.down))
        let tenths = totalTenths % 10
        let totalSec = totalTenths / 10
        let mins = (totalSec / 60) % 60
        let hours = totalSec / 3600
        let secs = totalSec % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%d", hours, mins, secs, tenths)
        }
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }
}

/// 하나의 디코더로 최신 포인터 위치만 처리합니다. 플레이어의 시각과 재생 상태는 건드리지 않습니다.
@MainActor @Observable
final class SourceSkimmer {
    var enabled = false { didSet { if !enabled { stop() } } }
    private(set) var time: Double?
    private(set) var frame: CGImage?
    @ObservationIgnored private var pending: (URL, Double)?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var generator: AVAssetImageGenerator?
    @ObservationIgnored private var currentURL: URL?

    func hover(_ time: Double, placements: [TimelineClipPlacement]) {
        guard enabled, time >= 0, time < (placements.last?.timelineEnd ?? 0) else { stop(); return }
        var lo = 0, hi = placements.count
        while lo < hi {
            let middle = (lo + hi) / 2
            if placements[middle].timelineEnd <= time { lo = middle + 1 } else { hi = middle }
        }
        let p = placements[lo]
        let source = p.clip.sourceStart + (time - p.timelineStart) * p.clip.playbackRate
        self.time = time
        if currentURL != p.clip.sourceURL { frame = nil }
        pending = (p.clip.sourceURL, source)
        guard worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { worker = nil } }
            while !Task.isCancelled, let (url, t) = pending {
                pending = nil
                if currentURL != url {
                    currentURL = url
                    let next = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    next.maximumSize = CGSize(width: 960, height: 540)
                    next.appliesPreferredTrackTransform = true
                    next.requestedTimeToleranceBefore = CMTime(seconds: 0.06, preferredTimescale: 600)
                    next.requestedTimeToleranceAfter = next.requestedTimeToleranceBefore
                    generator = next
                }
                guard let generator else { return }
                let image: CGImage? = await withCheckedContinuation { continuation in
                    generator.generateCGImageAsynchronously(for: CMTime(seconds: t, preferredTimescale: 600)) { frame, _, _ in
                        continuation.resume(returning: frame)
                    }
                }
                guard !Task.isCancelled else { return }
                if pending == nil || pending?.0 == url { frame = image }
                try? await Task.sleep(for: .milliseconds(55))
            }
        }
    }

    func stop() {
        worker?.cancel()
        generator?.cancelAllCGImageGeneration()
        worker = nil
        generator = nil
        currentURL = nil
        pending = nil
        time = nil
        frame = nil
    }
}
