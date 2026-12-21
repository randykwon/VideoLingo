import SwiftUI
import VideoLingoCore

/// 5축 멀티모달 분석(영상 · 얼굴/참여자 · 배경 · 음성/BGM · 텍스트) → 맞춤 편집 제안 → 다중 테마 결과물 생성·비교·일괄 내보내기 스튜디오 시트입니다.
struct MultimodalThemeAgentSheetView: View {
    enum Step: String, CaseIterable, Identifiable {
        case analyze
        case suggestions
        case themes

        var id: String { rawValue }
        var title: String {
            switch self {
            case .analyze: "1. 5축 통합 분석"
            case .suggestions: "2. 맞춤 편집 제안"
            case .themes: "3. 다중 테마 생성"
            }
        }
    }

    @Environment(AppModel.self) private var appModel
    @Environment(\.dismiss) private var dismiss
    @Bindable var editor: VideoEditorModel

    @State private var step: Step = .analyze
    @State private var useVisionLLM = false
    @State private var selectedThemes: Set<CreativeEditTheme> = [.viralShorts, .varietyHighlight, .cinematicVlog]
    @State private var targetDuration: Double = 45
    @State private var focusParticipantID: UUID?
    @State private var autoMatchBGM = true
    @State private var respectOriginalBGM = true
    @State private var useLLMDirector = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label("멀티모달 편집 에이전트", systemImage: "wand.and.rays")
                    .font(.headline)
                Spacer()
                Picker("단계", selection: $step) {
                    ForEach(Step.allCases) { s in
                        Text(s.title).tag(s)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 420)
            }

