import AVKit
import SwiftUI
import UniformTypeIdentifiers
import VideoLingoCore

/// 편집 중인 프로젝트와 독립적인 승인 목록 및 재생기입니다.
struct AIEditReviewSheet: View {
    @Environment(AppModel.self) private var model
    let editor: VideoEditorModel
    let original: AIEditPlan
    @Environment(\.dismiss) private var dismiss
    @State private var plan: AIEditPlan
    @State private var selection: UUID?
    @State private var search = ""
    @State private var after = true
    @State private var player = AVPlayer()
    @State private var loading = false
    @State private var previewError: String?
    @State private var name = ""
    @State private var exportError: String?
    @State private var approvedOnly = false
    @State private var beforeFit: AIEditPlan?
    @State private var target: Double
    @State private var conform: AIEditConform

    init(editor: VideoEditorModel, plan: AIEditPlan) {
        self.editor = editor
        self.original = plan
        _plan = State(initialValue: plan)
        _target = State(initialValue: editor.pendingTarget ?? min(60, editor.project.totalDuration))
        _selection = State(initialValue: plan.operations.first?.id)
        _conform = State(initialValue: AIEditConform(plan, project: editor.project))
    }

    private var hasKeeps: Bool {
        plan.operations.contains { if case .keepRanges = $0.kind { return true }; return false }
    }

