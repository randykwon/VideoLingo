import AVKit
import AppKit
import SwiftUI
@preconcurrency import Translation
import VideoLingoCore

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeManager.self) private var theme
    @Environment(\.openWindow) private var openWindow
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @AppStorage("simpleSidebar") private var simpleSidebar = false
    @State private var regenerationRequest: RegenerationRequest?
    @State private var showAdvancedSettings = false
    @State private var showProgressDetails = false
    @State private var showServiceDetails = false

    private var isCurrentJobRunning: Bool {
        guard let status = model.snapshot?.status else { return false }
        return [.queued, .extracting, .transcribing, .translating, .synthesizing, .refining].contains(status)
    }

    var body: some View {
        @Bindable var model = model
        Group {
        if model.isTheaterMode || model.isMiniViewer {
            Group {
                if model.playerMode == .editing {
                    VideoEditorWorkspaceView().id(ObjectIdentifier(model.editor))
                } else if model.playerMode == .viewing && model.isViewingMultiView {
                    ViewingMultiViewWorkspace()
                } else {
                    PlayerPane()
                }
            }
            .background(Color.black)
            .ignoresSafeArea()
            .onExitCommand {
                if model.isMiniViewer {
                    model.isMiniViewer = false
                }
            }
        } else {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            ZStack(alignment: .top) {
            ModePanes(selection: model.playerMode == .editing ? PlayerWorkspaceMode.editing : nil, kept: [.editing]) { _ in
                EditorSidebarView().id(ObjectIdentifier(model.editor))
            }
            if model.playerMode == .editing {
                EmptyView()
            } else if model.playerMode == .viewing {
                ViewingSidebarView()
            } else if simpleSidebar {
                SimpleSidebarView(simpleSidebar: $simpleSidebar)
            } else {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    PlayerModePicker(selection: $model.playerMode)
                    Button("심플 메뉴로 전환", systemImage: "list.bullet") { simpleSidebar = true }
                        .labelStyle(.iconOnly)
                        .controlSize(.small)
                        .help("핵심 버튼만 표시하는 심플 메뉴로 전환")
                }
                .controlSize(.large)
                .padding([.horizontal, .top], 12)
                FittingScroll {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 6) {
                        Button { model.openVideo() } label: {
                            Label("영상 열기", systemImage: "film")
                                .frame(maxWidth: .infinity)
                        }
                        .help("번역할 영상 파일 하나를 엽니다")
                        Button { model.openVideoFolder() } label: {
                            Label("폴더 열기…", systemImage: "folder")
                                .frame(maxWidth: .infinity)
                        }
                        .help("폴더 안의 영상 목록을 보고 선택해서 재생합니다")
                        Menu {
                            Button("웹 영상 받기…", systemImage: "arrow.down.circle") { openWindow(id: "youtube-download") }
                            Button("대량 번역…", systemImage: "rectangle.stack.badge.play") {
                                BatchProcessor.shared.configure(options: model.currentProcessingOptions(forNewVideos: true))
                                openWindow(id: "batch")
                            }
                            if FeatureVisibility.showDemosaicFeature {
                                Divider()
                                Button("모자이크 제거…", systemImage: "wand.and.stars") { model.isShowingDemosaicSheet = true }
                                    .disabled(!model.canOpenDemosaicSheet)
                            }
                        } label: {
                            Label("더 가져오기", systemImage: "ellipsis")
                        }
                        .labelStyle(.iconOnly)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("웹 영상 받기(⇧⌘Y) · 여러 영상 대량 번역(⇧⌘B)")
                    }
                    .buttonStyle(.bordered)

                    TranslationLanguageStrip()

                    if isCurrentJobRunning {
                        Button(role: .destructive) {
                            model.cancel()
                        } label: {
                            Label("STT·번역 중지", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button {
                            model.startOrResume()
                        } label: {
                            Label("STT·번역 시작/재개", systemImage: "waveform.and.magnifyingglass")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canStart)
                        .help(model.isDubbing ? "더빙이 끝나거나 중단된 뒤에 시작할 수 있습니다" : model.mediaURL == nil ? "먼저 영상을 열어 주세요" : "현재 설정으로 STT·번역을 시작하거나 저장된 지점부터 재개")
                    }
                    PartialWorkControls()

                    DubbingControls()

                    if let snapshot = model.snapshot {
                        HStack(spacing: 8) {
                            ProgressView(value: snapshot.progress)
                            Text(snapshot.progress, format: .percent.precision(.fractionLength(0)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(snapshot.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    if !model.transcript.isEmpty {
                        HStack(spacing: 6) {
                            Button { model.exportSRT() } label: {
                                Label("SRT 내보내기", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                            }
                            Button { model.revealOutput() } label: {
                                Label("결과 폴더", systemImage: "folder")
                                    .frame(maxWidth: .infinity)
                            }
                            .help("영상 옆 결과 폴더를 Finder에서 엽니다")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }

                    SidebarModelQuickCard()
                }
                .controlSize(.large)
                .padding(12)
                }

                Divider()
                VSplitView {
                    PlayerMediaLibraryView()
                        .padding(12)
                        .frame(minHeight: 130, idealHeight: 420, maxHeight: .infinity, alignment: .top)
                        .clipped()
            Form {
                Section("현재 영상") {
                    if let url = model.mediaURL {
                        Text(url.lastPathComponent).lineLimit(2).font(.caption)
                        if let resultURL = model.resultDirectoryURL {
                            Text("결과: \(resultURL.lastPathComponent)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("상단의 ‘영상 열기’를 눌러 번역할 영상을 선택하세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("화자") {
                    Toggle("화자 나누기", isOn: $model.speakerDiarization)
                        .disabled(!model.canChangeSettings)
                        .help("영상 전체를 한 번 들어 줄마다 말한 사람을 붙입니다")
                    if model.speakerDiarization {
                        Toggle("목소리와 견줘 받아쓰기 다듬기", isOn: $model.voiceRefinement)
                            .disabled(!model.canChangeSettings)
                            .help("받아쓰기를 마친 뒤 놓친 말과 두 사람이 섞인 줄만 다시 듣고 확실할 때만 고칩니다. 번역은 그다음에 시작합니다")
                        Picker("말하는 사람 수", selection: $model.speakerCount) {
                            Text("자동").tag(0)
                            ForEach(1...10, id: \.self) { Text("\($0)명").tag($0) }
                        }
                        .disabled(!model.canChangeSettings)
                        .help("몇 명인지 알면 골라 주세요. 이 영상에만 적용됩니다")
                    }
                    Text(model.speakerDiarization
                         ? "다음에 시작하는 번역부터 적용됩니다. 목소리가 비슷하면 한 사람으로 합쳐질 수 있습니다."
                         : "끄면 음성 인식 엔진이 1분 단위로 붙이는 표시만 남고, 구간마다 번호가 다를 수 있습니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Section("자막 보기") {
                    Picker("화면에 볼 결과", selection: $model.selectedLanguage) {
                        ForEach(model.targetLanguages, id: \.self) { Text($0.uppercased()).tag($0) }
                    }
                    .onChange(of: model.selectedLanguage) { _, _ in model.refreshResults() }
                    Toggle("원문과 번역 자막 함께 보기", isOn: $model.showOriginalWithTranslation)
                        .help("번역 자막 아래에 같은 구간의 원문 STT를 함께 표시합니다")
                }
                Section {
                    DisclosureGroup(isExpanded: $showAdvancedSettings) {
                        if !model.canChangeSettings {
                            Label("작업이 진행 중입니다. 완료 또는 중지 후 엔진·모델 설정을 변경할 수 있습니다.", systemImage: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        // MARK: 1. STT · 번역 모델 (통합 관리 시트 바로가기)
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("STT: \(model.sttPlaceName)")
                                    .font(.caption)
                                    .lineLimit(1)
                                Text("번역: \(model.translationPlaceName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Button("선택 · 관리…") {
                                model.openModelManager()
                            }
                            .controlSize(.small)
                        }

                        Divider()

                        // MARK: 2. 품질 · 자동 개선
                        Group {
                            Text("품질 · 자동 개선")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Picker("품질 모드", selection: $model.qualityMode) {
                                Text("빠름").tag(ProcessingQualityMode.fast)
                                Text("품질 강화").tag(ProcessingQualityMode.enhanced)
                                Text("최고 품질").tag(ProcessingQualityMode.maximum)
                            }
                            Toggle("한국어 번역을 말 길이에 맞추기", isOn: $model.fitsDubbing)
                                .help("줄마다 원래 말한 시간 안에 읽을 수 있는 길이로 번역합니다. 더빙이 빨라지거나 밀리는 일이 줄어듭니다")
                            Toggle("완료 후 자동 품질 개선", isOn: $model.continuousImprovement)
                            if model.continuousImprovement {
                                Picker("최대 개선 회차", selection: $model.maximumRefinementPasses) {
                                    ForEach(1...5, id: \.self) { Text("\($0)회").tag($0) }
                                }
                                Text("완료 결과는 유지하며 백그라운드 후보가 더 좋을 때만 교체합니다.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Toggle("완료 후 미번역 구간 자동 재시도", isOn: $model.autoRetryUntranslated)
                                .help("품질 개선까지 끝나면 번역이 비어 있는 구간만 한 번 더 시도합니다. STT 재검토 상태는 자동 재추출하지 않습니다.")
                            if !model.supportsLLMTranslationControls {
                                Text("현재 번역 엔진은 비-LLM 방식이므로 2차 LLM 검수와 용어집 프롬프트가 적용되지 않습니다.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(!model.canChangeSettings)

                        Divider()

                        // MARK: 3. 출력 · 용어집
                        Group {
                            Text("출력 · 용어집")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Toggle("번역 음성 MP4 생성", isOn: $model.synthesizeSpeech)
                            if model.synthesizeSpeech {
                                let servers = DubbingServer.workers(engine: model.speechEngine)
                                if model.dubbingServer == .remote { SpeechEnginePicker() }
                                Picker("목소리", selection: $model.speechVoice) {
                                    Section("여성") { ForEach(SpeechVoice.women) { Text($0.title).tag($0) } }
                                    Section("남성") { ForEach(SpeechVoice.men) { Text($0.title).tag($0) } }
                                }
                                .disabled(servers.isEmpty)
                                .help("실제 사람이 아닌 만들어 낸 목소리입니다")
                                Text(servers.isEmpty
                                    ? "이 Mac의 기본 목소리로 만듭니다. 목소리를 고르려면 워커 관리에서 음성 합성을 설치하세요."
                                    : "\(servers.map(\.name).formatted(.list(type: .and)))에서 만듭니다.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            HStack(spacing: 6) {
                                Text("용어집 · 원문=번역")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if !model.glossaryEntries.isEmpty {
                                    Text("\(model.glossaryEntries.count)개 적용")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                if model.glossaryInvalidLineCount > 0 {
                                    Label("형식 오류 \(model.glossaryInvalidLineCount)줄", systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                        .monospacedDigit()
                                }
                            }
                            TextEditor(text: $model.glossaryText)
                                .font(.caption.monospaced())
                                .frame(minHeight: 68)
                                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.separator))
                                .opacity(model.supportsLLMTranslationControls ? 1 : 0.65)
                        }
                        .disabled(!model.canChangeSettings)

                        HStack {
                            Spacer()
                            SettingsLink {
                                Label("엔진 · 키 상세 설정…", systemImage: "slider.horizontal.3")
                            }
                            .controlSize(.small)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("모델·고급 설정")
                                if model.sttReadinessWarning != nil || model.translationReadinessWarning != nil {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                        .help(model.sttReadinessWarning ?? model.translationReadinessWarning ?? "")
                                }
                            }
                            if !showAdvancedSettings {
                                Text(model.advancedSettingsSummary)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                Section("결과 및 재처리") {
                    Menu("결과 재생성", systemImage: "arrow.trianglehead.2.clockwise.rotate.90") {
                        Button("STT 재생성", systemImage: "waveform.badge.magnifyingglass") {
                            model.regenerateSTT()
                        }
                        .disabled(!model.canRegenerateSTT)
                        .help("기존 STT를 유지한 채 전체 구간을 다시 추출하고, 더 나은 결과만 반영합니다")
                        Button("번역만 재생성", systemImage: "character.book.closed") {
                            regenerationRequest = .translation
                        }
                        Divider()
                        Button("기존 결과 삭제 후 처음부터…", systemImage: "trash", role: .destructive) {
                            regenerationRequest = .deleteAll
                        }
                        .help("현재 영상의 STT·번역 결과를 모두 삭제하고 처음부터 다시 생성합니다")
                    }
                    .disabled(!model.canRegenerate)
                    Button("화자 이름 분석 적용", systemImage: "person.text.rectangle") {
                        model.startOrResume(namesSpeakers: model.speakerDiarization)
                    }
                    .disabled(!model.canRegenerate || model.transcript.isEmpty)
                    .help("저장된 전체 스크립트에서 이름과 역할을 분석하고 STT·번역 결과에 반영합니다")
                    if let snapshot = model.snapshot {
                        DisclosureGroup("진행 상세", isExpanded: $showProgressDetails) {
                            StageProgressView(
                                title: "STT 추출",
                                icon: "waveform",
                                progress: snapshot.sttProgress,
                                liveLabel: "실시간 STT 추출 중",
                                liveText: snapshot.liveTranscriptText,
                                latestText: snapshot.lastTranscriptText
                            )
                            StageProgressView(
                                title: "다국어 번역",
                                icon: "character.book.closed",
                                progress: snapshot.translationProgress,
                                liveLabel: "실시간 번역 생성 중",
                                liveText: snapshot.liveTranslationText,
                                latestText: snapshot.lastTranslationText
                            )
                        }
                    }
                    if FeatureVisibility.showMobileShareFeature {
                        Button("iPhone·iPad로 공유", systemImage: "iphone.and.arrow.forward") {
                            model.exportMobilePackage()
                        }
                        .disabled(model.isExportingMobilePackage || model.transcript.isEmpty)
                    }
                    if FeatureVisibility.showMobileShareFeature {
                        if model.isExportingMobilePackage {
                            ProgressView()
                                .controlSize(.small)
                        }
                        if !model.mobileExportMessage.isEmpty {
                            Text(model.mobileExportMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section("STT·번역 품질 개선") {
                    QualityImprovementStatusView(
                        snapshot: model.snapshot,
                        enabled: model.continuousImprovement,
                        maximumPasses: model.maximumRefinementPasses,
                        canResume: model.mediaURL != nil && model.canStart,
                        onResume: { model.startOrResume() },
                        onStop: { model.cancel() }
                    )
                }
                Section {
                    DisclosureGroup(isExpanded: $showServiceDetails) {
                        if let status = model.serviceStatus {
                            Text("PID \(status.processIdentifier) · 실행 작업 \(status.activeJobCount)개")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("상태 확인", systemImage: "arrow.clockwise") { model.refreshServiceStatus() }
                            Button("서버 다시 시작", systemImage: "restart", role: .destructive) { model.restartService() }
                                .disabled(model.isRestartingService)
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(model.serviceIsAvailable ? Color.green : Color.orange)
                                .frame(width: 8, height: 8)
                            Text(model.serviceMessage).font(.caption.weight(.medium))
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(theme.translucent ? .hidden : .automatic)
            .frame(minHeight: 80)
                }
                // 위쪽 묶음이 길어져도 목록과 설정이 설 자리는 남깁니다.
                .frame(minHeight: 220)
            }
            }
            }
            // 내용이 창보다 길어도 아래가 잘릴 뿐, 창 전체가 위로 밀려 탭과 재생 화면이 가려지지 않게 합니다.
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
            .navigationSplitViewColumnWidth(min: 250, ideal: 300, max: 560)
            .background {
                if theme.translucent {
                    VisualEffectView(material: .sidebar).ignoresSafeArea()
                }
            }
        } detail: {
            VStack(spacing: 0) {
            ModePanes(
                selection: DetailPane(model),
                kept: model.isViewingMultiView ? [.player, .multiView, .editor] : [.player, .editor]
            ) { pane in
                switch pane {
                case .editor: VideoEditorWorkspaceView().id(ObjectIdentifier(model.editor))
                case .multiView: ViewingMultiViewWorkspace()
                // 플레이어·자막·화면글자 번역은 별도 뷰로 분리해, 실시간 갱신이 툴바를 다시 계산하지 않도록 합니다.
                case .player: PlayerPane()
                }
            }
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
            DubbingStatusBar()
            }
        }
        }
        }
        .modifier(EditProjectPresentation(model: model))
        .onAppear {
            columnVisibility = model.isSimpleMode ? .detailOnly : .all
        }
        .onChange(of: model.isSimpleMode) { _, simpleMode in
            withAnimation {
                columnVisibility = simpleMode ? .detailOnly : .all
            }
        }
        .confirmationDialog(
            regenerationRequest?.title ?? "결과를 재생성할까요?",
            isPresented: Binding(
                get: { regenerationRequest != nil },
                set: { if !$0 { regenerationRequest = nil } }
            ),
            presenting: regenerationRequest
        ) { request in
            Button(request.actionTitle, role: .destructive) {
                regenerationRequest = nil
                switch request {
                case .translation: model.regenerateTranslations()
                case .deleteAll: model.regenerateSTTAndTranslations()
                }
            }
            Button("취소", role: .cancel) { regenerationRequest = nil }
        } message: { request in
            Text(request.message)
        }
        .sheet(isPresented: Binding(
            get: { FeatureVisibility.showDemosaicFeature && model.isShowingDemosaicSheet },
            set: { model.isShowingDemosaicSheet = $0 }
        )) {
            DemosaicSheet()
                .environment(model)
        }
        .sheet(isPresented: $model.isShowingModelManagerSheet) {
            UnifiedModelManagerSheet(initialSection: model.modelManagerInitialSection)
                .environment(model)
        }
        .sheet(isPresented: $model.isShowingFormatConverterSheet) {
            VideoFormatConvertSheet(initialURL: model.mediaURL)
                .environment(model)
        }
        .alert("VAutoLang", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("확인", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .background(WindowModeAccessor(model: model, mini: model.isMiniViewer, opacity: model.windowOpacity, translucent: theme.translucent))
        .overlay {
            if model.isMiniViewer {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.separator, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            let formatConverter = VideoFormatConverterModel.shared
            if formatConverter.isConverting && !model.isShowingFormatConverterSheet && !model.isMiniViewer {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(formatConverter.statusMessage.isEmpty ? "포맷 변환 중…" : formatConverter.statusMessage)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        ProgressView(value: formatConverter.overallProgress)
                            .frame(width: 140)
                    }
                    Text("\(Int((formatConverter.overallProgress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("열기") {
                        model.isShowingFormatConverterSheet = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button {
                        formatConverter.cancelConversion()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("백그라운드 포맷 변환 취소")
                    .buttonStyle(.plain)
                    .help("백그라운드 포맷 변환 취소")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.separator, lineWidth: 0.75)
                )
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                .padding(14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
}

/// 왼쪽 사이드바의 심플 버전. 핵심 동작만 큰 버튼으로 보여줍니다.
private struct SimpleSidebarView: View {
    @Environment(AppModel.self) private var model
    @Binding var simpleSidebar: Bool

    private var isRunning: Bool {
        guard let status = model.snapshot?.status else { return false }
        return [.queued, .extracting, .transcribing, .translating, .synthesizing, .refining].contains(status)
    }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            PlayerModePicker(selection: $model.playerMode)
            HStack(spacing: 8) {
                Button("영상 열기", systemImage: "film") { model.openVideo() }
                Button("폴더 열기…", systemImage: "folder") { model.openVideoFolder() }
            }
            .buttonStyle(.bordered)
            if let url = model.mediaURL {
                Text(url.lastPathComponent)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Divider()
            PlayerMediaLibraryView()
                .frame(maxWidth: .infinity, minHeight: 100, maxHeight: .infinity, alignment: .top)
                .clipped()
            Divider()
            FittingScroll {
            VStack(alignment: .leading, spacing: 8) {
                SidebarModelQuickCard()
                if isRunning {
                    Button("STT·번역 중지", systemImage: "stop.fill", role: .destructive) { model.cancel() }
                        .buttonStyle(.bordered)
                } else {
                    Button("STT·번역 시작/재개", systemImage: "waveform.and.magnifyingglass") { model.startOrResume() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canStart)
                }
                PartialWorkControls()
                DubbingControls()
                if FeatureVisibility.showDemosaicFeature {
                    Button("모자이크 제거…", systemImage: "wand.and.stars") {
                        model.isShowingDemosaicSheet = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(!model.canOpenDemosaicSheet)
                    .help(model.mediaURL == nil ? "먼저 영상을 열어 주세요" : "모자이크 제거 · 영상 복원 테스트 창 열기 (⌘⇧M)")
                }
                if let snapshot = model.snapshot {
                    ProgressView(value: snapshot.progress)
                    Text(snapshot.message)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 8) {
                    Label(model.serviceMessage, systemImage: model.serviceIsAvailable ? "checkmark.circle" : "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("서버 상태 새로 고침", systemImage: "arrow.clockwise") { model.refreshServiceStatus() }
                        .labelStyle(.iconOnly)
                }
                HStack(spacing: 12) {
                    SettingsLink { Label("설정", systemImage: "gearshape") }
                    Button("고급 메뉴", systemImage: "slider.horizontal.3") { simpleSidebar = false }
                }
                .buttonStyle(.borderless)
            }
            .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// 자리가 넉넉하면 내용 높이만큼만 차지하고, 창이 낮아 모자라면 아래와 겹치는 대신 안에서 스크롤합니다.
private struct FittingScroll<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var height: CGFloat?

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: height)
        .layoutPriority(1)
    }
}

/// AI 작업 설정을 감추고 재생·자막·화면 제어만 제공하는 영상 감상 전용 사이드바입니다.
private struct ViewingSidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeManager.self) private var theme
    @State private var showSettings = false

    var body: some View {
        @Bindable var model = model
        @Bindable var theme = theme
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                PlayerModePicker(selection: $model.playerMode)

                Picker("감상 화면", selection: Binding(
                    get: { model.isViewingMultiView },
                    set: { model.setViewingMultiView($0) }
                )) {
                    Label("단일 보기", systemImage: "rectangle").tag(false)
                    Label("멀티 뷰 (\(model.multiView.tiles.count)/\(ViewingMultiViewController.maxTiles))", systemImage: "rectangle.grid.2x2").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help("최대 \(ViewingMultiViewController.maxTiles)개 영상을 동시에 재생하고 화면 크기·배치·음량을 각각 조절합니다 (⌘⇧G)")

                HStack(spacing: 8) {
                    if model.isViewingMultiView {
                        Button("영상 추가…", systemImage: "plus.rectangle.on.rectangle") {
                            model.multiView.openVideosWithPanel()
                        }
                        .disabled(!model.multiView.canAddMore)
                        .help(model.multiView.canAddMore ? "멀티 뷰에 영상 추가 (최대 \(ViewingMultiViewController.maxTiles)개)" : "최대 \(ViewingMultiViewController.maxTiles)개 영상이 열려 있습니다")
                    } else {
                        Button("영상 열기…", systemImage: "film") { model.openVideo() }
                    }
                    Button("폴더 열기…", systemImage: "folder") { model.openVideoFolder() }
                }
                .buttonStyle(.bordered)
                if model.isViewingMultiView {
                    Text("목록에서 영상을 클릭하면 멀티 뷰에 바로 추가됩니다. (\(model.multiView.tiles.count)/\(ViewingMultiViewController.maxTiles))")
                        .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                } else if let url = model.mediaURL {
                    Text(url.lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(12)
            Divider()
            PlayerMediaLibraryView()
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if model.isViewingMultiView {
                    ViewingMultiViewSidebarTransport()
                } else {
                    ViewingSidebarTransport()
                }
                HStack(spacing: 8) {
                    Button("자막·화면 설정", systemImage: "gearshape") { showSettings.toggle() }
                    if FeatureVisibility.showDemosaicFeature {
                        Button("모자이크 제거…", systemImage: "wand.and.stars") {
                            model.isShowingDemosaicSheet = true
                        }
                        .disabled(!model.canOpenDemosaicSheet)
                        .help(model.mediaURL == nil ? "먼저 영상을 열어 주세요" : "모자이크 제거 · 영상 복원 테스트 창 열기 (⌘⇧M)")
                    }
                }
                    .popover(isPresented: $showSettings) {
                        Form {
            Section("자막") {
                Toggle("자막 표시", isOn: $model.subtitlesEnabled)
                Picker("번역 언어", selection: $model.selectedLanguage) {
                    ForEach(model.targetLanguages, id: \.self) { language in
                        Text(language.uppercased()).tag(language)
                    }
                }
                .disabled(!model.subtitlesEnabled || model.targetLanguages.isEmpty)
                .onChange(of: model.selectedLanguage) { _, _ in model.refreshResults() }
                Toggle("원문과 번역 함께 보기", isOn: $model.showOriginalWithTranslation)
                    .disabled(!model.subtitlesEnabled)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("자막 크기")
                        Spacer()
                        Text("\(Int(theme.subtitleFontSize.rounded())) pt")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        Button("자막 작게", systemImage: "textformat.size.smaller") {
                            theme.adjustSubtitleFontSize(by: -2)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(theme.subtitleFontSize <= ThemeManager.subtitleFontSizeRange.lowerBound)
                        Slider(value: $theme.subtitleFontSize, in: ThemeManager.subtitleFontSizeRange, step: 1) {
                            Text("자막 크기")
                        }
                        .labelsHidden()
                        Button("자막 크게", systemImage: "textformat.size.larger") {
                            theme.adjustSubtitleFontSize(by: 2)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(theme.subtitleFontSize >= ThemeManager.subtitleFontSizeRange.upperBound)
                    }
                }
                .disabled(!model.subtitlesEnabled)
                Picker("자막 위치", selection: $theme.subtitleVerticalZone) {
                    ForEach(SubtitleVerticalZone.allCases) { zone in
                        Label(zone.displayName, systemImage: zone.symbol).tag(zone)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!model.subtitlesEnabled)
            }

            Section("재생 속도") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("속도")
                        Spacer()
                        Text(AppModel.formatPlaybackRate(model.playbackRate))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(abs(model.playbackRate - 1.0) > 0.005 ? Color.accentColor : .secondary)
                    }
                    HStack(spacing: 6) {
                        Button("느리게 (-0.1×)", systemImage: "minus") {
                            model.adjustPlaybackRate(by: -0.1)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(model.playbackRate <= AppModel.playbackSpeedRange.lowerBound + 0.001)

                        Slider(value: $model.playbackRate, in: AppModel.playbackSpeedRange, step: 0.1) {
                            Text("재생 속도")
                        }
                        .labelsHidden()

                        Button("빠르게 (+0.1×)", systemImage: "plus") {
                            model.adjustPlaybackRate(by: 0.1)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(model.playbackRate >= AppModel.playbackSpeedRange.upperBound - 0.001)
                    }
                    HStack(spacing: 4) {
                        ForEach([0.1, 0.5, 1.0, 1.5, 2.0, 3.0], id: \.self) { preset in
                            Button(AppModel.formatPlaybackRate(preset)) {
                                model.setPlaybackRate(preset)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .tint(abs(model.playbackRate - preset) < 0.01 ? Color.accentColor : nil)
                        }
                    }
                }
            }

            Section("화면") {
                Button("전체 화면", systemImage: "arrow.up.left.and.arrow.down.right") {
                    model.toggleFullScreen()
                }
                Button(model.isMiniViewer ? "작게 보기 종료" : "작게 보기", systemImage: model.isMiniViewer ? "pip.exit" : "pip.enter") {
                    model.isMiniViewer.toggle()
                }
                Button("영화관 보기", systemImage: "rectangle.inset.filled") {
                    // 화면 구성은 전체 화면 전환이 끝난 뒤 WindowModeAccessor가 바꿉니다.
                    model.toggleFullScreen()
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("창 불투명도")
                        Spacer()
                        Text("\(Int((model.windowOpacity * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        Button("10% 투명하게", systemImage: "minus") {
                            model.adjustWindowOpacity(by: -0.1)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(model.windowOpacity <= 0.101)
                        Slider(value: $model.windowOpacity, in: 0.1...1.0, step: 0.1) {
                            Text("창 불투명도")
                        }
                        .labelsHidden()
                        Button("10% 선명하게", systemImage: "plus") {
                            model.adjustWindowOpacity(by: 0.1)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(model.windowOpacity >= 0.999)
                    }
                }
            }
            .disabled(model.mediaURL == nil)

            Section {
                Text("STT·번역 작업이 실행 중이어도 감상 모드에서는 백그라운드에서 계속됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

                        }
                        .formStyle(.grouped)
                        .frame(width: 340, height: 520)
                    }
            }
            .padding(12)
        }
    }
}

/// 멀티 뷰 활성 상태일 때 왼쪽 사이드바 하단의 전체 제어 컨트롤입니다.
private struct ViewingMultiViewSidebarTransport: View {
    @Environment(AppModel.self) private var model

    private var controller: ViewingMultiViewController { model.multiView }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button("전체 시작", systemImage: "play.fill") {
                    controller.playAll()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("전체 중지", systemImage: "pause.fill") {
                    controller.pauseAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("처음부터 동시 시작", systemImage: "backward.end.fill") {
                    controller.restartAllFromBeginning()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("모든 영상을 0초부터 동시에 시작")
            }
            .disabled(controller.tiles.isEmpty)

            HStack(spacing: 6) {
                Button(
                    controller.subtitlesEnabled ? "자막 끄기" : "자막 켜기",
                    systemImage: controller.subtitlesEnabled ? "captions.bubble.fill" : "captions.bubble"
                ) {
                    controller.setAllSubtitlesEnabled(!controller.subtitlesEnabled)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(controller.subtitlesEnabled ? "모든 멀티 뷰 화면에서 자막 제외" : "모든 멀티 뷰 화면에 자막 표시")

                Button(
                    controller.allMuted ? "소리 켜기" : "음소거",
                    systemImage: controller.allMuted ? "speaker.wave.2.fill" : "speaker.slash.fill"
                ) {
                    if controller.allMuted { controller.unmuteAll() } else { controller.muteAll() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(controller.tiles.isEmpty)
            }

            Text("열린 영상 \(controller.tiles.count)개 · 재생 중 \(controller.tiles.filter(\.isPlaying).count)개 · 자막 \(controller.subtitlesEnabled ? "켜짐" : "제외")")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// Keep clock updates out of the folder list and its filename grouping work.
private struct ViewingSidebarTransport: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button("10초 뒤로", systemImage: "gobackward.10") { model.seekVideo(by: -10) }
                    .labelStyle(.iconOnly)
                Button(model.isPlaying ? "일시 정지" : "재생", systemImage: model.isPlaying ? "pause.fill" : "play.fill") { model.togglePlayback() }
                    .buttonStyle(.borderedProminent)
                Button("10초 앞으로", systemImage: "goforward.10") { model.seekVideo(by: 10) }
                    .labelStyle(.iconOnly)
            }
            .disabled(model.mediaURL == nil)
            Text("\(timeText(model.currentTime)) / \(timeText(model.duration))")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func timeText(_ seconds: TimeInterval) -> String {
        let value = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

private struct VideoAppearancePanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("화면 조정", systemImage: "slider.horizontal.3").font(.headline)
                Spacer()
                Button("초기화") {
                    model.videoAppearance = VideoAppearance()
                    model.videoAppearanceEnabled = true
                }
                .disabled(model.videoAppearance == VideoAppearance() && model.videoAppearanceEnabled)
            }
            Toggle("조정 효과 적용", isOn: $model.videoAppearanceEnabled)
                .help("끄면 원본 화면과 비교할 수 있습니다. 조정값은 유지됩니다.")
            Form {
                Picker("프리셋", selection: Binding(
                    get: { VideoAppearancePreset.allCases.first { $0.appearance == model.videoAppearance }?.rawValue ?? "custom" },
                    set: { if let preset = VideoAppearancePreset(rawValue: $0) { model.videoAppearance = preset.appearance } }
                )) {
                    ForEach(VideoAppearancePreset.allCases) { preset in
                        Text(preset.title).tag(preset.rawValue)
                    }
                    if !VideoAppearancePreset.allCases.contains(where: { $0.appearance == model.videoAppearance }) {
                        Text("사용자 지정").tag("custom")
                    }
                }
                adjustment("밝기", value: $model.videoAppearance.brightness, range: -0.3...0.3)
                adjustment("명암", value: $model.videoAppearance.contrast, range: 0.5...1.8)
                adjustment("채도", value: $model.videoAppearance.saturation, range: 0...2)
                adjustment("색온도", value: $model.videoAppearance.warmth, range: -1...1)
                adjustment("선명도", value: $model.videoAppearance.sharpness, range: 0...1.5)
            }
            .disabled(!model.videoAppearanceEnabled)
            Text("재생 화면에만 적용되며 원본 파일은 변경되지 않습니다. 조정값은 다음 영상에도 유지됩니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 360)
    }

    private func adjustment(_ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Slider(value: value, in: range, step: 0.01) { Text(title) }
                    .labelsHidden()
                Text(value.wrappedValue, format: .number.precision(.fractionLength(2)))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
            }
        }
    }
}

private enum DetailPane: Hashable {
    case player, multiView, editor

    @MainActor init(_ model: AppModel) {
        self = switch model.playerMode {
        case .editing: .editor
        case .viewing where model.isViewingMultiView: .multiView
        default: .player
        }
    }
}

/// 영상 재생 영역. 화면글자 OCR 번역의 실시간 상태 변화를 이 뷰 안으로 가둬,
/// 툴바를 호스팅하는 ContentView가 매번 다시 계산되어 크래시하는 것을 방지합니다.
private struct PlayerPane: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeManager.self) private var theme
    @State private var showSubtitleAppearance = false
    @State private var showVideoAppearance = false
    @State private var screenTextConfig: TranslationSession.Configuration?
    @AppStorage("transcriptPanelHeight") private var transcriptPanelHeight: Double = 320
    @AppStorage("subtitlePositionLocked") private var subtitlePositionLocked = false
    @State private var subtitleDragStart: CGPoint?
    @State private var swipeSeekStart: TimeInterval?
    @State private var swipeSeekTarget: TimeInterval?
    @State private var swipeSeekFeedback: TimeInterval?
    @State private var swipeFeedbackID = UUID()
    @State private var isHoveringVideo = false

    var body: some View {
        VStack(spacing: 0) {
            if !model.isMiniViewer && model.mediaURL != nil && theme.volumeBarPosition == .top {
                LivePlayerControlBar()
                Divider()
            }

            Group {
                if model.isUsingMPVEngine, let mpv = model.mpvEngine {
                    MPVPlayerSurface(engine: mpv)
                } else {
                    PlayerVideoSurface(player: model.player)
                }
            }
                .background(Color.black)
                .overlay(alignment: .top) {
                    PlayerScreenTextOverlay()
                }
                .overlay {
                    PlayerSubtitleOverlay(
                        subtitlePositionLocked: subtitlePositionLocked,
                        subtitleDragStart: $subtitleDragStart
                    )
                }
                .overlay(alignment: .topTrailing) {
                    if model.isMiniViewer {
                        if isHoveringVideo {
                            Button {
                                model.isMiniViewer = false
                            } label: {
                                Label("원래 크기로", systemImage: "pip.exit")
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(.regularMaterial, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("작게 보기 종료 (Esc · ⌘⇧M)")
                            .padding(8)
                            .transition(.opacity)
                        }
                    } else if model.mediaURL != nil {
                        let showTopButtons = isHoveringVideo || showVideoAppearance || showSubtitleAppearance
                        HStack(spacing: 8) {
                            if model.isUsingMPVEngine {
                                Button {
                                    withAnimation(.snappy) {
                                        model.setMPVEngineEnabled(false)
                                    }
                                } label: {
                                    Label("리얼 코덱 (mpv)", systemImage: "cpu.fill")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.cyan)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(.regularMaterial, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("libmpv 원본 화질 · VideoToolbox 하드웨어 디코딩 활성 (재인코딩 없음 · 클릭하여 기본 플레이어로 전환)")
                            } else if model.isUsingCompatibilityStream {
                                Button {
                                    withAnimation(.snappy) {
                                        model.setCompatibilityStreamEnabled(false)
                                    }
                                } label: {
                                    Label(
                                        model.compatibilityAssessment?.badgeTitle ?? "떨림 보정",
                                        systemImage: "waveform.path.ecg"
                                    )
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(.regularMaterial, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("FFmpeg VideoToolbox 호환 스트림 활성 · \(model.compatibilityAssessment?.summary ?? "타임스탬프·코덱 보정 중") (클릭하여 끄기)")
                            }
                            CaptionOverlayButton(title: "작게 보기", systemImage: "pip.enter") {
                                model.isMiniViewer = true
                            }
                            CaptionOverlayButton(title: "화면 조정", systemImage: "slider.horizontal.3") {
                                showVideoAppearance.toggle()
                            }
                            .popover(isPresented: $showVideoAppearance) {
                                VideoAppearancePanel().environment(model)
                            }
                            // 번역 자막을 화면에서 없앴다 되돌리는 토글입니다.
                            CaptionOverlayButton(
                                title: model.subtitlesEnabled ? "자막 끄기" : "자막 켜기",
                                systemImage: model.subtitlesEnabled ? "captions.bubble.fill" : "captions.bubble"
                            ) {
                                withAnimation(.snappy) { model.subtitlesEnabled.toggle() }
                            }
                            CaptionOverlayButton(title: "자막 가독성", systemImage: "textformat") {
                                showSubtitleAppearance.toggle()
                            }
                            .popover(isPresented: $showSubtitleAppearance) {
                                VStack(alignment: .leading, spacing: 16) {
                                    Text("자막 가독성").font(.headline)
                                    Form { SubtitleAppearanceControls() }
                                    Text("변경 사항은 바로 적용되며 자동으로 저장됩니다.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(20)
                                .frame(width: 400)
                                .environment(theme)
                            }
                            // 자막을 반투명하게 만들어 화면을 덜 가리게 합니다.
                            CaptionOverlayButton(
                                title: theme.subtitleTranslucent ? "자막 불투명하게" : "자막 반투명하게",
                                systemImage: theme.subtitleTranslucent ? "circle.lefthalf.filled" : "circle.fill"
                            ) {
                                withAnimation(.snappy) { theme.toggleSubtitleTranslucency() }
                            }
                            .disabled(!model.subtitlesEnabled)
                            CaptionOverlayButton(
                                title: subtitlePositionLocked ? "자막 위치 고정 해제" : "자막 위치 고정",
                                systemImage: subtitlePositionLocked ? "lock.fill" : "lock.open",
                                accessibilityValue: subtitlePositionLocked ? "고정됨" : "이동 가능"
                            ) {
                                subtitleDragStart = nil
                                withAnimation(.snappy) { subtitlePositionLocked.toggle() }
                            }
                        }
                        .padding(12)
                        .opacity(showTopButtons ? 1 : 0)
                        .allowsHitTesting(showTopButtons)
                        .animation(.easeOut(duration: 0.18), value: showTopButtons)
                    }
                }
                .overlay {
                    PlayerInteractionSurface {
                        model.togglePlayback()
                    } onHorizontalSwipe: { seconds in
                        seekWithSwipe(by: seconds)
                    } onSwipeEnded: {
                        swipeSeekStart = nil
                        swipeSeekTarget = nil
                    }
                }
                .overlay {
                    if let seconds = swipeSeekFeedback {
                        Label(
                            swipeFeedbackText(seconds),
                            systemImage: seconds < 0 ? "gobackward" : "goforward"
                        )
                        .font(.headline)
                        .monospacedDigit()
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(.regularMaterial, in: Capsule())
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    }
                }
                .overlay(alignment: .bottom) {
                    // 작게 보기(스크린 전용 플로팅)에서만 호버 시 초경량 컨트롤 바를 표시합니다.
                    // 일반 보기에서는 컨트롤 바가 영상 바깥에 도킹되어 화면을 전혀 가리지 않습니다.
                    if model.mediaURL != nil && model.isMiniViewer && isHoveringVideo {
                        CompactMiniPlayerControlBar()
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)
                            .transition(.opacity)
                    }
                }
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.16)) {
                        isHoveringVideo = hovering
                    }
                }
                .contextMenu {
                    Button {
                        model.isMiniViewer.toggle()
                    } label: {
                        Label(
                            model.isMiniViewer ? "원래 크기로 복귀" : "작게 보기",
                            systemImage: model.isMiniViewer ? "pip.exit" : "pip.enter"
                        )
                    }
                    Divider()
                    Menu {
                        ForEach(AppModel.playbackSpeedPresets, id: \.self) { preset in
                            Button {
                                model.setPlaybackRate(preset)
                            } label: {
                                if abs(model.playbackRate - preset) < 0.01 {
                                    Label(AppModel.formatPlaybackRate(preset), systemImage: "checkmark")
                                } else {
                                    Text(AppModel.formatPlaybackRate(preset))
                                }
                            }
                        }
                    } label: {
                        Label("재생 속도 (\(AppModel.formatPlaybackRate(model.playbackRate)))", systemImage: "gauge.with.dots.needle.67percent")
                    }
                    Divider()
                    Button {
                        model.subtitlesEnabled.toggle()
                    } label: {
                        Label(
                            model.subtitlesEnabled ? "자막 끄기" : "자막 켜기",
                            systemImage: model.subtitlesEnabled ? "captions.bubble.fill" : "captions.bubble"
                        )
                    }
                    Menu {
                        Button("크게 (+2 pt)", systemImage: "textformat.size.larger") {
                            theme.adjustSubtitleFontSize(by: 2)
                        }
                        .disabled(theme.subtitleFontSize >= ThemeManager.subtitleFontSizeRange.upperBound)
                        Button("작게 (-2 pt)", systemImage: "textformat.size.smaller") {
                            theme.adjustSubtitleFontSize(by: -2)
                        }
                        .disabled(theme.subtitleFontSize <= ThemeManager.subtitleFontSizeRange.lowerBound)
                        Divider()
                        Button("기본 크기 (20 pt)", systemImage: "arrow.counterclockwise") {
                            theme.subtitleFontSize = ThemeManager.defaultSubtitleFontSize
                        }
                    } label: {
                        Label("자막 크기 (\(Int(theme.subtitleFontSize.rounded())) pt)", systemImage: "textformat.size")
                    }
                    .disabled(!model.subtitlesEnabled)
                    Menu {
                        ForEach(SubtitleVerticalZone.allCases) { zone in
                            Button {
                                theme.subtitleVerticalZone = zone
                            } label: {
                                if theme.subtitleVerticalZone == zone {
                                    Label(zone.displayName, systemImage: "checkmark")
                                } else {
                                    Label(zone.displayName, systemImage: zone.symbol)
                                }
                            }
                        }
                    } label: {
                        Label("자막 위치 (\(theme.subtitleVerticalZone == .top ? "상단" : "하단"))", systemImage: theme.subtitleVerticalZone.symbol)
                    }
                    .disabled(!model.subtitlesEnabled)
                    Divider()
                    Button {
                        model.setMPVEngineEnabled(!model.isUsingMPVEngine)
                    } label: {
                        Label(
                            !MPVLibrary.isAvailable
                                ? "리얼 코덱 재생 (mpv 필요: brew install mpv)"
                                : (model.isUsingMPVEngine ? "리얼 코덱 (mpv) 끄기 · 기본 플레이어로" : "리얼 코덱 (mpv) 원본 화질 재생"),
                            systemImage: "cpu.fill"
                        )
                    }
                    .disabled(model.mediaURL == nil || !MPVLibrary.isAvailable)
                    Button {
                        model.setCompatibilityStreamEnabled(!model.isUsingCompatibilityStream)
                    } label: {
                        Label(
                            !FFmpegToolLocator.isAvailable
                                ? "떨림 보정 · 코덱 호환 (FFmpeg 필요: brew install ffmpeg)"
                                : (model.isUsingCompatibilityStream ? "떨림 보정 · 코덱 호환 끄기" : "떨림 보정 · 코덱 호환 켜기 (FFmpeg)"),
                            systemImage: "waveform.path.ecg"
                        )
                    }
                    .disabled(model.mediaURL == nil || !FFmpegToolLocator.isAvailable)
                    Divider()
                    Button {
                        model.isShowingFormatConverterSheet = true
                    } label: {
                        Label("영상 포맷 변환…", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(!FFmpegToolLocator.isAvailable)
                }
            if !model.isMiniViewer && model.mediaURL != nil && theme.volumeBarPosition == .bottom {
                Divider()
                LivePlayerControlBar()
            }
            if !model.isMiniViewer && model.playerMode == .translation && !model.isSimpleMode && !model.hideTranscriptPanel {
                PanelResizeHandle(height: $transcriptPanelHeight)
                TranscriptInspector()
                    .frame(height: max(160, min(700, transcriptPanelHeight)))
            }
        }
        .overlay {
            if model.mediaURL == nil {
                ContentUnavailableView("영상을 선택하세요", systemImage: "film.stack", description: Text("MP4를 열면 재생과 동시에 로컬 STT·번역을 진행할 수 있습니다."))
                    .background(.background)
            }
        }
        .translationTask(screenTextConfig) { session in
            guard let text = model.recognizedScreenText, !text.isEmpty else {
                model.translatedScreenText = nil
                return
            }
            let language = model.selectedLanguage
            if let response = try? await session.translate(text),
               !Task.isCancelled, model.screenTextTranslationEnabled,
               model.recognizedScreenText == text, model.selectedLanguage == language {
                model.translatedScreenText = response.targetText
            }
        }
        .onChange(of: model.recognizedScreenText) { _, _ in
            guard model.screenTextTranslationEnabled else { return }
            if screenTextConfig == nil {
                screenTextConfig = TranslationSession.Configuration(
                    source: nil,
                    target: Locale.Language(identifier: model.selectedLanguage)
                )
            } else {
                screenTextConfig?.invalidate()
            }
        }
        .onChange(of: model.screenTextTranslationEnabled) { _, enabled in
            if !enabled { screenTextConfig = nil }
        }
        .onChange(of: model.selectedLanguage) { _, language in
            guard model.screenTextTranslationEnabled else { screenTextConfig = nil; return }
            screenTextConfig = TranslationSession.Configuration(
                source: nil,
                target: Locale.Language(identifier: language)
            )
        }
    }

    private func seekWithSwipe(by seconds: TimeInterval) {
        let current: TimeInterval
        let totalDuration: TimeInterval
        if model.isUsingMPVEngine {
            current = model.currentTime
            totalDuration = model.duration
        } else {
            guard let item = model.player.currentItem else { return }
            let sec = model.player.currentTime().seconds
            guard sec.isFinite else { return }
            current = sec
            totalDuration = item.duration.seconds
        }

        let start = swipeSeekStart ?? current
        let previousTarget = swipeSeekTarget ?? current
        var target = max(0, previousTarget + seconds)
        if totalDuration.isFinite, totalDuration > 0 {
            target = min(target, totalDuration)
        }
        swipeSeekStart = start
        swipeSeekTarget = target
        model.seekVideo(to: target, exact: false)

        let feedbackID = UUID()
        swipeFeedbackID = feedbackID
        withAnimation(.snappy) {
            swipeSeekFeedback = target - start
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard swipeFeedbackID == feedbackID else { return }
            withAnimation(.snappy) {
                swipeSeekFeedback = nil
            }
        }
    }

    private func swipeFeedbackText(_ seconds: TimeInterval) -> String {
        let rounded = Int64(abs(seconds).rounded())
        let format = seconds < 0
            ? String(localized: "%lld초 뒤로")
            : String(localized: "%lld초 앞으로")
        return String(format: format, rounded)
    }
}

/// 화면 글자 OCR 번역 자막 오버레이를 격리해 PlayerPane 본체 리렌더를 방지합니다.
private struct PlayerScreenTextOverlay: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeManager.self) private var theme

    var body: some View {
        if model.screenTextTranslationEnabled,
           let screenText = model.translatedScreenText,
           !screenText.isEmpty {
            PlayerCaption(text: screenText, color: .yellow)
                .padding(.top, 14)
                .allowsHitTesting(false)
        }
    }
}

/// 재생 자막 오버레이를 격리해 자막 변경이 비디오 표면·컨트롤 바·결과 패널을 다시 그리지 않게 합니다.
private struct PlayerSubtitleOverlay: View {
    @Environment(AppModel.self) private var model
    @Environment(ThemeManager.self) private var theme
    let subtitlePositionLocked: Bool
    @Binding var subtitleDragStart: CGPoint?

    var body: some View {
        if model.subtitlesEnabled, !model.activeSubtitle.isEmpty {
            let primarySize = model.isMiniViewer ? max(11, theme.subtitleFontSize * 0.65) : theme.subtitleFontSize
            let secondarySize = max(10, primarySize * 0.80)
            GeometryReader { geometry in
                VStack(spacing: CGFloat(theme.subtitleStackSpacing)) {
                    PlayerCaption(
                        text: model.activeSubtitle,
                        color: theme.subtitleColor,
                        opacity: theme.subtitleOpacity,
                        backgroundColor: theme.subtitleBackgroundColor,
                        backgroundOpacity: theme.subtitleBackgroundOpacity,
                        fontSize: primarySize
                    )
                    if model.showOriginalWithTranslation,
                       model.activeTranslationSubtitle != nil,
                       !model.activeOriginalSubtitle.isEmpty {
                        PlayerCaption(
                            text: model.activeOriginalSubtitle,
                            color: theme.subtitleOriginalColor,
                            isSecondary: true,
                            isItalic: model.originalSubtitleItalic,
                            opacity: theme.subtitleOpacity * (model.originalSubtitleTranslucent ? 0.68 : 1),
                            backgroundColor: theme.subtitleBackgroundColor,
                            backgroundOpacity: theme.subtitleBackgroundOpacity,
                            fontSize: secondarySize
                        )
                    }
                }
                .frame(maxWidth: max(0, geometry.size.width * CGFloat(theme.subtitleMaxWidthRatio)))
                .position(
                    x: geometry.size.width * theme.subtitlePositionX,
                    y: geometry.size.height * theme.subtitlePositionY
                )
                .contentShape(Rectangle())
                .overlay {
                    if !subtitlePositionLocked {
                        RightMouseDragSurface { translation in
                            moveSubtitle(by: translation, in: geometry.size)
                        } onEnded: {
                            subtitleDragStart = nil
                        }
                    }
                }
                .help(subtitlePositionLocked ? "자막 위치가 고정되어 있습니다" : "오른쪽 버튼을 누른 채 드래그해서 자막 위치 이동")
            }
        }
    }

    private func moveSubtitle(by translation: CGSize, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let start = subtitleDragStart ?? CGPoint(x: theme.subtitlePositionX, y: theme.subtitlePositionY)
        if subtitleDragStart == nil { subtitleDragStart = start }
        theme.subtitlePositionX = min(
            ThemeManager.subtitlePositionRange.upperBound,
            max(ThemeManager.subtitlePositionRange.lowerBound, start.x + translation.width / size.width)
        )
        theme.subtitlePositionY = min(
            ThemeManager.subtitlePositionRange.upperBound,
            max(ThemeManager.subtitlePositionRange.lowerBound, start.y + translation.height / size.height)
        )
    }
}

/// AVPlayer의 기본 컨트롤은 그대로 통과시키면서 더블 클릭과 가로 스와이프만 받습니다.
private struct PlayerInteractionSurface: NSViewRepresentable {
    let onDoubleClick: () -> Void
    let onHorizontalSwipe: (TimeInterval) -> Void
    let onSwipeEnded: () -> Void

    func makeNSView(context: Context) -> SurfaceView {
        SurfaceView(
            onDoubleClick: onDoubleClick,
            onHorizontalSwipe: onHorizontalSwipe,
            onSwipeEnded: onSwipeEnded
        )
    }

    func updateNSView(_ view: SurfaceView, context: Context) {
        view.onDoubleClick = onDoubleClick
        view.onHorizontalSwipe = onHorizontalSwipe
        view.onSwipeEnded = onSwipeEnded
    }

    final class SurfaceView: NSView {
        var onDoubleClick: () -> Void
        var onHorizontalSwipe: (TimeInterval) -> Void
        var onSwipeEnded: () -> Void

        init(
            onDoubleClick: @escaping () -> Void,
            onHorizontalSwipe: @escaping (TimeInterval) -> Void,
            onSwipeEnded: @escaping () -> Void
        ) {
            self.onDoubleClick = onDoubleClick
            self.onHorizontalSwipe = onHorizontalSwipe
            self.onSwipeEnded = onSwipeEnded
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            if event.type == .leftMouseDown, event.clickCount >= 2 {
                return self
            }
            if event.type == .scrollWheel,
               abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY),
               abs(event.scrollingDeltaX) > 0.1 {
                return self
            }
            return nil
        }

        override func mouseDown(with event: NSEvent) {
            guard event.clickCount >= 2 else { return }
            onDoubleClick()
        }

        override func scrollWheel(with event: NSEvent) {
            let horizontal = event.scrollingDeltaX
            guard abs(horizontal) > abs(event.scrollingDeltaY), abs(horizontal) > 0.1 else {
                nextResponder?.scrollWheel(with: event)
                return
            }

            // 정밀 트랙패드는 포인트 단위이므로 부드럽게, 휠은 한 단계씩 탐색합니다.
            let multiplier = event.hasPreciseScrollingDeltas ? 0.18 : 2.0
            let seconds = min(12, max(-12, horizontal * multiplier))
            onHorizontalSwipe(seconds)
            if event.phase == .ended || event.momentumPhase == .ended {
                onSwipeEnded()
            }
        }
    }
}

/// 왼쪽 클릭은 아래의 VideoPlayer로 통과시키고, 오른쪽 버튼 드래그만 자막 이동에 사용합니다.
private struct RightMouseDragSurface: NSViewRepresentable {
    let onChanged: (CGSize) -> Void
    let onEnded: () -> Void

    func makeNSView(context: Context) -> SurfaceView {
        SurfaceView(onChanged: onChanged, onEnded: onEnded)
    }

    func updateNSView(_ view: SurfaceView, context: Context) {
        view.onChanged = onChanged
        view.onEnded = onEnded
    }

    final class SurfaceView: NSView {
        var onChanged: (CGSize) -> Void
        var onEnded: () -> Void
        private var dragStart: NSPoint?

        init(onChanged: @escaping (CGSize) -> Void, onEnded: @escaping () -> Void) {
            self.onChanged = onChanged
            self.onEnded = onEnded
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            switch event.type {
            case .rightMouseDown, .rightMouseDragged, .rightMouseUp:
                return super.hitTest(point)
            default:
                return nil
            }
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func rightMouseDown(with event: NSEvent) {
            dragStart = event.locationInWindow
            NSCursor.closedHand.set()
        }

        override func rightMouseDragged(with event: NSEvent) {
            guard let dragStart else { return }
            let current = event.locationInWindow
            onChanged(CGSize(
                width: current.x - dragStart.x,
                height: dragStart.y - current.y
            ))
        }

        override func rightMouseUp(with event: NSEvent) {
            dragStart = nil
            onEnded()
            NSCursor.openHand.set()
        }
    }
}

private struct DemosaicSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var setup = VideoEnhancerSetupManager.shared

    private var supportsRegionSelection: Bool {
        model.demosaicModel != .flashVSRMLX && model.demosaicModel != .seedVR2
    }

    private var currentTimestampLabel: String {
        let sec = max(0, model.isUsingMPVEngine ? model.currentTime : model.player.currentTime().seconds)
        guard sec.isFinite else { return "00:00" }
        let total = Int(sec.rounded(.down))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private var activeCoreMLRecord: ManagedModelRecord? {
        guard let id = model.demosaicModel.coreMLModelID else { return nil }
        return model.managedModel(kind: .demosaic, modelID: id)
    }

    var body: some View {
        @Bindable var model = model
        let trackBinding = Binding<VideoEnhancerTrack>(
            get: { model.demosaicTrack },
            set: { model.demosaicTrack = $0 }
        )

        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("영상 복원 · 모자이크 제거 테스트")
                    .font(.title2.weight(.semibold))
                Text("3가지 오픈 웨이트 엔진 트랙을 선택해 짧은 테스트 구간(5초~30초) 또는 전체 영상으로 비교할 수 있습니다. 결과는 AI 재구성이며 권리 있는 영상에만 사용하세요.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker("엔진 트랙", selection: trackBinding) {
                ForEach(VideoEnhancerTrack.allCases) { track in
                    Text(track.title).tag(track)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(model.demosaicTrack.shortDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            Form {
                Section("모델 및 준비 상태") {
                    switch model.demosaicTrack {
                    case .coreMLNative:
                        Picker("CoreML 모델", selection: $model.demosaicModel) {
                            ForEach(DemosaicModel.models(for: .coreMLNative)) { item in
                                let badge: String = {
                                    if item == .classical { return " · 즉시 실행" }
                                    guard let id = item.coreMLModelID else { return "" }
                                    return setup.installedCoreMLIDs.contains(id) ? " ✓" : " · 다운로드 필요"
                                }()
                                Text(item.displayName + badge).tag(item)
                            }
                        }
                        if let preset = VideoRestorationCatalog.coreMLPreset(for: model.demosaicModel) {
                            coreMLPresetStatusRow(preset)
                        }

                    case .mlxFlashVSR:
                        LabeledContent("모델") {
                            Text("FlashVSR v1.1 (mlx-community/FlashVSR-v1.1-bf16 · 3.5 GB)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Picker("출력 배율", selection: $model.demosaicFlashVSRScale) {
                            Text("×2 (빠른 테스트 권장)").tag(2)
                            Text("×4 (네이티브 고해상도)").tag(4)
                        }
                        .pickerStyle(.segmented)
                        flashVSRStatusRow

                    case .comfyOrUVMPS:
                        Picker("모델", selection: $model.demosaicModel) {
                            ForEach(DemosaicModel.models(for: .comfyOrUVMPS)) { item in
                                Text(item.displayName).tag(item)
                            }
                        }
                        Picker("실행 백엔드", selection: $model.demosaicExternalBackend) {
                            ForEach(VideoEnhancerBackend.allCases) { backend in
                                Text(backend.title).tag(backend)
                            }
                        }
                        .pickerStyle(.segmented)

                        if model.demosaicExternalBackend == .comfyUI {
                            HStack(spacing: 8) {
                                TextField("ComfyUI 주소", text: $model.demosaicComfyUIURL)
                                    .textFieldStyle(.roundedBorder)
                                Button {
                                    setup.probeComfyUI(baseURLString: model.demosaicComfyUIURL)
                                } label: {
                                    if setup.isProbingComfyUI {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("연결 점검", systemImage: "antenna.radiowaves.left.and.right")
                                    }
                                }
                                .disabled(setup.isProbingComfyUI)
                            }
                            if let probe = setup.comfyProbe {
                                Label(probe.summary, systemImage: probe.reachable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(probe.reachable ? .green : .orange)
                            }
                            HStack(spacing: 8) {
                                TextField("커스텀 워크플로 JSON (비우면 내장 템플릿)", text: $model.demosaicComfyUIWorkflowPath)
                                    .textFieldStyle(.roundedBorder)
                                Button("선택…") {
                                    if let chosen = setup.chooseWorkflowJSON() {
                                        model.demosaicComfyUIWorkflowPath = chosen
                                    }
                                }
                                if !model.demosaicComfyUIWorkflowPath.isEmpty {
                                    Button("초기화") { model.demosaicComfyUIWorkflowPath = "" }
                                }
                            }
                        } else {
                            localWorkerStatusRow
                        }

                        if model.demosaicModel == .wanVACE {
                            TextField("복원 프롬프트 (선택, 비우면 기본 자연 복원)", text: $model.demosaicPrompt)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    if setup.isRunningSetup || !setup.setupLogTail.isEmpty || setup.setupError != nil {
                        setupProgressPanel
                    }
                }

                Section("테스트 구간 및 영역") {
                    Picker("테스트 길이", selection: $model.demosaicClipDurationSeconds) {
                        Text("현재 위치(\(currentTimestampLabel))부터 5초 (권장)").tag(5.0)
                        Text("현재 위치(\(currentTimestampLabel))부터 10초").tag(10.0)
                        Text("현재 위치(\(currentTimestampLabel))부터 30초").tag(30.0)
                        Text("전체 영상").tag(0.0)
                    }

                    if supportsRegionSelection {
                        Picker("처리 영역", selection: $model.demosaicRegionMode) {
                            Text("얼굴 영역만").tag(DemosaicRegionMode.face)
                            Text("모자이크 자동 탐지(실험적)").tag(DemosaicRegionMode.autoMosaic)
                            Text("화면에서 직접 지정").tag(DemosaicRegionMode.manual)
                            Text("전체 화면").tag(DemosaicRegionMode.wholeFrame)
                        }
                        if model.demosaicRegionMode == .manual, let mediaURL = model.mediaURL {
                            MosaicRegionEditor(
                                mediaURL: mediaURL,
                                regions: $model.demosaicManualRegions
                            )
                        }
                    } else {
                        Label("선택한 모델은 전체 프레임 화질 복원·초해상 전용으로 동작합니다.", systemImage: "rectangle.dashed")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if model.demosaicTrack == .coreMLNative {
                        VStack(alignment: .leading) {
                            Text("충실도 \(Int(model.demosaicFidelity * 100))%")
                                .font(.caption)
                                .monospacedDigit()
                            Slider(value: $model.demosaicFidelity, in: 0...1)
                        }
                    }
                    Toggle("합성 표식 남기기(권장)", isOn: $model.demosaicWatermark)
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 340, maxHeight: (supportsRegionSelection && model.demosaicRegionMode == .manual) ? 560 : 420)

            HStack(spacing: 8) {
                Button("모델 폴더 열기", systemImage: "folder") {
                    setup.revealModelsFolder()
                }
                .controlSize(.small)
                Button("상태 새로 고침", systemImage: "arrow.clockwise") {
                    setup.refreshStatus()
                }
                .controlSize(.small)
                Spacer()
                Button("취소") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("복원 테스트 시작") {
                    model.startDemosaic()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!model.canStartDemosaic)
            }
        }
        .padding(20)
        .frame(width: (supportsRegionSelection && model.demosaicRegionMode == .manual) ? 680 : 580)
        .onAppear {
            setup.refreshStatus()
            if model.demosaicTrack == .comfyOrUVMPS && model.demosaicExternalBackend == .comfyUI {
                setup.probeComfyUI(baseURLString: model.demosaicComfyUIURL)
            }
        }
        .onChange(of: model.managedModels.filter { $0.kind == .demosaic }.map { "\($0.modelID):\($0.state.rawValue)" }) { _, _ in
            setup.refreshStatus()
        }
    }

    @ViewBuilder
    private func coreMLPresetStatusRow(_ preset: CoreMLRestorationPreset) -> some View {
        let installed = setup.installedCoreMLIDs.contains(preset.id)
        let record = activeCoreMLRecord
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(
                    installed ? "설치됨 (\(preset.id).mlpackage · \(preset.license))" : "미설치 (\(preset.sizeDescription) · \(preset.license))",
                    systemImage: installed ? "checkmark.circle.fill" : "arrow.down.circle"
                )
                .font(.caption)
                .foregroundStyle(installed ? .green : .orange)
                Spacer()
                if let record, record.state == .downloading {
                    ProgressView(value: record.progress)
                        .frame(width: 80)
                    Text("\(Int((record.progress * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if let url = preset.downloadURL {
                    Button(installed ? "다시 받기" : "원클릭 다운로드 (\(preset.sizeDescription))") {
                        model.downloadDemosaicModel(name: preset.id, sourceURL: url)
                    }
                    .controlSize(.small)
                }
            }
            Text(preset.summary)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if !installed {
                Text("모델이 없으면 기본(Core Image) 복원으로 폴백됩니다. 위 버튼으로 바로 내려받을 수 있습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var flashVSRStatusRow: some View {
        let ready = setup.flashVSRBinaryInstalled && setup.flashVSRWeightsInstalled
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(
                    ready ? "MLX 바이너리 · 가중치 준비 완료" : "실행 파일: \(setup.flashVSRBinaryInstalled ? "✓" : "미설치") · 가중치(3.5GB): \(setup.flashVSRWeightsInstalled ? "✓" : "미설치")",
                    systemImage: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(ready ? .green : .orange)
                Spacer()
                Button(ready ? "재설치/업데이트" : "FlashVSR 자동 설치") {
                    setup.runSetupScript(target: "flashvsr", label: "FlashVSR v1.1 MLX")
                }
                .controlSize(.small)
                .disabled(setup.isRunningSetup)
            }
            Text("xocialize/mlx-flashvsr-swift를 로컬 빌드하고 mlx-community/FlashVSR-v1.1-bf16을 다운로드합니다. (실사 영상 권장, 약 19GB 통합 메모리 사용)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var localWorkerStatusRow: some View {
        let isSeed = model.demosaicModel == .seedVR2
        let weightsReady = isSeed ? setup.seedVR2WeightsInstalled : setup.wanVACEWeightsInstalled
        let target = isSeed ? "seedvr2" : "wan-vace"
        let title = isSeed ? "SeedVR2-3B" : "Wan2.1-VACE-1.3B"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(
                    "uv: \(setup.uvInstalled ? "✓" : "미설치") · 워커: \(setup.workerScriptFound ? "✓" : "없음") · \(title) 가중치: \(weightsReady ? "✓" : "미설치")",
                    systemImage: (setup.uvInstalled && setup.workerScriptFound && weightsReady) ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle((setup.uvInstalled && setup.workerScriptFound && weightsReady) ? .green : .orange)
                Spacer()
                Button(weightsReady ? "가중치 갱신" : "가중치 다운로드") {
                    setup.runSetupScript(target: target, label: title)
                }
                .controlSize(.small)
                .disabled(setup.isRunningSetup)
            }
            Text(isSeed
                 ? "SeedVR2-3B는 ComfyUI 로컬 API 실행을 권장합니다. 로컬 워커에서는 SEEDVR2_CLI_PATH가 설정된 경우에만 실행됩니다."
                 : "uv run --script tools/video-enhancer/worker.py 로 PyTorch MPS(bfloat16)에서 Wan2.1-VACE-1.3B를 실행합니다.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var setupProgressPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if setup.isRunningSetup {
                    ProgressView().controlSize(.small)
                }
                Text(setup.setupError ?? setup.setupStatusMessage)
                    .font(.caption)
                    .foregroundStyle(setup.setupError == nil ? Color.primary : Color.red)
                    .lineLimit(2)
                Spacer()
                if setup.isRunningSetup {
                    Button("중지", role: .destructive) { setup.cancelSetup() }
                        .controlSize(.mini)
                }
            }
            if !setup.setupLogTail.isEmpty {
                ScrollView {
                    Text(setup.setupLogTail.joined(separator: "\n"))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 72)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct MosaicRegionEditor: View {
    let mediaURL: URL
    @Binding var regions: [DemosaicRegion]
    @State private var previewImage: NSImage?
    @State private var draftRect: CGRect?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("복원할 영역")
                        .font(.callout.weight(.semibold))
                    Text("미리보기에서 모자이크 영역을 드래그하세요. 여러 영역을 지정할 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(regions.count)개")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("마지막 영역 취소") {
                    if !regions.isEmpty { regions.removeLast() }
                }
                .disabled(regions.isEmpty)
                Button("모두 지우기", role: .destructive) { regions.removeAll() }
                    .disabled(regions.isEmpty)
            }

            GeometryReader { proxy in
                let canvas = CGRect(origin: .zero, size: proxy.size)
                let imageRect = fittedImageRect(in: canvas)
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.black.opacity(0.85))
                    if let previewImage {
                        Image(nsImage: previewImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: imageRect.width, height: imageRect.height)
                            .position(x: imageRect.midX, y: imageRect.midY)
                    } else {
                        ProgressView("미리보기 준비 중")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .foregroundStyle(.white)
                    }
                    ForEach(Array(regions.enumerated()), id: \.offset) { index, region in
                        let rect = displayRect(for: region, in: imageRect)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(.tint.opacity(0.18))
                            .stroke(.tint, lineWidth: 2)
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                            .accessibilityLabel("복원 영역 \(index + 1)")
                    }
                    if let draftRect {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(.white.opacity(0.15))
                            .stroke(.white, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                            .frame(width: draftRect.width, height: draftRect.height)
                            .position(x: draftRect.midX, y: draftRect.midY)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .gesture(regionDrag(in: imageRect))
            }
            .frame(height: 260)
        }
        .task(id: mediaURL) { await loadPreview() }
    }

    private func fittedImageRect(in canvas: CGRect) -> CGRect {
        guard let previewImage, previewImage.size.width > 0, previewImage.size.height > 0 else { return canvas }
        let scale = min(canvas.width / previewImage.size.width, canvas.height / previewImage.size.height)
        let size = CGSize(width: previewImage.size.width * scale, height: previewImage.size.height * scale)
        return CGRect(x: canvas.midX - size.width / 2, y: canvas.midY - size.height / 2, width: size.width, height: size.height)
    }

    private func displayRect(for normalized: DemosaicRegion, in imageRect: CGRect) -> CGRect {
        CGRect(
            x: imageRect.minX + CGFloat(normalized.x) * imageRect.width,
            y: imageRect.minY + CGFloat(1 - normalized.y - normalized.height) * imageRect.height,
            width: CGFloat(normalized.width) * imageRect.width,
            height: CGFloat(normalized.height) * imageRect.height
        )
    }

    private func regionDrag(in imageRect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                guard imageRect.contains(value.startLocation) else { return }
                let start = clamped(value.startLocation, to: imageRect)
                let current = clamped(value.location, to: imageRect)
                draftRect = CGRect(
                    x: min(start.x, current.x),
                    y: min(start.y, current.y),
                    width: abs(current.x - start.x),
                    height: abs(current.y - start.y)
                )
            }
            .onEnded { _ in
                defer { draftRect = nil }
                guard let rect = draftRect, rect.width >= 8, rect.height >= 8 else { return }
                regions.append(DemosaicRegion(
                    x: Double((rect.minX - imageRect.minX) / imageRect.width),
                    y: Double(1 - (rect.maxY - imageRect.minY) / imageRect.height),
                    width: Double(rect.width / imageRect.width),
                    height: Double(rect.height / imageRect.height)
                ))
            }
    }

    private func clamped(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(rect.maxX, max(rect.minX, point.x)),
            y: min(rect.maxY, max(rect.minY, point.y))
        )
    }

    @MainActor
    private func loadPreview() async {
        let asset = AVURLAsset(url: mediaURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1_200, height: 800)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let seconds = min(5, max(0, duration * 0.1))
        guard let result = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) else { return }
        previewImage = NSImage(cgImage: result.image, size: .zero)
    }
}

private enum RegenerationRequest: String, Identifiable {
    case translation
    case deleteAll

    var id: String { rawValue }
    var title: String {
        switch self {
        case .translation: "현재 언어 번역을 다시 생성할까요?"
        case .deleteAll: "기존 결과를 삭제하고 다시 생성할까요?"
        }
    }
    var actionTitle: String {
        switch self {
        case .translation: "번역 재생성"
        case .deleteAll: "삭제 후 재생성"
        }
    }
    var message: String {
        switch self {
        case .translation:
            "저장된 STT와 발화 타이밍은 유지하고 선택한 언어·모델의 번역만 삭제한 뒤 다시 생성합니다."
        case .deleteAll:
            "현재 영상의 기존 STT·번역 체크포인트와 사이드카 파일을 삭제한 뒤 처음부터 다시 생성합니다."
        }
    }
}

/// 하단 결과 패널 위의 드래그 핸들. 위아래로 끌어 패널 높이를 조절합니다.
private struct PanelResizeHandle: View {
    @Environment(ThemeManager.self) private var theme
    @Binding var height: Double
    @State private var startHeight: Double?
    @State private var cursorPushed = false
    private let minHeight: Double = 160
    private let maxHeight: Double = 700

    var body: some View {
        ZStack {
            Divider()
            Capsule()
                .fill(.secondary)
                .frame(width: 44, height: 5)
                .opacity(0.6)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 12)
        .background {
            if theme.translucent {
                VisualEffectView(material: .contentBackground)
            } else {
                Color(nsColor: .windowBackgroundColor)
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside && !cursorPushed {
                NSCursor.resizeUpDown.push()
                cursorPushed = true
            } else if !inside && cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
        }
        .onDisappear {
            if cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    let base = startHeight ?? height
                    if startHeight == nil { startHeight = height }
                    height = min(maxHeight, max(minHeight, base - value.translation.height))
                }
                .onEnded { _ in startHeight = nil }
        )
        .help("드래그해서 결과 패널 높이 조절")
    }
}

/// 영상 위에 얹는 통일된 자막 캡션. color가 nil이면 화자 색상(기본 흰색),
/// 지정하면 단색으로 렌더링합니다. 비어 있으면 아무것도 그리지 않습니다.
/// AVKit 기본 재생 컨트롤을 끈 영상 표면입니다.
/// 기본 컨트롤에도 음량 슬라이더가 있어 커스텀 컨트롤 바와 중복으로 보였습니다.
struct PlayerVideoSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

/// 영상 화면 바깥(상단 또는 하단)에 도킹되어 영상을 전혀 가리지 않는 정밀 재생·음량 컨트롤 바입니다.
private struct LivePlayerControlBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        PlayerControlBar(
            volume: $model.playerVolume,
            playbackRate: $model.playbackRate,
            currentTime: model.currentTime,
            duration: model.duration,
            isPlaying: model.isPlaying,
            onTogglePlayback: { model.togglePlayback() },
            onSeek: { target, exact in model.seekVideo(to: target, exact: exact) },
            onStepSeek: { delta in model.seekVideo(by: delta, exact: true) }
        )
    }
}

/// 작게 보기(스크린 전용 플로팅)에서 호버 시에만 표시되는 초경량 정밀 재생·음량 컨트롤 바입니다.
private struct CompactMiniPlayerControlBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 8) {
            Button {
                model.togglePlayback()
            } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(model.isPlaying ? "일시 정지" : "재생")

            PrecisionSeekScrubber(
                currentTime: model.currentTime,
                duration: model.duration,
                darkOverlayStyle: false,
                compact: true,
                onSeek: { target, exact in model.seekVideo(to: target, exact: exact) }
            )

            PlaybackSpeedButton(
                rate: $model.playbackRate,
                darkOverlayStyle: false,
                compact: true
            )

            PrecisionVolumeControl(
                volume: $model.playerVolume,
                darkOverlayStyle: false,
                compact: true,
                sliderWidth: 54
            )
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
    }
}

/// 화면을 가리지 않고 플레이어 바깥에 도킹되는 전체 폭 정밀 재생·볼륨 컨트롤 바입니다.
struct PlayerControlBar: View {
    @Binding var volume: Double
    @Binding var playbackRate: Double
    let currentTime: TimeInterval
    let duration: TimeInterval
    let isPlaying: Bool
    let onTogglePlayback: () -> Void
    let onSeek: (TimeInterval, Bool) -> Void
    var onStepSeek: ((TimeInterval) -> Void)? = nil

    @State private var previewScrubTime: TimeInterval?

    var body: some View {
        HStack(spacing: 10) {
            // 재생 및 1초/5초 미세 이동 버튼
            HStack(spacing: 3) {
                if let onStepSeek {
                    Button {
                        onStepSeek(-5)
                    } label: {
                        Image(systemName: "gobackward.5")
                            .font(.caption)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("5초 뒤로")
                    .buttonStyle(.borderless)
                    .disabled(duration <= 0)
                    .help("5초 뒤로")

                    Button {
                        onStepSeek(-1)
                    } label: {
                        Text("-1s")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(duration <= 0)
                    .help("1초 뒤로 (정밀 이동)")
                }

                Button(action: onTogglePlayback) {
                    Label(isPlaying ? "일시 정지" : "재생", systemImage: isPlaying ? "pause.fill" : "play.fill")
                        .labelStyle(.iconOnly)
                        .font(.callout)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(isPlaying ? "일시 정지" : "재생")

                if let onStepSeek {
                    Button {
                        onStepSeek(1)
                    } label: {
                        Text("+1s")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(duration <= 0)
                    .help("1초 앞으로 (정밀 이동)")

                    Button {
                        onStepSeek(5)
                    } label: {
                        Image(systemName: "goforward.5")
                            .font(.caption)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("5초 앞으로")
                    .buttonStyle(.borderless)
                    .disabled(duration <= 0)
                    .help("5초 앞으로")
                }
            }

            Text(PrecisionSeekScrubber.formatTime(previewScrubTime ?? currentTime, totalDuration: duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: duration >= 3600 ? 54 : 42, alignment: .trailing)

            PrecisionSeekScrubber(
                currentTime: currentTime,
                duration: duration,
                darkOverlayStyle: false,
                compact: false,
                onScrubPreviewChanged: { previewScrubTime = $0 },
                onSeek: onSeek
            )

            Text(PrecisionSeekScrubber.formatTime(duration, totalDuration: duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: duration >= 3600 ? 54 : 42, alignment: .leading)

            Divider().frame(height: 16)

            PlaybackSpeedButton(
                rate: $playbackRate,
                darkOverlayStyle: false,
                compact: false
            )

            Divider().frame(height: 16)

            PrecisionVolumeControl(
                volume: $volume,
                darkOverlayStyle: false,
                compact: false,
                sliderWidth: 112
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("재생 컨트롤")
    }
}

/// 0.1× ~ 3.0× 재생 속도를 팝오버 슬라이더·0.1× 미세 버튼·프리셋으로 조절하는 공용 컨트롤입니다.
struct PlaybackSpeedButton: View {
    @Binding var rate: Double
    var darkOverlayStyle: Bool = false
    var compact: Bool = false
    @State private var showPopover = false

    private var isCustomRate: Bool {
        abs(rate - 1.0) > 0.005
    }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            Text(AppModel.formatPlaybackRate(rate))
                .font((compact ? Font.caption2 : Font.caption).weight(isCustomRate ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(isCustomRate ? Color.accentColor : (darkOverlayStyle ? Color.white.opacity(0.9) : Color.primary))
                .padding(.horizontal, compact ? 5 : 7)
                .padding(.vertical, compact ? 2 : 3)
                .background(
                    isCustomRate
                        ? Color.accentColor.opacity(darkOverlayStyle ? 0.25 : 0.14)
                        : (darkOverlayStyle ? Color.white.opacity(0.14) : Color.primary.opacity(0.07)),
                    in: Capsule()
                )
                .frame(minWidth: compact ? 34 : 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("재생 속도 조절 (0.1× ~ 3.0×)")
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("재생 속도", systemImage: "gauge.with.dots.needle.67percent")
                        .font(.headline)
                    Spacer()
                    Text(AppModel.formatPlaybackRate(rate))
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(isCustomRate ? Color.accentColor : .primary)
                    if isCustomRate {
                        Button("1.0×") {
                            rate = 1.0
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }

                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        Button {
                            let step = NSEvent.modifierFlags.contains(.shift) ? 0.5 : 0.1
                            rate = max(AppModel.playbackSpeedRange.lowerBound, ((rate - step) * 10).rounded() / 10)
                        } label: {
                            Image(systemName: "minus")
                                .frame(width: 18, height: 18)
                        }
                        .accessibilityLabel("0.1× 느리게")
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(rate <= AppModel.playbackSpeedRange.lowerBound + 0.001)
                        .help("0.1× 느리게 (⇧ 0.5×)")

                        Slider(value: $rate, in: AppModel.playbackSpeedRange, step: 0.1) {
                            Text("재생 속도")
                        }
                        .labelsHidden()

                        Button {
                            let step = NSEvent.modifierFlags.contains(.shift) ? 0.5 : 0.1
                            rate = min(AppModel.playbackSpeedRange.upperBound, ((rate + step) * 10).rounded() / 10)
                        } label: {
                            Image(systemName: "plus")
                                .frame(width: 18, height: 18)
                        }
                        .accessibilityLabel("0.1× 빠르게")
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(rate >= AppModel.playbackSpeedRange.upperBound - 0.001)
                        .help("0.1× 빠르게 (⇧ 0.5×)")
                    }
                    HStack {
                        Text("0.1×")
                        Spacer()
                        Text("1.0×")
                        Spacer()
                        Text("2.0×")
                        Spacer()
                        Text("3.0×")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 26)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("슬로우 · 표준")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 5) {
                        ForEach([0.1, 0.25, 0.5, 0.75, 1.0], id: \.self) { preset in
                            presetChip(preset)
                        }
                    }

                    Text("배속")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    HStack(spacing: 5) {
                        ForEach([1.25, 1.5, 2.0, 2.5, 3.0], id: \.self) { preset in
                            presetChip(preset)
                        }
                    }
                }
            }
            .padding(14)
            .frame(width: 288)
        }
    }

    private func presetChip(_ preset: Double) -> some View {
        let selected = abs(rate - preset) < 0.01
        return Button {
            rate = preset
        } label: {
            Text(AppModel.formatPlaybackRate(preset))
                .font(.caption.monospacedDigit())
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(selected ? Color.accentColor : nil)
    }
}

/// 클릭 즉시 이동, 호버 시각 미리보기, ⌥/⇧ 또는 세로 드래그 감속 정밀 탐색을 지원하는 커스텀 위치 조정바입니다.
struct PrecisionSeekScrubber: View {
    let currentTime: TimeInterval
    let duration: TimeInterval
    var darkOverlayStyle: Bool = false
    var compact: Bool = false
    var onScrubPreviewChanged: ((TimeInterval?) -> Void)? = nil
    let onSeek: (TimeInterval, Bool) -> Void

    @State private var isHovering = false
    @State private var hoverX: CGFloat?
    @State private var isDragging = false
    @State private var scrubbingTime: TimeInterval?
    @State private var lastDragX: CGFloat = 0
    @State private var dragStartY: CGFloat = 0
    @State private var activePrecisionScale: Double = 1.0
    @State private var lastLiveSeekWallTime: TimeInterval = 0

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let safeDuration = max(duration, 0.001)
            let displayedTime = min(max(0, scrubbingTime ?? currentTime), safeDuration)
            let progress = duration > 0 ? CGFloat(displayedTime / safeDuration) : 0
            let trackHeight: CGFloat = (isHovering || isDragging) ? (compact ? 5 : 6) : (compact ? 3 : 4)
            let thumbSize: CGFloat = compact ? 10 : 12

            ZStack(alignment: .leading) {
                // 바탕 트랙
                Capsule()
                    .fill(darkOverlayStyle ? Color.white.opacity(0.24) : Color.primary.opacity(0.14))
                    .frame(height: trackHeight)

                // 호버 미리보기 범위 하이라이트
                if isHovering, !isDragging, let hoverX, duration > 0 {
                    Capsule()
                        .fill(darkOverlayStyle ? Color.white.opacity(0.22) : Color.primary.opacity(0.10))
                        .frame(width: min(width, max(0, hoverX)), height: trackHeight)
                }

                // 현재 재생 진행 바
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: min(width, max(0, width * progress)), height: trackHeight)

                // 호버 커서 위치 표시선
                if isHovering, !isDragging, let hoverX, duration > 0 {
                    Rectangle()
                        .fill(darkOverlayStyle ? Color.white.opacity(0.85) : Color.primary.opacity(0.55))
                        .frame(width: 1.5, height: trackHeight + 4)
                        .offset(x: min(width - 1.5, max(0, hoverX - 0.75)))
                        .allowsHitTesting(false)
                }

                // 썸(노브): 호버 또는 드래그 시 선명하게 표시
                if (isHovering || isDragging) && duration > 0 {
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.5))
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                        .frame(width: thumbSize, height: thumbSize)
                        .offset(x: min(width - thumbSize, max(0, width * progress - thumbSize / 2)))
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                // 호버 또는 정밀 드래그 중 플로팅 시각 툴팁
                if duration > 0, let tooltip = activeTooltip(width: width) {
                    HStack(spacing: 4) {
                        Text(tooltip.text)
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        if let badge = tooltip.precisionBadge {
                            Text(badge)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.orange)
                        }
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                    .fixedSize()
                    .position(x: min(max(34, tooltip.x), max(34, width - 34)), y: -12)
                    .allowsHitTesting(false)
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    isHovering = true
                    hoverX = min(width, max(0, location.x))
                case .ended:
                    isHovering = false
                    hoverX = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        let clampedX = min(width, max(0, value.location.x))
                        if !isDragging {
                            isDragging = true
                            dragStartY = value.location.y
                            lastDragX = clampedX
                            activePrecisionScale = 1.0
                            let initialTarget = TimeInterval(clampedX / width) * duration
                            scrubbingTime = initialTarget
                            onScrubPreviewChanged?(initialTarget)
                            lastLiveSeekWallTime = CACurrentMediaTime()
                            onSeek(initialTarget, false)
                            return
                        }

                        let precision = Self.precisionScale(verticalOffset: abs(value.location.y - dragStartY))
                        activePrecisionScale = precision
                        let dx = value.location.x - lastDragX
                        lastDragX = value.location.x

                        let currentBase = scrubbingTime ?? currentTime
                        let deltaSeconds = (Double(dx) / Double(width)) * duration * precision
                        let nextTarget = min(duration, max(0, currentBase + deltaSeconds))
                        scrubbingTime = nextTarget
                        onScrubPreviewChanged?(nextTarget)

                        let now = CACurrentMediaTime()
                        if now - lastLiveSeekWallTime >= 0.08 {
                            lastLiveSeekWallTime = now
                            onSeek(nextTarget, false)
                        }
                    }
                    .onEnded { _ in
                        guard isDragging else { return }
                        let finalTarget = scrubbingTime ?? currentTime
                        isDragging = false
                        activePrecisionScale = 1.0
                        scrubbingTime = nil
                        onScrubPreviewChanged?(nil)
                        onSeek(finalTarget, true)
                    }
            )
            .help("클릭·드래그로 위치 이동 · ⌥/⇧ 키를 누르거나 위아래로 떼어 드래그하면 초정밀 탐색")
        }
        .frame(height: compact ? 16 : 20)
        .disabled(duration <= 0)
    }

    private func activeTooltip(width: CGFloat) -> (x: CGFloat, text: String, precisionBadge: String?)? {
        if isDragging, let t = scrubbingTime {
            let x = CGFloat(t / max(duration, 0.001)) * width
            let badge: String? = {
                if activePrecisionScale <= 0.12 { return "초정밀" }
                if activePrecisionScale < 0.99 { return "정밀" }
                return nil
            }()
            return (x, Self.formatTime(t, totalDuration: duration, includeTenths: activePrecisionScale < 0.99), badge)
        }
        if isHovering, let hoverX, !compact {
            let previewTime = TimeInterval(min(width, max(0, hoverX)) / width) * duration
            return (hoverX, Self.formatTime(previewTime, totalDuration: duration), nil)
        }
        return nil
    }

    private static func precisionScale(verticalOffset: CGFloat) -> Double {
        let flags = NSEvent.modifierFlags
        if flags.contains(.option) { return 0.1 }
        if flags.contains(.shift) { return 0.25 }
        if verticalOffset > 56 { return 0.08 }
        if verticalOffset > 24 { return 0.25 }
        return 1.0
    }

    static func formatTime(_ seconds: TimeInterval, totalDuration: TimeInterval, includeTenths: Bool = false) -> String {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        let tenths = Int((safe * 10).rounded(.down)) % 10
        let total = Int(safe.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if totalDuration >= 3600 || h > 0 {
            return includeTenths
                ? String(format: "%d:%02d:%02d.%d", h, m, s, tenths)
                : String(format: "%d:%02d:%02d", h, m, s)
        }
        return includeTenths
            ? String(format: "%d:%02d.%d", m, s, tenths)
            : String(format: "%d:%02d", m, s)
    }
}

/// 1% 단위 정밀 조절(-/+ 미세 버튼, 클릭/드래그 및 ⌥/⇧ 감속 드래그)을 지원하는 커스텀 볼륨 컨트롤입니다.
struct PrecisionVolumeControl: View {
    @Binding var volume: Double
    var darkOverlayStyle: Bool = false
    var compact: Bool = false
    var sliderWidth: CGFloat = 112

    @State private var volumeBeforeMute: Double?
    @State private var isHoveringTrack = false
    @State private var isDragging = false
    @State private var lastDragX: CGFloat = 0

    var body: some View {
        let fg: Color = darkOverlayStyle ? .white : .primary
        let mutedFg: Color = darkOverlayStyle ? .white.opacity(0.75) : .secondary

        HStack(spacing: compact ? 4 : 5) {
            Button {
                toggleMute()
            } label: {
                Label(volume <= 0.001 ? "음량 켜기" : "음소거", systemImage: symbol)
                    .labelStyle(.iconOnly)
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(volume <= 0.001 ? .orange : fg)
                    .frame(width: compact ? 16 : 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(volume <= 0.001 ? "음량 켜기" : "음소거")

            if !compact {
                Button {
                    nudgeVolume(by: -stepDelta)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(mutedFg)
                        .frame(width: 16, height: 18)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("음량 1% 낮추기")
                .buttonStyle(.borderless)
                .disabled(volume <= 0.001)
                .help("음량 1% 낮추기 (⇧ 5%)")
            }

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let clamped = min(1, max(0, volume))
                let trackHeight: CGFloat = (isHoveringTrack || isDragging) ? 5 : 3.5
                let thumbSize: CGFloat = compact ? 9 : 11

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(darkOverlayStyle ? Color.white.opacity(0.24) : Color.primary.opacity(0.14))
                        .frame(height: trackHeight)

                    Capsule()
                        .fill(clamped <= 0.001 ? Color.secondary.opacity(0.5) : Color.accentColor)
                        .frame(width: width * CGFloat(clamped), height: trackHeight)

                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.25))
                        .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                        .frame(width: thumbSize, height: thumbSize)
                        .offset(x: min(width - thumbSize, max(0, width * CGFloat(clamped) - thumbSize / 2)))
                        .opacity((isHoveringTrack || isDragging) ? 1 : 0.78)
                        .allowsHitTesting(false)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onHover { hovering in
                    withAnimation(.easeOut(duration: 0.12)) {
                        isHoveringTrack = hovering
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let clampedX = min(width, max(0, value.location.x))
                            if !isDragging {
                                isDragging = true
                                lastDragX = clampedX
                                let clicked = (Double(clampedX / width) * 100).rounded() / 100
                                volume = min(1, max(0, clicked))
                                return
                            }
                            let flags = NSEvent.modifierFlags
                            let scale = (flags.contains(.option) || flags.contains(.shift)) ? 0.25 : 1.0
                            let dx = value.location.x - lastDragX
                            lastDragX = value.location.x
                            let next = volume + (Double(dx) / Double(width)) * scale
                            volume = min(1, max(0, (next * 100).rounded() / 100))
                        }
                        .onEnded { _ in
                            isDragging = false
                        }
                )
            }
            .frame(width: sliderWidth, height: 18)
            .help("클릭·드래그로 1% 단위 조절 · ⌥/⇧ 드래그로 초미세 조절")

            if !compact {
                Button {
                    nudgeVolume(by: stepDelta)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(mutedFg)
                        .frame(width: 16, height: 18)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("음량 1% 높이기")
                .buttonStyle(.borderless)
                .disabled(volume >= 0.999)
                .help("음량 1% 높이기 (⇧ 5%)")
            }

            Text("\(Int((min(1, max(0, volume)) * 100).rounded()))%")
                .font((compact ? Font.caption2 : Font.caption).monospacedDigit())
                .foregroundStyle(mutedFg)
                .frame(width: compact ? 28 : 34, alignment: .trailing)
        }
    }

    private var stepDelta: Double {
        NSEvent.modifierFlags.contains(.shift) ? 0.05 : 0.01
    }

    private func nudgeVolume(by delta: Double) {
        let next = ((volume + delta) * 100).rounded() / 100
        volume = min(1, max(0, next))
    }

    private var symbol: String {
        switch volume {
        case ..<0.01: "speaker.slash.fill"
        case ..<0.34: "speaker.wave.1.fill"
        case ..<0.67: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }

    private func toggleMute() {
        if volume > 0.005 {
            volumeBeforeMute = volume
            volume = 0
        } else {
            volume = max(0.05, volumeBeforeMute ?? 0.5)
        }
    }
}

/// 영상 위에 겹쳐 놓는 원형 아이콘 버튼입니다. 자막 관련 조작을 같은 모양으로 통일합니다.
private struct CaptionOverlayButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var accessibilityValue: LocalizedStringKey?
    let action: () -> Void

    init(
        title: LocalizedStringKey,
        systemImage: String,
        accessibilityValue: LocalizedStringKey? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.accessibilityValue = accessibilityValue
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .background(.regularMaterial, in: Circle())
        .help(title)
        .accessibilityValue(accessibilityValue.map { Text($0) } ?? Text(""))
    }
}

private struct SubtitleAppearanceControls: View {
    @Environment(ThemeManager.self) private var theme

    var body: some View {
        @Bindable var theme = theme
        Picker("자막 위치", selection: $theme.subtitleVerticalZone) {
            ForEach(SubtitleVerticalZone.allCases) { zone in
                Label(zone.displayName, systemImage: zone.symbol).tag(zone)
            }
        }
        .pickerStyle(.segmented)
        Text("세부 위치(가로·세로 % · 최대 폭 · 줄 간격)는 설정(⌘,) ▸ 화면 자막 ▸ 고급에서 조절할 수 있습니다.")
            .font(.caption2)
            .foregroundStyle(.secondary)
        Menu {
            ForEach(SubtitleColorPreset.allCases) { preset in
                Button(preset.title) { theme.applySubtitlePreset(preset) }
            }
        } label: {
            Label("색상 조합 프리셋", systemImage: "paintpalette")
        }
        ColorPicker("자막 색상", selection: $theme.subtitleColor, supportsOpacity: false)
        ColorPicker("원문 자막 색상", selection: $theme.subtitleOriginalColor, supportsOpacity: false)
        ColorPicker("자막 배경 색상", selection: $theme.subtitleBackgroundColor, supportsOpacity: false)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("자막 글자 크기")
                Spacer()
                Text("\(Int(theme.subtitleFontSize.rounded())) pt")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button("작게", systemImage: "textformat.size.smaller") {
                    theme.adjustSubtitleFontSize(by: -2)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(theme.subtitleFontSize <= ThemeManager.subtitleFontSizeRange.lowerBound)
                Slider(value: $theme.subtitleFontSize, in: ThemeManager.subtitleFontSizeRange, step: 1) {
                    Text("자막 글자 크기")
                }
                .labelsHidden()
                Button("크게", systemImage: "textformat.size.larger") {
                    theme.adjustSubtitleFontSize(by: 2)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(theme.subtitleFontSize >= ThemeManager.subtitleFontSizeRange.upperBound)
            }
        }
        opacitySlider("글자 불투명도", value: $theme.subtitleOpacity, range: 0.35...1)
        opacitySlider("배경 불투명도", value: $theme.subtitleBackgroundOpacity, range: 0...1)
        Text("배경 0%는 투명, 100%는 불투명입니다.")
            .font(.caption).foregroundStyle(.secondary)
        PlayerCaption(
            text: String(localized: "자막 미리보기"),
            color: theme.subtitleColor,
            opacity: theme.subtitleOpacity,
            backgroundColor: theme.subtitleBackgroundColor,
            backgroundOpacity: theme.subtitleBackgroundOpacity,
            fontSize: theme.subtitleFontSize
        )
        .frame(maxWidth: .infinity)
        Button("자막 스타일 초기화", systemImage: "arrow.counterclockwise") {
            theme.resetSubtitleStyle()
        }
    }

    private func opacitySlider(_ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: 0.01) { Text(title) }.labelsHidden()
        }
    }
}

/// 설정(⌘,) > 화면 자막 > 고급에서 자막의 X/Y 세부 좌표, 최대 폭, 줄 간격을 정밀 조정하는 패널입니다.
private struct AdvancedSubtitlePositionControls: View {
    @Environment(ThemeManager.self) private var theme

    var body: some View {
        @Bindable var theme = theme
        VStack(alignment: .leading, spacing: 12) {
            // 16:9 인터랙티브 자막 위치 미리보기 (직접 드래그 배치 가능)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("위치 미리보기 (드래그하여 직접 이동)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("X \(Int((theme.subtitlePositionX * 100).rounded()))% · Y \(Int((theme.subtitlePositionY * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    let h = max(1, geo.size.height)
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.black.opacity(0.88))

                        // 중앙 50% 십자 가이드선
                        Path { path in
                            path.move(to: CGPoint(x: w * 0.5, y: 0))
                            path.addLine(to: CGPoint(x: w * 0.5, y: h))
                            path.move(to: CGPoint(x: 0, y: h * 0.5))
                            path.addLine(to: CGPoint(x: w, y: h * 0.5))
                        }
                        .stroke(Color.white.opacity(0.18), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
                        .allowsHitTesting(false)

                        Text("자막 미리보기")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.subtitleColor.opacity(theme.subtitleOpacity))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                theme.subtitleBackgroundColor.opacity(theme.subtitleBackgroundOpacity),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1)
                            }
                            .frame(maxWidth: w * CGFloat(theme.subtitleMaxWidthRatio))
                            .position(
                                x: w * CGFloat(theme.subtitlePositionX),
                                y: h * CGFloat(theme.subtitlePositionY)
                            )
                            .allowsHitTesting(false)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.separator, lineWidth: 0.75)
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let nx = Double(value.location.x / w)
                                let ny = Double(value.location.y / h)
                                theme.subtitlePositionX = (nx * 100).rounded() / 100
                                theme.subtitlePositionY = (ny * 100).rounded() / 100
                            }
                    )
                }
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: 320)
            }

            // 가로 위치 (X) 정밀 슬라이더 + -1% / +1% + 프리셋
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("가로 위치 (X)")
                    Spacer()
                    Text("\(Int((theme.subtitlePositionX * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Button("-1%") {
                        theme.subtitlePositionX = ((theme.subtitlePositionX - 0.01) * 100).rounded() / 100
                    }
                    .disabled(theme.subtitlePositionX <= ThemeManager.subtitlePositionRange.lowerBound + 0.001)
                    Slider(value: $theme.subtitlePositionX, in: ThemeManager.subtitlePositionRange, step: 0.01) {
                        Text("가로 위치")
                    }
                    .labelsHidden()
                    Button("+1%") {
                        theme.subtitlePositionX = ((theme.subtitlePositionX + 0.01) * 100).rounded() / 100
                    }
                    .disabled(theme.subtitlePositionX >= ThemeManager.subtitlePositionRange.upperBound - 0.001)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                HStack(spacing: 6) {
                    Button("왼쪽 (22%)") { theme.subtitlePositionX = 0.22 }
                    Button("중앙 (50%)") { theme.subtitlePositionX = 0.50 }
                    Button("오른쪽 (78%)") { theme.subtitlePositionX = 0.78 }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            // 세로 위치 (Y) 정밀 슬라이더 + -1% / +1% + 프리셋
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("세로 위치 (Y)")
                    Spacer()
                    Text("\(Int((theme.subtitlePositionY * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Button("-1%") {
                        theme.subtitlePositionY = ((theme.subtitlePositionY - 0.01) * 100).rounded() / 100
                    }
                    .disabled(theme.subtitlePositionY <= ThemeManager.subtitlePositionRange.lowerBound + 0.001)
                    Slider(value: $theme.subtitlePositionY, in: ThemeManager.subtitlePositionRange, step: 0.01) {
                        Text("세로 위치")
                    }
                    .labelsHidden()
                    Button("+1%") {
                        theme.subtitlePositionY = ((theme.subtitlePositionY + 0.01) * 100).rounded() / 100
                    }
                    .disabled(theme.subtitlePositionY >= ThemeManager.subtitlePositionRange.upperBound - 0.001)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                HStack(spacing: 6) {
                    Button("상단 (14%)") { theme.subtitlePositionY = ThemeManager.defaultSubtitleTopY }
                    Button("중단 (50%)") { theme.subtitlePositionY = 0.50 }
                    Button("하단 (86%)") { theme.subtitlePositionY = ThemeManager.defaultSubtitlePositionY }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            // 자막 최대 폭 및 이중 자막 줄 간격
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("자막 최대 가로 폭")
                    Spacer()
                    Text("\(Int((theme.subtitleMaxWidthRatio * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $theme.subtitleMaxWidthRatio, in: ThemeManager.subtitleMaxWidthRange, step: 0.01) {
                    Text("자막 최대 가로 폭")
                }
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("이중 자막 줄 간격")
                    Spacer()
                    Text("\(Int(theme.subtitleStackSpacing.rounded())) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $theme.subtitleStackSpacing, in: ThemeManager.subtitleStackSpacingRange, step: 1) {
                    Text("이중 자막 줄 간격")
                }
                .labelsHidden()
            }
        }
    }
}

private struct PlayerCaption: View {
    let text: String
    var color: Color?
    var isSecondary: Bool
    var isItalic: Bool
    var opacity: Double
    var backgroundColor: Color
    var backgroundOpacity: Double
    var fontSize: Double

    init(
        text: String,
        color: Color? = nil,
        isSecondary: Bool = false,
        isItalic: Bool = false,
        opacity: Double = 1,
        backgroundColor: Color = .black,
        backgroundOpacity: Double = 0.42,
        fontSize: Double = ThemeManager.defaultSubtitleFontSize
    ) {
        self.text = text
        self.color = color
        self.isSecondary = isSecondary
        self.isItalic = isItalic
        self.opacity = opacity
        self.backgroundColor = backgroundColor
        self.backgroundOpacity = backgroundOpacity
        self.fontSize = fontSize
    }

    var body: some View {
        if !text.isEmpty {
            Group {
                if let color {
                    Text(text).foregroundStyle(color.opacity(min(1, max(0.35, opacity))))
                } else {
                    SpeakerColoredText(text: text, defaultColor: .white)
                }
            }
            .font(captionFont)
            .multilineTextAlignment(.center)
            .lineLimit(isSecondary ? 2 : 3)
            .truncationMode(.tail)
            .shadow(color: .black.opacity(backgroundOpacity < 0.1 ? 0.85 : 0.25), radius: 3)
            .padding(.horizontal, isSecondary ? 12 : 16)
            .padding(.vertical, isSecondary ? 6 : 8)
            .background(backgroundColor.opacity(min(1, max(0, backgroundOpacity))), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 24)
            .accessibilityLabel(text)
        }
    }

    private var captionFont: Font {
        let clampedSize = CGFloat(min(48, max(10, fontSize)))
        let base: Font = .system(size: clampedSize, weight: isSecondary ? .medium : .semibold)
        return isItalic ? base.italic() : base
    }
}

private struct StageProgressView: View {
    let title: String
    let icon: String
    let progress: Double
    let liveLabel: String
    let liveText: String?
    let latestText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.callout.weight(.medium))
                Spacer()
                Text(progress, format: .percent.precision(.fractionLength(0)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: progress)
            if let liveText, !liveText.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Label(liveLabel, systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tint)
                    SpeakerColoredText(text: liveText, defaultColor: .primary)
                        .font(.callout)
                        .lineLimit(5)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }
            if let latestText, !latestText.isEmpty {
                SpeakerColoredText(text: latestText, defaultColor: .secondary)
                    .font(.caption)
                    .lineLimit(3)
                    .textSelection(.enabled)
            } else {
                Text("저장된 결과를 기다리는 중")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct QualityImprovementStatusView: View {
    let snapshot: JobSnapshot?
    let enabled: Bool
    let maximumPasses: Int
    let canResume: Bool
    let onResume: () -> Void
    let onStop: () -> Void

    private var liveCandidate: (label: String, text: String)? {
        if let text = snapshot?.liveTranslationText,
           text.contains("품질 개선 후보") {
            return ("번역 후보 검토 중", text)
        }
        if let text = snapshot?.liveTranscriptText,
           text.contains("품질 개선 후보") {
            return ("STT 후보 검토 중", text)
        }
        return nil
    }

    private var isRunning: Bool {
        snapshot?.status == .refining || liveCandidate != nil
    }

    private var state: (title: String, icon: String, color: Color) {
        guard enabled else { return ("자동 개선 꺼짐", "pause.circle", .secondary) }
        guard let snapshot else { return ("완료 후 자동 시작", "clock", .secondary) }
        if isRunning { return ("품질 개선 진행 중", "sparkles", .blue) }
        if snapshot.status == .failed { return ("오류 · 재개 가능", "exclamationmark.triangle", .orange) }
        if snapshot.status == .cancelled { return ("중지됨 · 재개 가능", "pause.circle", .orange) }
        if snapshot.status == .completed, snapshot.refinementPass != nil {
            return ("품질 개선 완료", "checkmark.seal", .green)
        }
        if snapshot.progress >= 1 { return ("품질 개선 대기", "clock", .secondary) }
        return ("STT·번역 완료 후 시작", "hourglass", .secondary)
    }

    private var refinementProgress: Double {
        if let progress = snapshot?.refinementProgress { return min(1, max(0, progress)) }
        return snapshot?.status == .completed && snapshot?.refinementPass != nil ? 1 : 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: state.icon)
                    .foregroundStyle(state.color)
                Text(state.title)
                    .font(.callout.weight(.semibold))
                Spacer()
                Text("\(snapshot?.refinementImprovements ?? 0)건 채택")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                ProgressView(value: refinementProgress)
                Text(refinementProgress, format: .percent.precision(.fractionLength(0)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("검토 \(snapshot?.refinementPass ?? 0)/\(maximumPasses)회차")
                Spacer()
                Text("완료 결과 보호")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)

            if let liveCandidate {
                VStack(alignment: .leading, spacing: 4) {
                    Label(liveCandidate.label, systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.blue)
                    SpeakerColoredText(text: liveCandidate.text, defaultColor: .primary)
                        .font(.caption)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            } else if let message = snapshot?.message, !message.isEmpty {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            if isRunning {
                Button("품질 개선 중지", systemImage: "stop.circle", role: .destructive, action: onStop)
                    .buttonStyle(.borderless)
            } else if enabled, snapshot?.progress == 1 {
                Button("품질 개선 시작/재개", systemImage: "play.circle", action: onResume)
                    .buttonStyle(.borderless)
                    .disabled(!canResume)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("STT와 번역 품질 개선 상태")
    }
}

private enum ResultDisplayMode: String, CaseIterable, Identifiable {
    case transcript = "STT 원문"
    case translation = "번역"
    case both = "함께 보기"

    var id: Self { self }
}

private enum ResultGroupingMode: String, CaseIterable, Identifiable {
    case sentence = "문장별"
    case chunk = "청크별"

    var id: Self { self }
}

private struct TranscriptInspector: View {
    @State private var showRegenerateConfirmation = false
    @State private var showSeparateConfirmation = false
    @State private var showRefineConfirmation = false
    @State private var renamedSpeaker: String?
    @State private var speakerName = ""
    @State private var speakerDraft: SpeakerDraft?

    @Environment(\.undoManager) private var undoManager
    @Environment(AppModel.self) private var model
    @Environment(ThemeManager.self) private var theme
    @State private var displayMode: ResultDisplayMode = .both
    @AppStorage("transcriptGroupingMode") private var groupingModeRaw = ResultGroupingMode.sentence.rawValue
    @State private var searchText = ""
    @State private var lastAutoScrolledSegmentID: UUID?
    @State private var lastAutoScrolledSentenceID: String?

    private var groupingMode: ResultGroupingMode {
        ResultGroupingMode(rawValue: groupingModeRaw) ?? .sentence
    }

    private var filteredSegments: [TranscriptSegment] {
        guard !searchText.isEmpty else { return model.transcript }
        return model.transcript.filter { segment in
            segment.text.localizedCaseInsensitiveContains(searchText)
                || model.translations[segment.id]?.text.localizedCaseInsensitiveContains(searchText) == true
        }
    }

    private var filteredSentences: [AlignedSentenceItem] {
        guard !searchText.isEmpty else { return model.alignedSentences }
        return model.alignedSentences.filter { item in
            item.originalText.localizedCaseInsensitiveContains(searchText)
                || (item.translatedText?.localizedCaseInsensitiveContains(searchText) == true)
        }
    }

    /// 모든 구간의 번역이 채워졌는지. 진행 상태가 아니라 실제 결과를 기준으로 판단합니다.
    private var resultsAreComplete: Bool {
        !model.transcript.isEmpty && model.untranslatedSegmentCount == 0
    }

    private var remainingSegmentCount: Int { model.untranslatedSegmentCount }

    var body: some View {
        let groupingBinding = Binding<ResultGroupingMode>(
            get: { groupingMode },
            set: { groupingModeRaw = $0.rawValue }
        )
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text("STT·번역 결과 확인")
                                .font(.headline)
                            if resultsAreComplete {
                                Label("완료", systemImage: "checkmark.seal.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                                    .labelStyle(.titleAndIcon)
                                    .help("모든 구간의 번역이 채워졌습니다")
                            } else if remainingSegmentCount > 0 {
                                Text("남은 구간 \(remainingSegmentCount)개")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.orange)
                            }
                        }
                        Text(
                            groupingMode == .sentence
                                ? "문장 \(model.alignedSentences.count)개 · STT \(model.transcript.count)청크 · \(model.selectedLanguage.uppercased()) 번역 \(model.translations.count)청크"
                                : "STT \(model.transcript.count)개 · \(model.selectedLanguage.uppercased()) 번역 \(model.translations.count)개"
                        )
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("삭제 후 다시 생성", systemImage: "trash") {
                        showRegenerateConfirmation = true
                    }
                    .labelStyle(.iconOnly)
                    .disabled(!model.canRegenerate)
                    .help("저장된 STT·번역을 모두 지우고 처음부터 다시 만듭니다")
                    .confirmationDialog(
                        "저장된 STT·번역을 모두 지우고 다시 생성할까요?",
                        isPresented: $showRegenerateConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button("삭제 후 다시 생성", role: .destructive) {
                            model.regenerateSTTAndTranslations()
                        }
                        Button("취소", role: .cancel) {}
                    } message: {
                        Text("이 영상의 저장된 결과가 삭제됩니다. 되돌릴 수 없습니다.")
                    }
                    speakerMenu
                    Picker("묶음 단위", selection: groupingBinding) {
                        ForEach(ResultGroupingMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 124)
                    .help("한 문장 단위로 모아서 보거나 60초 청크 단위로 봅니다")
                    Picker("표시 내용", selection: $displayMode) {
                        ForEach(ResultDisplayMode.allCases) { mode in
                            Text(LocalizedStringKey(mode.rawValue)).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                    TextField("내용 검색", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                    Button("현재 재생 위치", systemImage: "scope") {
                        locateCurrentPlayback(using: proxy)
                    }
                    .labelStyle(.iconOnly)
                    .help("현재 영상 재생 위치의 문장으로 이동")
                    .disabled(groupingMode == .sentence ? model.activeAlignedSentenceID == nil : model.activeTranscriptSegmentID == nil)
                    Button("새로 고침", systemImage: "arrow.clockwise") {
                        model.refreshResults()
                    }
                    .labelStyle(.iconOnly)
                    .help("저장된 STT·번역 결과 다시 불러오기")
                    let pendingCount = model.untranslatedSegmentCount
                    Button {
                        model.retryUntranslatedSegments()
                    } label: {
                        Label("미번역 재시도\(pendingCount > 0 ? " (\(pendingCount))" : "")", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                    }
                    .help("번역이 안 된 항목만 STT 추출과 번역을 다시 시도")
                    .disabled(!model.canRegenerateSegment || pendingCount == 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider()

                if groupingMode == .sentence {
                    let lookup = model.transcriptByID
                    List(filteredSentences) { item in
                        sentenceRow(item, parentSegment: lookup[item.segmentID])
                            .id(item.id)
                            .listRowBackground(
                                model.activeAlignedSentenceID == item.id
                                    ? Color.accentColor.opacity(0.12)
                                    : Color.clear
                            )
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(theme.translucent ? .hidden : .automatic)
                    .onChange(of: model.activeAlignedSentenceID) { _, sentenceID in
                        guard searchText.isEmpty,
                              let sentenceID,
                              sentenceID != lastAutoScrolledSentenceID else { return }
                        lastAutoScrolledSentenceID = sentenceID
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(sentenceID, anchor: .center)
                        }
                    }
                } else {
                    List(filteredSegments) { segment in
                        resultRow(segment)
                            .id(segment.id)
                            .listRowBackground(
                                model.activeTranscriptSegmentID == segment.id
                                    ? Color.accentColor.opacity(0.12)
                                    : Color.clear
                            )
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(theme.translucent ? .hidden : .automatic)
                    .onChange(of: model.activeTranscriptSegmentID) { _, segmentID in
                        guard searchText.isEmpty,
                              let segmentID,
                              segmentID != lastAutoScrolledSegmentID else { return }
                        lastAutoScrolledSegmentID = segmentID
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(segmentID, anchor: .center)
                        }
                    }
                }
            }
            .background {
                if theme.translucent {
                    VisualEffectView(material: .contentBackground)
                        .ignoresSafeArea()
                } else {
                    Color(nsColor: .windowBackgroundColor)
                }
            }
            .overlay {
                if model.transcript.isEmpty {
                    ContentUnavailableView(
                        "아직 확정된 결과가 없습니다",
                        systemImage: "captions.bubble",
                        description: Text("STT 청크가 확정되면 원문과 번역 문장이 여기에 추가됩니다.")
                    )
                    .padding(.top, 50)
                } else if (groupingMode == .sentence ? filteredSentences.isEmpty : filteredSegments.isEmpty) {
                    ContentUnavailableView.search(text: searchText)
                        .padding(.top, 50)
                }
            }
        }
    }

    /// 영상 전체의 화자를 다루는 메뉴
    private var speakerMenu: some View {
        Menu {
            ForEach(model.speakerLabels, id: \.self) { label in
                Button("‘\(label)’ 이름 바꾸기…") { beginRenaming(label) }
            }
            if !model.speakerLabels.isEmpty {
                Divider()
                Button("화자 맞추기 · 인물 등록…", systemImage: "person.crop.circle.badge.plus") {
                    speakerDraft = model.speakerSource(undo: undoManager).map { SpeakerDraft($0) }
                }
            }
            Button(model.speakerLabels.isEmpty ? "화자 나누기" : "화자 다시 나누기…", systemImage: "person.2.wave.2") {
                if model.speakerLabels.isEmpty { model.separateSpeakersAgain() } else { showSeparateConfirmation = true }
            }
            Button("목소리와 견줘 받아쓰기 다듬기…", systemImage: "waveform.badge.magnifyingglass") { showRefineConfirmation = true }
        } label: {
            Label("화자", systemImage: "person.2.wave.2")
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        .disabled(!model.canEditSpeakers)
        .help(model.canEditSpeakers || model.transcript.isEmpty
              ? "화자 이름을 바꾸거나 화자를 다시 나눕니다" : "이 영상을 처리하는 중에는 화자를 고칠 수 없습니다")
        .sheet(item: $speakerDraft) { SpeakerMatchView(draft: $0, count: model.speakerCount) }
        .confirmationDialog("화자를 처음부터 다시 나눌까요?", isPresented: $showSeparateConfirmation, titleVisibility: .visible) {
            Button("다시 나누기", role: .destructive) { model.separateSpeakersAgain() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("지금 붙은 화자와 바꾼 이름이 사라집니다. 되돌릴 수 없습니다. 글과 번역은 그대로입니다.")
        }
        .confirmationDialog("목소리와 견줘 받아쓰기를 다듬을까요?", isPresented: $showRefineConfirmation, titleVisibility: .visible) {
            Button("다듬기") { model.refineTranscriptByVoice() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("놓친 말과 두 사람이 섞인 줄만 다시 듣고 확실할 때만 고칩니다. 글이 바뀐 구간은 옛 번역을 지우고 지금 고른 언어로 다시 번역합니다. 되돌릴 수 없습니다.")
        }
        .alert("화자 이름 바꾸기", isPresented: Binding(get: { renamedSpeaker != nil }, set: { if !$0 { renamedSpeaker = nil } })) {
            TextField("이름", text: $speakerName)
            Button("취소", role: .cancel) {}
            Button("바꾸기") {
                if let renamedSpeaker { model.renameSpeaker(renamedSpeaker, to: speakerName, undo: undoManager) }
            }
            .keyboardShortcut(.defaultAction)
        } message: {
            Text("이 영상의 모든 줄에 적용됩니다. 이미 있는 이름을 쓰면 두 화자가 합쳐집니다. 실행 취소할 수 있습니다.")
        }
    }

    private func beginRenaming(_ label: String) {
        speakerName = label
        renamedSpeaker = label
    }

    /// 한 줄의 화자. 누르면 다른 화자로 고칩니다.
    private func speakerChip(_ label: String, item: AlignedSentenceItem) -> some View {
        Menu {
            speakerChoices(label, item: item)
        } label: {
            Label(label, systemImage: "person.wave.2")
                .font(.caption.weight(.semibold))
                .foregroundStyle(SpeakerPalette.color(label))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!model.canEditSpeakers)
        .help(model.canEditSpeakers ? "이 줄의 화자를 바꿉니다" : "이 영상을 처리하는 중에는 화자를 고칠 수 없습니다")
        .accessibilityLabel("화자 \(label)")
    }

    @ViewBuilder
    private func speakerChoices(_ label: String, item: AlignedSentenceItem) -> some View {
        ForEach(model.speakerLabels, id: \.self) { other in
            Toggle(other, isOn: Binding(get: { other == label }, set: { _ in model.assignSpeaker(other, to: item, undo: undoManager) }))
        }
        Button("새 화자") { model.assignSpeaker(newSpeakerLabel, to: item, undo: undoManager) }
        Divider()
        Button("‘\(label)’ 이름 바꾸기…") { beginRenaming(label) }
    }

    private var newSpeakerLabel: String {
        var number = model.speakerLabels.count + 1
        while model.speakerLabels.contains("화자 \(number)") { number += 1 }
        return "화자 \(number)"
    }

    /// 이 줄의 화자. `[웃음]` 같은 소리 설명은 화자가 아닙니다.
    private func speaker(of item: AlignedSentenceItem) -> String? {
        SpeakerLines.leadingLabel(item.originalText).flatMap { model.speakerLabels.contains($0) ? $0 : nil }
    }

    private func locateCurrentPlayback(using proxy: ScrollViewProxy) {
        if !searchText.isEmpty {
            searchText = ""
        }
        if groupingMode == .sentence {
            guard let sentenceID = model.activeAlignedSentenceID else { return }
            Task { @MainActor in
                await Task.yield()
                withAnimation {
                    proxy.scrollTo(sentenceID, anchor: .center)
                }
            }
        } else {
            guard let segment = model.activeTranscriptSegment else { return }
            Task { @MainActor in
                await Task.yield()
                withAnimation {
                    proxy.scrollTo(segment.id, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private func sentenceRow(_ item: AlignedSentenceItem, parentSegment: TranscriptSegment?) -> some View {
        let speaker = speaker(of: item)
        let labels = Set(speaker.map { [$0] } ?? [])
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Button {
                    model.seekVideo(to: item.startTime, exact: true)
                } label: {
                    Text("\(time(item.startTime))–\(time(item.endTime))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("클릭해 이 문장 시작 위치로 이동")
                Text("#\(item.sentenceNumber)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .help("원본 청크 #\(item.chunkIndex + 1)")
                if let status = item.sttQualityStatus, status == .warning {
                    qualityBadge("STT \(qualityLabel(status))", status: status)
                        .help(item.sttQualityNotes.joined(separator: "\n"))
                }
                if displayMode != .transcript,
                   let status = item.translationQualityStatus,
                   status == .warning {
                    qualityBadge("번역 \(qualityLabel(status))", status: status)
                        .help(item.translationQualityNotes.joined(separator: "\n"))
                }
            }
            .frame(width: 96, alignment: .leading)

            VStack(alignment: .leading, spacing: 5) {
                if let speaker { speakerChip(speaker, item: item) }
                if displayMode != .translation {
                    SpeakerColoredText(text: SpeakerLines.body(of: item.originalText, labels: labels), defaultColor: .primary)
                        .font(.callout)
                }
                if displayMode != .transcript {
                    if let translated = item.translatedText, !translated.isEmpty {
                        SpeakerColoredText(text: SpeakerLines.body(of: translated, labels: labels), defaultColor: displayMode == .translation ? .primary : .secondary)
                            .font(.callout)
                    } else {
                        Label("번역 대기 중", systemImage: "clock")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .textSelection(.enabled)

            Spacer(minLength: 8)

            Button {
                copySentence(item)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .accessibilityLabel("이 문장의 원문과 번역 복사")
            .buttonStyle(.borderless)
            .help("이 문장의 원문과 번역 복사")

            if let parentSegment {
                Button {
                    model.regenerateSTT(for: parentSegment)
                } label: {
                    Image(systemName: "waveform.badge.magnifyingglass")
                }
                .accessibilityLabel("이 문장의 청크 STT 재추출")
                .buttonStyle(.borderless)
                .help("이 문장이 속한 청크(#\(item.chunkIndex + 1)) STT 재추출")
                .disabled(!model.canRegenerateSegment)
                Button {
                    model.regenerateTranslation(for: parentSegment)
                } label: {
                    Image(systemName: "character.book.closed")
                }
                .accessibilityLabel("이 문장의 청크 번역 재생성")
                .buttonStyle(.borderless)
                .help("이 문장이 속한 청크(#\(item.chunkIndex + 1)) 번역 재생성")
                .disabled(!model.canRegenerateSegment)
            }

            Button("이동") {
                model.seekVideo(to: item.startTime, exact: true)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("이 문장으로 이동", systemImage: "arrow.right.circle") {
                model.seekVideo(to: item.startTime, exact: true)
            }
            Button("원문·번역 복사", systemImage: "doc.on.doc") {
                copySentence(item)
            }
            if let speaker {
                Menu("화자", systemImage: "person.2.wave.2") { speakerChoices(speaker, item: item) }
                    .disabled(!model.canEditSpeakers)
            }
            if let parentSegment {
                Divider()
                Button("소속 청크(#\(item.chunkIndex + 1)) STT 재추출", systemImage: "waveform.badge.magnifyingglass") {
                    model.regenerateSTT(for: parentSegment)
                }
                .disabled(!model.canRegenerateSegment)
                Button("소속 청크(#\(item.chunkIndex + 1)) 번역 재생성", systemImage: "character.book.closed") {
                    model.regenerateTranslation(for: parentSegment)
                }
                .disabled(!model.canRegenerateSegment)
            }
        }
    }

    private func copySentence(_ item: AlignedSentenceItem) {
        var lines: [String] = []
        if displayMode != .translation { lines.append(item.originalText) }
        if displayMode != .transcript, let tr = item.translatedText, !tr.isEmpty { lines.append(tr) }
        let payload = lines.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload, forType: .string)
    }

    @ViewBuilder
    private func resultRow(_ segment: TranscriptSegment) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(time(segment.startTime))–\(time(segment.endTime))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("#\(segment.chunkIndex + 1)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                if let status = segment.qualityStatus {
                    qualityBadge("STT \(qualityLabel(status))", status: status)
                        .help((segment.qualityNotes ?? []).joined(separator: "\n"))
                }
                if displayMode != .transcript,
                   let translation = model.translations[segment.id],
                   let status = translation.qualityStatus {
                    qualityBadge("번역 \(qualityLabel(status))", status: status)
                        .help((translation.qualityNotes ?? []).joined(separator: "\n"))
                }
            }
            .frame(width: 100, alignment: .leading)

            VStack(alignment: .leading, spacing: 7) {
                if displayMode != .translation {
                    ResultTextBlock(label: "STT 원문", text: segment.text, color: .primary)
                }
                if displayMode != .transcript {
                    if let translated = model.translations[segment.id]?.text, !translated.isEmpty {
                        ResultTextBlock(label: "\(model.selectedLanguage.uppercased()) 번역", text: translated, color: .secondary)
                    } else {
                        Label("번역 대기 중", systemImage: "clock")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .textSelection(.enabled)

            Spacer(minLength: 8)
            Button {
                model.regenerateSTT(for: segment)
            } label: {
                Image(systemName: "waveform.badge.magnifyingglass")
            }
            .accessibilityLabel("이 구간 STT 재추출")
            .buttonStyle(.borderless)
            .help("이 구간 STT 재추출")
            .disabled(!model.canRegenerateSegment)
            Button {
                model.regenerateTranslation(for: segment)
            } label: {
                Image(systemName: "character.book.closed")
            }
            .accessibilityLabel("이 문장 번역 재생성")
            .buttonStyle(.borderless)
            .help("이 문장 번역 재생성")
            .disabled(!model.canRegenerateSegment)
            Button("이동") {
                model.seekVideo(to: segment.startTime, exact: true)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 5)
        .contextMenu {
            Button("이 구간으로 이동", systemImage: "arrow.right.circle") {
                model.seekVideo(to: segment.startTime, exact: true)
            }
            Divider()
            Button("이 구간 STT 재추출", systemImage: "waveform.badge.magnifyingglass") {
                model.regenerateSTT(for: segment)
            }
            .disabled(!model.canRegenerateSegment)
            Button("이 문장 번역 재생성", systemImage: "character.book.closed") {
                model.regenerateTranslation(for: segment)
            }
            .disabled(!model.canRegenerateSegment)
        }
    }

    @ViewBuilder
    private func qualityBadge(_ title: String, status: SegmentQualityStatus) -> some View {
        let tint: Color = status == .warning ? .orange : (status == .good ? .green : .secondary)
        Label(title, systemImage: qualityIcon(status))
            .font(.caption2)
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private func qualityLabel(_ status: SegmentQualityStatus) -> String {
        switch status {
        case .good: String(localized: "양호")
        case .reviewed: String(localized: "재검토됨")
        case .warning: String(localized: "확인 필요")
        }
    }

    private func qualityIcon(_ status: SegmentQualityStatus) -> String {
        switch status {
        case .good: "checkmark.circle"
        case .reviewed: "checkmark.seal"
        case .warning: "exclamationmark.triangle"
        }
    }

    private func time(_ seconds: TimeInterval) -> String {
        let totalSeconds = max(0, Int(seconds))
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let remainingSeconds = totalSeconds % 60
        return hours > 0
            ? String(format: "%02d:%02d:%02d", hours, minutes, remainingSeconds)
            : String(format: "%02d:%02d", minutes, remainingSeconds)
    }
}

private struct ResultTextBlock: View {
    let label: String
    let text: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringKey(label))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            SpeakerColoredText(text: text, defaultColor: color)
        }
    }
}

private struct SpeakerColoredText: View {
    let text: String
    let defaultColor: Color

    var body: some View {
        renderedText
    }

    private var renderedText: Text {
        var result = AttributedString()
        for (index, lineValue) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if index > 0 {
                result.append(AttributedString("\n"))
            }
            let line = String(lineValue)
            var attributedLine = AttributedString(line)
            attributedLine.foregroundColor = speakerLabel(in: line).map(speakerColor) ?? defaultColor
            result.append(attributedLine)
        }
        return Text(result)
    }

    private func speakerLabel(in line: String) -> String? {
        guard line.hasPrefix("["), let closingBracket = line.firstIndex(of: "]") else { return nil }
        let start = line.index(after: line.startIndex)
        guard start < closingBracket else { return nil }
        return String(line[start..<closingBracket])
    }

    private func speakerColor(_ speaker: String) -> Color { SpeakerPalette.color(speaker) }
}

/// 화자마다 늘 같은 색을 씁니다.
private enum SpeakerPalette {
    static func color(_ speaker: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.10, green: 0.62, blue: 0.92),
            Color(red: 0.94, green: 0.42, blue: 0.12),
            Color(red: 0.16, green: 0.66, blue: 0.34),
            Color(red: 0.90, green: 0.24, blue: 0.55),
            Color(red: 0.58, green: 0.35, blue: 0.92),
            Color(red: 0.05, green: 0.68, blue: 0.65),
            Color(red: 0.72, green: 0.48, blue: 0.10),
            Color(red: 0.34, green: 0.48, blue: 0.88)
        ]
        if speaker.hasPrefix("화자 "), let number = Int(speaker.dropFirst("화자 ".count)) {
            return palette[(max(1, number) - 1) % palette.count]
        }
        let stableValue = speaker.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fff_ffff }
        return palette[stableValue % palette.count]
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("일반", systemImage: "gearshape") }
            EngineSettingsTabView()
                .tabItem { Label("엔진 설정", systemImage: "cpu") }
            DatabaseSettingsView()
                .tabItem { Label("데이터베이스", systemImage: "cylinder") }
            ServerSettingsView()
                .tabItem { Label("LLM 서버", systemImage: "server.rack") }
            EditingLLMSettingsTab()
                .tabItem { Label("편집·생성 LLM", systemImage: "film.stack") }
            ModelFilesSettingsView()
                .tabItem { Label("모델 파일", systemImage: "square.and.arrow.down") }
            MediaReadCacheSettingsView()
                .tabItem { Label("읽기 캐시", systemImage: "internaldrive") }
            AdvancedFeatureSettingsView()
                .tabItem { Label("고급", systemImage: "slider.horizontal.3") }
            KeyboardShortcutSettingsView()
                .tabItem { Label("단축키", systemImage: "keyboard") }
        }
        .frame(width: 720, height: 600)
        .task { model.refreshSettings() }
        .onAppear { model.applyWindowTransparency() }
    }
}

/// Experimental processing tools in Settings (mirrors player window action).
private struct AdvancedFeatureSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var showDemosaicSheet = false
    @State private var targetPlayerModel: AppModel?

    var body: some View {
        @Bindable var model = model
        let activePlayer = model.mediaURL != nil ? model : AppModel.firstPlayerModelWithMedia()
        Form {
            if FeatureVisibility.showDemosaicFeature {
                Section("영상 복원 · 모자이크 제거") {
                    Button("모자이크 제거…", systemImage: "wand.and.stars") {
                        if let activePlayer {
                            targetPlayerModel = activePlayer
                            showDemosaicSheet = true
                        }
                    }
                    .disabled(activePlayer?.canOpenDemosaicSheet != true)
                    Text("실험적 · CoreML(LaMa/Real-ESRGAN/GFPGAN) · MLX FlashVSR · ComfyUI/uv MPS 3가지 트랙을 선택해 테스트할 수 있습니다. 권리 있는 영상에만 사용하세요.")
                        .font(.caption).foregroundStyle(.secondary)
                    if activePlayer == nil {
                        Text("플레이어에서 영상을 연 뒤 사용할 수 있습니다. 플레이어 왼쪽 사이드바나 메뉴(⌘⇧M)에서도 바로 열 수 있습니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("화면 글자 번역 자막") {
                Toggle("재생 중 화면 글자 인식·번역", isOn: $model.screenTextTranslationEnabled)
                Text("영상에 박힌 글자(간판·자막 등)를 재생 중 OCR로 읽어 선택한 언어로 번역해 하단 자막으로 보여줍니다. 온디바이스 처리.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("실험적 기능입니다. 켜면 재생 성능에 영향을 줄 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showDemosaicSheet) {
            if let sheetModel = targetPlayerModel ?? activePlayer {
                DemosaicSheet().environment(sheetModel)
            }
        }
    }
}

private struct GeneralSettingsView: View {
    @Environment(LocalizationManager.self) private var localization
    @Environment(ThemeManager.self) private var theme
    @Environment(AppModel.self) private var model
    @Environment(BatchProcessor.self) private var batchProcessor
    @AppStorage("subtitlePositionLocked") private var subtitlePositionLocked = false
    @State private var showAdvancedSubtitlePosition = false

    var body: some View {
        @Bindable var localization = localization
        @Bindable var theme = theme
        @Bindable var model = model
        @Bindable var batchProcessor = batchProcessor
        Form {
            Section("테마") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("프리셋")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        ForEach(ThemePreset.allCases) { preset in
                            Button {
                                withAnimation(.smooth) { theme.apply(preset) }
                            } label: {
                                Label(preset.displayName, systemImage: preset.symbol)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .labelStyle(.titleAndIcon)
                }
                Picker("외형", selection: $theme.appearance) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Picker("강조 색", selection: $theme.accent) {
                    ForEach(AccentTheme.allCases) { accent in
                        HStack {
                            Circle()
                                .fill(accent.swatch)
                                .frame(width: 10, height: 10)
                            Text(accent.displayName)
                        }
                        .tag(accent)
                    }
                }
                Picker("밀도", selection: $theme.density) {
                    ForEach(InterfaceDensity.allCases) { density in
                        Text(density.displayName).tag(density)
                    }
                }
                Toggle("반투명(글래스) 배경", isOn: $theme.translucent)
                Text("외형·강조 색·밀도·반투명을 바꾸면 앱 전체에 바로 반영됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("언어") {
                Picker("표시 언어", selection: $localization.language) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                Text("앱 메뉴와 화면 문구에 사용할 언어입니다. 변경하면 즉시 적용됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("영상 다운로드") {
                DownloadFolderControls()
            }
            Section("화면 자막") {
                SubtitleAppearanceControls()
                Picker("음량 바 위치", selection: $theme.volumeBarPosition) {
                    ForEach(VolumeBarPosition.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle("원문과 번역 자막 함께 보기", isOn: $model.showOriginalWithTranslation)
                Toggle("원문 자막 반투명", isOn: $model.originalSubtitleTranslucent)
                    .disabled(!model.showOriginalWithTranslation)
                Toggle("원문 자막 이탤릭체", isOn: $model.originalSubtitleItalic)
                    .disabled(!model.showOriginalWithTranslation)
                Toggle("자막 위치 고정", isOn: $subtitlePositionLocked)
                DisclosureGroup("고급: 자막 세부 위치 조정", isExpanded: $showAdvancedSubtitlePosition) {
                    AdvancedSubtitlePositionControls()
                        .padding(.top, 6)
                }
                HStack {
                    Button("색상 초기화", systemImage: "paintbrush") {
                        theme.resetSubtitleColor()
                    }
                    Button("위치 초기화", systemImage: "arrow.counterclockwise") {
                        theme.resetSubtitlePosition()
                    }
                }
                Text("이중 자막을 켜면 번역 아래에 원문 STT를 표시합니다. 잠금을 해제한 뒤 자막을 오른쪽 버튼으로 드래그해 옮길 수 있으며 왼쪽 클릭은 재생 조작에 사용됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("동작") {
                Toggle("앱 시작 시 무음", isOn: $model.startMuted)
                Toggle("마지막 영상 자동 복원", isOn: $model.autoloadLastVideoPreference)
                Toggle("이전 재생 위치 기억", isOn: $model.rememberPlaybackPosition)
                Toggle("모든 영상에 리얼 코덱(mpv) 기본 사용", isOn: $model.alwaysUseMPVEngine)
                    .disabled(!MPVLibrary.isAvailable)
                    .help(
                        MPVLibrary.isAvailable
                            ? "모든 영상을 libmpv 원본 화질 + VideoToolbox 하드웨어 디코딩으로 재생합니다."
                            : "libmpv를 찾을 수 없습니다 (brew install mpv)."
                    )
                Text(
                    MPVLibrary.isAvailable
                        ? "hev1 10-bit HEVC · MKV · VP9 · AV1 등 비호환 영상은 이 설정과 무관하게 자동으로 libmpv 원본 화질로 재생됩니다."
                        : "libmpv가 설치되지 않아 비호환 영상은 FFmpeg 고화질 호환 스트림으로 재생됩니다."
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                BatchIdleToggle()
                Toggle("앱 재시작 후 대량 번역 자동 재개", isOn: $batchProcessor.automaticallyResumeOnLaunch)
                    .help("실행 중이던 파일만 저장된 STT·번역 지점부터 자동으로 계속합니다")
                Picker("방향키 음량 조절 폭", selection: $model.volumeAdjustmentStep) {
                    Text("1% · 매우 미세").tag(0.01)
                    Text("2% · 미세").tag(0.02)
                    Text("5% · 보통").tag(0.05)
                    Text("10% · 크게").tag(0.10)
                }
                .help("위·아래 방향키를 한 번 누를 때 바뀌는 음량입니다")
                Text("대량 번역 자동 재개 설정은 즉시 저장되며, 다음 앱 실행 때 적용됩니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Section("화자") {
                Toggle(isOn: $model.speakerDiarization) {
                    Text("화자 나누기")
                    Text("영상 전체를 한 번 들어 줄마다 말한 사람을 붙입니다. 이 Mac 안에서만 처리합니다.")
                }
                Toggle(isOn: $model.voiceRefinement) {
                    Text("목소리와 견줘 받아쓰기 다듬기")
                    Text("받아쓰기를 마친 뒤 놓친 말과 두 사람이 섞인 줄만 다시 듣고 확실할 때만 고칩니다. 번역은 그다음에 시작합니다.")
                }
                .disabled(!model.speakerDiarization)
            }
            Section("번역 품질 개선") {
                Toggle(isOn: $model.fitsDubbing) {
                    Text("한국어 번역을 말 길이에 맞추기")
                    Text("줄마다 원래 말한 시간 안에 읽을 수 있는 길이로 번역합니다. 더빙이 빨라지거나 밀리는 일이 줄어듭니다.")
                }
                Toggle("완료 후 자동 품질 개선", isOn: $model.continuousImprovement)
                Picker("최대 개선 회차", selection: $model.maximumRefinementPasses) {
                    ForEach(1...5, id: \.self) { Text("\($0)회").tag($0) }
                }
                .disabled(!model.continuousImprovement)
                Toggle("완료 후 미번역 구간 자동 재시도", isOn: $model.autoRetryUntranslated)
                Text("변경 사항은 열려 있는 모든 창에 즉시 동기화되며 새로 시작하는 작업부터 적용됩니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct KeyboardShortcutSettingsView: View {
    @Environment(ShortcutSettings.self) private var shortcuts
    private let categories = ["앱·화면", "재생", "STT·번역"]

    var body: some View {
        Form {
            Section {
                Text("오른쪽 단축키 영역을 클릭한 다음 원하는 키 조합을 누르세요. 방향키와 Space는 보조키 없이 사용할 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(categories, id: \.self) { category in
                Section(LocalizedStringKey(category)) {
                    ForEach(ShortcutAction.allCases.filter { $0.category == category }) { action in
                        LabeledContent(LocalizedStringKey(action.title)) {
                            ShortcutRecorder(shortcut: shortcuts[action]) { value in
                                shortcuts.assign(value, to: action)
                            }
                            .frame(width: 118, height: 28)
                        }
                    }
                }
            }
            Section {
                HStack {
                    Button("기본 단축키 복원", systemImage: "arrow.counterclockwise") {
                        shortcuts.reset()
                    }
                    Spacer()
                    if !shortcuts.message.isEmpty {
                        Text(shortcuts.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct DatabaseSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmsReset = false

    private var databasePath: String {
        (try? AppPaths().database.path) ?? "경로를 확인할 수 없습니다."
    }

    var body: some View {
        Form {
            Section("DB 상태") {
                LabeledContent("작업", value: "\(model.databaseStatistics.jobCount)개")
                LabeledContent("STT 문장", value: "\(model.databaseStatistics.transcriptCount)개")
                LabeledContent("번역 문장", value: "\(model.databaseStatistics.translationCount)개")
                LabeledContent("사용 용량", value: formattedBytes(model.databaseSizeInBytes))
                LabeledContent("저장 위치") {
                    Text(databasePath)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
            }
            Section("관리") {
                HStack {
                    Button("Finder에서 보기", systemImage: "folder") { model.revealDatabase() }
                    Button("DB 최적화", systemImage: "sparkles") { model.optimizeDatabase() }
                        .disabled(!model.canMutateStorage || model.settingsIsBusy)
                    Spacer()
                    Button("모든 DB 기록 삭제", systemImage: "trash", role: .destructive) {
                        confirmsReset = true
                    }
                    .disabled(!model.canMutateStorage || model.settingsIsBusy)
                }
                Text("최적화는 WAL 체크포인트, VACUUM, SQLite 최적화를 순서대로 실행합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            SettingsMessageView()
        }
        .formStyle(.grouped)
        .padding()
        .confirmationDialog("모든 DB 기록을 삭제할까요?", isPresented: $confirmsReset) {
            Button("작업·STT·번역 기록 삭제", role: .destructive) { model.deleteAllDatabaseData() }
        } message: {
            Text("모델 파일과 원본 영상은 삭제되지 않지만 DB 기록은 복구할 수 없습니다.")
        }
    }
}

private struct EmbeddedAPIServerSettingsSections: View {
    @Bindable var server: EmbeddedAPIServer
    @State private var copiedMessage = ""
    @State private var confirmsKeyRotation = false
    @State private var confirmsKeyRevocation = false

    var body: some View {
        Group {
            Section("외부용 STTLMMServer") {
                HStack(spacing: 12) {
                    Label(server.statusText, systemImage: statusSymbol)
                        .foregroundStyle(statusColor)
                    Spacer()
                    Toggle("서버 사용", isOn: $server.isEnabled)
                        .toggleStyle(.switch)
                        .onChange(of: server.isEnabled) { _, enabled in
                            Task {
                                if enabled { await server.start() }
                                else { server.stop() }
                            }
                        }
                }
                LabeledContent("기본 API 주소") {
                    HStack(spacing: 8) {
                        Text(server.endpoint)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                        copyButton(server.endpoint, label: "기본 주소 복사")
                    }
                }
                HStack(spacing: 8) {
                    TextField("포트", value: $server.port, format: .number)
                        .frame(width: 100)
                    Button("포트 적용 및 재시작", systemImage: "arrow.trianglehead.2.clockwise.rotate.90") {
                        Task { await server.apply() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!server.isEnabled || server.state == .starting)
                    Button("중지", systemImage: "stop.fill") { server.stop(); server.isEnabled = false }
                        .disabled(server.state == .stopped)
                }
                if case .failed(let message) = server.state {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
                Text("같은 네트워크의 Windows·Linux·macOS 기기에서 이 주소를 STTLMMServer로 등록할 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("API URI") {
                ForEach(EmbeddedAPIServer.apiEndpoints) { endpoint in
                    LabeledContent {
                        HStack(spacing: 8) {
                            Text(server.uri(for: endpoint.path))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(1)
                            copyButton(server.uri(for: endpoint.path), label: "\(endpoint.title) URI 복사")
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(endpoint.title)
                            Text(endpoint.method)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !copiedMessage.isEmpty {
                    Label(copiedMessage, systemImage: "checkmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("외부 접속 API 키") {
                SecureField("비워 두면 인증 없이 연결", text: $server.apiKey)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 8) {
                    Button(server.apiKey.isEmpty ? "새 키 발급" : "키 재발급", systemImage: "key.fill") {
                        if server.apiKey.isEmpty { issueAndCopyKey() }
                        else { confirmsKeyRotation = true }
                    }
                    Button("키 복사", systemImage: "doc.on.doc") { copy(server.apiKey, message: "API 키를 복사했습니다.") }
                        .disabled(server.apiKey.isEmpty)
                    Button("키 폐기", systemImage: "trash", role: .destructive) { confirmsKeyRevocation = true }
                        .disabled(server.apiKey.isEmpty)
                    Spacer()
                    Label(server.apiKey.isEmpty ? "인증 없음" : "Bearer 인증 사용", systemImage: server.apiKey.isEmpty ? "lock.open" : "lock.fill")
                        .foregroundStyle(server.apiKey.isEmpty ? .orange : .green)
                }
                Text(server.apiKey.isEmpty
                     ? "현재 키 없이 접속할 수 있습니다. 외부 제공 시 API 키 발급을 권장합니다."
                     : "키는 macOS Keychain에 저장됩니다. 클라이언트는 Authorization: Bearer <API 키> 헤더를 보내야 하며, 재발급하면 기존 키는 즉시 사용할 수 없습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("요청 모니터링") {
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                    GridRow {
                        monitorValue("처리 중", value: server.activeRequests, color: .blue)
                        monitorValue("STT", value: server.activeSTTRequests, color: .purple)
                        monitorValue("번역", value: server.activeTranslationRequests, color: .indigo)
                    }
                    GridRow {
                        monitorValue("성공", value: server.successfulRequests, color: .green)
                        monitorValue("실패", value: server.failedRequests, color: .red)
                        monitorValue("인증 거부", value: server.unauthorizedRequests, color: .orange)
                    }
                }
                if let startedAt = server.startedAt {
                    LabeledContent("서버 시작", value: startedAt.formatted(date: .abbreviated, time: .standard))
                }
                if let lastError = server.lastError {
                    LabeledContent("최근 오류") {
                        Text(lastError).foregroundStyle(.orange).textSelection(.enabled)
                    }
                }
                if server.recentRequests.isEmpty {
                    ContentUnavailableView("요청 기록 없음", systemImage: "waveform.path.ecg", description: Text("외부 요청이 들어오면 최근 처리 상태가 표시됩니다."))
                } else {
                    ForEach(server.recentRequests.prefix(10)) { request in
                        HStack(spacing: 8) {
                            Text(request.method).font(.caption2.monospaced()).foregroundStyle(.secondary).frame(width: 34, alignment: .leading)
                            Text(request.path).font(.caption.monospaced()).lineLimit(1)
                            Spacer()
                            if let status = request.statusCode {
                                Text("\(status)").font(.caption.monospaced()).foregroundStyle(status < 400 ? .green : .red)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                            if let duration = request.duration {
                                Text(duration.formatted(.number.precision(.fractionLength(2))) + "초")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                HStack {
                    Text("누적 요청 \(server.totalRequests)건").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    Button("모니터링 초기화", systemImage: "arrow.counterclockwise") { server.clearMonitoring() }
                        .disabled(server.totalRequests == 0 && server.lastError == nil)
                }
            }
        }
        .confirmationDialog("새 API 키를 발급할까요?", isPresented: $confirmsKeyRotation) {
            Button("기존 키 폐기 후 재발급", role: .destructive) { issueAndCopyKey() }
            Button("취소", role: .cancel) { }
        } message: {
            Text("기존 키를 사용하는 외부 클라이언트는 즉시 인증에 실패합니다. 새 키가 자동으로 클립보드에 복사됩니다.")
        }
        .confirmationDialog("API 키를 폐기할까요?", isPresented: $confirmsKeyRevocation) {
            Button("키 폐기", role: .destructive) { server.revokeAPIKey() }
            Button("취소", role: .cancel) { }
        } message: {
            Text("키를 폐기하면 서버는 인증 없이 접속 가능한 상태가 됩니다. 필요하지 않다면 서버도 함께 중지하세요.")
        }
    }

    private var statusSymbol: String {
        switch server.state {
        case .running: "checkmark.circle.fill"
        case .starting: "clock.arrow.circlepath"
        case .failed: "exclamationmark.triangle.fill"
        case .stopped: "stop.circle"
        }
    }

    private var statusColor: Color {
        switch server.state {
        case .running: .green
        case .starting: .blue
        case .failed: .red
        case .stopped: .secondary
        }
    }

    private func copyButton(_ value: String, label: String) -> some View {
        Button(label, systemImage: "doc.on.doc") { copy(value, message: "URI를 복사했습니다.") }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(label)
    }

    private func copy(_ value: String, message: String) {
        guard !value.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedMessage = message
    }

    private func issueAndCopyKey() {
        copy(server.issueAPIKey(), message: "새 API 키를 발급하고 복사했습니다.")
    }

    private func monitorValue(_ title: String, value: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text("\(value)").font(.title3.weight(.semibold)).foregroundStyle(color).monospacedDigit()
        }
        .frame(minWidth: 88, alignment: .leading)
    }
}

private struct ServerSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var remotePool = RemoteWorkerPool.shared
    @State private var embeddedServer = EmbeddedAPIServer.shared
    @State private var workerName = ""
    @State private var workerAddress = ""
    @State private var workerToken = ""
    @State private var workerMessage = ""
    @State private var defaultServerKey = ""
    @State private var keyMessage = ""
    @State private var workerUsesAuthentication = true
    @State private var workerToRemove: RemoteWorkerConfiguration?
    @State private var isAddingWorker = false
    @State private var confirmsClearingServerKey = false
    @State private var bulkWorkerAddresses = ""
    @State private var bulkWorkerMessage = ""
    @State private var bulkUsesAuthentication = false
    @FocusState private var workerAddressIsFocused: Bool

    var body: some View {
        Form {
            StreamingServerSettingsSection()
            EmbeddedAPIServerSettingsSections(server: embeddedServer)
            Section("내장 LLM 서버") {
                HStack {
                    Circle()
                        .fill(model.serviceIsAvailable ? Color.green : (model.isRestartingService ? Color.orange : Color.red))
                        .frame(width: 10, height: 10)
                    Text(model.serviceMessage)
                    Spacer()
                    if model.isRestartingService { ProgressView().controlSize(.small) }
                }
                if let status = model.serviceStatus {
                    LabeledContent("프로세스 ID", value: "\(status.processIdentifier)")
                    LabeledContent("실행 중 작업", value: "\(status.activeJobCount)개")
                    LabeledContent("시작 시간", value: status.startedAt.formatted(date: .abbreviated, time: .standard))
                    LabeledContent("버전", value: status.version)
                }
            }
            Section("서버 제어") {
                HStack {
                    Button("상태 확인", systemImage: "arrow.clockwise") { model.refreshServiceStatus() }
                    Button("서버 다시 시작", systemImage: "restart", role: .destructive) { model.restartService() }
                        .disabled(model.isRestartingService)
                }
                Text("재시작 중인 STT·번역 작업은 DB의 마지막 저장 지점부터 자동으로 이어집니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("원격 서버 API 키") {
                SecureField("STTLMMServer 공통 API 키", text: $defaultServerKey)
                    .onSubmit { saveDefaultServerKey() }
                HStack {
                    Button("키 저장", systemImage: "key") { saveDefaultServerKey() }
                        .disabled(defaultServerKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("저장된 키 삭제", systemImage: "trash", role: .destructive) {
                        confirmsClearingServerKey = true
                    }
                    .disabled(!remotePool.hasDefaultAuthenticationToken)
                    Spacer()
                    Label(
                        remotePool.hasDefaultAuthenticationToken ? "Keychain에 저장됨" : "저장된 키 없음",
                        systemImage: remotePool.hasDefaultAuthenticationToken ? "checkmark.circle.fill" : "circle"
                    )
                    .foregroundStyle(remotePool.hasDefaultAuthenticationToken ? .green : .secondary)
                }
                if !keyMessage.isEmpty {
                    Text(keyMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("키는 macOS Keychain에 안전하게 저장되며, 별도 키를 입력하지 않은 모든 원격 서버에 자동 적용됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("STTLMMServer 추가") {
                VStack(alignment: .leading, spacing: 12) {
                    Label("설치 없이 서버 연결", systemImage: "network")
                        .font(.callout.weight(.semibold))
                    Text("Windows·Linux·macOS에서 이미 실행 중인 STTLMMServer 주소만 입력하세요. VAutoLang Worker나 추가 프로그램을 설치할 필요가 없습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if remotePool.workers.isEmpty {
                    ContentUnavailableView(
                        "추가 서버 없음",
                        systemImage: "server.rack",
                        description: Text("실행 중인 STTLMMServer의 IP 주소나 도메인을 아래에 입력하세요.")
                    )
                } else {
                    ForEach(remotePool.workers) { worker in
                        HStack(spacing: 12) {
                            workerStatusIcon(remotePool.states[worker.id] ?? .unchecked)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(worker.name.isEmpty ? worker.baseURL.host() ?? "Worker" : worker.name)
                                    .font(.callout.weight(.semibold))
                                Text(worker.baseURL.absoluteString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Label(worker.usesAuthentication ? "API 키 인증" : "키 없이 연결", systemImage: worker.usesAuthentication ? "key" : "key.slash")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                workerStatusText(remotePool.states[worker.id] ?? .unchecked)
                            }
                            Spacer()
                            Toggle("사용", isOn: Binding(
                                get: { worker.isEnabled },
                                set: { remotePool.setEnabled($0, for: worker.id) }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                            Button("상태 확인", systemImage: "arrow.clockwise") {
                                Task { await remotePool.refresh(worker.id) }
                            }
                            .labelStyle(.iconOnly)
                            .disabled(!worker.isEnabled || remotePool.states[worker.id] == .checking)
                            Button("서버 제거", systemImage: "trash", role: .destructive) {
                                workerToRemove = worker
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                    LabeledContent("사용 가능한 추가 용량") {
                        Text("STT \(remotePool.totalSTTSlots)개 · 번역 \(remotePool.totalTranslationSlots)개")
                            .monospacedDigit()
                    }
                }

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("이름")
                        TextField("예: 작업실 STTLMM GPU", text: $workerName)
                    }
                    GridRow {
                        Text("서버 IP 또는 주소")
                        TextField("예: 192.168.0.20", text: $workerAddress)
                            .focused($workerAddressIsFocused)
                            .onSubmit { connectAndAddRemoteWorker() }
                    }
                    GridRow {
                        Text("인증")
                        Toggle("API 키 사용", isOn: $workerUsesAuthentication)
                    }
                    GridRow {
                        Text("개별 키 (선택)")
                        SecureField("공통 키와 다른 경우에만 입력", text: $workerToken)
                            .onSubmit { connectAndAddRemoteWorker() }
                            .disabled(!workerUsesAuthentication)
                    }
                }
                HStack {
                    Button("연결 후 추가", systemImage: "link.badge.plus") { connectAndAddRemoteWorker() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(workerAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingWorker)
                    if isAddingWorker { ProgressView().controlSize(.small) }
                    Button("전체 상태 확인", systemImage: "arrow.clockwise") {
                        Task { await remotePool.refreshAll() }
                    }
                    .disabled(remotePool.workers.isEmpty || isAddingWorker)
                    Spacer()
                }
                if !workerMessage.isEmpty {
                    Text(workerMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("IP만 입력하면 http와 기본 포트 8848을 자동 적용합니다. API 키 사용을 끄면 인증 헤더 없이 연결하며, 켜면 개별 키 또는 위의 공통 키를 사용합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("여러 대 한 번에 등록") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("한 줄에 하나씩 주소를 넣으세요. `이름=주소` 형식으로 이름을 함께 지정할 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $bulkWorkerAddresses)
                        .font(.body.monospaced())
                        .frame(minHeight: 88)
                        .overlay(alignment: .topLeading) {
                            if bulkWorkerAddresses.isEmpty {
                                Text("10.0.1.19\n작업실 GPU=10.0.1.32:8848\nhttp://mac-studio.local:8848")
                                    .font(.body.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, 8)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                        }
                        .border(.separator)
                    HStack(spacing: 8) {
                        Toggle("API 키 사용", isOn: $bulkUsesAuthentication)
                        Spacer()
                        Button("\(bulkAddressCount)대 연결 후 추가", systemImage: "square.stack.3d.up.badge.a") {
                            connectAndAddRemoteWorkersInBulk()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(bulkAddressCount == 0 || isAddingWorker)
                        if isAddingWorker { ProgressView().controlSize(.small) }
                    }
                    if !bulkWorkerMessage.isEmpty {
                        Text(bulkWorkerMessage)
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                    Text("각 주소를 차례로 연결해 보고, 실패한 주소만 사유와 함께 남깁니다. 공통 키를 저장해 두었다면 키 없이도 인증됩니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            SettingsMessageView()
        }
        .formStyle(.grouped)
        .padding()
        .task {
            await remotePool.refreshAll()
        }
        .confirmationDialog(
            "이 추가 서버를 목록에서 제거할까요?",
            isPresented: Binding(get: { workerToRemove != nil }, set: { if !$0 { workerToRemove = nil } }),
            presenting: workerToRemove
        ) { worker in
            Button("‘\(worker.name)’ 제거", role: .destructive) {
                remotePool.remove(worker.id)
                workerToRemove = nil
            }
            Button("취소", role: .cancel) { workerToRemove = nil }
        } message: { _ in
            Text("원격 PC의 Worker와 저장된 결과는 삭제되지 않습니다.")
        }
        .confirmationDialog("Keychain에 저장된 원격 서버 키를 삭제할까요?", isPresented: $confirmsClearingServerKey) {
            Button("키 삭제", role: .destructive) { clearDefaultServerKey() }
            Button("취소", role: .cancel) { }
        } message: {
            Text("공통 키를 사용하는 서버는 다음 연결 확인 및 작업부터 인증에 실패할 수 있습니다.")
        }
    }

    private func saveDefaultServerKey() {
        do {
            try remotePool.saveDefaultAuthenticationToken(defaultServerKey)
            defaultServerKey = ""
            keyMessage = "원격 서버 공통 키를 Keychain에 저장했습니다."
        } catch {
            keyMessage = "키를 저장하지 못했습니다: \(error.localizedDescription)"
        }
    }

    private func clearDefaultServerKey() {
        do {
            try remotePool.clearDefaultAuthenticationToken()
            defaultServerKey = ""
            keyMessage = "저장된 원격 서버 공통 키를 삭제했습니다."
        } catch {
            keyMessage = "키를 삭제하지 못했습니다: \(error.localizedDescription)"
        }
    }

    /// 입력한 줄을 `(이름, 주소)`로 해석합니다. 빈 줄과 주석(#)은 건너뜁니다.
    private var bulkWorkerEntries: [(name: String, address: String)] {
        bulkWorkerAddresses.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            guard let separator = line.firstIndex(of: "="), !line.hasPrefix("http") else {
                return (name: "", address: line)
            }
            let name = line[line.startIndex..<separator].trimmingCharacters(in: .whitespaces)
            let address = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            return address.isEmpty ? nil : (name: name, address: address)
        }
    }

    private var bulkAddressCount: Int { bulkWorkerEntries.count }

    /// 여러 서버를 차례로 연결 확인하며 등록합니다. 하나가 실패해도 나머지는 계속 진행합니다.
    private func connectAndAddRemoteWorkersInBulk() {
        let entries = bulkWorkerEntries
        guard !isAddingWorker, !entries.isEmpty else { return }
        isAddingWorker = true
        bulkWorkerMessage = String(localized: "\(entries.count)대를 차례로 확인하는 중…")
        Task {
            defer { isAddingWorker = false }
            var added: [String] = []
            var failed: [String] = []
            var remaining: [String] = []
            for entry in entries {
                do {
                    let status = try await remotePool.connectAndAdd(
                        name: entry.name,
                        address: entry.address,
                        token: "",
                        usesAuthentication: bulkUsesAuthentication
                    )
                    added.append("\(status.name) · STT \(status.capabilities.sttSlots) · 번역 \(status.capabilities.translationSlots)")
                } catch {
                    failed.append("\(entry.address): \(error.localizedDescription)")
                    // 실패한 줄만 남겨 두어 고쳐서 다시 시도할 수 있게 합니다.
                    remaining.append(entry.name.isEmpty ? entry.address : "\(entry.name)=\(entry.address)")
                }
            }
            bulkWorkerAddresses = remaining.joined(separator: "\n")
            var lines: [String] = []
            if !added.isEmpty { lines.append(String(localized: "추가 \(added.count)대: ") + added.joined(separator: ", ")) }
            if !failed.isEmpty { lines.append(String(localized: "실패 \(failed.count)대: ") + failed.joined(separator: " / ")) }
            bulkWorkerMessage = lines.joined(separator: "\n")
        }
    }

    private func connectAndAddRemoteWorker() {
        guard !isAddingWorker, !workerAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isAddingWorker = true
        workerMessage = "STTLMMServer 연결을 확인하는 중…"
        Task {
            defer { isAddingWorker = false }
            do {
                let status = try await remotePool.connectAndAdd(
                    name: workerName,
                    address: workerAddress,
                    token: workerToken,
                    usesAuthentication: workerUsesAuthentication
                )
                workerName = ""
                workerAddress = ""
                workerToken = ""
                workerUsesAuthentication = true
                workerMessage = "연결 및 추가 완료 · \(status.name) · STT \(status.capabilities.sttSlots)개 · 번역 \(status.capabilities.translationSlots)개"
            } catch {
                workerMessage = "추가하지 못했습니다: \(error.localizedDescription)"
                workerAddressIsFocused = true
            }
        }
    }

    @ViewBuilder
    private func workerStatusIcon(_ state: RemoteWorkerConnectionState) -> some View {
        switch state {
        case .available:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .checking:
            ProgressView().controlSize(.small)
        case .unchecked:
            Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
        case .unavailable:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private func workerStatusText(_ state: RemoteWorkerConnectionState) -> some View {
        switch state {
        case .available(let status):
            Text("연결됨 · STT \(status.capabilities.sttSlots) · 번역 \(status.capabilities.translationSlots) · 실행 \(status.activeJobs)")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        case .checking:
            Text("연결 확인 중…").font(.caption).foregroundStyle(.secondary)
        case .unchecked:
            Text("상태를 확인하지 않음").font(.caption).foregroundStyle(.secondary)
        case .unavailable(let message):
            Text("연결 실패 · \(message)").font(.caption).foregroundStyle(.orange).lineLimit(2)
        }
    }
}

private struct ModelDeleteTarget: Identifiable {
    let kind: ManagedModelKind
    let modelID: String
    var id: String { "\(kind.rawValue):\(modelID)" }
}

private struct ModelFilesSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var runtime = ManagedRuntimeManager.shared
    @State private var deleteTarget: ModelDeleteTarget?
    @State private var demosaicModelName = "realesrgan"
    @State private var demosaicModelURL = ""
    @State private var showingManagedModels = false
    @State private var customWhisperID = ""
    @State private var customMLXID = ""

    var body: some View {
        @Bindable var model = model
        Form {
            Section("자체 모델 · 서버 (whisper.cpp GGML 9종 · llama.cpp GGUF 11종)") {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("설치된 GGML/GGUF 모델 \(runtime.installed.count)개")
                            .font(.callout.weight(.medium))
                            .monospacedDigit()
                        Text("Tiny~Large v3 Turbo, Qwen2.5/3, Gemma 2/3, Llama 3.2, Muse Glimmer 1.5 다운로드 및 로컬 .bin/.gguf 파일 직접 추가")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("자체 모델 · 서버 관리…", systemImage: "cpu") {
                        showingManagedModels = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            if FeatureVisibility.showDemosaicFeature {
                DisclosureGroup("고급 · 영상 복원 · 모자이크 제거 모델 (CoreML 3종 원클릭)") {
                    ForEach(VideoRestorationCatalog.coreMLPresets.filter { $0.downloadURL != nil }) { preset in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(preset.title) · \(preset.sizeDescription)")
                                    .font(.callout)
                                Text("\(preset.license) · \(preset.summary)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            demosaicStatus(preset.id)
                            if let url = preset.downloadURL {
                                Button("다운로드", systemImage: "square.and.arrow.down") {
                                    model.downloadDemosaicModel(name: preset.id, sourceURL: url)
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    Divider()
                    Picker("직접 URL 모델 이름", selection: $demosaicModelName) {
                        Text("lama").tag("lama")
                        Text("realesrgan").tag("realesrgan")
                        Text("gfpgan").tag("gfpgan")
                        Text("codeformer").tag("codeformer")
                    }
                    TextField("Core ML 모델 URL (.zip 권장)", text: $demosaicModelURL)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Button("URL에서 다운로드", systemImage: "square.and.arrow.down") {
                            if let url = URL(string: demosaicModelURL.trimmingCharacters(in: .whitespaces)) {
                                model.downloadDemosaicModel(name: demosaicModelName, sourceURL: url)
                            }
                        }
                        .disabled(URL(string: demosaicModelURL.trimmingCharacters(in: .whitespaces)) == nil)
                        Spacer()
                        demosaicStatus(demosaicModelName)
                    }
                    Text("Models/Demosaic/<이름>.mlpackage 로 저장되며 .zip은 격리 폴더에서 안전하게 자동 추출됩니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Section("WhisperKit STT 모델 (\(model.models.count)종)") {
                ForEach(model.models, id: \.self) { modelID in
                    modelRow(kind: .stt, modelID: modelID)
                }
                HStack(spacing: 8) {
                    TextField("사용자 정의 WhisperKit 모델 ID 추가", text: $customWhisperID)
                        .textFieldStyle(.roundedBorder)
                    Button("추가") {
                        model.addCustomWhisperKitModel(customWhisperID)
                        customWhisperID = ""
                    }
                    .disabled(customWhisperID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Section("음성 합성 모델") {
                modelRow(kind: .tts, modelID: "qwen3-tts-0.6b")
            }
            Section("MLX 번역 LLM (\(model.mlxTranslationModels.count)종)") {
                Picker("사용할 MLX 번역 모델", selection: $model.translationModel) {
                    ForEach(model.mlxTranslationModels, id: \.self) { modelID in
                        Text(translationModelName(modelID)).tag(modelID)
                    }
                }
                ForEach(model.mlxTranslationModels, id: \.self) { modelID in
                    modelRow(kind: .translation, modelID: modelID)
                }
                HStack(spacing: 8) {
                    TextField("Hugging Face MLX 모델 ID 추가 (예: mlx-community/...)", text: $customMLXID)
                        .textFieldStyle(.roundedBorder)
                    Button("추가") {
                        model.addCustomMLXModel(customMLXID)
                        customMLXID = ""
                    }
                    .disabled(customMLXID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                LabeledContent("Apple Foundation Models / 전용 번역", value: "macOS에서 관리")
                Text("Apple Intelligence와 Apple 전용 번역 언어 팩은 macOS 시스템에서 관리하며 엔진 설정 탭에서 준비할 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button("상태 새로 고침", systemImage: "arrow.clockwise") { model.refreshModelManager() }
                    Button("모델 폴더 열기", systemImage: "folder") { model.revealModelsFolder() }
                }
                Text("다운로드 파일은 Application Support/VideoLingo/Models에 저장되며 앱 재실행 후에도 유지됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            SettingsMessageView()
        }
        .formStyle(.grouped)
        .padding()
        .sheet(isPresented: $showingManagedModels) {
            ManagedRuntimeModelsSheet()
                .environment(model)
        }
        .confirmationDialog(
            "모델 파일을 삭제할까요?",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            presenting: deleteTarget
        ) { target in
            Button("\(target.modelID) 삭제", role: .destructive) {
                model.deleteModel(kind: target.kind, modelID: target.modelID)
            }
        } message: { target in
            Text("다음 사용 시 \(target.modelID) 모델을 다시 다운로드해야 합니다.")
        }
    }

    @ViewBuilder
    private func demosaicStatus(_ name: String) -> some View {
        if let record = model.managedModel(kind: .demosaic, modelID: name) {
            switch record.state {
            case .downloading:
                Text("다운로드 중 \(Int((record.progress * 100).rounded()))%")
                    .font(.caption).foregroundStyle(.secondary)
            case .downloaded:
                Label("설치됨", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
            case .failed:
                Label(record.error ?? "실패", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            case .notDownloaded:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func modelRow(kind: ManagedModelKind, modelID: String) -> some View {
        let record = model.managedModel(kind: kind, modelID: modelID)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(kind == .translation ? translationModelName(modelID) : sttModelName(modelID))
                    .font(.callout.weight(.medium))
                switch record?.state ?? .notDownloaded {
                case .notDownloaded:
                    Text("다운로드되지 않음").font(.caption).foregroundStyle(.secondary)
                case .downloading:
                    ProgressView(value: record?.progress ?? 0)
                    Text(record?.progress ?? 0, format: .percent.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit())
                case .downloaded:
                    Text("다운로드 완료 · \(formattedBytes(record?.sizeInBytes ?? 0))")
                        .font(.caption).foregroundStyle(.green)
                case .failed:
                    Text(record?.error ?? "다운로드 실패")
                        .font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
            Spacer()
            if record?.state == .downloaded {
                Button("삭제", role: .destructive) {
                    deleteTarget = ModelDeleteTarget(kind: kind, modelID: modelID)
                }
                .disabled(!model.canMutateStorage)
            } else if record?.state != .downloading {
                Button("다운로드") { model.downloadModel(kind: kind, modelID: modelID) }
                    .disabled(!model.serviceIsAvailable || !model.canMutateStorage)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct SettingsMessageView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if !model.settingsMessage.isEmpty {
            Section("최근 작업") {
                Text(model.settingsMessage)
                    .font(.caption)
                    .textSelection(.enabled)
            }
        }
    }
}

private func formattedBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func sttModelName(_ modelID: String) -> String {
    if let desc = ModelCatalog.whisperKitDescriptor(for: modelID) {
        return desc.pickerLabel
    }
    return modelID
}

/// 외부 LLM 서버 접속 정보를 입력받습니다. 좁은 사이드바에서도 잘리지 않도록 프리셋은 메뉴로 제공합니다.
struct ExternalServerFields: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CloudModelButton(translation: true)
            if !model.externalServerEndpoint.isEmpty {
                Text(model.externalServerModel).font(.caption.bold()).textSelection(.enabled)
                Text(model.externalServerEndpoint).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }
}

private func translationModelName(_ modelID: String) -> String {
    if modelID.hasPrefix(ProcessingOptions.managedLlamaModelPrefix) {
        let id = String(modelID.dropFirst(ProcessingOptions.managedLlamaModelPrefix.count))
        return "자체 llama.cpp · \(ManagedRuntimeModelCatalog.model(id)?.name ?? id)"
    }
    if let desc = ModelCatalog.mlxDescriptor(for: modelID) {
        return desc.pickerLabel
    }
    return switch modelID {
    case "apple-foundation-models": String(localized: "Apple Foundation Models (시스템)")
    case ProcessingOptions.appleTranslationModelID: String(localized: "Apple 전용 번역 · 기기 내 NMT")
    case ProcessingOptions.azureTranslationModelID: String(localized: "Azure Translator")
    case ProcessingOptions.localAPITranslationModelID: String(localized: "로컬 커스텀 번역 API")
    case ProcessingOptions.externalServerModelID: String(localized: "외부 LLM 서버 (OpenAI 호환)")
    default: modelID
    }
}


/// 감상·번역·편집 사이드바가 함께 쓰는 모드 전환 버튼.
/// 모드를 바꿔도 같은 자리, 같은 크기에 있어야 손이 헤매지 않는다.
struct PlayerModePicker: View {
    @Binding var selection: PlayerWorkspaceMode

    var body: some View {
        Picker("플레이어 모드", selection: $selection) {
            ForEach(PlayerWorkspaceMode.allCases) { mode in
                Label(mode.title, systemImage: mode.symbol).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.regular)
        .fixedSize()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 번역 사이드바의 "원어 → 번역 언어" 한 줄 설정. 시작 버튼 바로 위에 두어 시작 전에 확인하게 합니다.
private struct TranslationLanguageStrip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 6) {
            Menu {
                Picker("STT 원어", selection: $model.sourceLanguage) {
                    ForEach(model.sourceLanguages, id: \.self) { language in
                        Text(model.sourceLanguageName(language)).tag(language)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Text(model.sourceLanguage.isEmpty ? "원어 자동" : model.sourceLanguageName(model.sourceLanguage))
                    .lineLimit(1)
            }
            .help(model.sourceLanguage.isEmpty
                  ? "원어 자동 감지 중 · 초반에 음악·무음이 길면 직접 지정하는 것이 정확합니다"
                  : "\(model.sourceLanguageName(model.sourceLanguage))로 고정해 인식합니다. 바꾼 뒤 시작하면 기존 결과를 보존한 새 STT 작업으로 처리합니다")

            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Menu {
                ForEach(model.languages, id: \.self) { language in
                    Button {
                        model.toggleTargetLanguage(language)
                    } label: {
                        Label(language.uppercased(),
                              systemImage: model.targetLanguages.contains(language) ? "checkmark.circle.fill" : "circle")
                    }
                }
            } label: {
                Label(model.targetLanguages.map { $0.uppercased() }.joined(separator: ", "), systemImage: "globe")
                    .lineLimit(1)
            }
            .help("번역 언어 · 언어를 추가한 뒤 시작/재개하면 기존 STT로 추가 번역만 생성합니다")
        }
        .controlSize(.regular)
        .disabled(!model.canChangeSettings)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("원어와 번역 언어")
    }
}
