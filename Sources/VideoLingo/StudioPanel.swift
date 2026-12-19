import SwiftUI
import VideoLingoCore
import VideoToolbox

struct StudioButton: View {
    let editor: VideoEditorModel
    @State private var presented = false
    var body: some View {
        Button("AI 스튜디오", systemImage: "wand.and.rays") { presented = true }
            .disabled(editor.project.clips.isEmpty || editor.isExporting)
            .help("배경 제거 · 크로마키 · 인물 조명 · 슬로모션 · 자동 연출")
            .sheet(isPresented: $presented) { StudioPanel(editor: editor) }
    }
}

private struct StudioPanel: View {
    let editor: VideoEditorModel
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var visual = StudioVisuals()
    @State private var direction = false
    @State private var brief = "핵심 장면에 짧은 강조 자막, 이모지와 효과음을 넣어 주세요."
    @State private var events: [StudioDirection.Event] = []
    @State private var original: VideoEditProject?
    @State private var task: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var message: String?
    private var clip: VideoClipSegment? {
        editor.selectedClip ?? (editor.project.clips.count == 1 ? editor.project.clips.first : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("AI 스튜디오").font(.title2.bold())
            Picker("작업", selection: $direction) {
                Text("선택 클립").tag(false)
                Text("전체 영상 연출").tag(true)
            }.pickerStyle(.segmented).labelsHidden().disabled(task != nil)
            Form {
                if direction {
                    Section("편집용 LLM") {
                        TextField("연출 지시", text: $brief, axis: .vertical).lineLimit(2...4)
                            .onChange(of: brief) { events = [] }
                        Text("연결된 대본에서 최대 36문장을 추립니다. 대본이 없으면 클립 이름을 사용합니다. 외부 모델 선택 시 해당 내용과 지시가 서버로 전송됩니다.")
                            .foregroundStyle(.secondary)
                    }
                    if !events.isEmpty {
                        Section("적용할 연출 · 자막은 내보내기에서 번인 선택") {
                            ForEach(events) { e in
                                HStack {
                                    Text(String(format: "%.1f초", e.start)).monospacedDigit()
                                    Text(e.sticker + " " + e.caption)
                                    Spacer()
                                    Text(e.sound).foregroundStyle(.secondary)
                                    Button("제외", systemImage: "minus.circle") { events.removeAll { $0.id == e.id } }
                                        .labelStyle(.iconOnly)
                                }
                            }
                        }
                    }
                } else {
                    Section(clip?.displayName ?? "타임라인에서 영상 클립 하나를 선택하세요") {
                        Picker("처리 방식", selection: $visual.mode) {
                            ForEach(StudioVisuals.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        if visual.mode == .slow {
                            Text(
                                VTLowLatencyFrameInterpolationConfiguration.isSupported
                                    ? "프레임 사이에 한 장씩 생성합니다. 클립 길이가 두 배로 늘어나며 기존 자막과 별도 음성의 위치는 유지됩니다."
                                    : "이 Mac은 프레임 보간을 지원하지 않습니다.")
                        } else if visual.mode == .light {
                            Slider(value: $visual.exposure, in: -1...2) {
                                Text("인물 노출 \(visual.exposure,specifier:"%.1f") EV")
                            }
                            Slider(value: $visual.smoothing, in: 0...0.1) { Text("피부 노이즈 감소") }
                        } else {
                            if visual.mode != .remove {
                                Slider(value: $visual.threshold, in: 0.01...0.8) { Text("색상 임계값") }
                                Slider(value: $visual.softness, in: 0.01...0.5) { Text("경계 부드럽게") }
                            }
                            Toggle("원본 배경 흐리기", isOn: $visual.blur)
                            HStack {
                                Text(visual.background?.lastPathComponent ?? "검은 배경").lineLimit(1)
                                Spacer()
                                Button("이미지 선택…") {
                                    let panel = NSOpenPanel()
                                    panel.allowedContentTypes = [.image]
                                    if panel.runModal() == .OK { visual.background = panel.url }
                                }
                                Button("초기화") { visual.background = nil }
                            }.disabled(visual.blur)
                        }
                    }
                    Text("선택 구간을 새 H.264 파일로 저장하고 타임라인에서 교체합니다. 원본은 유지되며 실행 취소할 수 있습니다.").foregroundStyle(.secondary)
                }
            }.formStyle(.grouped).disabled(task != nil)
            if let message { Text(message).foregroundStyle(.orange).textSelection(.enabled) }
            if task != nil {
                if direction { ProgressView("연출 처리 중…").controlSize(.small) } else { ProgressView(value: progress) }
            }
            HStack {
                Button(task == nil ? "닫기" : "작업 취소") {
                    if let task { task.cancel() } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Spacer()
                if direction && !events.isEmpty {
                    Button("다시 생성") {
                        events = []
                        run()
                    }.disabled(task != nil)
                }
                Button(direction ? (events.isEmpty ? "연출 제안 생성" : "타임라인 적용") : "처리 후 적용") { run() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(task != nil || (!direction && clip == nil))
            }
        }.padding(20).frame(width: 560, height: 540).interactiveDismissDisabled(task != nil)
            .onDisappear { task?.cancel() }
    }

    private func run() {
        message = nil
        progress = 0
        let snapshot = editor.project
        if editor.isPlaying { editor.togglePlayback() }
        task = Task { @MainActor in
            defer { task = nil }
            do {
                var next = snapshot
                if direction {
                    if events.isEmpty {
                        let llm = try await AIEditPlannerService.resolveLLM(
                            preference: editor.aiEditPreference, appModel: model)
                        let plan = try await StudioDirection.generate(
                            project: snapshot, cues: editor.aiTranscript?.cues ?? [], brief: brief, llm: llm)
                        try Task.checkCancellation()
                        events = plan
                        original = snapshot
                        return
                    }
                    guard original == snapshot else {
                        events = []
                        throw VideoLingoError.modelUnavailable("편집 내용이 변경되었습니다. 연출을 다시 생성하세요.")
                    }
                    next = try await StudioDirection.applying(events, to: snapshot)
                } else if let clip, let i = snapshot.clips.firstIndex(where: { $0.id == clip.id }) {
                    var settings = visual
                    if settings.mode == .light || settings.mode == .slow || settings.blur { settings.background = nil }
                    next.clips[i] = try await settings.render(clip) { value in await MainActor.run { progress = value }
                    }
                }
                try Task.checkCancellation()
                guard editor.project == snapshot else {
                    throw VideoLingoError.modelUnavailable("편집 내용이 변경되었습니다. 다시 시도하세요.")
                }
                editor.commitProject(next, rebuildComposition: true)
                dismiss()
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }
}