    private var selected: Int? { plan.operations.firstIndex { $0.id == selection } }
    private var issue: String? {
        if editor.aiPlanIsStale { return "타임라인이 변경되었습니다. 닫고 새 계획을 생성하세요." }
        if plan.enabledOperationCount == 0 { return "적용할 제안을 선택하세요." }
        return conform.issue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("AI 편집 검토", systemImage: "film.stack").font(.title2.bold())
                Text(plan.engineLabel).foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.2f초 → %.2f초", editor.project.totalDuration, conform.duration))
                    .font(.headline.monospacedDigit())
                if editor.pendingTarget != nil || hasKeeps {
                    Text(String(format: "목표 %.0f초 · %+.2f초", target, conform.duration - target))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
            }
            if hasKeeps {
                HStack {
                    Text("목표(초)")
                    TextField("목표 길이", value: $target, format: .number)
                        .frame(width: 70).monospacedDigit()
                    Button("목표 길이로 단축") {
                        if let fitted = plan.shorteningKeeps(to: target, cues: editor.reviewCues) {
                            beforeFit = plan
                            plan = fitted
                            exportError = nil
                        } else {
                            exportError = "배속 지시, 최소 구간 길이 또는 대사 경계 때문에 더 줄일 수 없습니다."
                        }
                    }
                    .disabled(target < 0.2 || target >= conform.duration || issue != nil)
                    if let previous = beforeFit {
                        Button("단축 전으로") { plan = previous; beforeFit = nil }
                    }
                    Text("IN은 유지하고 대사 경계에 맞춰 OUT을 당깁니다. 실제 길이는 목표와 다를 수 있습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(alignment: .top, spacing: 16) {
                proposalList.frame(width: 330)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("검토 화면", selection: $after) {
                            Text("편집 전").tag(false)
                            Text("가편집").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 180)
                        Spacer()
                        Button("접점 2초 전부터 재생", systemImage: "play.fill") { cueSelection(play: true) }
                            .disabled(loading || player.currentItem == nil)
                    }
                    ZStack {
                        Color.black
                        if loading { ProgressView().controlSize(.small) }
                        else if let previewError {
                            Text(previewError).foregroundStyle(.white).padding().textSelection(.enabled)
                        } else {
                            VideoPlayer(player: player)
                        }
                    }
                    .frame(minHeight: 180, maxHeight: 315).clipShape(RoundedRectangle(cornerRadius: 8))
                    Text("V1·오디오·표시 자막을 검토합니다. 추가 영상과 전환 효과는 타임라인에서 확인하세요.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let selected {
                        OperationInspector(operation: $plan.operations[selected], project: editor.project,
                                           cues: editor.reviewCues, sourcePlayer: after || loading ? nil : player)
                            .id(plan.operations[selected].id)
                    } else {
                        ContentUnavailableView("검토할 제안을 선택하세요", systemImage: "checklist")
                    }
                    Spacer(minLength: 0)
                }
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                let notes = conform.warnings + (!editor.rippleSubtitles && conform.changes > 0 ? ["자막 연동이 꺼져 있어 자막 시각은 유지됩니다."] : [])
                if !notes.isEmpty {
                    Text(notes.joined(separator: " ")).font(.caption).foregroundStyle(.orange)
                }
            }
            if let exportError { Text(exportError).foregroundStyle(.red) }
            Divider()
            HStack {
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("컷 목록 CSV…") { exportCuts() }.disabled(issue != nil)
                Spacer()
                TextField("변형 이름", text: $name).frame(width: 132)
                Button("변형으로 저장") {
                    editor.pendingAIPlan = plan
                    editor.saveAIReviewVariant(plan, name: name)
                    dismiss()
                }.disabled(issue != nil)
                Button("검토 내용 유지") { editor.pendingAIPlan = plan; dismiss() }.disabled(editor.aiPlanIsStale)
                Button("타임라인에 적용") {
                    editor.pendingAIPlan = plan
                    editor.applyPendingAIPlan(appModel: model)
                    dismiss()
                }
                .buttonStyle(.borderedProminent).disabled(issue != nil)
            }
        }
        .controlSize(.small).padding(20).frame(minWidth: 890, idealWidth: 980, minHeight: 650, idealHeight: 730)
        .onAppear { editor.pause() }
        .onChange(of: selection) { _, _ in cueSelection(play: false) }
        .onChange(of: plan) { _, value in
            conform = AIEditConform(value, project: editor.project)
            exportError = nil
        }
        .task(id: PreviewRequest(plan: after ? plan : nil, stale: editor.aiPlanIsStale)) { await preparePreview() }
        .onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
    }

    private var proposalList: some View {
        let shown = plan.operations.filter { op in
            (!approvedOnly || op.isEnabled) &&
            (search.isEmpty || (op.badgeTitle + " " + op.reason).localizedCaseInsensitiveContains(search))
        }
        return VStack(alignment: .leading, spacing: 8) {
            TextField("제안 종류 또는 근거 검색", text: $search).textFieldStyle(.roundedBorder)
            HStack {
                Toggle("선택만 보기", isOn: $approvedOnly)
                Spacer()
                Text("\(plan.enabledOperationCount) / \(plan.operations.count)").monospacedDigit()
                Button("전체 선택") { setEnabled(true) }
                Button("해제") { setEnabled(false) }
            }
            List(shown, selection: $selection) { op in
                HStack(alignment: .top, spacing: 8) {
                    Toggle("제안 적용", isOn: Binding(get: { op.isEnabled }, set: { enabled in
                        if let index = plan.operations.firstIndex(where: { $0.id == op.id }) {
                            plan.operations[index].isEnabled = enabled
                        }
                    })).labelsHidden().toggleStyle(.checkbox)
                    VStack(alignment: .leading, spacing: 4) {
                        Label(op.badgeTitle, systemImage: op.symbol).font(.headline)
                        if let r = op.reviewRange {
                            Text(String(format: "%.3f → %.3f초  ·  %.2f초", r.start, r.end, r.duration))
                                .font(.caption.monospacedDigit())
                        }
                        Text(op.reason).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 4).tag(op.id)
            }
            .listStyle(.bordered)
            .overlay { if shown.isEmpty { Text("표시할 제안이 없습니다.").foregroundStyle(.secondary) } }
            HStack {
                Button("위로", systemImage: "chevron.up") { move(-1) }.disabled((selected ?? 0) == 0)
                Button("아래로", systemImage: "chevron.down") { move(1) }
                    .disabled((selected ?? plan.operations.count) >= plan.operations.count - 1)
                Spacer()
                Button("초기화") { plan = original; selection = original.operations.first?.id; search = ""; approvedOnly = false; beforeFit = nil; exportError = nil }
            }
            Text("유지 구간은 위에서 아래 순서로 이어집니다. 삭제와 배속은 편집 전 시각을 기준으로 합니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func move(_ delta: Int) {
        guard let selected, plan.operations.indices.contains(selected + delta) else { return }
        plan.operations.swapAt(selected, selected + delta)
    }

    private func setEnabled(_ enabled: Bool) {
        var copy = plan
        for i in copy.operations.indices { copy.operations[i].isEnabled = enabled }
        plan = copy
    }

    private struct PreviewRequest: Equatable {
        let plan: AIEditPlan?
        let stale: Bool
    }

    private func preparePreview() async {
        player.pause()
        player.replaceCurrentItem(with: nil)
        loading = true
        previewError = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(240))
            if after, let issue { previewError = issue; return }
            let source = editor.project
            let draft = plan
            let ripple = editor.rippleSubtitles
            let project: VideoEditProject
            if after {
                project = await Task.detached(priority: .userInitiated) {
                    AIEditPlanExecutor.apply(draft, to: source, rippleSubtitles: ripple).project
                }.value
            } else { project = source }
            try Task.checkCancellation()
            let built = try await VideoEditCompositionBuilder.build(project: project)
            try Task.checkCancellation()
            let item = AVPlayerItem(asset: built.composition)
            item.audioMix = built.audioMix
            item.videoComposition = VideoEditCompositionBuilder.makeVideoComposition(for: built, project: project, burnInSubtitles: true)
            player.replaceCurrentItem(with: item)
            cueSelection(play: false)
        } catch {
            if !Task.isCancelled { previewError = "가편집 재생 불가 · " + error.localizedDescription }
        }
    }

    private func cueSelection(play: Bool) {
        guard player.currentItem != nil else { return }
        let time = selected.flatMap { plan.operations[$0].reviewTime(in: editor.project) } ?? 0
        let target: Double
        if after, let selected, case .keepRanges = plan.operations[selected].kind, plan.operations[selected].isEnabled {
            let index = plan.operations[..<selected].filter { op in
                if case .keepRanges = op.kind { return op.isEnabled }
                return false
            }.count
            target = conform.keepOffsets.indices.contains(index) ? conform.keepOffsets[index] : conform.outputTime(for: time)
        } else { target = after ? conform.outputTime(for: time) : time }
        player.pause()
        player.seek(to: CMTime(seconds: max(0, target - (play ? 2 : 0)), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        if play { player.play() }
    }

    private func exportCuts() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = editor.project.title + "-cuts.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try conform.cutListCSV.write(to: url, atomically: true, encoding: .utf8)
            exportError = nil
        } catch { exportError = error.localizedDescription }
    }
}

