import SwiftUI
import VideoLingoCore

enum EditorJob: String, CaseIterable, Identifiable {
    case cuts = "자동 컷"
    case speech = "음성 인식·번역"
    case screenText = "화면 글자 번역"
    case intro = "소개 자막"
    case themes = "멀티모달 분석·테마"
    case stems = "화자 음성 분리"
    case faces = "인물 검증"
    case search = "영상 검색"
    case tracking = "객체 추적"
    case scan = "인물 분석"
    case faceFind = "얼굴로 영상 찾기"
    case privacy = "모자이크 추적"
    case dubbing = "더빙"
    case audio = "오디오 분리"
    case ai = "AI 자동 편집"
    case chat = "편집 도우미"
    case creation = "테마 제작"
    case preview = "미리보기 렌더"
    case export = "내보내기"
    case proxies = "프록시 변환"
    var id: Self { self }
    var hasSheet: Bool { [Self.cuts, .speech, .screenText, .intro, .themes, .stems, .faces, .search, .tracking].contains(self) }
    @MainActor func state(_ e: VideoEditorModel) -> JobInfo {
        switch self {
        case .cuts: .init(e.isDetectingSceneCuts, e.sceneCutProgress, e.sceneCutStatus, e.sceneCutError)
        case .speech: .init(e.isGeneratingClipSTT, e.clipSTTProgress, e.clipSTTStatus, e.clipSTTError)
        case .screenText: .init(e.screenCaptions.running, e.screenCaptions.progress, e.screenCaptions.status, e.screenCaptions.error)
        case .intro: .init(e.isGeneratingClipIntroSubtitles, nil, e.clipIntroSubtitleStatus, e.clipIntroSubtitleError)
        case .themes:
            .init(
                e.isRunningMultimodalAgent, e.multimodalAgentProgress, e.multimodalAgentStatus, e.multimodalAgentError)
        case .stems:
            .init(
                e.isSeparatingSpeakerAudio, e.speakerSeparationProgress, e.speakerSeparationStatus,
                e.speakerSeparationError)
        case .faces:
            .init(
                e.isRunningVLMVerification, e.vlmVerificationProgress, e.vlmVerificationStatus, e.vlmVerificationError)
        case .search: .init(e.isRunningVLMSearch, e.vlmSearchProgress, e.vlmSearchStatus, e.vlmSearchError)
        case .tracking:
            .init(
                e.isRunningDynamicTracking, e.dynamicTrackingProgress, e.dynamicTrackingStatus, e.dynamicTrackingError)
        case .scan: .init(e.isScanningPeople, e.personScanProgress, e.personScanStatus, e.personScanError)
        case .faceFind: .init(e.faceFinder.running, e.faceFinder.progress, e.faceFinder.status, e.faceFinder.error)
        case .privacy: .init(e.isTrackingPrivacy, e.privacyProgress, e.privacyStatusMessage)
        case .dubbing: .init(e.isSynthesizingDubbing, e.dubbingProgress, e.dubbingStatusMessage)
        case .audio: .init(e.detachingClipID != nil, nil, e.detachingClipID == nil ? e.statusMessage : "오디오 분리 중…")
        case .ai: .init(e.isRunningAIEdit, nil, e.aiEditStatusMessage, e.aiEditErrorMessage)
        case .chat: .init(e.editChat.busy, nil, e.editChat.statusText)
        case .creation: .init(e.editChat.production?.busy == true, nil, e.editChat.production?.status ?? "")
        case .preview: .init(e.deskMedia.busy, e.deskMedia.progress, e.deskMedia.status)
        case .export: .init(e.isExporting, e.exportProgress, e.exportStatusMessage)
        case .proxies:
            .init(
                !e.proxyProgressByAssetID.isEmpty, nil,
                e.proxyProgressByAssetID.isEmpty ? "변환 종료" : "\(e.proxyProgressByAssetID.count)개 변환 중")
        }
    }
    @MainActor func cancel(_ e: VideoEditorModel) {
        switch self {
        case .cuts: e.cancelSceneCutDetection()
        case .speech: e.cancelClipSTTGeneration()
        case .screenText: e.screenCaptions.cancel()
        case .intro: e.cancelClipIntroSubtitleGeneration()
        case .themes: e.cancelMultimodalAgent()
        case .stems: e.cancelSpeakerAudioSeparation()
        case .faces: e.cancelVLMVerification()
        case .search: e.cancelVLMSearch()
        case .tracking: e.cancelDynamicTracking()
        case .scan: e.cancelPersonScan()
        case .faceFind: e.faceFinder.cancel()
        case .privacy: e.cancelPrivacyTracking()
        case .dubbing: e.cancelDubbingSynthesis()
        case .audio: e.cancelAudioSeparation()
        case .ai: e.cancelAIEdit()
        case .chat: e.editChat.cancel(e)
        case .creation:
            e.editChat.production?.stop()
            e.editChat.production?.status = "제작 작업을 중지했습니다."
        case .preview: e.deskMedia.stop()
        case .export: e.cancelExport()
        case .proxies: break
        }
    }
}
struct JobInfo {
    let running: Bool
    let fraction: Double?
    let message: String
    let error: String?
    init(_ active: Bool, _ progress: Double?, _ text: String, _ error: String? = nil) {
        running = active
        fraction = progress.map { min(1, max(0, $0)) }
        message = text
        self.error = error
    }
}

