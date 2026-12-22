import SwiftUI
import AVKit
import VideoLingoCore

/// AI 편집 사이드바: 영상 색인(샷 카드 + 화면 설명)과 단계별 AI 편집.
struct FootageStorySection: View {
    let editor: VideoEditorModel
    @Environment(AppModel.self) private var appModel
    @State private var showsShots = false

    var body: some View {
        @Bindable var editor = editor
        VStack(alignment: .leading, spacing: 8) {
            Label("영상 색인 · 단계별 AI 편집", systemImage: "rectangle.stack.badge.play")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Text(indexLine)
                .font(.caption2)
                .foregroundStyle(editor.footageIndexIsCurrent ? .secondary : .tertiary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("화면을 비전 LLM으로 설명", isOn: $editor.aiUseVisionLLM)
                .font(.caption)
                .controlSize(.small)
                .help("이미지를 읽는 모델(Qwen2.5-VL, Gemma 3, GPT-4o 등)이 샷마다 화면을 한국어로 설명합니다. 꺼져 있거나 모델이 이미지를 못 읽으면 Apple Vision으로 대신합니다.")
            if editor.aiUseVisionLLM {
                TextField("비전 모델 이름 (비우면 편집용 LLM)", text: $editor.aiVisionModel)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .help("편집용 LLM과 같은 서버에서 이 이름의 모델로 화면을 봅니다. 예: qwen2.5vl:7b")
            }

            AnalysisWorkerControl(kind: .scenes)

            HStack(spacing: 6) {
                Button(editor.isBuildingFootageIndex ? "색인 중…" : (editor.footageIndex == nil ? "색인 만들기" : "다시 색인")) {
                    editor.buildFootageIndex(appModel: appModel)
                }
                .help("원본 화면 전환을 감지하고 대사·화자·화면 글자와 품질 정보를 연결합니다. 결과는 프로젝트에 저장되어 AI 편집 지시에도 쓰입니다.")
                if editor.footageIndex != nil {
                    Button(showsShots ? "샷 숨기기" : "샷 보기") { showsShots.toggle() }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(editor.isRunningAIEdit || editor.project.clips.isEmpty)

            if showsShots, let index = editor.footageIndex {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(index.cards.prefix(60)) { card in
                        Button {
                            if let t = index.timelineCards(for: editor.project).first(where: { $0.card.id == card.id })?.start {
                                editor.previewTimeRange(start: t)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(String(format: "#%d · %@ · %@", card.id, FootageIndexer.clock(card.start), card.sourceName))
                                    .font(.caption2.monospacedDigit()).foregroundStyle(Color.accentColor)
                                Text(card.visual.isEmpty ? "(화면 설명 없음)" : card.visual)
                                    .font(.caption2).lineLimit(2)
                                if !card.transcript.isEmpty {
                                    Text(card.transcript).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(5)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                    if index.cards.count > 60 {
                        Text("외 \(index.cards.count - 60)개").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }

            Divider().padding(.vertical, 2)

            HStack(spacing: 6) {
                Text("목표 길이").font(.caption)
                TextField("초", value: $editor.storyTargetSeconds, format: .number.precision(.fractionLength(0)))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 56)
                    .controlSize(.small)
                Text("초").font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            Button {
                editor.runStagedStoryEdit(appModel: appModel)
            } label: {
                Label("단계별 AI 편집", systemImage: "list.number")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(editor.isRunningAIEdit || editor.project.clips.isEmpty)
            .help("① 샷 색인을 묶음으로 나눠 LLM이 쓸 샷을 고르고 ② 시작·본문·끝으로 구성한 뒤 ③ 목표 길이에 맞춰 낮은 점수부터 뺍니다. 편집 브리프를 따르고, 결과는 변형으로도 저장되며 ⌘Z로 되돌립니다.")
            HStack(spacing: 6) {
                Text("결과 검토").font(.caption)
                Picker("", selection: $editor.storyReviewRounds) {
                    Text("안 함").tag(0)
                    Text("1회").tag(1)
                    Text("2회").tag(2)
                    Text("3회").tag(3)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.mini)
            }
            .help("조립한 컷을 LLM이 다시 보고(문장 중간 컷·점프컷·짧은 샷·화질·길이 규칙 검사 포함, 비전 모델이면 컷 지점 화면도) 빼기·옮기기·다듬기·바꾸기를 제안해 고칩니다. 85점 이상이거나 고칠 게 없으면 멈춥니다.")
            Text("편집 브리프를 지시로 씁니다. 바로 적용하지 않고 제안으로 보여 주니, 샷을 끄거나 순서를 바꾼 뒤 적용하세요.")
                .font(.caption2).foregroundStyle(.secondary)

            if let proposal = editor.pendingStory {
                StoryProposalReview(editor: editor, proposal: proposal)
            }

            if editor.pendingStory == nil, !editor.storyDecisions.isEmpty {
                if !editor.storySummary.isEmpty {
                    Text(editor.storySummary).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(spacing: 3) {
                    ForEach(editor.storyDecisions) { decision in
                        Button {
                            editor.previewTimeRange(start: decision.timelineStart)
                        } label: {
                            HStack(alignment: .top, spacing: 6) {
                                Text(partTitle(decision.part))
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(partColor(decision.part).opacity(0.25), in: Capsule())
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(String(format: "%@ · #%d · %d점", VideoEditorModel.formatTimestamp(decision.timelineStart), decision.shot, decision.score))
                                        .font(.caption2.monospacedDigit()).foregroundStyle(Color.accentColor)
                                    Text(decision.reason.isEmpty ? decision.preview : decision.reason)
                                        .font(.caption2).lineLimit(2)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(5)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var indexLine: String {
        guard let index = editor.footageIndex else { return "색인 없음 · 단계별 AI 편집을 누르면 먼저 만듭니다." }
        let stale = editor.footageIndexIsCurrent ? "" : " · 타임라인 원본이 바뀌어 다시 색인 필요"
        let date = index.builtAt.formatted(date: .abbreviated, time: .shortened)
        return "샷 \(index.cards.count)개 · \(index.visionLabel) · \(date)\(stale)"
    }

}

private func partTitle(_ part: String) -> String {
    switch part { case "opening": "시작"; case "ending": "끝"; default: "본문" }
}

private func partColor(_ part: String) -> Color {
    switch part { case "opening": .orange; case "ending": .purple; default: .teal }
}

/// 4. 적용 전 검토·승인.
private struct StoryProposalReview: View {
    @Bindable var editor: VideoEditorModel
    let proposal: StoryProposal
    @Environment(AppModel.self) private var appModel
    @State private var showsAlternates = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label("제안 검토", systemImage: "checklist").font(.caption.weight(.semibold))
                Spacer()
                Text(lengthLine).font(.caption2.monospacedDigit()).foregroundStyle(lengthColor)
            }
            if !proposal.summary.isEmpty {
                Text(proposal.summary).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(proposal.reviews, id: \.round) { review in
                VStack(alignment: .leading, spacing: 1) {
                    Text("검토 \(review.round)차 · \(review.score)점 · \(review.verdict)")
                        .font(.caption2.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    ForEach(review.applied, id: \.self) { line in
                        Text("↳ " + line).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if review.applied.isEmpty, !review.notes.isEmpty {
                        Text("남은 지적: " + review.notes.prefix(3).map(\.message).joined(separator: " · "))
                            .font(.caption2).foregroundStyle(.orange).lineLimit(2)
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            }

            ForEach(Array(proposal.steps.enumerated()), id: \.element.shot) { position, step in
                row(step, position: position)
            }

            if !proposal.alternates.isEmpty {
                DisclosureGroup(isExpanded: $showsAlternates) {
                    ForEach(proposal.alternates.prefix(12), id: \.shot) { pick in
                        HStack(spacing: 5) {
                            Button { editor.addStoryAlternate(pick.shot) } label: { Image(systemName: "plus.circle") }
                                .buttonStyle(.borderless).help("본문 끝에 넣기")
                            Button { editor.previewStoryShot(pick.shot) } label: {
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(cardTitle(pick.shot) + " · \(pick.score)점").font(.caption2.monospacedDigit())
                                    Text(pick.reason).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } label: {
                    Text("넣지 않은 후보 \(proposal.alternates.count)개").font(.caption2)
                }
            }

            HStack(spacing: 6) {
                Button("버리기", role: .destructive) { editor.discardPendingStory() }
                    .controlSize(.small)
                Button {
                    editor.reviewPendingStory(appModel: appModel)
                } label: {
                    Label("다시 검토", systemImage: "eye")
                }
                .controlSize(.small)
                .disabled(editor.isRunningAIEdit)
                .help("손본 제안을 LLM이 한 번 더 보고 고칩니다.")
                Spacer()
                Button {
                    editor.applyPendingStory()
                } label: {
                    Label("적용", systemImage: "checkmark")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(proposal.enabledCount == 0 || editor.isRunningAIEdit)
                .help("켜 둔 샷을 이 순서로 타임라인에 조립합니다(⌘Z로 되돌리기, 변형으로도 저장).")
            }
        }
        .padding(6)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    private func row(_ step: StagedStoryEditor.Step, position: Int) -> some View {
        let card = proposal.index.card(step.shot)
        let score = proposal.pick(step.shot)?.score
        return HStack(alignment: .top, spacing: 5) {
            Toggle("", isOn: Binding(get: { step.isEnabled }, set: { _ in editor.toggleStoryStep(step.shot) }))
                .labelsHidden().toggleStyle(.checkbox).controlSize(.small)
            Button { editor.previewStoryShot(step.shot) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(partTitle(step.part))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(partColor(step.part).opacity(0.25), in: Capsule())
                        Text(cardTitle(step.shot) + String(format: " · %.1f초", proposal.length(of: step)) + (score.map { " · \($0)점" } ?? ""))
                            .font(.caption2.monospacedDigit()).foregroundStyle(Color.accentColor)
                        if proposal.dropped.contains(step.shot), !step.isEnabled {
                            Text("길이로 뺌").font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    Text(step.reason.isEmpty ? (card?.transcript ?? "") : step.reason)
                        .font(.caption2).lineLimit(2)
                    if let card, !card.transcript.isEmpty, !step.reason.isEmpty {
                        Text("\u{201C}" + card.transcript + "\u{201D}").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(step.isEnabled ? 1 : 0.45)
            }
            .buttonStyle(.plain)
            .help("원본에서 이 샷 미리 보기")
            VStack(spacing: 0) {
                Button { editor.moveStoryStep(step.shot, by: -1) } label: { Image(systemName: "chevron.up") }
                    .disabled(position == 0)
                Button { editor.moveStoryStep(step.shot, by: 1) } label: { Image(systemName: "chevron.down") }
                    .disabled(position == proposal.steps.count - 1)
            }
            .buttonStyle(.borderless)
            .font(.caption2)
        }
        .padding(4)
        .background(.quaternary.opacity(step.isEnabled ? 0.35 : 0.15), in: RoundedRectangle(cornerRadius: 6))
    }

    private func cardTitle(_ shot: Int) -> String {
        guard let card = proposal.index.card(shot) else { return "#\(shot)" }
        let name = URL(fileURLWithPath: card.sourcePath).deletingPathExtension().lastPathComponent
        return "#\(shot) \(name) \(FootageIndexer.clock(card.start))"
    }

    private var lengthLine: String {
        let d = VideoEditorModel.formatTimestamp(proposal.enabledDuration)
        guard let t = proposal.targetSeconds else { return "\(proposal.enabledCount)개 · \(d)" }
        return "\(proposal.enabledCount)개 · \(d) / 목표 \(Int(t))초"
    }

    private var lengthColor: Color {
        guard let t = proposal.targetSeconds, t > 0 else { return .secondary }
        let r = proposal.enabledDuration / t
        return r > 1.2 || r < 0.6 ? .orange : .secondary
    }
}

/// 6. 대화형 편집 조수.
struct EditChatSection: View {
    @Bindable var editor: VideoEditorModel
    @Environment(AppModel.self) private var appModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("편집 조수와 대화", systemImage: "bubble.left.and.text.bubble.right")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !editor.chatTurns.isEmpty {
                    Button("지우기") { editor.clearChat() }.buttonStyle(.borderless).font(.caption2)
                }
            }
            Text("재생 위치와 선택한 클립·자막을 함께 알려 줍니다. 예: \"여기서 3초 앞까지 잘라\", \"이 자막 더 짧게\", \"말 없는 부분 1.5배속\"")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            ForEach(editor.chatTurns) { turn in
                VStack(alignment: .leading, spacing: 3) {
                    Text(turn.user)
                        .font(.caption)
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    if turn.reply.isEmpty {
                        ProgressView().controlSize(.small)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(turn.reply).font(.caption).foregroundStyle(turn.isError ? .orange : .primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            ForEach(turn.applied, id: \.self) { line in
                                Text("✓ " + line).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                            }
                            if turn.after != nil, turn.after == editor.project {
                                Button("이 편집 되돌리기") { editor.undoChatTurn(turn.id) }
                                    .buttonStyle(.link).font(.caption2)
                            } else if turn.undone {
                                Text("되돌림").font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            HStack(spacing: 5) {
                TextField("편집 지시나 질문", text: $editor.chatInput)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit { editor.sendChat(appModel: appModel) }
                Button {
                    editor.sendChat(appModel: appModel)
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title3)
                }
                .accessibilityLabel("보내기")
                .buttonStyle(.borderless)
                .disabled(editor.chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || editor.isChatting || editor.isRunningAIEdit)
                .help("보내기 (Return)")
            }
            Text(String(format: "재생 위치 %@", VideoEditorModel.formatTimestamp(editor.currentTime)))
                .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
        }
    }
}


struct SceneBrowser: View {
    @Environment(AppModel.self) private var app
    let editor: VideoEditorModel
    @State private var source = 0
    @State private var filter = "전체"
    @State private var query = ""
    @State private var selection: Set<Int> = []
    @State private var lane: UUID?
    @State private var preview: AVPlayer?
    @State private var notice = ""
    @State private var useModel = false
    private var analyzing: Bool { editor.isBuildingFootageIndex && editor.indexingBin == (source != 0) }
    private var index: FootageIndex? { source == 0 ? editor.footageIndex : editor.binAnalysis }
    private var cards: [ShotCard] {
        let all = analyzing ? editor.sceneCardsInProgress : index?.cards ?? []
        let paths: Set<String>
        if source == 0 {
            paths = Set(editor.project.clips.map(\.sourcePath))
        } else {
            let ids = assets ?? []
            paths = Set(editor.project.mediaBin.filter { ids.contains($0.id) }.map(\.sourcePath))
        }
        return all.filter { paths.contains($0.sourcePath) }
    }
    private var assets: Set<UUID>? {
        if source == 0 { return nil }
        return Set(editor.project.mediaBin.filter { !$0.isImage && (source == 1 || $0.id == editor.selectedMediaBinAssetID) }.map(\.id))
    }
    private func entry(_ card: ShotCard) -> ClipBankEntry? {
        let asset = editor.project.mediaBin.first { $0.sourcePath == card.sourcePath }
        let clip = editor.project.clips.first { $0.sourcePath == card.sourcePath }
        guard let id = asset?.id ?? clip?.id, let duration = asset?.duration ?? clip?.sourceDuration,
              card.end <= duration + 0.001 else { return nil }
        return ClipBankEntry(id:id,sourcePath:card.sourcePath,name:"\(card.sourceName) · \(card.id)",
                             start:card.start,end:card.end,sourceDuration:duration)
    }
    private func stop() { preview?.pause(); preview = nil }
    private func play(_ shot: ShotCard, at time: Double? = nil) {
        stop()
        let item = AVPlayerItem(url:URL(fileURLWithPath:shot.sourcePath))
        item.forwardPlaybackEndTime = CMTime(seconds:shot.end,preferredTimescale:600)
        let player = AVPlayer(playerItem:item)
        player.seek(to:CMTime(seconds:time ?? shot.start,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero)
        preview = player
        player.play()
    }
    private func matches(_ card:ShotCard) -> Bool {
        if filter == "글자" { return card.screenText.map { !$0.isEmpty && (query.isEmpty || $0.localizedCaseInsensitiveContains(query)) } ?? false }
        guard query.isEmpty || card.searchText.localizedCaseInsensitiveContains(query) else { return false }
        switch filter {
        case "품질": return card.quality != "ok" || card.evidence?.contains(where: \.isQualityWarning) == true
        case "유사": return card.similarTo != nil
        case "인물": return card.people > 0
        case "소리": return card.evidence?.contains(where: { !$0.isQualityWarning }) == true
        default: return true
        }
    }

    var body: some View {
        @Bindable var model = editor
        let shown = cards.filter(matches)
        let chosen = shown.filter { selection.contains($0.id) }
        let entries = chosen.compactMap(entry)
        return VStack(alignment:.leading,spacing:7) {
            Picker("원본",selection:$source) {
                Text("V1 원본").tag(0)
                Text("빈 전체").tag(1)
                Text("빈 선택 영상").tag(2)
            }.disabled(editor.isBuildingFootageIndex)
            Toggle("웃음·박수·음악 분류",isOn:$model.classifySceneSounds)
            Toggle("설정한 비전 LLM으로 화면 설명",isOn:$useModel)
                .disabled(!editor.aiUseVisionLLM || editor.isBuildingFootageIndex)
                .help("외부 모델을 사용하면 장면 이미지와 대사가 설정한 서버로 전달됩니다.")
            AnalysisWorkerControl(kind: .scenes)
            HStack {
                if editor.isBuildingFootageIndex {
                    ProgressView().controlSize(.small)
                    Text(editor.aiEditStatusMessage).lineLimit(2)
                    Button("중지") { editor.cancelAIEdit() }
                } else {
                    Button("장면 분석",systemImage:"viewfinder") {
                        selection = []
                        notice = ""
                        stop()
                        editor.buildFootageIndex(appModel:app,binIDs:assets,localOnly:!useModel)
                    }.buttonStyle(.borderedProminent)
                        .disabled(editor.isRunningAIEdit || (assets?.isEmpty ?? editor.project.clips.isEmpty))
                    Text("\(shown.count) / \(cards.count)개").foregroundStyle(.secondary)
                }
            }
            if let msg = editor.aiEditErrorMessage ?? index?.analysisWarnings?.first {
                Text(msg).foregroundStyle(.orange).lineLimit(2).help(msg)
            }
            HStack {
                TextField("대사·인물·글자·파일명",text:$query).textFieldStyle(.roundedBorder)
                Picker("필터",selection:$filter) {
                    ForEach(["전체","품질","유사","인물","소리","글자"],id:\.self) { Text($0) }
                }.labelsHidden().fixedSize()
            }
            if let preview {
                VideoPlayer(player:preview).frame(height:130).overlay(alignment:.topTrailing) {
                    Button("닫기",systemImage:"xmark.circle.fill") { stop() }.labelStyle(.iconOnly)
                }
            }
            List(shown,selection:$selection) { shot in
                if let e = entry(shot) {
                    SceneCardRow(card:shot,play:{ play(shot) }, query: filter == "글자" ? query : "", previewText: { play(shot, at: $0) }).tag(shot.id).timelineSource(e)
                }
            }.listStyle(.plain).frame(minHeight:85)
            HStack {
                Text("\(chosen.count)개 · \(FootageIndexer.clock(ClipBankEngine.totalDuration(entries)))")
                Spacer()
                Button("전체 선택") { selection = Set(shown.map(\.id)) }
            }
            Picker("대상",selection:$lane) {
                Text("V1 삽입").tag(UUID?.none)
                ForEach(Array(editor.displayedVideoLanes.enumerated()),id:\.element.id) { i,row in
                    Text("V\(i+2) 전체 화면").tag(Optional(row.id))
                }
            }
            HStack {
                Button("보관함") {
                    let list = entries.map { e in var copy = e; copy.id = UUID(); return copy }
                    let added = ClipBankManager.shared.add(list)
                    notice = "\(added.count)개 보관함에 추가"
                }
                Button("현재 위치에 배치") {
                    stop()
                    editor.placeScenes(entries,at:editor.currentTime,lane:lane)
                    notice = editor.statusMessage
                }.buttonStyle(.borderedProminent)
            }.disabled(entries.isEmpty || entries.count != chosen.count || analyzing)
            if !notice.isEmpty { Text(notice).lineLimit(3).foregroundStyle(.secondary) }
        }
        .font(.caption).controlSize(.small).padding(8)
        .onChange(of:source) { selection = []; stop(); notice = "" }
        .onChange(of:editor.selectedMediaBinAssetID) {
            if source == 2 { selection = []; stop(); notice = "" }
        }
        .onChange(of:editor.sceneRun) { selection = [] }
        .onChange(of:editor.project.id) { selection = []; stop() }
        .onDisappear { stop() }
    }
}

private struct SceneCardRow: View {
    let card: ShotCard
    let play: () -> Void
    let query: String
    let previewText: (Double) -> Void
    @State private var image: NSImage?
    var body: some View {
        VStack(alignment:.leading,spacing:3) {
            HStack {
                Button(action:play) {
                    ZStack {
                        Color.black
                        if let image { Image(nsImage:image).resizable().scaledToFit() }
                        Image(systemName:"play.circle.fill").foregroundStyle(.white).shadow(radius:2)
                    }.frame(width:72,height:42).clipShape(RoundedRectangle(cornerRadius:4))
                }.buttonStyle(.plain)
                VStack(alignment:.leading) {
                    Text("#\(card.id) \(card.sourceName)").lineLimit(1)
                    Text("\(FootageIndexer.clock(card.start))–\(FootageIndexer.clock(card.end))").monospacedDigit()
                    Text(String(format: "%.1f초", card.duration))
                    if let similar = card.similarTo { Text("유사 후보 #\(similar)").foregroundStyle(.secondary) }
                }
            }
            if !card.visual.isEmpty { Text(card.visual).lineLimit(2) }
            if !card.transcript.isEmpty { Text(card.transcript).foregroundStyle(.secondary).lineLimit(2) }
            if let samples = card.screenSamples, !samples.isEmpty {
                let hits = samples.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }
                DisclosureGroup("화면 글자 · \(hits.count)건") {
                    ForEach(hits.indices, id: \.self) { i in
                        let item = hits[i]
                        HStack(alignment: .firstTextBaseline) {
                            Button(String(format: "%.2f초", item.time)) { previewText(item.time) }
                                .buttonStyle(.link).help("원본에서 인식 시점 재생")
                            Text(item.text).textSelection(.enabled)
                            Spacer()
                            Text("\(Int(item.confidence * 100))%").foregroundStyle(.secondary)
                        }.help("화면 왼쪽에서 \(Int(item.bounds.minX*100))%, 위에서 \(Int(item.bounds.minY*100))%")
                    }
                }
            } else if let text = card.screenText, !text.isEmpty { Text("글자 · \(text)").lineLimit(1) }
            let tags = Set((card.evidence ?? []).map(\.label)).sorted()
            if !tags.isEmpty { Text(tags.joined(separator:" · ")).foregroundStyle(.orange) }
        }
        .task(id:"\(card.sourcePath)|\(card.start)|\(card.end)") {
            image = nil
            if let frame = await FootageIndexService.thumbnail(for: card), !Task.isCancelled {
                image = NSImage(cgImage:frame,size:.zero)
            }
        }
    }
}
