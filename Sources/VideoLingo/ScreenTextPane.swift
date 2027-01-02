import AppKit
import SwiftUI
import VideoLingoCore

/// 화면 글자의 언어, 번역할 언어, 자막 위치입니다. 패널과 설정 창이 함께 씁니다.
struct ScreenTextPickers: View {
    @Bindable var job: ScreenCaptionModel

    var body: some View {
        Picker("화면 글자 언어", selection: $job.sourceLanguage) {
            Text("자동 감지").tag("auto")
            Text("일본어").tag("ja")
            Text("중국어").tag("zh")
            Text("영어").tag("en")
            Text("한국어").tag("ko")
        }
        Picker("번역 언어", selection: $job.targetLanguage) {
            Text("한국어").tag("ko")
            Text("영어").tag("en")
            Text("일본어").tag("ja")
            Text("중국어").tag("zh")
        }
        Picker("자막 위치", selection: $job.placesOnTop) {
            Text("위쪽").tag(true)
            Text("아래쪽").tag(false)
        }
        .pickerStyle(.segmented)
    }
}

/// 속성 패널의 ‘화면 글자’ 탭: 지금 화면을 찍어 글자를 읽고, 고친 뒤 자막이나 번역 자막으로 넣습니다.
struct ScreenTextPane: View {
    let editor: VideoEditorModel
    @Environment(AppModel.self) private var model

    private var job: ScreenCaptionModel { editor.screenCaptions }

