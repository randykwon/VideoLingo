import AppKit
import SwiftUI
import VideoLingoCore

/// 1단계(CoreML 전용 얼굴 모델 설치·관리) + 2단계(오픈웨이트 VLM 경계선 인물 검증 & 자연어 영상 검색) 통합 시트입니다.
struct FaceModelAndVLMSheetView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case faceModelAndVerify
        case videoSearch

        var id: String { rawValue }
        var title: String {
            switch self {
            case .faceModelAndVerify: "얼굴 모델 · VLM 검증"
            case .videoSearch: "자연어 영상 검색"
            }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var faceManager = FaceModelManager.shared
    @State private var selectedTab: Tab

    private var editor: VideoEditorModel { model.editor }

    init(initialTab: Tab = .faceModelAndVerify) {
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("고정밀 얼굴 모델 · VLM 영상 검색", systemImage: "brain.head.profile")
                    .font(.headline)
                Spacer()
                Picker("모드", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 280)
            }

            Divider()

            switch selectedTab {
            case .faceModelAndVerify:
                faceModelAndVerifyTab
            case .videoSearch:
                videoSearchTab
            }

            Divider()

            HStack {
                Label(faceManager.activeBackendSummary, systemImage: faceManager.hasInstalledCoreMLModel ? "checkmark.seal.fill" : "cpu")
                    .font(.caption)
                    .foregroundStyle(faceManager.hasInstalledCoreMLModel ? .green : .secondary)
                Spacer()
                Button("닫기") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 680, height: 640)
        .onAppear {
            faceManager.refreshInstalledModels()
        }
    }

    // MARK: - 탭 1: CoreML 얼굴 모델 + VLM 경계선 인물 검증

    private var faceModelAndVerifyTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                coreMLModelSection
                Divider()
                vlmConnectionSection
                Divider()
                vlmVerificationSection
            }
            .padding(.trailing, 4)
        }
    }

    private var coreMLModelSection: some View {
        @Bindable var faceManager = faceManager
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("1단계 · CoreML 전용 얼굴 임베딩 모델 (ANE 가속)")
                        .font(.subheadline.weight(.semibold))
                    Text("AdaFace · InsightFace ArcFace · EdgeFace 모델을 설치하면 측면/조명 변화 정확도가 크게 향상됩니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("직접 가져오기…", systemImage: "square.and.arrow.down") {
                    faceManager.importCoreMLModelWithPanel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(".mlpackage / .mlmodelc / .mlmodel 파일을 직접 선택해 설치")

                Button("폴더", systemImage: "folder") {
                    faceManager.openModelsFolderInFinder()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("FaceModels 폴더를 Finder에서 열기")
            }

            if faceManager.isInstalling {
                HStack(spacing: 8) {
                    ProgressView(value: faceManager.installProgress)
                        .progressViewStyle(.linear)
                    Text(faceManager.installStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button("취소") {
                        faceManager.cancelInstall()
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else if !faceManager.installStatus.isEmpty {
                Label(faceManager.installStatus, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            if let err = faceManager.lastError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if !faceManager.installedModels.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("설치된 모델 (활성 모델 선택)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(faceManager.installedModels) { installed in
                        let isActive = installed.name == faceManager.activeModelName
                        HStack(spacing: 8) {
                            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isActive ? .green : .secondary)
                            Text(installed.name)
                                .font(.callout.weight(isActive ? .semibold : .regular))
                            Text(installed.formattedSize)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            if !isActive {
                                Button("사용") {
                                    faceManager.activeModelName = installed.name
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            } else {
                                Text("활성")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                            Button("삭제", systemImage: "trash") {
                                faceManager.deleteInstalledModel(installed)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("추천 오픈웨이트 얼굴 모델 (원클릭 ONNX → CoreML 자동 설치)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                ForEach(FaceModelManager.catalog) { item in
                    let alreadyInstalled = faceManager.installedModels.contains { $0.name == item.fileStem }
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.displayName)
                                .font(.callout.weight(.medium))
                            Text("\(item.subtitle) · \(item.accuracyNote) · \(item.sizeNote)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if alreadyInstalled {
                            Label("설치됨", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else {
                            Button("설치") {
                                faceManager.downloadAndInstallCatalogModel(item)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(faceManager.isInstalling)
                        }
                    }
                    .padding(8)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }

    private var vlmConnectionSection: some View {
        @Bindable var editor = editor
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("2단계 · 오픈웨이트 VLM 서버 연결 (Qwen3-VL · Qwen2.5-VL · Gemma3 등)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Toggle("편집용 LLM과 공유", isOn: $editor.vlmSettings.useEditingLLM)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .onChange(of: editor.vlmSettings.useEditingLLM) { _, _ in
                        editor.saveVLMSettings()
                    }
            }

            if !editor.vlmSettings.useEditingLLM {
                HStack(spacing: 8) {
                    TextField("서버 주소 (예: http://127.0.0.1:11434)", text: $editor.vlmSettings.endpoint)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onChange(of: editor.vlmSettings.endpoint) { _, _ in editor.saveVLMSettings() }

                    TextField("VLM 모델명 (예: qwen2.5vl:7b)", text: $editor.vlmSettings.modelName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(width: 170)
                        .onChange(of: editor.vlmSettings.modelName) { _, _ in editor.saveVLMSettings() }

                    Menu("프리셋") {
                        ForEach(VLMConnectionSettings.recommendedModels, id: \.name) { preset in
                            Button(preset.label) {
                                editor.vlmSettings.modelName = preset.name
                                editor.saveVLMSettings()
                            }
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
                Text("Ollama (`ollama run qwen2.5vl:7b`), LM Studio, 또는 `--mmproj`가 로드된 `llama-server`의 OpenAI 호환 엔드포인트를 지원합니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var vlmVerificationSection: some View {
        let sameUnappliedCount = editor.vlmVerificationResults.filter { $0.isSamePerson && !$0.isApplied }.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("경계선 인물 쌍 VLM 2차 동일인 검증")
                        .font(.subheadline.weight(.semibold))
                    Text("얼굴 각도·조명 차이로 애매하게 분리된 인물 쌍의 썸네일을 VLM이 시각적으로 비교 검증합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if editor.isRunningVLMVerification {
                    Button("취소") {
                        editor.cancelVLMVerification()
                    }
                    .controlSize(.small)
                } else {
                    Button {
                        editor.runVLMFaceVerification(appModel: model)
                    } label: {
                        Label("VLM 검증 실행", systemImage: "sparkles")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(editor.recognizedPeople.count < 2)
                }
            }

            if editor.isRunningVLMVerification {
                HStack(spacing: 8) {
                    ProgressView(value: editor.vlmVerificationProgress)
                        .progressViewStyle(.linear)
                    Text(editor.vlmVerificationStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if !editor.vlmVerificationStatus.isEmpty {
                HStack {
                    Text(editor.vlmVerificationStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if sameUnappliedCount > 0 {
                        Button("동일인 \(sameUnappliedCount)쌍 일괄 병합") {
                            editor.applyAllVerifiedVLMMerges()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }
            }

            if let err = editor.vlmVerificationError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if !editor.vlmVerificationResults.isEmpty {
                VStack(spacing: 6) {
                    ForEach(editor.vlmVerificationResults) { result in
                        verificationRow(result)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func verificationRow(_ result: VLMFaceVerificationResult) -> some View {
        HStack(spacing: 10) {
            personThumb(result.candidate.personAID)
            Image(systemName: result.isSamePerson ? "equal.circle.fill" : "xmark.circle")
                .foregroundStyle(result.isSamePerson ? .green : .secondary)
            personThumb(result.candidate.personBID)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("\(result.candidate.personAName) ↔ \(result.candidate.personBName)")
                        .font(.callout.weight(.medium))
                    Text(result.isSamePerson ? "동일인 \(Int((result.confidence * 100).rounded()))%" : "다른 인물 \(Int((result.confidence * 100).rounded()))%")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(
                            (result.isSamePerson ? Color.green : Color.secondary).opacity(0.16),
                            in: Capsule()
                        )
                        .foregroundStyle(result.isSamePerson ? .green : .secondary)
                }
                Text(result.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            if result.isApplied {
                Label("병합됨", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else if result.isSamePerson {
                Button("병합") {
                    editor.applyVLMVerificationMerge(resultID: result.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func personThumb(_ personID: UUID) -> some View {
        if let img = editor.personThumbnails[personID] {
            Image(nsImage: img)
                .resizable()
                .scaledToFill()
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.quaternary)
                .frame(width: 38, height: 38)
                .overlay(Image(systemName: "person.fill").foregroundStyle(.secondary))
        }
    }

    // MARK: - 탭 2: 자연어 영상 장면 · 인물 검색

    private var videoSearchTab: some View {
        @Bindable var editor = editor
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("찾고 싶은 인물 특징이나 장면을 자연어로 입력 (예: 안경 쓰고 웃는 장면)", text: $editor.vlmSearchQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        editor.runVLMVideoSearch(appModel: model)
                    }

                if editor.isRunningVLMSearch {
                    Button("취소") {
                        editor.cancelVLMSearch()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        editor.runVLMVideoSearch(appModel: model)
                    } label: {
                        Label("영상 검색", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(editor.vlmSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            HStack(spacing: 8) {
                ForEach(["웃는 클로즈업", "안경 쓴 인물", "두 사람이 대화하는 장면", "야외 풍경"], id: \.self) { sample in
                    Button(sample) {
                        editor.vlmSearchQuery = sample
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                Spacer()
                Text("샘플 \(editor.vlmSearchFrameCount)장")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { Double(editor.vlmSearchFrameCount) },
                        set: { editor.vlmSearchFrameCount = Int($0.rounded()) }
                    ),
                    in: 12...48,
                    step: 4
                )
                .frame(width: 90)
                .controlSize(.mini)
            }

            if editor.isRunningVLMSearch {
                HStack(spacing: 8) {
                    ProgressView(value: editor.vlmSearchProgress)
                        .progressViewStyle(.linear)
                    Text(editor.vlmSearchStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if !editor.vlmSearchStatus.isEmpty {
                Text(editor.vlmSearchStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let err = editor.vlmSearchError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if editor.vlmSearchMatches.isEmpty {
                ContentUnavailableView(
                    "자연어 영상 검색 결과 없음",
                    systemImage: "sparkle.magnifyingglass",
                    description: Text("오픈웨이트 VLM(\(editor.vlmSettings.useEditingLLM ? "편집용 LLM" : editor.vlmSettings.modelName))으로 의상·표정·배경·행동 등 원하는 장면을 검색하세요.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(editor.vlmSearchMatches) { match in
                        searchMatchRow(match)
                    }
                }
                .listStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private func searchMatchRow(_ match: VLMVideoSearchMatch) -> some View {
        HStack(spacing: 10) {
            if let img = editor.vlmSearchThumbnails[match.id] {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 84, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.quaternary)
                    .frame(width: 84, height: 50)
                    .overlay(Image(systemName: "film").foregroundStyle(.secondary))
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("\(StorySourceTimeRangeSpec.formatTimecode(match.startTime)) ~ \(StorySourceTimeRangeSpec.formatTimecode(match.endTime))")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                    Text("일치 \(Int((match.score * 100).rounded()))%")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.green.opacity(0.16), in: Capsule())
                        .foregroundStyle(.green)
                }
                Text(match.description)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if !match.matchedReason.isEmpty {
                    Text(match.matchedReason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            HStack(spacing: 4) {
                Button("이동") {
                    editor.seek(to: match.timestamp)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("스토리+") {
                    editor.addVLMSearchMatchToStoryboard(match)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("현재 인물 스토리보드에 장면 추가")

                Button("클립+") {
                    editor.appendVLMSearchMatchToTimeline(match)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("편집 타임라인 끝에 클립으로 바로 추가")
            }
        }
        .padding(.vertical, 3)
    }
}
