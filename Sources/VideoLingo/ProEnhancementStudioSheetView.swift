import SwiftUI
import VideoLingoCore

/// 보강 A/B/C 통합 스튜디오 시트:
/// 1) 고급 색상 보정(LUT·HSL·컬러휠·곡선) 2) AI 대사복원·잔향제거·채널 EQ 믹서
/// 3) 동적 리프레임·모션 트래킹 4) 영상 전체 디자인 템플릿 5) 효과음·온라인 스톡 검색
struct ProEnhancementStudioSheetView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case colorGrading
        case audioMixer
        case tracking
        case templates
        case stockMedia

        var id: String { rawValue }
        var title: String {
            switch self {
            case .colorGrading: "색상 · LUT"
            case .audioMixer: "AI 음성 · EQ"
            case .tracking: "리프레임 · 추적"
            case .templates: "디자인 템플릿"
            case .stockMedia: "효과음 · 스톡"
            }
        }
    }

    @Bindable var editor: VideoEditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: Tab

    // 모션 트래킹 입력 상태
    @State private var trackKind: MotionAttachmentKind = .text
    @State private var trackText: String = "여기에 주목!"
    @State private var trackEmoji: String = "🔥"
    @State private var trackImagePath: String?
    @State private var trackStartX: Double = 0.5
    @State private var trackStartY: Double = 0.4
    @State private var trackDuration: Double = 5.0

    // 온라인 스톡 검색 상태
    @State private var stockQuery: String = ""

    init(editor: VideoEditorModel, initialTab: Tab = .colorGrading) {
        self.editor = editor
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("고급 편집 스튜디오", systemImage: "wand.and.stars")
                    .font(.headline)
                Spacer()
                Picker("스튜디오 탭", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 470)
            }

            Divider()

            switch selectedTab {
            case .colorGrading:
                colorGradingTab
            case .audioMixer:
                audioMixerTab
            case .tracking:
                trackingTab
            case .templates:
                templatesTab
            case .stockMedia:
                stockMediaTab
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
                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 760, height: 620)
        .onDisappear { editor.stopAudioAudition() }
    }

    // MARK: - 1. 고급 색상 보정 (LUT · HSL · 컬러 휠 · 톤 커브)

    private var colorGradingTab: some View {
        let adv = editor.project.colorEffect.advanced ?? AdvancedColorGradingConfig()
        return ScrollView {
            Form {
                Section("3D LUT 프리셋 & 외부 .cube LUT") {
                    Picker("내장 LUT 프리셋", selection: Binding(
                        get: { adv.lutPreset },
                        set: { p in editor.updateAdvancedColorGrading(immediatePreview: true) { $0.lutPreset = p; $0.customCubeLUTPath = nil } }
                    )) {
                        ForEach(BuiltInLUTPreset.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }

                    HStack {
                        if let cubePath = adv.customCubeLUTPath, !cubePath.isEmpty {
                            Label(URL(fileURLWithPath: cubePath).lastPathComponent, systemImage: "cube.fill")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                            Button("해제", role: .destructive) {
                                editor.updateAdvancedColorGrading(immediatePreview: true) { $0.customCubeLUTPath = nil }
                            }
                            .controlSize(.mini)
                        } else {
                            Text("커스텀 .cube 3D LUT 파일을 불러올 수 있습니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(".cube 파일 열기…") {
                            editor.chooseCubeLUTWithPanel()
                        }
                        .controlSize(.small)
                    }
                }

                Section("HSL 색상 보정") {
                    LabeledContent("색조 회전 (\(Int(adv.hueShiftDegrees.rounded()))°)") {
                        Slider(value: Binding(
                            get: { adv.hueShiftDegrees },
                            set: { v in editor.updateAdvancedColorGrading { $0.hueShiftDegrees = v } }
                        ), in: -180...180)
                    }
                    LabeledContent("HSL 채도 (\(String(format: "%+.0f%%", adv.hslSaturationDelta * 100)))") {
                        Slider(value: Binding(
                            get: { adv.hslSaturationDelta },
                            set: { v in editor.updateAdvancedColorGrading { $0.hslSaturationDelta = v } }
                        ), in: -1.0...1.0)
                    }
                    LabeledContent("HSL 명도 (\(String(format: "%+.0f%%", adv.hslLuminanceDelta * 100)))") {
                        Slider(value: Binding(
                            get: { adv.hslLuminanceDelta },
                            set: { v in editor.updateAdvancedColorGrading { $0.hslLuminanceDelta = v } }
                        ), in: -0.5...0.5)
                    }
                }

                Section("3-Way 컬러 휠 (Shadows / Midtones / Highlights)") {
                    wheelRow("어두운 영역 (Shadows)", wheel: adv.shadowsWheel) { w in
                        editor.updateAdvancedColorGrading { $0.shadowsWheel = w }
                    }
                    wheelRow("중간 톤 (Midtones)", wheel: adv.midtonesWheel) { w in
                        editor.updateAdvancedColorGrading { $0.midtonesWheel = w }
                    }
                    wheelRow("밝은 영역 (Highlights)", wheel: adv.highlightsWheel) { w in
                        editor.updateAdvancedColorGrading { $0.highlightsWheel = w }
                    }
                }

                Section("5포인트 색상 톤 커브") {
                    LabeledContent("블랙 (\(String(format: "%.2f", adv.toneCurve.blacks)))") {
                        Slider(value: Binding(get: { adv.toneCurve.blacks }, set: { v in editor.updateAdvancedColorGrading { $0.toneCurve.blacks = v } }), in: 0.0...0.25)
                    }
                    LabeledContent("섀도우 (\(String(format: "%.2f", adv.toneCurve.shadows)))") {
                        Slider(value: Binding(get: { adv.toneCurve.shadows }, set: { v in editor.updateAdvancedColorGrading { $0.toneCurve.shadows = v } }), in: 0.05...0.45)
                    }
                    LabeledContent("미드톤 (\(String(format: "%.2f", adv.toneCurve.midtones)))") {
                        Slider(value: Binding(get: { adv.toneCurve.midtones }, set: { v in editor.updateAdvancedColorGrading { $0.toneCurve.midtones = v } }), in: 0.25...0.75)
                    }
                    LabeledContent("하이라이트 (\(String(format: "%.2f", adv.toneCurve.highlights)))") {
                        Slider(value: Binding(get: { adv.toneCurve.highlights }, set: { v in editor.updateAdvancedColorGrading { $0.toneCurve.highlights = v } }), in: 0.55...0.95)
                    }
                    LabeledContent("화이트 (\(String(format: "%.2f", adv.toneCurve.whites)))") {
                        Slider(value: Binding(get: { adv.toneCurve.whites }, set: { v in editor.updateAdvancedColorGrading { $0.toneCurve.whites = v } }), in: 0.75...1.0)
                    }
                    HStack {
                        Spacer()
                        Button("고급 색상 초기화", role: .destructive) {
                            editor.updateAdvancedColorGrading(immediatePreview: true) { $0 = AdvancedColorGradingConfig() }
                        }
                        .controlSize(.small)
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    private func wheelRow(_ title: String, wheel: ColorWheelRGB, onChange: @escaping (ColorWheelRGB) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.medium))
            HStack(spacing: 8) {
                Text("R").font(.caption2).foregroundStyle(.red)
                Slider(value: Binding(get: { wheel.r }, set: { var w = wheel; w.r = $0; onChange(w) }), in: -0.35...0.35)
                Text("G").font(.caption2).foregroundStyle(.green)
                Slider(value: Binding(get: { wheel.g }, set: { var w = wheel; w.g = $0; onChange(w) }), in: -0.35...0.35)
                Text("B").font(.caption2).foregroundStyle(.blue)
                Slider(value: Binding(get: { wheel.b }, set: { var w = wheel; w.b = $0; onChange(w) }), in: -0.35...0.35)
            }
            .controlSize(.mini)
        }
    }

    // MARK: - 2. AI 대사 복원 · 잔향 제거 & 채널별 EQ 믹서

    private var audioMixerTab: some View {
        let voice = editor.project.exportOptions.voiceEnhancement
        let channels: [AudioBGMTrack] = ([editor.project.bgmTrack].compactMap { $0 }) + editor.project.audioTracks

        return ScrollView {
            Form {
                Section("AI 음성 정리 (대사 복원 · 노이즈 제거 · 잔향 제거)") {
                    Toggle("적응형 배경 잡음 제거 (FFT Noise Reduction)", isOn: Binding(
                        get: { voice.enableNoiseReduction },
                        set: { v in editor.updateVoiceEnhancement { $0.enableNoiseReduction = v } }
                    ))
                    Toggle("AI 대사 명료도 복원 (Voice Clarity + 다이나믹 컴프레서)", isOn: Binding(
                        get: { voice.enableVoiceRestoration },
                        set: { v in editor.updateVoiceEnhancement { $0.enableVoiceRestoration = v } }
                    ))
                    Toggle("실내 울림 · 잔향 제거 (De-reverb + 룸 공진 감쇠)", isOn: Binding(
                        get: { voice.enableDereverb },
                        set: { v in editor.updateVoiceEnhancement { $0.enableDereverb = v } }
                    ))
                    if voice.isActive {
                        LabeledContent("처리 강도 (\(Int((voice.strength * 100).rounded()))%)") {
                            Slider(value: Binding(
                                get: { voice.strength },
                                set: { v in editor.updateVoiceEnhancement { $0.strength = v } }
                            ), in: 0.2...1.0)
                        }
                        HStack(spacing: 8) {
                            Button {
                                editor.auditionVoiceEnhancement(bypass: false)
                            } label: {
                                Label("AI 음성 미리듣기 (8초)", systemImage: "waveform.and.magnifyingglass")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(editor.isAuditioningVoice || editor.project.clips.isEmpty)

                            Button {
                                editor.auditionVoiceEnhancement(bypass: true)
                            } label: {
                                Label("원본 비교", systemImage: "ear")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(editor.isAuditioningVoice || editor.project.clips.isEmpty)

                            Button("정지") {
                                editor.stopAudioAudition()
                            }
                            .controlSize(.small)

                            if editor.isAuditioningVoice {
                                ProgressView().controlSize(.small)
                            }
                            Spacer()
                        }
                        if let err = editor.auditionVoiceError {
                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

                Section("채널별 3밴드 EQ 오디오 믹서 (\(channels.count)개 오디오 트랙)") {
                    if channels.isEmpty {
                        Text("BGM 또는 A2/A3 오디오 트랙을 추가하면 각 채널별로 개별 3밴드 EQ를 조절할 수 있습니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button(editor.isPlaying ? "일시 정지" : "믹스 재생") { editor.togglePlayback() }
                        ForEach(channels) { track in
                            RealtimeStripView(editor: editor, track: track)
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    // MARK: - 3. 동적 리프레임 (움직이는 인물 추적) & 모션 트래킹 부착물

    private var trackingTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("동적 자동 리프레임 (움직이는 인물 실시간 추적)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Apple Vision으로 영상 전체에서 움직이는 주인공 얼굴의 가로 좌표를 추적해 9:16 숏폼 크롭 카메라가 부드럽게 따라갑니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
                            Button {
                                editor.runDynamicReframeTracking()
                            } label: {
                                Label("움직이는 인물 추적 실행", systemImage: "viewfinder.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(editor.isRunningDynamicTracking || editor.project.clips.isEmpty)

                            if let track = editor.project.dynamicReframe, track.isActive {
                                Label("\(track.points.count)포인트 활성", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                                Button("해제", role: .destructive) {
                                    editor.clearDynamicReframe()
                                }
                                .controlSize(.small)
                            }
                            Spacer()
                        }
                    }
                    .padding(6)
                }

                GroupBox("객체 모션 트래킹 (자막 · 스티커 · 이미지를 움직이는 물체에 부착)") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Picker("유형", selection: $trackKind) {
                                Text("추적 자막").tag(MotionAttachmentKind.text)
                                Text("추적 스티커").tag(MotionAttachmentKind.sticker)
                                Text("추적 이미지").tag(MotionAttachmentKind.image)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 260)

                            if trackKind == .text {
                                TextField("물체에 붙일 자막", text: $trackText)
                                    .textFieldStyle(.roundedBorder)
                                    .controlSize(.small)
                            } else if trackKind == .sticker {
                                HStack(spacing: 4) {
                                    ForEach(["🔥", "✨", "👀", "❤️", "🎯", "💥"], id: \.self) { em in
                                        Button(em) { trackEmoji = em }
                                            .buttonStyle(.bordered)
                                            .tint(trackEmoji == em ? Color.accentColor : nil)
                                            .controlSize(.small)
                                    }
                                }
                            } else {
                                HStack(spacing: 6) {
                                    Button("이미지 선택…") {
                                        if let picked = editor.chooseMotionTrackingImageWithPanel() {
                                            trackImagePath = picked
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    if let path = trackImagePath {
                                        Text(URL(fileURLWithPath: path).lastPathComponent)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    } else {
                                        Text("PNG/JPG/GIF 등 선택")
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                        }

                        HStack(spacing: 12) {
                            Text("시작 X \(Int((trackStartX * 100).rounded()))%").font(.caption2.monospacedDigit())
                            Slider(value: $trackStartX, in: 0.1...0.9).controlSize(.mini)
                            Text("Y \(Int((trackStartY * 100).rounded()))%").font(.caption2.monospacedDigit())
                            Slider(value: $trackStartY, in: 0.1...0.9).controlSize(.mini)
                            Text("길이 \(String(format: "%.1f초", trackDuration))").font(.caption2.monospacedDigit())
                            Slider(value: $trackDuration, in: 1.0...15.0, step: 0.5).controlSize(.mini).frame(width: 90)
                        }

                        HStack {
                            Text("현재 플레이헤드(\(StorySourceTimeRangeSpec.formatTimecode(editor.currentTime)))에서 추적 시작")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                editor.createMotionTrackedAttachment(
                                    kind: trackKind,
                                    text: trackText,
                                    stickerEmoji: trackEmoji,
                                    imagePath: trackImagePath,
                                    initialX: trackStartX,
                                    initialY: trackStartY,
                                    duration: trackDuration
                                )
                            } label: {
                                Label("물체 추적 및 부착", systemImage: "scope")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(editor.isRunningDynamicTracking || editor.project.clips.isEmpty || (trackKind == .image && (trackImagePath?.isEmpty ?? true)))
                        }

                        if !editor.project.trackedAttachments.isEmpty {
                            Divider()
                            ForEach(editor.project.trackedAttachments) { item in
                                HStack {
                                    Text(
                                        item.kind == .sticker
                                            ? item.stickerEmoji
                                            : (item.kind == .image
                                                ? "🖼️ \(item.imagePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "이미지")"
                                                : "💬 \(item.text)")
                                    )
                                        .font(.callout.weight(.medium))
                                    Text("\(StorySourceTimeRangeSpec.formatTimecode(item.startTime))~\(StorySourceTimeRangeSpec.formatTimecode(item.endTime)) · \(item.points.count)pt")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("이동") { editor.seek(to: item.startTime) }
                                        .controlSize(.mini)
                                    Button("삭제", systemImage: "trash", role: .destructive) {
                                        editor.removeMotionTrackedAttachment(id: item.id)
                                    }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                    .padding(6)
                }

                if editor.isRunningDynamicTracking {
                    HStack(spacing: 8) {
                        ProgressView(value: editor.dynamicTrackingProgress)
                            .progressViewStyle(.linear)
                        Text(editor.dynamicTrackingStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("취소", role: .cancel) {
                            editor.cancelDynamicTracking()
                        }
                        .controlSize(.mini)
                    }
                }
                if let err = editor.dynamicTrackingError {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    // MARK: - 4. 영상 전체 디자인 템플릿 (6종)

    private var templatesTab: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(VideoDesignTemplate.allCases) { tpl in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label(tpl.title, systemImage: tpl.symbol)
                                .font(.callout.weight(.semibold))
                            Spacer()
                            Button("적용") {
                                editor.applyVideoDesignTemplate(tpl)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        Text(tpl.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    // MARK: - 5. 프로 효과음(SFX) & 온라인 스톡 영상 라이브러리

    private var stockMediaTab: some View {
        @Bindable var editor = editor
        return VStack(alignment: .leading, spacing: 12) {
            GroupBox("즉시 사용 프로 효과음 (SFX) — 현재 플레이헤드 위치에 바로 삽입") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(OnlineStockMediaService.builtInSFXCatalog) { sfx in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(sfx.title).font(.caption.weight(.medium))
                                Text("\(sfx.category) · \(String(format: "%.2f초", sfx.duration))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                editor.previewBuiltInSFX(sfx)
                            } label: {
                                Image(systemName: editor.previewingSFXID == sfx.id ? "stop.fill" : "play.fill")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .help(editor.previewingSFXID == sfx.id ? "미리듣기 정지" : "효과음 미리듣기")
                            Button("삽입", systemImage: "plus.circle.fill") {
                                editor.insertBuiltInSFXAtPlayhead(sfx)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(6)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                .padding(4)
            }

            GroupBox("온라인 스톡 영상 검색 (Pexels 무료 API)") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        SecureField("Pexels API 키 (무료 발급)", text: $editor.pexelsAPIKey)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 210)
                        TextField("영문/키워드 검색 (예: city night, ocean, office)", text: $stockQuery)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .onSubmit { editor.searchOnlineStockVideos(query: stockQuery) }
                        Button("검색") {
                            editor.searchOnlineStockVideos(query: stockQuery)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(editor.isSearchingStock || stockQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let err = editor.stockError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if editor.isSearchingStock {
                        ProgressView("스톡 영상 검색/다운로드 중…")
                            .controlSize(.small)
                    } else if !editor.stockSearchResults.isEmpty {
                        List(editor.stockSearchResults) { item in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).font(.callout.weight(.medium)).lineLimit(1)
                                    Text("\(item.provider) · \(String(format: "%.0f초", item.duration))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("다운로드 후 빈에 추가") {
                                    editor.downloadAndAddStockVideoToBin(item)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .frame(height: 150)
                        .listStyle(.bordered)
                    }
                }
                .padding(4)
            }
        }
    }
}

// MARK: - 프리뷰 캔버스용 실시간 모션 트래킹 부착물 오버레이

struct EditorMotionTrackingPreviewOverlay: View {
    let editor: VideoEditorModel

    var body: some View {
        let attachments = editor.project.trackedAttachments
        if !attachments.isEmpty {
            GeometryReader { geo in
                ForEach(attachments) { item in
                    if let pt = item.position(at: editor.currentTime) {
                        TrackedBadge(item: item)
                            .fixedSize()
                            .scaleEffect(geo.size.height / 720 * pt.scale)
                        .position(x: geo.size.width * pt.x, y: geo.size.height * pt.y)
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

struct RealtimeStripView: View {
    let editor: VideoEditorModel
    let track: AudioBGMTrack
    @State private var draft: AudioChannelEQConfig?
    private var eq: AudioChannelEQConfig { draft ?? track.channelEQ ?? AudioChannelEQConfig() }
    private func save() {
        guard let draft else { return }
        editor.updateAudioTrackChannelEQ(trackID: track.id) { $0 = draft }
        let committed=editor.project.audioTracks.first(where:{$0.id==track.id}) ?? editor.project.bgmTrack
        if let committed, committed.id==track.id {editor.channelBus.set(track.id,committed.channelEQ ?? .init())}
        self.draft = nil
    }
    private func slider(_ label: String, _ range: ClosedRange<Double>, _ get: @escaping (AudioChannelEQConfig) -> Double,
                        _ set: @escaping (inout AudioChannelEQConfig, Double) -> Void) -> some View {
        HStack {
            Text(label).frame(width: 70, alignment: .leading)
            Slider(value: Binding(get: { get(eq) }, set: { value in
                var next = eq
                set(&next,value)
                draft = next
                editor.channelBus.set(track.id,next)
            }), in: range, step: 1, onEditingChanged: { if !$0 { save() } }).accessibilityLabel(label)
            Text(String(format: "%.0f",get(eq))).monospacedDigit().frame(width: 35)
        }.font(.caption)
    }
    var body: some View {
        VStack {
            HStack {
                Text(track.displayName).lineLimit(1)
                Spacer()
                Button(track.isMuted ? "음소거 해제" : "음소거") {
                    if editor.project.bgmTrack?.id == track.id {
                        editor.updateBGMTrack { $0.isMuted.toggle() }
                    } else { editor.editAudio(track.id) { $0.isMuted.toggle() } }
                }
                if editor.project.bgmTrack?.id != track.id {
                    Button(track.isSolo == true ? "솔로 해제" : "솔로") {
                        editor.editAudioLane(track.lane) { $0.isSolo = track.isSolo != true }
                    }.help("다른 보조 오디오를 음소거합니다. BGM과 원본은 유지합니다.")
                }
                Picker("프리셋", selection: Binding(get: { eq.preset }, set: { p in
                    draft = .from(preset:p)
                    save()
                })) {
                    ForEach(AudioChannelEQPreset.allCases) { Text($0.title).tag($0) }
                }.frame(width: 180)
            }
            slider("게인 dB", -60...6, { $0.trimDB ?? 0 }) { $0.trimDB = $1 }
            slider("좌우 균형", -100...100, { ($0.stereoBalance ?? 0)*100 }) { $0.stereoBalance = $1/100 }
                .help("스테레오 원본 · 왼쪽 −100, 중앙 0, 오른쪽 +100")
            slider("저역 컷 Hz", 0...300, { Double($0.lowCutHz) }) { $0.lowCutHz = Int($1) }
            slider("저음 dB", -12...12, { $0.bassDB }) { $0.bassDB = $1 }
            slider("중음 dB", -12...12, { $0.midDB }) { $0.midDB = $1 }
            slider("고음 dB", -12...12, { $0.trebleDB }) { $0.trebleDB = $1 }
        }.controlSize(.small).onDisappear { save() }
            .disabled(editor.lockedLanes.contains(editor.project.bgmTrack?.id==track.id ? .bgm : .audioLane(track.lane)))
    }
}