            if editor.isRunningMultimodalAgent {
                HStack(spacing: 8) {
                    ProgressView(value: editor.multimodalAgentProgress)
                        .progressViewStyle(.linear)
                    Text(editor.multimodalAgentStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button("취소", role: .cancel) {
                        editor.cancelMultimodalAgent()
                    }
                    .controlSize(.mini)
                }
            }

            if let err = editor.multimodalAgentError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Divider()

            switch step {
            case .analyze:
                analyzeStepView
            case .suggestions:
                suggestionsStepView
            case .themes:
                themesStepView
            }

            Divider()

            HStack {
                if !editor.statusMessage.isEmpty {
                    Text(editor.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if editor.projectSnapshotBeforeThemeAgent != nil {
                    Button("원본 타임라인 복원", systemImage: "arrow.uturn.backward") {
                        editor.restoreBeforeThemeAgent()
                    }
                    .controlSize(.small)
                }
                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 840, height: 650)
    }

    // MARK: - 1단계: 5축 통합 분석 (영상 · 얼굴/참여자 · 배경 · 음성/BGM · 텍스트)

    private var analyzeStepView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                GroupBox {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("영상 · 얼굴/참여자 · 배경 · 음성/BGM · 텍스트 5축 통합 분석")
                                .font(.callout.weight(.semibold))
                            Text("한 번 분석하면 맞춤 편집 제안과 여러 테마(쇼츠·예능·시네마·요약·다큐·몽타주)의 결과물을 즉시 만들 수 있습니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("비전 LLM 배경 심층 분석", isOn: $useVisionLLM)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                        Button {
                            editor.runMultimodalAnalysis(appModel: appModel, useVisionLLM: useVisionLLM)
                        } label: {
                            Label(editor.multimodalReport == nil ? "5축 분석 시작" : "다시 분석", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(editor.isRunningMultimodalAgent || editor.project.clips.isEmpty)
                    }
                    .padding(6)
                }

                if let report = editor.multimodalReport {
                    HStack {
                        Label(report.headlineSummary, systemImage: "checkmark.seal.fill")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.green)
                        Spacer()
                        Button("2단계 제안 보기 →") { step = .suggestions }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button("3단계 다중 테마 생성 →") { step = .themes }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        // 1) 영상 축
                        axisCard(
                            title: "영상 · 샷 리듬",
                            symbol: "film.stack",
                            accent: .blue
                        ) {
                            metricRow("전체 길이", VideoEditorModel.formatTimestamp(report.video.totalDuration))
                            metricRow("샷 수 / 컷 빈도", "\(report.video.shotCount)샷 · 분당 \(String(format: "%.1f", report.video.cutsPerMinute))컷")
                            metricRow("평균 화면 품질", "\(Int((report.video.averageQuality * 100).rounded()))%")
                            metricRow("비전 엔진", report.video.visionBackendLabel)
                        }

                        // 2) 얼굴 · 참여자 축
                        axisCard(
                            title: "얼굴 · 참여자 분석",
                            symbol: "person.2.fill",
                            accent: .purple
                        ) {
                            metricRow("참여자 구성", "\(report.participants.composition.title) (\(report.participants.uniqueCount)명)")
                            metricRow("인물 등장 비율", "\(Int((report.participants.facePresenceRatio * 100).rounded()))%")
                            if let lead = report.participants.leadParticipant {
                                metricRow("주인공(최다 등장)", "\(lead.name) (\(Int((lead.appearanceRatio * 100).rounded()))%)")
                            }
                            if !report.participants.multiPersonRanges.isEmpty {
                                metricRow("다인 인터랙션", "\(report.participants.multiPersonRanges.count)구간 감지")
                            }
                            if !report.participants.usedDeepFaceScan {
                                Text("팁: 인물 탭에서 얼굴 스캔을 실행하면 참여자별 정밀 비중과 초점 선택이 활성화됩니다.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        // 3) 영상 배경 · 조명 축
                        axisCard(
                            title: "영상 배경 · 조명 환경",
                            symbol: "photo.on.rectangle.angled",
                            accent: .teal
                        ) {
                            metricRow("주 배경 유형", report.background.primaryCategory.title)
                            metricRow("조명 분위기", report.background.lightingMood.title)
                            metricRow("배경 다양성", "\(Int((report.background.varietyScore * 100).rounded()))%")
                            if !report.background.topSceneTags.isEmpty {
                                Text("배경 태그: \(report.background.topSceneTags.joined(separator: ", "))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }

                        // 4) 음성 · 배경음악(BGM) 축
                        axisCard(
                            title: "음성 · 배경음악 (BGM)",
                            symbol: "waveform.circle.fill",
                            accent: .orange
                        ) {
                            metricRow("무음 비율", "\(Int((report.audio.silenceRatio * 100).rounded()))% (\(report.audio.silenceCount)구간)")
                            metricRow("원본 오디오 구성", report.audio.originalMixType.title)
                            metricRow("권장 BGM 무드", report.audio.recommendedBGMMood.title)
                            metricRow("BGM 뱅크 매칭", report.audio.matchedBGMBankName ?? "등록된 BGM \(report.audio.availableBGMBankCount)개")
                        }
                    }

                    // 5) 텍스트 · 훅 문장 축 (전체 너비)
                    axisCard(
                        title: "텍스트 · 대사 · 훅(Hook) 분석",
                        symbol: "text.quote",
                        accent: .indigo
                    ) {
                        HStack(spacing: 16) {
                            metricRow("추정 장르", report.text.inferredGenre)
                            metricRow("자막 큐", "\(report.text.cueCount)개")
                            metricRow("발화 속도", "\(Int(report.text.wordsPerMinute.rounded())) WPM")
                        }
                        if let count = report.text.screenTextCount {
                            DisclosureGroup("화면 글자 OCR · \(count)건") {
                                if count == 0 { Text("인식된 글자가 없습니다.") }
                                ForEach(report.text.screenTextHints ?? [], id: \.self) { hint in
                                    Text(hint).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                if count > (report.text.screenTextHints ?? []).count {
                                    Text("대표 문구만 표시합니다. 장면 분석의 ‘글자’ 필터에서 전체 결과를 확인하세요.")
                                        .foregroundStyle(.secondary)
                                }
                            }.font(.caption)
                        }
                        if !report.text.topKeywords.isEmpty {
                            Text("핵심 키워드: \(report.text.topKeywords.joined(separator: " · "))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !report.text.hookCandidates.isEmpty {
                            Divider()
                            Text("대표 훅(Hook) 문장 후보")
                                .font(.caption.weight(.semibold))
                            ForEach(report.text.hookCandidates.prefix(3)) { hook in
                                HStack {
                                    Text(StorySourceTimeRangeSpec.formatTimecode(hook.start))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Text("“\(hook.text)”")
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                    Button("이동") { editor.seek(to: hook.start) }
                                        .controlSize(.mini)
                                }
                            }
                        } else if !report.text.hasTranscript {
                            Text("자막이 아직 없습니다. 클립 STT로 자막을 생성하면 훅 문장과 대사 기반 테마 선별 정확도가 크게 높아집니다.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "아직 통합 분석 전입니다",
                        systemImage: "wand.and.rays",
                        description: Text("상단의 ‘5축 분석 시작’ 버튼을 누르면 영상·얼굴/참여자·배경·음성/BGM·텍스트를 종합 진단합니다.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 340)
                }
            }
        }
    }

    // MARK: - 2단계: 분석 기반 맞춤 편집 제안

    private var suggestionsStepView: some View {
        VStack(alignment: .leading, spacing: 10) {
            if editor.multimodalSuggestions.isEmpty {
                ContentUnavailableView(
                    "맞춤 편집 제안이 없습니다",
                    systemImage: "lightbulb",
                    description: Text("먼저 1단계에서 5축 통합 분석을 실행하면 분석 근거와 함께 맞춤 제안을 도출합니다.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    Text("분석 근거 기반 맞춤 편집 제안 (\(editor.multimodalSuggestions.count)건)")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    let selectedCount = editor.multimodalSuggestions.filter(\.isSelected).count
                    Button {
                        editor.applySelectedMultimodalSuggestions(appModel: appModel)
                    } label: {
                        Label("선택 제안 \(selectedCount)건 일괄 적용", systemImage: "checkmark.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(selectedCount == 0 || editor.isRunningMultimodalAgent)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(editor.multimodalSuggestions) { item in
                            GroupBox {
                                HStack(alignment: .top, spacing: 10) {
                                    Toggle("", isOn: Binding(
                                        get: { item.isSelected },
                                        set: { _ in editor.toggleMultimodalSuggestionSelection(id: item.id) }
                                    ))
                                    .toggleStyle(.checkbox)
                                    .labelsHidden()
                                    .padding(.top, 2)

                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Label(item.category.title, systemImage: item.category.symbol)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                            Text(item.impactBadge)
                                                .font(.caption2.weight(.medium))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.quaternary, in: Capsule())
                                        }
                                        Text(item.title)
                                            .font(.callout.weight(.semibold))
                                        Text(item.rationale)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    Button("바로 적용") {
                                        editor.applyMultimodalSuggestion(item, appModel: appModel)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(editor.isRunningMultimodalAgent)
                                }
                                .padding(4)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 3단계: 다중 테마 결과물 일괄 생성 · 비교 · 내보내기

    private var themesStepView: some View {
        VStack(alignment: .leading, spacing: 10) {
            GroupBox("생성할 테마 선택 및 옵션") {
                VStack(alignment: .leading, spacing: 8) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), spacing: 6)], spacing: 6) {
                        ForEach(CreativeEditTheme.allCases) { theme in
                            let isOn = selectedThemes.contains(theme)
                            Button {
                                if isOn { selectedThemes.remove(theme) } else { selectedThemes.insert(theme) }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: isOn ? "checkmark.circle.fill" : theme.symbol)
                                        .foregroundStyle(isOn ? Color.accentColor : .secondary)
                                    Text(theme.title)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(
                                    isOn ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    HStack(spacing: 14) {
                        HStack(spacing: 6) {
                            Text("목표 길이 \(Int(targetDuration))초")
                                .font(.caption.monospacedDigit())
                            Slider(value: $targetDuration, in: 15...180, step: 5)
                                .frame(width: 120)
                                .controlSize(.mini)
                        }

                        if let people = editor.multimodalReport?.participants.participants, !people.isEmpty {
                            Picker("초점 참여자", selection: $focusParticipantID) {
                                Text("전체 참여자(자동)").tag(UUID?.none)
                                ForEach(people) { person in
                                    Text("\(person.name) (\(Int((person.appearanceRatio * 100).rounded()))%)")
                                        .tag(UUID?.some(person.id))
                                }
                            }
                            .controlSize(.small)
                            .frame(width: 190)
                        }

                        Toggle("BGM 자동 매칭", isOn: $autoMatchBGM)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                        Toggle("AI 디렉터 선별", isOn: $useLLMDirector)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)

                        Spacer()

                        Button {
                            let ordered = CreativeEditTheme.allCases.filter { selectedThemes.contains($0) }
                            let opts = ThemedGenerationOptions(
                                selectedThemes: ordered,
                                targetDuration: targetDuration,
                                focusParticipantID: focusParticipantID,
                                autoMatchBGM: autoMatchBGM,
                                respectOriginalBGM: respectOriginalBGM,
                                useLLMDirector: useLLMDirector
                            )
                            editor.generateMultimodalThemedVariants(options: opts, appModel: appModel)
                        } label: {
                            Label("선택 \(selectedThemes.count)개 테마 생성", systemImage: "wand.and.stars")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(editor.isRunningMultimodalAgent || selectedThemes.isEmpty || editor.multimodalReport == nil)
                    }
                }
                .padding(4)
            }

            if editor.themedEditVariants.isEmpty {
                ContentUnavailableView(
                    editor.multimodalReport == nil ? "먼저 1단계 분석을 실행하세요" : "생성된 테마 결과물이 없습니다",
                    systemImage: "square.grid.2x2",
                    description: Text("원하는 테마를 여러 개 선택하고 ‘선택 테마 생성’을 누르면 한 번에 비교 가능한 결과물을 만들어 드립니다.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack {
                    Text("생성된 테마 결과물 (\(editor.themedEditVariants.count)종) — 클릭해 타임라인에서 바로 비교")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Button {
                        editor.batchExportThemedVariants(editor.themedEditVariants)
                    } label: {
                        Label("전체 \(editor.themedEditVariants.count)종 MP4 일괄 내보내기…", systemImage: "square.and.arrow.up.on.square")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(editor.isRunningMultimodalAgent)
                }

                ScrollView {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        ForEach(editor.themedEditVariants) { variant in
                            let isActive = editor.activeThemedVariantID == variant.id
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label(variant.title, systemImage: variant.theme.symbol)
                                        .font(.callout.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(VideoEditorModel.formatTimestamp(variant.estimatedDuration))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }

                                Text(variant.rationale)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)

                                // 적용 효과 배지
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 4) {
                                        ForEach(variant.badges, id: \.self) { badge in
                                            Text(badge)
                                                .font(.caption2)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.quaternary, in: Capsule())
                                        }
                                    }
                                }

                                HStack(spacing: 6) {
                                    Button {
                                        editor.applyThemedVariant(variant)
                                    } label: {
                                        Label(isActive ? "타임라인 적용됨" : "타임라인 적용", systemImage: isActive ? "checkmark.circle.fill" : "play.rectangle.fill")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(isActive ? .green : Color.accentColor)
                                    .controlSize(.small)

                                    Spacer()

                                    Button("MP4 저장…") {
                                        editor.batchExportThemedVariants([variant])
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(editor.isRunningMultimodalAgent)
                                }
                            }
                            .padding(12)
                            .background(
                                isActive ? Color.green.opacity(0.10) : Color.secondary.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isActive ? Color.green.opacity(0.5) : Color.clear, lineWidth: 1.5)
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helper Views

    private func axisCard<Content: View>(
        title: String,
        symbol: String,
        accent: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
    }
}
