import SwiftUI
import VideoLingoCore

/// 내보내기 설정의 '방송 납품' 묶음입니다.
struct BroadcastDeliverySection: View {
    let editor: VideoEditorModel

    var body: some View {
        @Bindable var editor = editor
        let options = editor.project.exportOptions.broadcast
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $editor.project.exportOptions.broadcast.isEnabled) {
                Label("방송 납품 마스터", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.callout.weight(.semibold))
            }
            .help("편집본을 방송 규격(음량·합법 색 범위·프레임레이트·4:2:2)으로 다시 인코딩하고 QC 보고서와 FCPXML·EDL을 함께 저장합니다.")

            if options.isEnabled {
                Picker("음량 규격", selection: $editor.project.exportOptions.broadcast.spec) {
                    ForEach(BroadcastDeliverySpec.allCases) { Text($0.title).tag($0) }
                }
                Picker("파일 형식", selection: $editor.project.exportOptions.broadcast.format) {
                    ForEach(BroadcastMasterFormat.allCases) { Text($0.title).tag($0) }
                }
                Picker("프레임레이트", selection: $editor.project.exportOptions.broadcast.frameRate) {
                    Text("원본 기준 (\(editor.broadcastFrameRate.title))").tag(BroadcastFrameRate?.none)
                    ForEach([BroadcastFrameRate.fps2398, .fps25, .fps2997, .fps30, .fps50, .fps5994], id: \.self) { rate in
                        Text(rate.title + (rate.isDropFrame ? " DF" : "")).tag(BroadcastFrameRate?.some(rate))
                    }
                }
                Picker("해상도", selection: Binding(
                    get: { "\(options.width)x\(options.height)" },
                    set: { value in
                        let parts = value.split(separator: "x").compactMap { Int($0) }
                        guard parts.count == 2 else { return }
                        editor.project.exportOptions.broadcast.width = parts[0]
                        editor.project.exportOptions.broadcast.height = parts[1]
                    }
                )) {
                    Text("1920×1080 HD").tag("1920x1080")
                    Text("3840×2160 UHD").tag("3840x2160")
                    Text("1280×720").tag("1280x720")
                }
                Toggle("합법 색 범위로 제한 (16–235)", isOn: $editor.project.exportOptions.broadcast.clampLegalRange)
                Toggle("QC 검사 후 보고서 저장", isOn: $editor.project.exportOptions.broadcast.writeQCReport)
                Toggle("FCPXML·EDL·SRT 함께 저장", isOn: $editor.project.exportOptions.broadcast.writeEditDecisionLists)
                Text(String(format: "목표 %.0f %@ ±%.0f · 트루피크 %.0f dBTP · 시작 타임코드 %@",
                            options.spec.integratedLoudness, options.spec.unit, options.spec.loudnessTolerance,
                            options.spec.maxTruePeak, SMPTETimecode.string(seconds: 0, rate: editor.broadcastFrameRate, start: options.startTimecode)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
    }
}

/// 방송 편집 도구(편집 마감·자막 규칙·인물 자막·QC·편집 목록·안전 영역)입니다.
struct BroadcastToolsSection: View {
    let editor: VideoEditorModel
    @Environment(AppModel.self) private var appModel

    var body: some View {
        @Bindable var editor = editor
        VStack(alignment: .leading, spacing: 6) {
            Label("방송 편집 도구", systemImage: "checkmark.seal")
                .font(.callout.weight(.semibold))
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    toolButton("편집 마감", "scissors", "컷을 프레임에 맞추고, 장면 전환에 J컷·대사가 넘어가면 L컷, 모든 컷에 짧은 오디오 크로스페이드, 점프컷은 번갈아 확대합니다.") {
                        editor.applyBroadcastFinishing()
                    }
                    toolButton("자막 규칙 적용", "textformat.size", "한 줄 글자 수·두 줄 제한·최소 표시 시간·2프레임 간격·타이틀 세이프에 맞춰 자막을 고칩니다.") {
                        editor.conformCaptionsForBroadcast()
                    }
                }
                GridRow {
                    toolButton(editor.captionPhrasingTask == nil ? "긴 자막 뜻에 맞게 나누기" : "나누기 취소",
                               editor.captionPhrasingTask == nil ? "text.line.first.and.arrowtriangle.forward" : "xmark",
                               "한 줄에 들어가지 않는 자막을 말뜻이 끊기지 않는 자리에서 나눕니다. 음성 인식이 알려 준 낱말 시각이 있으면 실제로 말한 때에 맞춥니다. 글은 바꾸지 않습니다.") {
                        if let task = editor.captionPhrasingTask { task.cancel() } else { editor.phraseCaptions(appModel: appModel) }
                    }
                    .gridCellColumns(2)
                }
                GridRow {
                    toolButton(editor.pictureTask == nil ? "숫자·장소를 그림으로" : "그림 찾기 취소",
                               editor.pictureTask == nil ? "chart.bar.xaxis" : "xmark",
                               "숫자·비교·장소를 말하는 대사에 그래프와 장소 핀, 맞는 B-Roll을 넣습니다. 숫자는 자막에 적힌 값만 씁니다. 골라서 넣으려면 그래픽 작업 공간의 ‘장면별 추천’을 쓰세요.") {
                        if let task = editor.pictureTask { task.cancel() } else { editor.directPictures(appModel: appModel) }
                    }
                    .gridCellColumns(2)
                }
                GridRow {
                    toolButton("인물 하단 자막", "person.text.rectangle", "자막의 화자 이름으로 처음 나올 때 이름·직함 자막을 왼쪽 아래에 띄웁니다.") {
                        editor.generateLowerThirds()
                    }
                    toolButton("FCPXML·EDL", "film.stack", "Final Cut Pro·DaVinci Resolve·Premiere·Avid에서 원본으로 이어 작업할 편집 목록을 저장합니다.") {
                        editor.exportEditDecisionLists()
                    }
                }
                GridRow {
                    toolButton(editor.isPlacingBRoll ? "배치 중…" : "B-Roll 자동 배치", "photo.on.rectangle.angled", "미디어 빈의 B-Roll을 대사 내용에 맞춰 V2에 덮고, 점프컷을 B-Roll로 가리고, 긴 인터뷰 화면에 변화를 줍니다. 원래 대사는 그대로 들리고 B-Roll 현장음은 -18dB로 깝니다.") {
                        editor.placeBRollAutomatically(appModel: appModel)
                    }
                    .disabled(editor.isPlacingBRoll)
                    .gridCellColumns(2)
                }
                GridRow {
                    toolButton(editor.isRunningBroadcastQC ? "검사 중…" : "QC 검사", "stethoscope", "편집(플래시 프레임)과 자막 규칙을 검사합니다. 마지막으로 내보낸 파일이 있으면 음량·블랙·정지·무음·색 범위·섬광도 검사합니다.") {
                        editor.runBroadcastQC(includeFile: editor.lastExportedURL != nil)
                    }
                    .disabled(editor.isRunningBroadcastQC)
                    Toggle(isOn: $editor.showsSafeAreaGuides) {
                        Label("안전 영역", systemImage: "rectangle.dashed")
                            .frame(maxWidth: .infinity)
                    }
                    .toggleStyle(.button)
                    .help("미리보기에 액션 세이프(93%)와 타이틀 세이프(90%) 테두리를 보여줍니다.")
                }
            }
            if !editor.broadcastStatus.isEmpty {
                Text(editor.broadcastStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !editor.pictureStatus.isEmpty {
                Text(editor.pictureStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if editor.broadcastQCReport != nil {
                Button("QC 보고서 보기") { editor.showsBroadcastQC = true }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        .controlSize(.small)
    }

    private func toolButton(_ title: String, _ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .help(help)
    }
}

/// QC 결과 시트입니다. 문제를 누르면 그 위치로 이동합니다.
struct BroadcastQCReportView: View {
    let editor: VideoEditorModel
    @Environment(\.dismiss) private var dismiss
    let report: BroadcastQCReport

    var body: some View {
        let rate = editor.broadcastFrameRate
        let start = editor.project.exportOptions.broadcast.startTimecode
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: report.passed ? (report.warningCount == 0 ? "checkmark.seal.fill" : "checkmark.seal") : "xmark.seal.fill")
                    .foregroundStyle(report.passed ? (report.warningCount == 0 ? .green : .orange) : .red)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.summary).font(.headline)
                    Text(report.spec.title).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if report.integratedLoudness != nil || report.truePeak != nil {
                HStack(spacing: 18) {
                    if let i = report.integratedLoudness { metric("통합 음량", String(format: "%.1f %@", i, report.spec.unit)) }
                    if let tp = report.truePeak { metric("트루피크", String(format: "%.1f dBTP", tp)) }
                    if let lra = report.loudnessRange { metric("음량 범위", String(format: "%.1f LU", lra)) }
                }
            }
            if report.issues.isEmpty {
                ContentUnavailableView("문제 없음", systemImage: "checkmark.circle", description: Text("검사한 항목이 모두 기준 안에 있습니다."))
                    .frame(maxHeight: 160)
            } else {
                List(report.issues.sorted { ($0.severity, -($0.start ?? 0)) > ($1.severity, -($1.start ?? 0)) }) { issue in
                    Button {
                        if let t = issue.start { editor.seek(to: t) }
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: issue.severity == .error ? "xmark.octagon.fill" : (issue.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle"))
                                .foregroundStyle(issue.severity == .error ? .red : (issue.severity == .warning ? .orange : .secondary))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(issue.kind.title) · \(issue.message)").font(.callout)
                                if let s = issue.start {
                                    Text(SMPTETimecode.string(seconds: s, rate: rate, start: start))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .frame(minHeight: 220)
            }
            HStack {
                if let url = editor.broadcastQCReportURL {
                    Button("보고서 파일 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                } else {
                    Button("보고서 저장…") { editor.saveBroadcastQCReport() }
                }
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 560, height: 460)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit().weight(.semibold))
        }
    }
}

/// 액션 세이프(93%)·타이틀 세이프(90%) 테두리입니다.
struct SafeAreaGuidesOverlay: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            ZStack {
                Rectangle()
                    .stroke(Color.yellow.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
                    .frame(width: w * 0.93, height: h * 0.93)
                Rectangle()
                    .stroke(Color.cyan.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .frame(width: w * 0.90, height: h * 0.90)
                Path { p in
                    p.move(to: CGPoint(x: w / 2 - 10, y: h / 2)); p.addLine(to: CGPoint(x: w / 2 + 10, y: h / 2))
                    p.move(to: CGPoint(x: w / 2, y: h / 2 - 10)); p.addLine(to: CGPoint(x: w / 2, y: h / 2 + 10))
                }
                .stroke(Color.white.opacity(0.6), lineWidth: 1)
            }
            .frame(width: w, height: h)
        }
        .allowsHitTesting(false)
    }
}
