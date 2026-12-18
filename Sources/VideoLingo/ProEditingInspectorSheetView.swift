import SwiftUI
import VideoLingoCore

/// 1단계 전문 수동 편집 시트: 키프레임 편집기 · 속도 곡선 편집기 · 마스크/블렌딩 · 역재생/프리즈/흔들림 보정.
struct ProEditingInspectorSheetView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case keyframes
        case speedCurve
        case maskAndBlend
        case timeAndStab

        var id: String { rawValue }
        var title: String {
            switch self {
            case .keyframes: "키프레임"
            case .speedCurve: "속도 곡선"
            case .maskAndBlend: "마스크 · 블렌딩"
            case .timeAndStab: "역재생 · 프리즈 · 안정화"
            }
        }
    }

    @Bindable var editor: VideoEditorModel
    let clipID: UUID
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTab: Tab
    @State private var selectedKeyframeID: UUID?
    @State private var freezeDuration: Double = 3.0

    init(editor: VideoEditorModel, clipID: UUID, initialTab: Tab = .keyframes) {
        self.editor = editor
        self.clipID = clipID
        _selectedTab = State(initialValue: initialTab)
    }

    private var clip: VideoClipSegment? {
        editor.project.clips.first { $0.id == clipID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label("전문 수동 편집기", systemImage: "slider.horizontal.2.rectangle.and.arrow.trianglehead.2.clockwise.rotate.90")
                        .font(.headline)
                    if let clip {
                        Text("\(clip.displayName) · \(String(format: "%.1f", clip.effectiveDuration))초")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Picker("도구", selection: $selectedTab) {
                    ForEach(Tab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 400)
            }

            Divider()

            if let clip {
                switch selectedTab {
                case .keyframes:
                    keyframeEditorTab(clip)
                case .speedCurve:
                    speedCurveEditorTab(clip)
                case .maskAndBlend:
                    maskAndBlendTab(clip)
                case .timeAndStab:
                    timeAndStabilizationTab(clip)
                }
            } else {
                ContentUnavailableView(
                    "선택된 클립을 찾을 수 없습니다",
                    systemImage: "film",
                    description: Text("타임라인에서 편집할 클립을 선택한 뒤 다시 열어 주세요.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            HStack {
                if let clip {
                    proEffectBadges(clip)
                }
                Spacer()
                Button("닫기") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 720, height: 580)
    }

    // MARK: - 1. 키프레임 편집기

    private func keyframeEditorTab(_ clip: VideoClipSegment) -> some View {
        let sorted = clip.keyframes.sorted { $0.normalizedTime < $1.normalizedTime }
        let activeKF = sorted.first(where: { $0.id == selectedKeyframeID }) ?? sorted.first
        let currentNorm = editor.activePlayheadClipNormalizedTime?.clip.id == clip.id
            ? (editor.activePlayheadClipNormalizedTime?.normalizedTime ?? 0.5)
            : 0.5

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 원클릭 프리셋 바
                HStack(spacing: 6) {
                    Text("모션 프리셋")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(ClipKeyframePreset.allCases) { preset in
                        Button(preset.title) {
                            editor.applyKeyframePreset(preset, to: clip.id)
                            selectedKeyframeID = editor.project.clips.first(where: { $0.id == clip.id })?.keyframes.first?.id
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Spacer()
                    if !clip.keyframes.isEmpty {
                        Button("초기화", role: .destructive) {
                            editor.clearKeyframes(for: clip.id)
                            selectedKeyframeID = nil
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                }

                // 키프레임 타임라인 트랙
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("키프레임 타임라인 (\(sorted.count)개)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            editor.upsertKeyframe(clipID: clip.id, normalizedTime: currentNorm)
                            if let added = editor.project.clips.first(where: { $0.id == clip.id })?.keyframes.min(by: { abs($0.normalizedTime - currentNorm) < abs($1.normalizedTime - currentNorm) }) {
                                selectedKeyframeID = added.id
                            }
                        } label: {
                            Label("현재 위치(\(Int((currentNorm * 100).rounded()))%)에 키프레임 추가", systemImage: "diamond.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(.quaternary)
                                .frame(height: 36)

                            // 눈금선
                            ForEach([0.0, 0.25, 0.5, 0.75, 1.0], id: \.self) { mark in
                                Rectangle()
                                    .fill(.secondary.opacity(0.25))
                                    .frame(width: 1, height: 36)
                                    .offset(x: max(0, geo.size.width * mark - 0.5))
                            }

                            // 다이아몬드 키프레임 마커
                            ForEach(sorted) { kf in
                                let isSel = kf.id == activeKF?.id
                                Button {
                                    selectedKeyframeID = kf.id
                                } label: {
                                    Image(systemName: "diamond.fill")
                                        .font(.system(size: isSel ? 14 : 11))
                                        .foregroundStyle(isSel ? Color.accentColor : Color.orange)
                                }
                                .buttonStyle(.plain)
                                .offset(x: max(2, min(geo.size.width - 16, geo.size.width * kf.normalizedTime - 7)))
                                .help("\(Int((kf.normalizedTime * 100).rounded()))% · 확대 \(String(format: "%.2fx", kf.scale))")
                            }
                        }
                    }
                    .frame(height: 38)
                }

                // 선택된 키프레임 속성 편집
                if let kf = activeKF {
                    GroupBox("선택 키프레임 (\(Int((kf.normalizedTime * 100).rounded()))% 지점)") {
                        VStack(alignment: .leading, spacing: 10) {
                            keyframeSlider(label: "시각 위치", value: kf.normalizedTime, range: 0...1, display: "\(Int((kf.normalizedTime * 100).rounded()))%") { v in
                                editor.updateClip(id: clip.id) { c in
                                    if let i = c.keyframes.firstIndex(where: { $0.id == kf.id }) {
                                        c.keyframes[i].normalizedTime = v
                                        c.keyframes.sort { $0.normalizedTime < $1.normalizedTime }
                                    }
                                }
                            }
                            keyframeSlider(label: "확대/축소", value: kf.scale, range: 0.5...2.5, display: String(format: "%.2fx", kf.scale)) { v in
                                editor.upsertKeyframe(clipID: clip.id, normalizedTime: kf.normalizedTime, scale: v)
                            }
                            keyframeSlider(label: "가로 이동 (X)", value: kf.offsetX, range: -0.5...0.5, display: String(format: "%+.0f%%", kf.offsetX * 100)) { v in
                                editor.upsertKeyframe(clipID: clip.id, normalizedTime: kf.normalizedTime, offsetX: v)
                            }
                            keyframeSlider(label: "세로 이동 (Y)", value: kf.offsetY, range: -0.5...0.5, display: String(format: "%+.0f%%", kf.offsetY * 100)) { v in
                                editor.upsertKeyframe(clipID: clip.id, normalizedTime: kf.normalizedTime, offsetY: v)
                            }
                            keyframeSlider(label: "회전 각도", value: kf.rotationDegrees, range: -45...45, display: String(format: "%+.1f°", kf.rotationDegrees)) { v in
                                editor.upsertKeyframe(clipID: clip.id, normalizedTime: kf.normalizedTime, rotationDegrees: v)
                            }
                            keyframeSlider(label: "불투명도", value: kf.opacity, range: 0...1, display: "\(Int((kf.opacity * 100).rounded()))%") { v in
                                editor.upsertKeyframe(clipID: clip.id, normalizedTime: kf.normalizedTime, opacity: v)
                            }

                            HStack {
                                Picker("이징 곡선", selection: Binding(
                                    get: { kf.easing },
                                    set: { editor.upsertKeyframe(clipID: clip.id, normalizedTime: kf.normalizedTime, easing: $0) }
                                )) {
                                    ForEach(KeyframeEasing.allCases) { e in
                                        Text(e.title).tag(e)
                                    }
                                }
                                .frame(maxWidth: 240)
                                .controlSize(.small)

                                Spacer()

                                Button("이 키프레임 삭제", systemImage: "trash", role: .destructive) {
                                    editor.removeKeyframe(clipID: clip.id, keyframeID: kf.id)
                                    selectedKeyframeID = nil
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(8)
                    }
                } else {
                    ContentUnavailableView(
                        "키프레임이 없습니다",
                        systemImage: "diamond",
                        description: Text("상단 모션 프리셋을 선택하거나 '키프레임 추가' 버튼을 눌러 줌·패닝·회전·페이드 애니메이션을 만드세요.")
                    )
                    .frame(height: 180)
                }
            }
        }
    }

    private func keyframeSlider(
        label: String,
        value: Double,
        range: ClosedRange<Double>,
        display: String,
        onChange: @escaping (Double) -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .leading)
            Slider(
                value: Binding(get: { value }, set: { onChange($0) }),
                in: range
            )
            .controlSize(.small)
            Text(display)
                .font(.caption.monospacedDigit())
                .frame(width: 52, alignment: .trailing)
        }
    }

    // MARK: - 2. 속도 곡선 편집기 (Interactive Canvas)

    private func speedCurveEditorTab(_ clip: VideoClipSegment) -> some View {
        let curve = clip.speedCurve ?? SpeedCurveConfig(preset: .none)
        let sortedPoints = curve.points.sorted { $0.normalizedPosition < $1.normalizedPosition }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text("속도 프리셋")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(SpeedCurvePreset.allCases.filter { $0 != .custom }) { preset in
                            let selected = curve.preset == preset
                            Button(preset.title) {
                                editor.applySpeedCurvePreset(preset, to: clip.id)
                            }
                            .buttonStyle(.bordered)
                            .tint(selected ? Color.accentColor : nil)
                            .controlSize(.small)
                        }
                    }
                }
            }

            // 인터랙티브 속도 곡선 그래프 (0.25x ~ 4.0x)
            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("제어점을 위/아래로 드래그해 속도(0.25x ~ 4.0x)를 조절하세요")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("제어점 추가", systemImage: "plus.circle") {
                            editor.addSpeedCurvePoint(clipID: clip.id, at: 0.5, rate: 0.6)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(sortedPoints.count >= 8)
                    }

                    GeometryReader { geo in
                        let w = max(1, geo.size.width)
                        let h = max(1, geo.size.height)
                        let yForRate: (Double) -> CGFloat = { r in
                            let norm = (min(4.0, max(0.25, r)) - 0.25) / 3.75
                            return h * (1.0 - norm)
                        }
                        let rateForY: (CGFloat) -> Double = { y in
                            let norm = 1.0 - min(1.0, max(0.0, Double(y / h)))
                            return 0.25 + norm * 3.75
                        }

                        ZStack {
                            // 1.0x 기준선 + 그리드
                            Canvas { ctx, size in
                                let oneY = yForRate(1.0)
                                var refPath = Path()
                                refPath.move(to: CGPoint(x: 0, y: oneY))
                                refPath.addLine(to: CGPoint(x: size.width, y: oneY))
                                ctx.stroke(refPath, with: .color(.secondary.opacity(0.4)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                                // 속도 곡선 선 + 채우기
                                guard sortedPoints.count >= 2 else { return }
                                var linePath = Path()
                                for (idx, pt) in sortedPoints.enumerated() {
                                    let cgPt = CGPoint(x: size.width * pt.normalizedPosition, y: yForRate(pt.rate))
                                    if idx == 0 { linePath.move(to: cgPt) } else { linePath.addLine(to: cgPt) }
                                }
                                ctx.stroke(linePath, with: .color(.accentColor), lineWidth: 2.5)
                            }

                            // 드래그 가능한 제어점 핸들
                            ForEach(sortedPoints) { pt in
                                let cx = w * pt.normalizedPosition
                                let cy = yForRate(pt.rate)
                                VStack(spacing: 2) {
                                    Text(String(format: "%.2fx", pt.rate))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.primary)
                                    Circle()
                                        .fill(Color.accentColor)
                                        .frame(width: 14, height: 14)
                                        .overlay(Circle().stroke(.white, lineWidth: 2))
                                }
                                .position(x: min(w - 14, max(14, cx)), y: min(h - 10, max(14, cy)))
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { val in
                                            let newPos = Double(val.location.x / w)
                                            let newRate = (rateForY(val.location.y) * 20).rounded() / 20
                                            editor.updateSpeedCurvePoint(
                                                clipID: clip.id,
                                                pointID: pt.id,
                                                normalizedPosition: newPos,
                                                rate: newRate
                                            )
                                        }
                                )
                            }
                        }
                    }
                    .frame(height: 220)
                    .padding(.vertical, 8)
                }
            }

            HStack {
                Text("원본 길이: \(String(format: "%.1f", clip.trimmedSourceDuration))초 → 곡선 적용 후: \(String(format: "%.1f", clip.effectiveDuration))초")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("미리보기·내보내기 모두 \(SpeedCurveConfig.segmentCount)구간 가변 배속(오디오 함께)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
    }

    // MARK: - 3. 마스크 · 블렌딩 모드

    private func maskAndBlendTab(_ clip: VideoClipSegment) -> some View {
        let mask = clip.mask ?? ClipMaskConfig()
        return Form {
            Section("클립 마스크") {
                Picker("마스크 형태", selection: Binding(
                    get: { mask.shape },
                    set: { shape in editor.updateClipMask(clipID: clip.id) { $0.shape = shape } }
                )) {
                    ForEach(ClipMaskShape.allCases) { shape in
                        Text(shape.title).tag(shape)
                    }
                }

                if mask.isActive {
                    LabeledContent("가로 크기 (\(Int((mask.width * 100).rounded()))%)") {
                        Slider(value: Binding(
                            get: { mask.width },
                            set: { v in editor.updateClipMask(clipID: clip.id) { $0.width = v } }
                        ), in: 0.1...1.0)
                    }
                    LabeledContent("세로 크기 (\(Int((mask.height * 100).rounded()))%)") {
                        Slider(value: Binding(
                            get: { mask.height },
                            set: { v in editor.updateClipMask(clipID: clip.id) { $0.height = v } }
                        ), in: 0.1...1.0)
                    }
                    LabeledContent("중심 X (\(Int((mask.centerX * 100).rounded()))%)") {
                        Slider(value: Binding(
                            get: { mask.centerX },
                            set: { v in editor.updateClipMask(clipID: clip.id) { $0.centerX = v } }
                        ), in: 0.0...1.0)
                    }
                    LabeledContent("중심 Y (\(Int((mask.centerY * 100).rounded()))%)") {
                        Slider(value: Binding(
                            get: { mask.centerY },
                            set: { v in editor.updateClipMask(clipID: clip.id) { $0.centerY = v } }
                        ), in: 0.0...1.0)
                    }
                    LabeledContent("경계 부드러움 (\(Int((mask.feather * 100).rounded()))%)") {
                        Slider(value: Binding(
                            get: { mask.feather },
                            set: { v in editor.updateClipMask(clipID: clip.id) { $0.feather = v } }
                        ), in: 0.0...0.4)
                    }
                    Toggle("마스크 반전 (바깥쪽 유지)", isOn: Binding(
                        get: { mask.inverted },
                        set: { v in editor.updateClipMask(clipID: clip.id) { $0.inverted = v } }
                    ))
                }
            }

            Section {
                Text("V1 클립은 아래에 깔린 화면이 없어 합성 모드가 보이지 않습니다. 겹친 화면은 V2 오버레이 설정의 '합성'을 쓰세요.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("블렌딩 모드") {
                Picker("블렌딩 모드", selection: Binding(
                    get: { clip.blendMode },
                    set: { editor.updateClipBlendMode(clipID: clip.id, mode: $0) }
                )) {
                    ForEach(ClipBlendMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 4. 역재생 · 프리즈 프레임 · 흔들림 보정

    private func timeAndStabilizationTab(_ clip: VideoClipSegment) -> some View {
        let stab = clip.stabilization ?? VideoStabilizationConfig()
        return Form {
            Section("역재생 (Reverse)") {
                Toggle("이 클립 역재생 (영상 + 오디오 함께 역방향 재생)", isOn: Binding(
                    get: { clip.isReversed },
                    set: { _ in editor.toggleClipReverse(clipID: clip.id) }
                ))
                Text(editor.reversePreviewStatus(for: clip))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("프리즈 프레임 (정지 화면 삽입)") {
                LabeledContent("정지 화면 길이 (\(String(format: "%.1f", freezeDuration))초)") {
                    Slider(value: $freezeDuration, in: 1.0...10.0, step: 0.5)
                        .frame(width: 220)
                }
                HStack {
                    Text("현재 플레이헤드(\(StorySourceTimeRangeSpec.formatTimecode(editor.currentTime)))의 프레임을 정지 클립으로 삽입합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        editor.insertFreezeFrameAtPlayhead(duration: freezeDuration)
                    } label: {
                        Label("프리즈 프레임 삽입", systemImage: "snowflake")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            Section("흔들림 보정 (Stabilization)") {
                Toggle("흔들림 보정 활성화 (`deshake` + 가장자리 자동 크롭)", isOn: Binding(
                    get: { stab.isEnabled },
                    set: { enabled in
                        editor.updateClipStabilization(clipID: clip.id, isEnabled: enabled, strength: stab.strength)
                    }
                ))
                if stab.isEnabled {
                    Picker("보정 강도", selection: Binding(
                        get: { stab.strength },
                        set: { s in editor.updateClipStabilization(clipID: clip.id, isEnabled: true, strength: s) }
                    )) {
                        ForEach(StabilizationStrength.allCases) { s in
                            Text(s.title).tag(s)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func proEffectBadges(_ clip: VideoClipSegment) -> some View {
        HStack(spacing: 6) {
            if !clip.keyframes.isEmpty {
                badge("◆ 키프레임 \(clip.keyframes.count)")
            }
            if clip.speedCurve?.isActive == true {
                badge("⚡ 속도 곡선")
            }
            if clip.mask?.isActive == true {
                badge("◐ \(clip.mask?.shape.title ?? "마스크")")
            }
            if clip.isReversed {
                badge("↺ 역재생")
            }
            if clip.freezeFrame != nil {
                badge("❄️ 프리즈")
            }
            if clip.stabilization?.isActive == true {
                badge("📹 안정화")
            }
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.15), in: Capsule())
            .foregroundStyle(Color.accentColor)
    }
}