private struct BackgroundSheet: ViewModifier {
    let active: @MainActor () -> Bool
    @Environment(\.dismiss) private var dismiss
    @SettingStorage("editor.backgroundSheets") private var background = true
    func body(content: Content) -> some View {
        content.onChange(of: active()) { was, running in
            if !was && running && background { dismiss() }
        }
    }
}
extension View {
    func backgroundWhenStarted(_ running: @escaping @autoclosure @MainActor () -> Bool) -> some View {
        modifier(BackgroundSheet(active: running))
    }
}

struct EditorJobsButton: View {
    let editor: VideoEditorModel
    @SettingStorage("editor.backgroundSheets") private var background = true
    @State private var presented = false
    @State private var history: [EditorJob] = []
    @State private var summaries: [EditorJob: JobInfo] = [:]
    @State private var panel: EditorJob?
    var active: [EditorJob] { EditorJob.allCases.filter { $0.state(editor).running } }
    var body: some View {
        let running = active
        Button {
            presented.toggle()
        } label: {
            HStack(spacing: 4) {
                if running.isEmpty {
                    Image(systemName: history.isEmpty ? "list.bullet.rectangle" : "checkmark.circle.fill")
                        .foregroundStyle(history.isEmpty ? Color.secondary : Color.accentColor)
                } else {
                    ProgressView().controlSize(.mini)
                }
                Text(running.isEmpty ? (history.isEmpty ? "작업" : "결과 \(history.count)") : "작업 \(running.count)")
                    .monospacedDigit()
            }
        }.fixedSize().help("백그라운드 작업 · 진행률, 취소 및 결과 확인")
            .onChange(of: running) { old, new in
                for job in old where !new.contains(job) {
                    history.removeAll { $0 == job }
                    history.insert(job, at: 0)
                    summaries[job] = job.state(editor)
                }
                history.removeAll { new.contains($0) }
            }
            .onChange(of: editor.project.id) {
                history = []
                summaries = [:]
                panel = nil
                presented = false
            }
            .popover(isPresented: $presented, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("백그라운드 작업").font(.headline)
                        Spacer()
                        Button("기록 지우기") {
                            history = []
                            summaries = [:]
                        }.disabled(history.isEmpty)
                    }
                    Toggle("분석 시작 시 설정 창 자동 닫기", isOn: $background)
                    Text("창을 닫아도 작업은 계속됩니다. 자동 컷 결과는 확인 후 적용합니다.").font(.caption).foregroundStyle(.secondary).fixedSize(
                        horizontal: false, vertical: true)
                    Divider()
                    if running.isEmpty && history.isEmpty {
                        Text("진행 중인 작업이 없습니다.").foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(running) { job in row(job, job.state(editor)) }
                                if !history.isEmpty { Text("최근 종료").font(.caption.bold()).foregroundStyle(.secondary) }
                                ForEach(history) { job in row(job, summaries[job] ?? job.state(editor)) }
                            }
                        }.frame(height: min(390, CGFloat((running.count + history.count) * 94 + 28)))
                    }
                }.padding(14).frame(width: 355).controlSize(.small)
            }
            .sheet(item: $panel) { job in
                switch job {
                case .tracking:
                    ProEnhancementStudioSheetView(editor: editor, initialTab: .tracking)
                        .backgroundWhenStarted(editor.isRunningDynamicTracking)
                case .speech: EditorClipSTTSheetView().backgroundWhenStarted(editor.isGeneratingClipSTT)
                case .screenText: ScreenCaptionSheet().backgroundWhenStarted(editor.screenCaptions.running)
                case .intro: ClipIntroSubtitleSheetView().backgroundWhenStarted(editor.isGeneratingClipIntroSubtitles)
                case .stems:
                    SpeakerAudioSeparationSheetView(editor: editor).backgroundWhenStarted(
                        editor.isSeparatingSpeakerAudio)
                case .faces, .search:
                    FaceModelAndVLMSheetView(initialTab: job == .faces ? .faceModelAndVerify : .videoSearch)
                        .backgroundWhenStarted(editor.isRunningVLMSearch || editor.isRunningVLMVerification)
                default: EmptyView()
                }
            }
    }
    func row(_ job: EditorJob, _ info: JobInfo) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(job.rawValue).bold()
                Spacer()
                if info.running, let fraction = info.fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                }
                if info.running && job != .proxies { Button("중지") { job.cancel(editor) } }
                if job.hasSheet || [.ai, .creation, .chat].contains(job) {
                    Button(info.running ? "보기" : "열기") {
                        presented = false
                        Task { @MainActor in
                            await Task.yield()
                            switch job {
                            case .cuts: editor.isShowingSceneCutSheet = true
                            case .themes: editor.isShowingMultimodalAgentSheet = true
                            case .ai, .creation, .chat:
                                editor.showInspector = true
                                editor.timelineOnly = false
                                editor.desk = job == .ai ? .ai : .chat
                            default: panel = job
                            }
                        }
                    }
                }
                if job == .preview && !info.running && editor.deskMedia.result != nil {
                    Button("재생") { editor.deskMedia.openResult() }
                }
                if job == .export && !info.running, let output = editor.lastExportedURL {
                    Button("파일 보기") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                }
            }
            if info.running { ProgressView(value: info.fraction).progressViewStyle(.linear) }
            Text(info.error ?? (info.message.isEmpty ? (info.running ? "작업 중…" : "작업 종료") : info.message))
                .font(.caption).foregroundStyle(info.error == nil ? Color.secondary : .orange).lineLimit(3).fixedSize(
                    horizontal: false, vertical: true)
        }
    }
}
