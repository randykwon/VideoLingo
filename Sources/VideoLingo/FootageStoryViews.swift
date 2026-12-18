import SwiftUI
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

            HStack(spacing: 6) {
                Button(editor.isBuildingFootageIndex ? "색인 중…" : (editor.footageIndex == nil ? "색인 만들기" : "다시 색인")) {
                    editor.buildFootageIndex(appModel: appModel)
                }
                .help("원본을 대사·화자 기준 4~20초 샷으로 나누고 화면을 설명합니다. 결과는 프로젝트에 저장되어 AI 편집 지시에도 쓰입니다.")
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
            Text("편집 브리프를 지시로 씁니다. 원본 순서와 상관없이 다시 배치하며, 각 샷을 고른 이유를 아래에 보여 줍니다.")
                .font(.caption2).foregroundStyle(.secondary)

            if !editor.storyDecisions.isEmpty {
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

    private func partTitle(_ part: String) -> String {
        switch part { case "opening": "시작"; case "ending": "끝"; default: "본문" }
    }

    private func partColor(_ part: String) -> Color {
        switch part { case "opening": .orange; case "ending": .purple; default: .teal }
    }
}