private struct OperationInspector: View {
    @Binding var operation: AIEditOperation
    let project: VideoEditProject
    let cues: [EditableSubtitleCue]
    let sourcePlayer: AVPlayer?

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(operation.badgeTitle, systemImage: operation.symbol).font(.headline)
                    Spacer()
                    Toggle("적용", isOn: $operation.isEnabled)
                }
                Text(operation.reason).foregroundStyle(.secondary).lineLimit(3).help(operation.reason)
                if let range = operation.reviewRange {
                    HStack {
                        boundary("IN", start: true, range: range)
                        boundary("OUT", start: false, range: range)
                        Button("대사 경계 맞춤") { snap(range) }.disabled(cues.isEmpty)
                            .help("1초 안의 가장 가까운 대사 경계에 맞춥니다.")
                    }
                    if let sourcePlayer {
                        HStack {
                            Button("현재 위치를 IN으로") {
                                let time = sourcePlayer.currentTime().seconds
                                if time.isFinite { update(max(0, min(time, range.end - 0.2)), range.end) }
                            }
                            Button("현재 위치를 OUT으로") {
                                let time = sourcePlayer.currentTime().seconds
                                if time.isFinite { update(range.start, min(project.totalDuration, max(time, range.start + 0.2))) }
                            }
                        }.disabled(sourcePlayer.currentItem == nil)
                    }
                    if case .setSpeed(let a, let b, let rate) = operation.kind {
                        Stepper(String(format: "배속 %.2f×", rate), value: Binding(get: { rate }, set: {
                            operation.kind = .setSpeed(start: a, end: b, rate: $0)
                        }), in: 0.25...3, step: 0.05)
                    }
                    let dialogue = cues.filter { $0.startTime < range.end && $0.endTime > range.start }
                    if !dialogue.isEmpty {
                        Text(dialogue.prefix(3).map(\.text).joined(separator: " ")).lineLimit(2).font(.callout)
                        if dialogue.contains(where: { $0.startTime < range.start - 0.001 || $0.endTime > range.end + 0.001 }) {
                            Label("경계가 대사 중간에 있습니다.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                    }
                } else if case .refineSubtitle(let id, let original, let next) = operation.kind {
                    Text(original).foregroundStyle(.secondary).lineLimit(2)
                    TextField("교정 자막", text: Binding(get: { next }, set: {
                        operation.kind = .refineSubtitle(cueID: id, originalText: original, newText: $0)
                    }), axis: .vertical).lineLimit(1...3)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }

    private func boundary(_ label: String, start: Bool, range: AITimeRange) -> some View {
        let time = Binding<Double>(get: { start ? range.start : range.end }, set: { value in
            guard value.isFinite else { return }
            if start { update(min(max(0, value), range.end - 0.2), range.end) }
            else { update(range.start, max(range.start + 0.2, min(project.totalDuration, value))) }
        })
        return HStack(spacing: 4) {
            Text(label)
            TextField(label, value: time, format: .number.grouping(.never).precision(.fractionLength(3)))
                .frame(width: 80).monospacedDigit()
            Stepper(label, value: time, step: 0.01).labelsHidden()
        }
    }

    private func update(_ a: Double, _ b: Double) {
        switch operation.kind {
        case .cutRange: operation.kind = .cutRange(start: a, end: b)
        case .keepRanges: operation.kind = .keepRanges([AITimeRange(start: a, end: b)])
        case .setSpeed(_, _, let rate): operation.kind = .setSpeed(start: a, end: b, rate: rate)
        default: break
        }
    }

    private func snap(_ range: AITimeRange) {
        let bounds = cues.flatMap { [$0.startTime, $0.endTime] }
        func nearest(_ time: Double) -> Double {
            guard let value = bounds.min(by: { abs($0 - time) < abs($1 - time) }),
                  abs(value - time) <= 1, value >= 0, value <= project.totalDuration else { return time }
            return value
        }
        let a = nearest(range.start), b = nearest(range.end)
        if b - a >= 0.2 { update(a, b) }
    }
}
