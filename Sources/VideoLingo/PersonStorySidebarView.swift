import AppKit
import SwiftUI
import VideoLingoCore

/// 편집 모드 사이드바의 "인물" 탭: Apple Vision 얼굴 인식 → 인물별 구분·이름 지정·병합 → 스토리보드 구성 → 타임라인 적용.
struct PersonStorySidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var includeMediaBin = false
    @State private var expandedPersonID: UUID?
    @State private var zoomedPersonID: UUID?
    @State private var isShowingRelationshipSheet = false
    @State private var isShowingFaceVoiceMappingSheet = false
    @State private var isShowingScanVersionSheet = false
    @State private var isShowingSpeakerSeparationSheet = false
    @State private var isShowingSavedStorySheet = false
    @State private var faceModelVLMSheetTab: FaceModelAndVLMSheetView.Tab?
    @State private var isAIStoryAdvancedExpanded = false
    @State private var customRangeStartText = "00:00"
    @State private var customRangeEndText = ""
    @State private var editingPersonID: UUID?
    @State private var profilePerson: RecognizedPerson?
    @State private var editingNameDraft = ""

    private var editor: VideoEditorModel { model.editor }

    var body: some View {
        @Bindable var editor = editor
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerAndScanControls
                FaceFinderSection(editor: editor)
                FaceBankSection(editor: editor)

                if let err = editor.personScanError {
                    errorBanner(err) {
                        editor.personScanError = nil
                    }
                }

                if editor.isScanningPeople {
                    scanningProgressCard
                } else if editor.isLoadingPersonScans {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 12)
                } else if editor.recognizedPeople.isEmpty {
                    emptyStateView
                } else {
                    recognizedPeopleSection
                    Divider()
                    storyBuilderSection
                    if let draft = editor.personStoryDraft, !draft.beats.isEmpty {
                        Divider()
                        storyboardPreviewSection(draft)
                    }
                }
            }
            .padding(12)
        }
        .sheet(item: $profilePerson) { PersonProfileSheet(editor: editor, personID: $0.id) }
        .sheet(isPresented: $isShowingRelationshipSheet) {
            PersonRelationshipSheetView(editor: editor)
        }
        .sheet(isPresented: $isShowingFaceVoiceMappingSheet) {
            FaceVoiceMappingSheetView(editor: editor, includeMediaBin: includeMediaBin)
        }
        .sheet(isPresented: $isShowingScanVersionSheet) {
            PersonScanVersionHistorySheetView(editor: editor)
        }
        .sheet(isPresented: $isShowingSpeakerSeparationSheet) {
            SpeakerAudioSeparationSheetView(editor: editor).backgroundWhenStarted(editor.isSeparatingSpeakerAudio)
        }
        .sheet(isPresented: $isShowingSavedStorySheet) {
            SavedClipStoryManagerSheetView(editor: editor)
        }
        .sheet(item: $faceModelVLMSheetTab) { tab in
            FaceModelAndVLMSheetView(initialTab: tab).backgroundWhenStarted(editor.isRunningVLMVerification || editor.isRunningVLMSearch)
                .environment(model)
        }
    }

    // MARK: - 상단 스캔 컨트롤

    private var headerAndScanControls: some View {
        @Bindable var editor = editor
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("인물 인식 · 스토리", systemImage: "person.2.crop.square.stack")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !editor.recognizedPeople.isEmpty {
                    Text("\(editor.recognizedPeople.count)명")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Picker("인식 방식", selection: $editor.personRecognitionMode) {
                ForEach(PersonRecognitionMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .help("얼굴(Vision), 목소리(음색·화자), 또는 얼굴+목소리 통합 중 선택해 인물을 구분합니다.")

            if !editor.project.mediaBin.filter({ !$0.isImage }).isEmpty {
                Toggle("미디어 빈 전체 영상 함께 스캔", isOn: $includeMediaBin)
                    .toggleStyle(.checkbox)
                    .font(.caption)
            }

            // 목소리 분석은 이 Mac에서만 됩니다.
            if editor.personRecognitionMode != .voice { AnalysisWorkerControl(kind: .faces) }

            HStack(spacing: 8) {
                Button {
                    editor.scanPeopleInProject(includeMediaBin: includeMediaBin)
                } label: {
                    Label(
                        editor.recognizedPeople.isEmpty ? "\(editor.personRecognitionMode.title) 스캔" : "다시 스캔",
                        systemImage: editor.personRecognitionMode.symbol
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(editor.isScanningPeople || editor.isLoadingPersonScans || editor.faceFinder.running || editor.project.clips.isEmpty)
                .help(editor.project.clips.isEmpty ? "먼저 타임라인에 영상을 불러오세요." : "선택한 인식 방식(\(editor.personRecognitionMode.title))으로 영상 속 인물을 자동 분류합니다.")

                Button {
                    PersonCaptureSettingsFloatingPanelController.shared.toggle(editor: editor)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("민감도")
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("민감도 · 캡쳐 앞뒤 여유 · 최소 캡쳐 길이 플로팅 창 열기/닫기")

                Button {
                    faceModelVLMSheetTab = .faceModelAndVerify
                } label: {
                    Image(systemName: FaceModelManager.shared.hasInstalledCoreMLModel ? "brain.head.profile.fill" : "brain.head.profile")
                        .foregroundStyle(FaceModelManager.shared.hasInstalledCoreMLModel ? .green : .primary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("고정밀 CoreML 얼굴 모델 설치 · VLM 동일인 검증 (\(FaceModelManager.shared.activeBackendSummary))")

                Button {
                    faceModelVLMSheetTab = .videoSearch
                } label: {
                    Image(systemName: "sparkle.magnifyingglass")
                }
                .accessibilityLabel("오픈웨이트 VLM 자연어 영상 장면·인물 검색")
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("오픈웨이트 VLM 자연어 영상 장면·인물 검색")

                if editor.isScanningPeople {
                    Button("취소", role: .cancel) {
                        editor.cancelPersonScan()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            // 스캔 결과 버전 저장 · 복원 바
            if !editor.recognizedPeople.isEmpty || !editor.personScanVersions.isEmpty {
                HStack(spacing: 6) {
                    if let active = editor.activePersonScanVersion {
                        Text(active.versionTag)
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }

                    Button {
                        editor.savePersonScanVersion(isAutoSaved: false)
                    } label: {
                        Label("버전 저장", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(editor.recognizedPeople.isEmpty || editor.isScanningPeople)
                    .help("현재 인물 스캔·병합·분리·매핑 상태를 새 버전(v\(editor.personScanNextVersionNumber))으로 저장")

                    Spacer(minLength: 2)

                    Button {
                        isShowingScanVersionSheet = true
                    } label: {
                        Label("버전 기록 (\(editor.personScanVersions.count))", systemImage: "clock.arrow.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("저장된 스캔 버전 목록을 보고 원하는 버전으로 복원하거나 메모를 관리합니다")
                }
            }

            if !editor.personScanStatus.isEmpty && !editor.isScanningPeople {
                Text(editor.personScanStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var scanningProgressCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: editor.personScanProgress)
                .progressViewStyle(.linear)
            HStack {
                Text(editor.personScanStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Text("\(Int((editor.personScanProgress * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var emptyStateView: some View {
        ContentUnavailableView(
            "인물 얼굴 스캔 대기 중",
            systemImage: "person.crop.rectangle.stack",
            description: Text("영상 속 인물을 얼굴 인식으로 자동 구분하고, 원하는 인물 중심의 스토리를 만들어 타임라인에 바로 편집할 수 있습니다.")
        )
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    // MARK: - 인식된 인물 목록

    private var recognizedPeopleSection: some View {
        @Bindable var editor = editor
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("구분된 인물")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(editor.selectedPersonIDs.count == editor.recognizedPeople.count ? "선택 해제" : "전체 선택") {
                    if editor.selectedPersonIDs.count == editor.recognizedPeople.count {
                        editor.selectedPersonIDs.removeAll()
                    } else {
                        editor.selectedPersonIDs = Set(editor.recognizedPeople.map(\.id))
                    }
                }
                .buttonStyle(.borderless)
                .font(.caption2)
            }

            PersonAutoFillControls(editor: editor)

            if editor.recognizedPeople.count >= 2 {
                HStack(spacing: 6) {
                    Button {
                        editor.mergeSelectedPeople()
                    } label: {
                        Label(
                            editor.selectedPersonIDs.count >= 2
                                ? "선택 합치기 (\(editor.selectedPersonIDs.count)명)"
                                : "선택 합치기",
                            systemImage: "person.2.badge.plus"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(editor.selectedPersonIDs.count < 2)
                    .help(editor.selectedPersonIDs.count < 2 ? "합칠 동일인물 2명 이상을 왼쪽 체크박스로 선택하세요." : "선택한 동일인물들을 하나의 인물로 병합합니다.")

                    Button {
                        editor.autoMergeSimilarPeople()
                    } label: {
                        Label("자동 합치기", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("얼굴 특징이 비슷한 동일인물 후보를 자동으로 하나로 합칩니다.")
                }

                HStack(spacing: 6) {
                    Button {
                        isShowingRelationshipSheet = true
                    } label: {
                        Label("관계도 (\(editor.personRelationshipGraph.edges.count))", systemImage: "point.3.connected.trianglepath.dotted")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("공동 출연과 교차 대화 빈도를 바탕으로 인물 간 관계도를 시각화합니다.")

                    Button {
                        editor.refreshFaceVoiceMappings(includeMediaBin: includeMediaBin)
                        isShowingFaceVoiceMappingSheet = true
                    } label: {
                        Label("얼굴↔목소리", systemImage: "person.wave.2")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("단독 등장 발화 시간을 분석해 어느 목소리가 어느 얼굴과 동일인인지 추정하고 수동/자동 매핑합니다.")
                }
            }

            EditorSpeakerMatchButton(editor: editor, fills: true)
                .buttonStyle(.bordered)
                .controlSize(.small)

            Button {
                isShowingSpeakerSeparationSheet = true
            } label: {
                HStack(spacing: 5) {
                    if editor.isSeparatingSpeakerAudio {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "waveform.and.person.filled")
                    }
                    Text(editor.isSeparatingSpeakerAudio ? "화자별 음성 분리 중…" : "말하는 사람별 음성 분리…")
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(editor.project.clips.isEmpty)
            .help("말하는 사람별로 음성을 독립 오디오 트랙(A2, A3…) 또는 WAV 파일로 분리합니다.")

            if editor.canUndoPersonEdit || editor.canRedoPersonEdit {
                HStack(spacing: 6) {
                    Button {
                        editor.undoPersonEdit()
                    } label: {
                        let undoTitle = editor.lastPersonEditUndoLabel.map { "\($0) 이전으로 복원" } ?? "이전으로 복원"
                        Label(
                            editor.personEditUndoStack.count > 1 ? "\(undoTitle) (\(editor.personEditUndoStack.count))" : undoTitle,
                            systemImage: "arrow.uturn.backward"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .controlSize(.small)
                    .disabled(!editor.canUndoPersonEdit)
                    .help("자동 합치기 · 선택 합치기 · 분리 실행 직전 상태로 한 단계씩 복원합니다.")

                    if editor.canRedoPersonEdit {
                        Button {
                            editor.redoPersonEdit()
                        } label: {
                            Image(systemName: "arrow.uturn.forward")
                        }
                        .accessibilityLabel("다시 실행")
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("복원한 합치기 · 분리 작업을 다시 적용합니다.")
                    }
                }
            }

            ForEach(editor.recognizedPeople) { person in
                personRow(person)
            }

            Button {
                PersonCaptureSettingsFloatingPanelController.shared.toggle(editor: editor)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2)
                    Text(
                        editor.faceCaptureBoundaryMode == .dialogueSentence
                            ? String(format: "민감도 %.2f · 대사 끝 기준", editor.faceClusterSensitivity)
                            : String(
                                format: "민감도 %.2f · 앞뒤 ±%.1f초 · 최소 %.1f초",
                                editor.faceClusterSensitivity,
                                editor.faceCapturePadSeconds,
                                editor.faceCaptureMinDuration
                            )
                    )
                    .font(.caption2.monospacedDigit())
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("클릭하여 민감도·캡쳐 앞뒤 여유·최소 캡쳐 길이를 조절하는 플로팅 창을 엽니다.")
        }
    }

    @ViewBuilder
    private func personRow(_ person: RecognizedPerson) -> some View {
        let isSelected = editor.selectedPersonIDs.contains(person.id)
        let isExpanded = expandedPersonID == person.id
        let badgeColor = Color(subtitleHex: person.colorHex)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    editor.togglePersonSelection(person.id)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? badgeColor : .secondary)
                }
                .buttonStyle(.plain)
                .help("스토리 구성에 이 인물을 포함/제외합니다.")

                Button {
                    zoomedPersonID = (zoomedPersonID == person.id) ? nil : person.id
                } label: {
                    faceAvatar(for: person, badgeColor: badgeColor)
                }
                .buttonStyle(.plain)
                .help("클릭하여 인물 얼굴 크게 보기")
                .popover(
                    isPresented: Binding(
                        get: { zoomedPersonID == person.id },
                        set: { if !$0, zoomedPersonID == person.id { zoomedPersonID = nil } }
                    ),
                    arrowEdge: .trailing
                ) {
                    enlargedFacePopover(for: person, badgeColor: badgeColor, isSelected: isSelected)
                }

                VStack(alignment: .leading, spacing: 2) {
                    if editingPersonID == person.id {
                        TextField("인물 이름", text: $editingNameDraft)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .onSubmit {
                                editor.renamePerson(person.id, to: editingNameDraft)
                                editingPersonID = nil
                            }
                    } else {
                        Text(person.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .onTapGesture(count: 2) {
                                editingNameDraft = person.name
                                editingPersonID = person.id
                            }
                            .onTapGesture {
                                zoomedPersonID = (zoomedPersonID == person.id) ? nil : person.id
                            }
                    }

                    if person.profile == nil, let suggestion = editor.personAutoFill.results[person.id] {
                        Button(suggestion.match.map { "후보 확인 · " + $0.name } ?? "미확인 · 직접 입력") {
                            profilePerson = person
                        }.font(.caption).buttonStyle(.borderless).help(suggestion.reason + suggestion.evidence)
                    }
                    if let headline = person.profile?.headline, !headline.isEmpty {
                        Text(headline).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(headline)
                    }

                    Text("\(person.recognitionKind.badgeLabel) · \(person.appearances.count)구간 · \(formatSeconds(person.totalScreenTime))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .onTapGesture {
                            zoomedPersonID = (zoomedPersonID == person.id) ? nil : person.id
                        }
                }

                Spacer(minLength: 4)

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        expandedPersonID = isExpanded ? nil : person.id
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                .help("출연 구간 펼치기/접기")

                Menu {
                    Button {
                        editingNameDraft = person.name
                        editingPersonID = person.id
                    } label: {
                        Label("이름 변경", systemImage: "pencil")
                    }

                    Button {
                        profilePerson = person
                    } label: {
                        Label(person.profile == nil ? "인물 정보 찾기·입력…" : "인물 정보 보기·수정…", systemImage: "person.text.rectangle")
                    }

                    if person.recognitionKind != .voice {
                        Button {
                            editor.faceFinder.pick(person, editor)
                        } label: {
                            Label("이 얼굴이 나오는 영상 찾기", systemImage: "person.crop.badge.magnifyingglass")
                        }
                        .disabled(editor.faceFinder.running || editor.isScanningPeople)

                        Button {
                            editor.savePeopleToFaceBank([person.id])
                        } label: {
                            Label("인물 뱅크에 저장", systemImage: "person.crop.square.filled.and.at.rectangle")
                        }
                        .disabled(editor.isScanningPeople)
                    }

                    let others = editor.recognizedPeople.filter { $0.id != person.id }
                    if !others.isEmpty {
                        Menu("다른 인물과 병합") {
                            ForEach(others) { target in
                                Button("\(target.name)에 합치기") {
                                    editor.mergePerson(sourceID: person.id, into: target.id)
                                }
                            }
                        }
                    }

                    Button {
                        editor.splitPersonAuto(person.id)
                    } label: {
                        Label("2명으로 자동 분리", systemImage: "rectangle.split.2x1")
                    }
                    .disabled(person.appearances.count < 2 && editor.lastFaceSamples.count < 2)

                    Divider()

                    Button(role: .destructive) {
                        editor.deletePerson(person.id)
                    } label: {
                        Label("목록에서 제외", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .frame(width: 20)
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(person.appearances) { seg in
                        HStack(spacing: 6) {
                            Button {
                                editor.previewSourceTime(sourcePath: seg.sourcePath, startTime: seg.startTime)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "play.fill")
                                        .font(.caption2)
                                    Text("\(formatSeconds(seg.startTime))–\(formatSeconds(seg.endTime))")
                                        .font(.caption2.monospacedDigit())
                                    if !seg.transcriptSnippet.isEmpty {
                                        Text(seg.transcriptSnippet)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)

                            if person.appearances.count >= 2 {
                                Button {
                                    editor.splitAppearance(seg.id, from: person.id)
                                } label: {
                                    Image(systemName: "person.crop.circle.badge.minus")
                                        .font(.caption)
                                }
                                .accessibilityLabel("이 출연 구간을 별도 인물로 수동 분리")
                                .buttonStyle(.borderless)
                                .help("이 출연 구간을 별도 인물로 수동 분리")
                            }

                            Button {
                                editor.addAppearanceToPersonStory(person: person, segment: seg)
                            } label: {
                                Image(systemName: "plus.circle")
                                    .font(.caption)
                            }
                            .accessibilityLabel("이 장면을 스토리보드에 추가")
                            .buttonStyle(.borderless)
                            .help("이 장면을 스토리보드에 추가")
                        }
                        .padding(.vertical, 2)
                        .padding(.horizontal, 6)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                .padding(.leading, 24)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? badgeColor.opacity(0.08) : Color.secondary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isSelected ? badgeColor.opacity(0.4) : Color.clear, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func enlargedFacePopover(for person: RecognizedPerson, badgeColor: Color, isSelected: Bool) -> some View {
        VStack(spacing: 12) {
            if let image = editor.personThumbnails[person.id] {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 240, height: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(badgeColor.opacity(0.85), lineWidth: 2)
                    )
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(badgeColor.opacity(0.16))
                    .frame(width: 240, height: 240)
                    .overlay {
                        Image(systemName: "person.fill")
                            .font(.system(size: 64))
                            .foregroundStyle(badgeColor)
                    }
            }

            VStack(spacing: 3) {
                Text(person.name)
                    .font(.headline)
                Text("\(person.appearances.count)개 출연 구간 · 총 \(formatSeconds(person.totalScreenTime))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                if let best = person.appearances.max(by: { $0.peakQuality < $1.peakQuality }) ?? person.appearances.first {
                    Button {
                        editor.previewSourceTime(sourcePath: best.sourcePath, startTime: best.startTime)
                    } label: {
                        Label("등장 장면 보기", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button(isSelected ? "스토리 제외" : "스토리 포함") {
                    editor.togglePersonSelection(person.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            let others = editor.recognizedPeople.filter { $0.id != person.id }
            HStack(spacing: 6) {
                if !others.isEmpty {
                    Menu {
                        ForEach(others) { target in
                            Button("\(target.name)과(와) 합치기") {
                                zoomedPersonID = nil
                                editor.mergePerson(sourceID: person.id, into: target.id)
                            }
                        }
                    } label: {
                        Label("합치기", systemImage: "person.2.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                }

                Button {
                    zoomedPersonID = nil
                    editor.splitPersonAuto(person.id)
                } label: {
                    Label("2명 분리", systemImage: "rectangle.split.2x1")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(person.appearances.count < 2 && editor.lastFaceSamples.count < 2)
                .help("이 인물에 다른 사람이 섞여 있으면 얼굴 특징 기준으로 2명으로 자동 분리합니다.")
            }
        }
        .padding(14)
        .frame(width: 268)
    }

    @ViewBuilder
    private func faceAvatar(for person: RecognizedPerson, badgeColor: Color) -> some View {
        ZStack(alignment: .bottomTrailing) {
            if let image = editor.personThumbnails[person.id] {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(badgeColor, lineWidth: 1.5))
            } else {
                Circle()
                    .fill(badgeColor.opacity(0.2))
                    .frame(width: 34, height: 34)
                    .overlay {
                        Image(systemName: person.recognitionKind == .voice ? "waveform" : "person.fill")
                            .font(.caption)
                            .foregroundStyle(badgeColor)
                    }
            }
            if person.recognitionKind == .combined {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.white, badgeColor)
                    .offset(x: 2, y: 2)
            }
        }
    }

    // MARK: - 스토리 구성 컨트롤

    private var storyBuilderSection: some View {
        @Bindable var editor = editor
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("스토리 구성")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    isShowingSavedStorySheet = true
                } label: {
                    Label("스토리 보관함 (\(editor.savedClipStories.count))", systemImage: "books.vertical")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("저장해둔 클립 스토리를 관리하고 불러옵니다")
            }

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(PersonStoryTemplate.allCases) { tpl in
                    let active = editor.personStoryTemplate == tpl
                    Button {
                        editor.personStoryTemplate = tpl
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tpl.symbol)
                                .font(.caption2)
                            Text(tpl.shortTitle)
                                .font(.caption2.weight(active ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(active ? Color.accentColor : Color.secondary.opacity(0.12))
                        )
                        .foregroundStyle(active ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .help(tpl.description)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("목표 길이")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Toggle("전체", isOn: Binding(
                        get: { editor.personStoryTargetDuration <= 0 },
                        set: { full in
                            editor.personStoryTargetDuration = full ? 0 : 60
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.caption2)
                }

                if editor.personStoryTargetDuration > 0 {
                    let maxSliderSec = max(300.0, min(3600.0, ceil(max(60.0, editor.duration))))
                    HStack(spacing: 6) {
                        Slider(
                            value: Binding(
                                get: { min(maxSliderSec, max(5, editor.personStoryTargetDuration)) },
                                set: { editor.personStoryTargetDuration = ($0 / 5).rounded() * 5 }
                            ),
                            in: 5...maxSliderSec
                        )
                        .controlSize(.mini)

                        TextField(
                            "초",
                            value: Binding(
                                get: { Int(editor.personStoryTargetDuration.rounded()) },
                                set: { editor.personStoryTargetDuration = TimeInterval(max(5, min(7200, $0))) }
                            ),
                            format: .number
                        )
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 52)
                        .font(.caption.monospacedDigit())

                        Text("초")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 4) {
                        ForEach([15, 30, 60, 120, 180], id: \.self) { sec in
                            let selected = Int(editor.personStoryTargetDuration.rounded()) == sec
                            Button(sec >= 60 ? "\(sec / 60)분" : "\(sec)초") {
                                editor.personStoryTargetDuration = TimeInterval(sec)
                            }
                            .buttonStyle(.plain)
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(selected ? Color.accentColor : Color.secondary.opacity(0.14))
                            )
                            .foregroundStyle(selected ? Color.white : Color.primary)
                        }
                        Spacer()
                        Text(formatSeconds(editor.personStoryTargetDuration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            sourceRangeSection

            HStack(spacing: 8) {
                Picker("전환", selection: $editor.personStoryTransition) {
                    ForEach(VideoTransitionType.allCases) { tType in
                        Text(tType.title).tag(tType)
                    }
                }
                .controlSize(.small)
            }

            Toggle("9:16 크롭 시 주인공 얼굴 중심 자동 맞춤", isOn: $editor.personStoryAutoFrame)
                .toggleStyle(.checkbox)
                .font(.caption2)

            if editor.personStoryTemplate == .aiNarrative {
                TextField("예: 인물 1 중심으로 재미있는 1분 브이로그 스토리 만들어줘", text: $editor.personStoryPrompt, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                    .font(.caption)

                DisclosureGroup("AI 스토리 상세 연출 컨트롤", isExpanded: $isAIStoryAdvancedExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Text("장르 · 무드")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("장르", selection: $editor.aiStoryOptions.genre) {
                                ForEach(AIStoryGenre.allCases) { g in
                                    Text(g.title).tag(g)
                                }
                            }
                            .labelsHidden()
                            .controlSize(.mini)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("편집 템포")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Picker("템포", selection: $editor.aiStoryOptions.pacing) {
                                ForEach(AIStoryPacing.allCases) { p in
                                    Text(p.title).tag(p)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.mini)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text("서사 구조")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Picker("구조", selection: $editor.aiStoryOptions.arc) {
                                ForEach(AIStoryArc.allCases) { a in
                                    Text(a.title).tag(a)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.mini)
                        }

                        HStack(spacing: 6) {
                            Text("주인공 비중")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("주인공", selection: $editor.aiStoryOptions.leadPersonID) {
                                Text("균등 배분").tag(UUID?.none)
                                ForEach(editor.recognizedPeople.filter { editor.selectedPersonIDs.contains($0.id) }) { person in
                                    Text(person.name).tag(Optional(person.id))
                                }
                            }
                            .labelsHidden()
                            .controlSize(.mini)
                        }

                        HStack(spacing: 6) {
                            Text("목표 장면 수")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(editor.aiStoryOptions.preferredBeatCount == 0 ? "자동" : "\(editor.aiStoryOptions.preferredBeatCount)컷")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Stepper("", value: $editor.aiStoryOptions.preferredBeatCount, in: 0...25)
                                .labelsHidden()
                                .controlSize(.mini)
                        }

                        Toggle("오프닝 훅 (첫 3초 시선 집중 장면 선배치)", isOn: $editor.aiStoryOptions.includeOpeningHook)
                            .toggleStyle(.checkbox)
                            .font(.caption2)

                        Toggle("대사가 살아있는 구간 우선 선정", isOn: $editor.aiStoryOptions.preferDialogueCuts)
                            .toggleStyle(.checkbox)
                            .font(.caption2)

                        TextField("반드시 포함할 키워드 (예: 웃음, 고백, 결론)", text: $editor.aiStoryOptions.mustIncludeKeywords)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.mini)
                            .font(.caption2)

                        TextField("제외할 키워드/장면 (예: 인사, 잡담)", text: $editor.aiStoryOptions.excludeKeywords)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.mini)
                            .font(.caption2)
                    }
                    .padding(.top, 6)
                }
                .font(.caption.weight(.medium))
            }

            if let storyErr = editor.personStoryError {
                errorBanner(storyErr) {
                    editor.personStoryError = nil
                }
            }

            HStack(spacing: 6) {
                Button {
                    editor.generatePersonStory(appModel: model)
                } label: {
                    if editor.isGeneratingPersonStory {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("AI 스토리 구성 중…")
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        Label(
                            editor.personStoryTemplate == .aiNarrative ? "AI 스토리 생성" : "스토리보드 만들기",
                            systemImage: editor.personStoryTemplate.symbol
                        )
                        .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(editor.isGeneratingPersonStory || editor.selectedPersonIDs.isEmpty)
                .help(editor.selectedPersonIDs.isEmpty ? "스토리에 포함할 인물을 1명 이상 선택하세요." : "선택한 인물들의 출연 구간으로 스토리보드를 생성합니다.")

                Button {
                    editor.generateRandomAIStory(appModel: model)
                } label: {
                    Label("랜덤 AI", systemImage: "dice")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(editor.isGeneratingPersonStory || editor.recognizedPeople.isEmpty)
                .help("16가지 컨셉 × 8가지 편집 기법 × 7가지 전환 팔레트를 매번 새롭게 조합하고 직전 사용 구간을 피해 랜덤 AI 스토리를 생성합니다.")

                Menu {
                    Button {
                        editor.generateRandomAIStory(appModel: model)
                    } label: {
                        Label("완전 랜덤 (기법·컨셉·전환 자동 믹스)", systemImage: "dice.fill")
                    }

                    Button {
                        editor.generateRandomAIStoryVariants(count: 3)
                    } label: {
                        Label("3가지 스타일 한번에 생성 (보관함 저장)", systemImage: "square.stack.3d.up.fill")
                    }

                    Divider()

                    Section("편집 기법 지정 랜덤") {
                        ForEach(PersonStoryEngine.RandomEditingTechnique.allCases) { tech in
                            Button {
                                editor.generateRandomAIStory(appModel: model, preferredTechnique: tech)
                            } label: {
                                Text(tech.title)
                            }
                            .disabled(tech == .crossCutDialogue && editor.recognizedPeople.count < 2)
                        }
                    }
                } label: {
                    Image(systemName: "sparkles")
                }
                .accessibilityLabel("편집 기법별 랜덤 생성 또는 3가지 스타일 비교 생성")
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(editor.isGeneratingPersonStory || editor.recognizedPeople.isEmpty)
                .help("편집 기법별 랜덤 생성 또는 3가지 스타일 비교 생성")
            }
        }
    }

    // MARK: - 영상 추출 범위 선택 (전체 / 앞 / 중 / 뒤 / 랜덤 구간 / 시각 지정)

    private var sourceRangeSection: some View {
        let currentMode = editor.aiStoryOptions.sourceRange.mode
        let filteredCount: Int = {
            let filtered = PersonStoryEngine.filterPeople(editor.recognizedPeople, by: editor.aiStoryOptions.sourceRange)
            return filtered
                .filter { editor.selectedPersonIDs.isEmpty || editor.selectedPersonIDs.contains($0.id) }
                .reduce(0) { $0 + $1.appearances.count }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("영상 추출 범위")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("후보 \(filteredCount)구간")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(filteredCount == 0 ? .orange : .secondary)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 4)], alignment: .leading, spacing: 4) {
                ForEach(StorySourceTimeRangeMode.allCases) { mode in
                    let isSelected = currentMode == mode
                    Button {
                        withAnimation(.snappy(duration: 0.16)) {
                            editor.aiStoryOptions.sourceRange.mode = mode
                            if mode == .customRange {
                                syncCustomRangeFieldsFromModel()
                            }
                        }
                    } label: {
                        Text(mode.title)
                            .font(.caption2.weight(isSelected ? .semibold : .regular))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3)
                            .padding(.horizontal, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.14))
                            )
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .help(mode.promptDescription)
                }
            }

            if currentMode == .customRange {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("시작")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("00:00", text: $customRangeStartText)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.caption.monospacedDigit())
                            .frame(width: 64)
                            .onChange(of: customRangeStartText) { _, newValue in
                                editor.aiStoryOptions.sourceRange.customStartSeconds = StorySourceTimeRangeSpec.parseTimecode(newValue)
                            }
                        Button("현재") {
                            let sec = max(0, editor.currentTime)
                            editor.aiStoryOptions.sourceRange.customStartSeconds = sec
                            customRangeStartText = StorySourceTimeRangeSpec.formatTimecode(sec)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("현재 플레이헤드 시각을 시작 시각으로 지정")

                        Text("~")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        TextField("끝", text: $customRangeEndText)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.caption.monospacedDigit())
                            .frame(width: 64)
                            .onChange(of: customRangeEndText) { _, newValue in
                                editor.aiStoryOptions.sourceRange.customEndSeconds = StorySourceTimeRangeSpec.parseTimecode(newValue)
                            }
                        Button("현재") {
                            let sec = max(0, editor.currentTime)
                            editor.aiStoryOptions.sourceRange.customEndSeconds = sec
                            customRangeEndText = StorySourceTimeRangeSpec.formatTimecode(sec)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("현재 플레이헤드 시각을 종료 시각으로 지정")
                    }

                    Text("형식: MM:SS 또는 HH:MM:SS (비워두면 처음/끝까지)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
    }

    private func syncCustomRangeFieldsFromModel() {
        if let start = editor.aiStoryOptions.sourceRange.customStartSeconds {
            customRangeStartText = StorySourceTimeRangeSpec.formatTimecode(start)
        } else {
            customRangeStartText = "00:00"
        }
        if let end = editor.aiStoryOptions.sourceRange.customEndSeconds {
            customRangeEndText = StorySourceTimeRangeSpec.formatTimecode(end)
        } else if editor.duration > 0 {
            customRangeEndText = StorySourceTimeRangeSpec.formatTimecode(editor.duration)
            editor.aiStoryOptions.sourceRange.customEndSeconds = editor.duration
        } else {
            customRangeEndText = ""
        }
    }

    // MARK: - 스토리보드 미리보기 및 타임라인 적용

    private func storyboardPreviewSection(_ draft: PersonStoryDraft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(draft.title)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text(draft.summary)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    editor.saveCurrentClipStory()
                } label: {
                    Label("저장", systemImage: "bookmark.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("현재 만들어진 클립 스토리를 보관함에 저장합니다")
            }

            VStack(spacing: 5) {
                ForEach(Array(draft.beats.enumerated()), id: \.element.id) { idx, beat in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color(subtitleHex: beat.colorHex))
                            .frame(width: 7, height: 7)

                        Button {
                            editor.previewSourceTime(sourcePath: beat.sourcePath, startTime: beat.startTime)
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(idx + 1). \(beat.title)")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                HStack(spacing: 4) {
                                    Text("\(formatSeconds(beat.startTime))–\(formatSeconds(beat.endTime)) (\(String(format: "%.1f", beat.duration))초)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Menu {
                                        ForEach(VideoTransitionType.allCases) { tType in
                                            Button(tType.title) {
                                                editor.updatePersonStoryBeatTransition(id: beat.id, transition: tType)
                                            }
                                        }
                                    } label: {
                                        Text("· \(beat.transition.shortTitle)")
                                            .font(.caption2)
                                            .foregroundStyle(beat.transition == .none ? Color.secondary : Color.accentColor)
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                    .help("이 장면 진입 전환 효과 개별 변경")
                                }
                                if !beat.note.isEmpty {
                                    Text(beat.note)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 2) {
                            Button {
                                editor.adjustPersonStoryBeatDuration(id: beat.id, deltaSeconds: -1.0)
                            } label: {
                                Image(systemName: "minus.circle")
                                    .font(.caption2)
                            }
                            .accessibilityLabel("이 장면 길이 1초 줄이기")
                            .buttonStyle(.borderless)
                            .disabled(beat.duration <= 0.55)
                            .help("이 장면 길이 1초 줄이기")

                            Button {
                                editor.adjustPersonStoryBeatDuration(id: beat.id, deltaSeconds: 1.0)
                            } label: {
                                Image(systemName: "plus.circle")
                                    .font(.caption2)
                            }
                            .accessibilityLabel("이 장면 길이 1초 늘리기")
                            .buttonStyle(.borderless)
                            .disabled(beat.duration >= beat.sourceDuration - 0.05)
                            .help("이 장면 길이 1초 늘리기")

                            Button {
                                editor.movePersonStoryBeat(id: beat.id, direction: -1)
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.caption2)
                            }
                            .buttonStyle(.borderless)
                            .disabled(idx == 0)

                            Button {
                                editor.movePersonStoryBeat(id: beat.id, direction: 1)
                            } label: {
                                Image(systemName: "arrow.down")
                                    .font(.caption2)
                            }
                            .buttonStyle(.borderless)
                            .disabled(idx == draft.beats.count - 1)

                            Button(role: .destructive) {
                                editor.removePersonStoryBeat(id: beat.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(6)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }

            HStack(spacing: 6) {
                Button {
                    editor.applyPersonStoryToTimeline(replaceTimeline: true)
                } label: {
                    Label("타임라인에 적용", systemImage: "checkmark.rectangle.stack")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("현재 스토리보드로 타임라인을 재구성합니다 (⌘Z로 즉시 되돌리기 가능).")

                Button("뒤에 추가") {
                    editor.applyPersonStoryToTimeline(replaceTimeline: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("기존 타임라인 뒤에 스토리 장면들을 이어 붙입니다.")
            }

            Button {
                editor.applyPersonStoryToTimeline(replaceTimeline: true)
                editor.generateFullSubtitlesForAllClips(appModel: model)
            } label: {
                HStack(spacing: 5) {
                    if editor.isGeneratingClipSTT {
                        ProgressView().controlSize(.mini)
                        Text("전체 클립 자막 생성 중 (\(Int((editor.clipSTTProgress * 100).rounded()))%)…")
                    } else {
                        Image(systemName: "captions.bubble.fill")
                        Text("타임라인 적용 + 생성된 클립 전체 자막 생성")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.accentColor)
            .controlSize(.small)
            .disabled(editor.isGeneratingClipSTT)
            .help("스토리 클립을 타임라인에 적용한 뒤 생성된 모든 클립 전체의 새 STT · 번역 자막을 자동으로 생성합니다.")

            if editor.isGeneratingClipSTT {
                HStack(spacing: 6) {
                    ProgressView(value: editor.clipSTTProgress, total: 1.0)
                        .progressViewStyle(.linear)
                    Button("중지") {
                        editor.cancelClipSTTGeneration()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }
            }
        }
    }

    private func errorBanner(_ message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func formatSeconds(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - 인물 간 관계도 (공동 출연 · 교차 대화 네트워크 시트)

struct PersonRelationshipSheetView: View {
    @Environment(\.dismiss) private var dismiss
    let editor: VideoEditorModel
    @State private var focusedPersonID: UUID?

    private var graph: PersonStoryEngine.PersonRelationshipGraph {
        editor.personRelationshipGraph
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("인물 관계도 (공동 출연 · 교차 대화)", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.headline)
                Spacer()
                Button("유사 자동 합치기", systemImage: "wand.and.stars") {
                    editor.autoMergeSimilarPeople()
                }
                .controlSize(.small)
                if editor.canUndoPersonEdit {
                    Button("이전으로 복원", systemImage: "arrow.uturn.backward") {
                        editor.undoPersonEdit()
                    }
                    .tint(.orange)
                    .controlSize(.small)
                }
                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .padding(14)

            Divider()

            HSplitView {
                graphCanvasPane
                    .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)

                relationshipListPane
                    .frame(minWidth: 250, idealWidth: 280, maxWidth: 320, maxHeight: .infinity)
            }
        }
        .frame(width: 720, height: 520)
    }

    private var graphCanvasPane: some View {
        GeometryReader { geo in
            let nodes = graph.nodes
            let center = CGPoint(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
            let radius = max(70, min(geo.size.width, geo.size.height) * 0.34)
            let positions: [UUID: CGPoint] = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { idx, p in
                let angle = (2.0 * .pi * Double(idx) / Double(max(1, nodes.count))) - (.pi / 2.0)
                return (p.id, CGPoint(x: center.x + CGFloat(cos(angle)) * radius, y: center.y + CGFloat(sin(angle)) * radius))
            })

            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { focusedPersonID = nil }

                if nodes.count < 2 {
                    ContentUnavailableView(
                        "관계도를 표시할 인물이 부족합니다",
                        systemImage: "person.2.slash",
                        description: Text("최소 2명 이상의 인물이 인식되어야 관계도를 볼 수 있습니다.")
                    )
                } else {
                    Canvas { ctx, _ in
                        for edge in graph.edges {
                            guard let pA = positions[edge.personAID], let pB = positions[edge.personBID] else { continue }
                            let highlighted = focusedPersonID == nil || focusedPersonID == edge.personAID || focusedPersonID == edge.personBID
                            var path = Path()
                            path.move(to: pA)
                            path.addLine(to: pB)
                            let lineWidth = CGFloat(1.5 + edge.strength * 4.5)
                            let color = edge.coAppearanceCount > 0 ? Color.accentColor : Color.secondary
                            let style = edge.coAppearanceCount > 0
                                ? StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                                : StrokeStyle(lineWidth: lineWidth, lineCap: .round, dash: [6, 4])
                            ctx.stroke(path, with: .color(color.opacity(highlighted ? 0.78 : 0.16)), style: style)
                        }
                    }

                    // 상위 관계 엣지 중앙 라벨
                    ForEach(graph.edges.prefix(8)) { edge in
                        if let pA = positions[edge.personAID], let pB = positions[edge.personBID] {
                            let mid = CGPoint(x: (pA.x + pB.x) * 0.5, y: (pA.y + pB.y) * 0.5)
                            let highlighted = focusedPersonID == nil || focusedPersonID == edge.personAID || focusedPersonID == edge.personBID
                            Text(edge.relationLabel)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.regularMaterial, in: Capsule())
                                .opacity(highlighted ? 0.95 : 0.2)
                                .position(mid)
                        }
                    }

                    // 인물 원형 노드
                    ForEach(nodes) { person in
                        if let pos = positions[person.id] {
                            let badge = Color(subtitleHex: person.colorHex)
                            let isFocused = focusedPersonID == person.id
                            let isConnected = focusedPersonID == nil || isFocused || graph.edges.contains {
                                ($0.personAID == focusedPersonID && $0.personBID == person.id) ||
                                ($0.personBID == focusedPersonID && $0.personAID == person.id)
                            }
                            VStack(spacing: 4) {
                                Group {
                                    if let img = editor.personThumbnails[person.id] {
                                        Image(nsImage: img)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: isFocused ? 64 : 52, height: isFocused ? 64 : 52)
                                            .clipShape(Circle())
                                    } else {
                                        Circle()
                                            .fill(badge.opacity(0.22))
                                            .frame(width: isFocused ? 64 : 52, height: isFocused ? 64 : 52)
                                            .overlay {
                                                Image(systemName: "person.fill")
                                                    .foregroundStyle(badge)
                                            }
                                    }
                                }
                                .overlay(Circle().strokeBorder(badge, lineWidth: isFocused ? 3 : 2))
                                .shadow(color: .black.opacity(0.25), radius: 5, y: 2)

                                Text(person.name)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(.regularMaterial, in: Capsule())
                            }
                            .opacity(isConnected ? 1.0 : 0.3)
                            .position(pos)
                            .onTapGesture {
                                withAnimation(.snappy(duration: 0.18)) {
                                    focusedPersonID = (focusedPersonID == person.id) ? nil : person.id
                                }
                            }
                        }
                    }
                }
            }
        }
        .background(.quaternary.opacity(0.25))
    }

    private var relationshipListPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let focusID = focusedPersonID, let person = graph.nodes.first(where: { $0.id == focusID }) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(person.name)
                        .font(.subheadline.weight(.semibold))
                    Text("\(person.appearances.count)개 출연 구간 · 총 \(Int(person.totalScreenTime.rounded()))초")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        let others = graph.nodes.filter { $0.id != person.id }
                        if !others.isEmpty {
                            Menu("합치기") {
                                ForEach(others) { target in
                                    Button("\(target.name)에 합치기") {
                                        editor.mergePerson(sourceID: person.id, into: target.id)
                                        focusedPersonID = target.id
                                    }
                                }
                            }
                            .controlSize(.small)
                        }
                        Button("2명 분리") {
                            editor.splitPersonAuto(person.id)
                        }
                        .controlSize(.small)
                        .disabled(person.appearances.count < 2 && editor.lastFaceSamples.count < 2)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Text("관계 요약 (\(graph.edges.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            if graph.edges.isEmpty {
                ContentUnavailableView(
                    "동시·교차 출연 없음",
                    systemImage: "arrow.triangle.branch",
                    description: Text("인물들이 같은 장면에 함께 나오거나 4초 이내로 교차 등장하면 관계가 자동 연결됩니다.")
                )
            } else {
                List {
                    ForEach(graph.edges.filter {
                        focusedPersonID == nil || $0.personAID == focusedPersonID || $0.personBID == focusedPersonID
                    }) { edge in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("\(edge.personAName) ↔ \(edge.personBName)")
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Text(edge.relationLabel)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            HStack(spacing: 8) {
                                if edge.coAppearanceCount > 0 {
                                    Text("공동 \(Int(edge.coAppearanceDuration.rounded()))초 (\(edge.coAppearanceCount)회)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                if edge.dialogueTurnCount > 0 {
                                    Text("교차 \(edge.dialogueTurnCount)회")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("교차 스토리") {
                                    editor.buildDialogueStoryForRelationship(edge)
                                    dismiss()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
                .listStyle(.bordered)
            }
        }
        .padding(12)
    }
}

// MARK: - 인물 민감도 · 캡쳐 앞뒤 여유 · 최소 캡쳐 길이 플로팅 패널

@MainActor
final class PersonCaptureSettingsFloatingPanelController {
    static let shared = PersonCaptureSettingsFloatingPanelController()
    private var panel: NSPanel?

    private init() {}

    func toggle(editor: VideoEditorModel) {
        if let existing = panel, existing.isVisible {
            existing.orderOut(nil)
            return
        }
        show(editor: editor)
    }

    func show(editor: VideoEditorModel) {
        let contentView = PersonCaptureSettingsFloatingView(editor: editor) { [weak self] in
            self?.panel?.orderOut(nil)
        }
        if let existing = panel {
            existing.contentView = NSHostingView(rootView: contentView)
            existing.orderFront(nil)
            return
        }

        let hosting = NSHostingView(rootView: contentView)
        let newPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 340),
            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.title = "인물 캡쳐 · 민감도 설정"
        newPanel.level = .floating
        newPanel.isFloatingPanel = true
        newPanel.hidesOnDeactivate = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        newPanel.isMovableByWindowBackground = true
        newPanel.contentView = hosting
        newPanel.center()
        newPanel.orderFront(nil)
        self.panel = newPanel
    }
}

private struct PersonCaptureSettingsFloatingView: View {
    @Bindable var editor: VideoEditorModel
    let onClose: () -> Void

    @State private var presetNameDraft = ""
    @State private var sensitivityDraft: Double = 0.24
    @State private var padDraft: Double = 0.4
    @State private var minDurationDraft: Double = 0.8

    private var hasCachedSamples: Bool {
        !editor.lastFaceSamples.isEmpty || !editor.lastVoiceSamples.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label("인물 구분 · 캡쳐 조절", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if editor.isReclusteringPeople {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("재분류 중…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(editor.recognizedPeople.isEmpty ? "대기 중" : "\(editor.recognizedPeople.count)명 구분됨")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            // 저장된 프리셋 & 기본 프리셋 빠른 적용
            VStack(alignment: .leading, spacing: 6) {
                Text("설정 · 민감도 프리셋")
                    .font(.caption.weight(.medium))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(editor.savedPersonSettingsPresets) { preset in
                            HStack(spacing: 3) {
                                Button(preset.name) {
                                    editor.applyPersonSettingsPreset(preset)
                                }
                                .buttonStyle(.bordered)
                                .tint(.accentColor)
                                .controlSize(.mini)
                                .help(String(
                                    format: "민감도 %.2f · 앞뒤 ±%.1f초 · 최소 %.1f초 · %@",
                                    preset.preferences.sensitivity,
                                    preset.preferences.capturePadSeconds,
                                    preset.preferences.captureMinDuration,
                                    preset.preferences.captureBoundaryMode.title
                                ))
                                Button {
                                    editor.deletePersonSettingsPreset(id: preset.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .accessibilityLabel("\(preset.name) 프리셋 삭제")
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .help("'\(preset.name)' 프리셋 삭제")
                            }
                            .padding(.trailing, 4)
                        }
                        ForEach(PersonCaptureSettingsPreset.builtInPresets) { preset in
                            Button(preset.name) {
                                editor.applyPersonSettingsPreset(preset)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help(String(
                                format: "민감도 %.2f · 앞뒤 ±%.1f초 · 최소 %.1f초 · %@",
                                preset.preferences.sensitivity,
                                preset.preferences.capturePadSeconds,
                                preset.preferences.captureMinDuration,
                                preset.preferences.captureBoundaryMode.title
                            ))
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(editor.personRecognitionMode == .voice ? "목소리 구분 민감도" : "얼굴 구분 민감도")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Text(String(format: "%.2f", sensitivityDraft))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $sensitivityDraft, in: 0.12...0.45, step: 0.02) { editing in
                    if !editing {
                        editor.faceClusterSensitivity = sensitivityDraft
                        editor.saveCurrentPersonSettingsAsDefault(silent: true)
                        if hasCachedSamples {
                            editor.reclusterDetectedFaces()
                        }
                    }
                }
                .controlSize(.small)
                Text("작을수록 엄격하게 분리 · 클수록 유사 인물을 하나로 묶음")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("캡쳐 길이 기준")
                    .font(.caption.weight(.medium))
                Picker("캡쳐 길이 기준", selection: $editor.faceCaptureBoundaryMode) {
                    ForEach(PersonCaptureBoundaryMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .onChange(of: editor.faceCaptureBoundaryMode) { _, _ in
                    editor.saveCurrentPersonSettingsAsDefault(silent: true)
                    if hasCachedSamples {
                        editor.reclusterDetectedFaces()
                    }
                }
                if editor.faceCaptureBoundaryMode == .dialogueSentence {
                    Text("캡쳐 순간과 겹치는 자막 대사가 끝날 때까지 자동으로 연장해 말끝이 잘리지 않습니다 (대사 없는 구간은 아래 시간 기준 적용).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("캡쳐 앞뒤 여유")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Text(String(format: "±%.1f초", padDraft))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $padDraft, in: 0.0...5.0, step: 0.2) { editing in
                    if !editing {
                        editor.faceCapturePadSeconds = padDraft
                        editor.saveCurrentPersonSettingsAsDefault(silent: true)
                        if hasCachedSamples {
                            editor.reclusterDetectedFaces()
                        }
                    }
                }
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("최소 캡쳐 길이")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Text(String(format: "%.1f초", minDurationDraft))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $minDurationDraft, in: 0.5...10.0, step: 0.5) { editing in
                    if !editing {
                        editor.faceCaptureMinDuration = minDurationDraft
                        editor.saveCurrentPersonSettingsAsDefault(silent: true)
                        if hasCachedSamples {
                            editor.reclusterDetectedFaces()
                        }
                    }
                }
                .controlSize(.small)
            }

            // 현재 설정을 이름 붙여 프리셋으로 저장
            HStack(spacing: 6) {
                TextField("프리셋 이름 (예: 브이로그 2인)", text: $presetNameDraft)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.mini)
                Button("프리셋 저장", systemImage: "square.and.arrow.down") {
                    editor.savePersonSettingsPreset(name: presetNameDraft)
                    presetNameDraft = ""
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("현재 민감도·캡쳐 설정을 프리셋으로 저장해 언제든 원클릭 적용")
            }

            if !editor.personSettingsSavedNotice.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption2)
                    Text(editor.personSettingsSavedNotice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Divider()

            HStack(spacing: 6) {
                Button("기본값 저장") {
                    editor.saveCurrentPersonSettingsAsDefault(silent: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("현재 민감도·캡쳐 설정을 앱 기본값으로 저장 (재시작 후에도 유지)")

                Button("초기화") {
                    editor.faceClusterSensitivity = 0.24
                    editor.faceCaptureBoundaryMode = .fixedTime
                    editor.faceCapturePadSeconds = 0.4
                    editor.faceCaptureMinDuration = 0.8
                    editor.saveCurrentPersonSettingsAsDefault(silent: true)
                    editor.personSettingsSavedNotice = "초기 기본값으로 복원됨"
                    if hasCachedSamples {
                        editor.reclusterDetectedFaces()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if hasCachedSamples {
                    Button("재분류") {
                        editor.reclusterDetectedFaces()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button("닫기", action: onClose)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 350)
        .onAppear {
            sensitivityDraft = editor.faceClusterSensitivity
            padDraft = editor.faceCapturePadSeconds
            minDurationDraft = editor.faceCaptureMinDuration
        }
        .onChange(of: editor.faceClusterSensitivity) { _, newValue in
            if abs(sensitivityDraft - newValue) > 0.0001 { sensitivityDraft = newValue }
        }
        .onChange(of: editor.faceCapturePadSeconds) { _, newValue in
            if abs(padDraft - newValue) > 0.0001 { padDraft = newValue }
        }
        .onChange(of: editor.faceCaptureMinDuration) { _, newValue in
            if abs(minDurationDraft - newValue) > 0.0001 { minDurationDraft = newValue }
        }
    }
}

// MARK: - 얼굴 ↔ 목소리 동일인 추정 & 매핑 시트

struct FaceVoiceMappingSheetView: View {
    @Environment(\.dismiss) private var dismiss
    let editor: VideoEditorModel
    let includeMediaBin: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("얼굴 ↔ 목소리 동일인 추정 매핑", systemImage: "person.wave.2")
                    .font(.headline)
                Spacer()
                Button("다시 추정", systemImage: "arrow.clockwise") {
                    editor.refreshFaceVoiceMappings(includeMediaBin: includeMediaBin)
                }
                .controlSize(.small)
                .disabled(editor.isScanningPeople)
            }

            Text("단독 등장 시 발화 겹침(2.5×)과 배타적 일치도를 계산해 각 목소리 화자가 어느 얼굴 인물과 동일인인지 추정합니다. 아래에서 매핑을 확인하거나 직접 변경한 뒤 적용할 수 있습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if editor.isScanningPeople {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: editor.personScanProgress)
                    Text(editor.personScanStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            } else if editor.faceVoiceMappings.isEmpty {
                ContentUnavailableView(
                    "추정할 얼굴·목소리 데이터가 없습니다",
                    systemImage: "waveform.and.person.filled",
                    description: Text("상단의 '다시 추정'을 누르면 얼굴과 목소리를 함께 분석해 동일인을 자동 매핑합니다.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(editor.faceVoiceMappings) { item in
                        mappingRow(item)
                    }
                }
                .listStyle(.bordered)
            }

            HStack {
                Text("얼굴 \(editor.lastFacePeople.count)명 · 목소리 \(editor.lastVoicePeople.count)명")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("매핑 적용") {
                    editor.applyCurrentFaceVoiceMappings()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(editor.isScanningPeople || editor.faceVoiceMappings.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 600, height: 460)
    }

    @ViewBuilder
    private func mappingRow(_ item: PersonStoryEngine.FaceVoiceMappingCandidate) -> some View {
        let matchedFace = editor.lastFacePeople.first { $0.id == item.facePersonID }
        let matchedVoice = editor.lastVoicePeople.first { $0.id == item.voicePersonID }
        let pct = Int((item.confidence * 100).rounded())

        HStack(spacing: 10) {
            Button {
                editor.toggleFaceVoiceMappingApproval(voiceID: item.voicePersonID)
            } label: {
                Image(systemName: item.isApproved && item.facePersonID != nil ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(item.isApproved && item.facePersonID != nil ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .disabled(item.facePersonID == nil)

            // 목소리 화자 정보
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(item.voicePersonName)
                        .font(.callout.weight(.semibold))
                    if let firstSeg = matchedVoice?.appearances.first {
                        Button {
                            editor.previewSourceTime(sourcePath: firstSeg.sourcePath, startTime: firstSeg.startTime)
                        } label: {
                            Image(systemName: "play.circle")
                                .font(.caption)
                        }
                        .accessibilityLabel("이 목소리 화자의 대표 발화 구간 미리듣기")
                        .buttonStyle(.borderless)
                        .help("이 목소리 화자의 대표 발화 구간 미리듣기")
                    }
                }
                Text(item.evidenceSummary)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 185, alignment: .leading)

            Image(systemName: "arrow.left.arrow.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)

            // 매핑된 얼굴 썸네일 + 수동 선택 피커
            HStack(spacing: 8) {
                if let face = matchedFace, let img = face.thumbnailJPEGData.flatMap(NSImage.init(data:)) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 32, height: 32)
                        .clipShape(Circle())
                } else {
                    Circle()
                        .fill(Color.secondary.opacity(0.18))
                        .frame(width: 32, height: 32)
                        .overlay {
                            Image(systemName: "person.fill.questionmark")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                }

                Picker("", selection: Binding<UUID?>(
                    get: { item.facePersonID },
                    set: { newFaceID in
                        editor.updateFaceVoiceMapping(voiceID: item.voicePersonID, assignedFaceID: newFaceID)
                    }
                )) {
                    Text("매핑 안 함 (화면 밖 화자)").tag(nil as UUID?)
                    ForEach(editor.lastFacePeople) { face in
                        Text(face.name).tag(Optional(face.id))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            }

            Spacer(minLength: 4)

            if item.facePersonID != nil {
                Text("\(pct)%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (pct >= 70 ? Color.green : pct >= 45 ? Color.orange : Color.secondary).opacity(0.18),
                        in: Capsule()
                    )
                    .foregroundStyle(pct >= 70 ? .green : pct >= 45 ? .orange : .secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
