import SwiftUI
import VideoLingoCore

extension AIEditPlan {
    var deskIntervals: [(Double, Double, Bool)] {
        operations.filter(\.isEnabled).flatMap { op -> [(Double, Double, Bool)] in
            switch op.kind {
            case .cutRange(let a, let b): return [(a, b, false)]
            case .setSpeed(let a, let b, _): return [(a, b, true)]
            case .keepRanges(let ranges): return ranges.map { ($0.start, $0.end, true) }
            default: return []
            }
        }
    }
}
struct PlanGhost: View {
    let editor: VideoEditorModel
    let pps: CGFloat
    var body: some View {
        if let plan = editor.pendingAIPlan, !editor.aiPlanIsStale {
            Canvas { context, size in
                for (a, b, keep) in plan.deskIntervals {
                    let rect = CGRect(x: a * pps, y: 0, width: max(1, (b - a) * pps), height: size.height)
                    context.fill(Path(rect), with: .color((keep ? Color.mint : Color.red).opacity(0.33)))
                    context.fill(
                        Path(CGRect(x: rect.minX, y: 0, width: rect.width, height: 4)),
                        with: .color(keep ? .mint : .red))
                }
            }.allowsHitTesting(false)
        }
    }
}

struct PlanAudition: View {
    let editor: VideoEditorModel
    var body: some View {
        let media = editor.deskMedia
        GroupBox("AI 연출과 편집안 비교") {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    StudioButton(editor: editor)
                    Text("배경 · 자막 · 효과음").font(.caption).foregroundStyle(.secondary)
                }
                if media.source?.matchesPreview(editor.project) == true && !media.plans.isEmpty {
                    ForEach(media.plans.indices, id: \.self) { i in
                        let p = media.plans[i]
                        Button {
                            editor.stageAIPlan(p, for: editor.project, cues: editor.aiTranscript?.cues)
                        } label: {
                            HStack {
                                Text(["A", "B", "C"][i]).bold()
                                Text(p.summary).lineLimit(1)
                                Spacer()
                                Text(
                                    VideoEditorModel.formatTimestamp(
                                        AIEditPlanExecutor.estimateResultDuration(for: p, on: editor.project)))
                            }
                        }
                    }
                }
                if let plan = editor.pendingAIPlan, !editor.aiPlanIsStale {
                    Button("현재 안 보관 · 최근 3개") {
                        if media.source?.matchesPreview(editor.project) != true { media.plans = [] }
                        media.source = editor.project
                        media.plans.removeAll { $0 == plan }
                        media.plans.append(plan)
                        if media.plans.count > 3 { media.plans.removeFirst() }
                    }
                    Button("선택 클립의 컷·배속만 남기기") {
                        let narrowed = plan.restrictingTimeline(to: editor.selectedClipIDs, in: editor.project)
                        if narrowed.operations.isEmpty {
                            editor.aiEditErrorMessage = "선택 영역에 적용할 컷·배속이 없습니다."
                        } else {
                            editor.pendingAIPlan = narrowed
                        }
                    }.disabled(editor.selectedClipIDs.isEmpty)
                    Text("V1 빨강은 삭제, 민트는 유지·속도 변경입니다.").font(.caption)
                    if !plan.deskIntervals.isEmpty {
                        Menu("변경 구간으로 이동") {
                            ForEach(Array(plan.deskIntervals.enumerated()), id: \.offset) { _, r in
                                Button(
                                    VideoEditorModel.formatTimestamp(r.0) + " – "
                                        + VideoEditorModel.formatTimestamp(r.1)
                                ) { editor.seek(to: r.0) }
                            }
                        }
                    }
                    if AIEditConform(plan, project: editor.project).issue == nil {
                        RenderControls(editor: editor, project: editor.project, plan: plan)
                    }
                }
            }
        }
    }
}