    var body: some View {
        @Bindable var job = job
        let shot = job.capture.flatMap { $0.projectID == editor.project.id ? $0 : nil }
        VStack(alignment: .leading, spacing: 12) {
            Label("화면 글자", systemImage: "text.viewfinder").font(.headline)
            Text("영상 화면에 보이는 글자를 읽어 자막이나 번역 자막으로 넣습니다.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                captureButton(first: shot == nil)
                if job.capturing { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                if let shot {
                    Text(verbatim: VideoEditorModel.formatTimestamp(shot.timelineTime))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .help("캡처한 위치")
                }
            }
            if let error = job.captureError { warning(error) }
            if let shot { captured(shot) }

            VStack(alignment: .leading, spacing: 8) { ScreenTextPickers(job: job) }
                .controlSize(.small)
                .disabled(job.running)
                .onChange(of: job.sourceLanguage) { if shot != nil { job.readCapture(in: shot?.region) } }

            progress
            Divider()
            wholeClips
        }
    }

    @ViewBuilder private func captureButton(first: Bool) -> some View {
        let button = Button(first ? "지금 화면 캡처" : "다시 캡처", systemImage: "camera.viewfinder") { job.captureScreen(editor) }
            .controlSize(.small)
            .disabled(editor.project.clips.isEmpty || job.capturing || job.running)
            .help("재생 위치의 영상 화면을 찍어 글자를 읽습니다. 편집에서 얹은 자막은 읽지 않습니다")
        if first { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
    }

    @ViewBuilder private func captured(_ shot: ScreenCaptionModel.Capture) -> some View {
        ScreenTextImage(shot: shot, onToggle: { id in
            if let i = job.capture?.items.firstIndex(where: { $0.id == id }) { job.capture?.items[i].included.toggle() }
        }, onSelect: { job.readCapture(in: $0) })
        .disabled(job.running)
        if shot.region != nil {
            Button("화면 전체 읽기", systemImage: "arrow.up.left.and.arrow.down.right") { job.readCapture(in: nil) }
                .buttonStyle(.borderless).controlSize(.small).disabled(job.running)
        } else {
            Text("화면에서 드래그하면 그 부분만 더 자세히 읽습니다.").font(.caption2).foregroundStyle(.secondary)
        }

        if shot.reading {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("글자 읽는 중…").font(.caption).foregroundStyle(.secondary)
            }
        } else if shot.items.isEmpty {
            Label("글자를 찾지 못했습니다. 글자 부분을 드래그하거나 화면 글자 언어를 골라 보세요.", systemImage: "text.magnifyingglass")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(shot.items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Toggle("자막에 넣기", isOn: binding(item.id, \.included, item.included)).labelsHidden().toggleStyle(.checkbox)
                        TextField("읽은 글자", text: binding(item.id, \.text, item.text), axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .foregroundStyle(item.included ? .primary : .secondary)
                    }
                }
            }
            .disabled(job.running)

            let texts = shot.items.filter(\.included).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            HStack(spacing: 8) {
                Button("번역 자막 추가") { job.addCapture(as: .translation, to: editor, appModel: model) }
                    .buttonStyle(.borderedProminent)
                    .help("고른 글자를 번역해, 글자가 보이는 동안 자막으로 띄웁니다")
                Button("원문 자막 추가") { job.addCapture(as: .original, to: editor, appModel: model) }
                    .buttonStyle(.bordered)
                    .help("고른 글자를 번역하지 않고 그대로 자막으로 넣습니다")
                Spacer(minLength: 0)
                Button("글자 복사", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(texts.joined(separator: "\n"), forType: .string)
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .help("고른 글자를 클립보드에 복사")
            }
            .controlSize(.small)
            .disabled(texts.isEmpty || job.running)
        }
    }

    @ViewBuilder private var progress: some View {
        if job.running {
            HStack(alignment: .bottom, spacing: 8) {
                ProgressView(value: job.progress) { Text(job.status).font(.caption).monospacedDigit() }
                Button("중지") { job.cancel() }.controlSize(.small)
            }
        } else if let error = job.error {
            warning(error)
        } else if !job.status.isEmpty {
            Text(job.status).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var wholeClips: some View {
        @Bindable var job = job
        return VStack(alignment: .leading, spacing: 8) {
            Text("클립에서 한 번에 읽기").font(.subheadline.weight(.semibold))
            Picker("범위", selection: Binding(get: { job.scope == .selectedClip ? .selectedClip : .allClips }, set: { job.scope = $0 })) {
                Text("선택한 클립").tag(ScreenCaptionModel.Scope.selectedClip)
                Text("전체 클립").tag(ScreenCaptionModel.Scope.allClips)
            }
            .pickerStyle(.segmented)
            Toggle("계속 떠 있는 로고·워터마크 제외", isOn: $job.skipsLogos)
            HStack(spacing: 8) {
                Button("번역 자막 만들기") { startClips(.translation) }
                Button("원문 자막 만들기") { startClips(.original) }
            }
            Text("다시 만들면 이 범위의 화면 글자 자막만 바뀝니다. 말 자막은 그대로 둡니다.")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .controlSize(.small)
        .disabled(job.running || editor.project.clips.isEmpty)
    }

    private func startClips(_ output: ScreenCaptionModel.Output) {
        if job.scope == .current { job.scope = .allClips }
        job.start(editor, appModel: model, as: output)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 다시 읽으면 목록이 통째로 바뀌므로 순서가 아니라 id로 찾습니다.
    private func binding<Value>(_ id: UUID, _ path: WritableKeyPath<ScreenCaptionModel.Item, Value>, _ shown: Value) -> Binding<Value> {
        Binding(get: { job.capture?.items.first { $0.id == id }?[keyPath: path] ?? shown }, set: { value in
            if let i = job.capture?.items.firstIndex(where: { $0.id == id }) { job.capture?.items[i][keyPath: path] = value }
        })
    }
}

/// 캡처한 화면과 읽은 글자의 자리입니다. 글자를 누르면 고르거나 빼고, 드래그하면 읽을 영역을 정합니다.
private struct ScreenTextImage: View {
    let shot: ScreenCaptionModel.Capture
    let onToggle: (UUID) -> Void
    let onSelect: (CGRect) -> Void
    @GestureState private var drag: CGRect?

    var body: some View {
        Image(decorative: shot.image, scale: 1)
            .resizable()
            .aspectRatio(CGSize(width: shot.image.width, height: shot.image.height), contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        if let region = drag ?? shot.region {
                            Path { $0.addRect(CGRect(origin: .zero, size: geo.size)); $0.addRect(scaled(region, geo.size)) }
                                .fill(.black.opacity(0.5), style: FillStyle(eoFill: true))
                                .allowsHitTesting(false)
                        }
                        ForEach(shot.items) { item in
                            let box = scaled(item.block.bounds, geo.size).insetBy(dx: -2, dy: -2)
                            Rectangle()
                                .fill(Color.accentColor.opacity(item.included ? 0.22 : 0.001))
                                .strokeBorder(item.included ? Color.accentColor : Color.white.opacity(0.7),
                                              style: StrokeStyle(lineWidth: 1.5, dash: item.included ? [] : [3, 2]))
                                .frame(width: box.width, height: box.height)
                                .offset(x: box.minX, y: box.minY)
                                .onTapGesture { onToggle(item.id) }
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .updating($drag) { value, state, _ in state = region(value, geo.size) }
                            .onEnded { value in
                                let picked = region(value, geo.size)
                                if picked.width > 0.02, picked.height > 0.02 { onSelect(picked) }
                            }
                    )
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .frame(maxWidth: .infinity, maxHeight: 320)
            .accessibilityElement()
            .accessibilityLabel("캡처한 화면")
    }

    private func scaled(_ r: CGRect, _ size: CGSize) -> CGRect {
        CGRect(x: r.minX * size.width, y: r.minY * size.height, width: r.width * size.width, height: r.height * size.height)
    }

    private func region(_ value: DragGesture.Value, _ size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let a = value.startLocation, b = value.location
        return CGRect(x: min(a.x, b.x) / size.width, y: min(a.y, b.y) / size.height,
                      width: abs(a.x - b.x) / size.width, height: abs(a.y - b.y) / size.height)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}
