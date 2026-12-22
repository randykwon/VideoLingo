import SwiftUI
import VideoLingoCore

/// 영상 화면의 프레임 변화를 분석해 자동 컷 지점을 탐지하고, 썸네일 미리보기 후 타임라인에 일괄 분할 적용하는 시트입니다.
struct SceneCutDetectionSheetView: View {
    let editor: VideoEditorModel
    @Environment(\.dismiss) private var dismiss

    private var selectedCount: Int {
        editor.detectedSceneCuts.filter(\.isSelected).count
    }

    var body: some View {
        @Bindable var editor = editor
        VStack(alignment: .leading, spacing: 14) {
            // 헤더
            HStack(spacing: 8) {
                Image(systemName: "scissors.badge.ellipsis")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("화면 분석 자동 컷 인식")
                        .font(.headline)
                    Text("영상의 장면 전환·카메라 앵글 변화를 자동 분석해 컷 지점을 찾아내고 타임라인을 일괄 분할합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("닫기")
                .buttonStyle(.plain)
                .help("닫기")
            }

            Divider()

            // 감지 설정 바
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("장면 전환 민감도")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("민감도", selection: $editor.sceneCutSensitivity) {
                        ForEach(SceneCutDetectionSensitivity.allCases) { s in
                            Text(s.title).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("최소 컷 간격")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%.1f초", editor.sceneCutMinGapSeconds))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $editor.sceneCutMinGapSeconds, in: 0.4...5.0, step: 0.2)
                        .controlSize(.mini)
                }
                .frame(width: 150)

                Button {
                    editor.detectSceneCutsInTimeline()
                } label: {
                    Label(editor.detectedSceneCuts.isEmpty ? "화면 분석 시작" : "다시 분석", systemImage: "waveform.path.ecg.rectangle")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(editor.isDetectingSceneCuts || editor.project.clips.isEmpty)
            }

            AnalysisWorkerControl(kind: .cuts)

            // 진행 상태 / 오류
            if editor.sceneCutsAreStale {
                Label("분석 이후 영상 구간이 바뀌었습니다. 다시 분석하세요.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if editor.isDetectingSceneCuts || !editor.sceneCutStatus.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    if editor.isDetectingSceneCuts {
                        ProgressView(value: editor.sceneCutProgress, total: 1.0)
                            .progressViewStyle(.linear)
                    }
                    HStack(spacing: 6) {
                        if editor.isDetectingSceneCuts {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                        Text(editor.sceneCutStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if editor.isDetectingSceneCuts {
                            Button("중지") { editor.cancelSceneCutDetection() }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }

            if let err = editor.sceneCutError, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
                    Text(err).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            // 탐지된 컷 미리보기 리스트
            if editor.detectedSceneCuts.isEmpty && !editor.isDetectingSceneCuts {
                ContentUnavailableView {
                    Label("감지된 자동 컷이 없습니다", systemImage: "film.stack")
                } description: {
                    Text("위 '화면 분석 시작' 버튼을 누르면 영상의 장면 전환 시점을 자동으로 찾아 썸네일과 함께 보여줍니다.")
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            } else {
                HStack {
                    Text("감지된 컷 지점 (\(selectedCount) / \(editor.detectedSceneCuts.count)개 선택)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("전체 선택") { editor.setAllDetectedSceneCutsSelected(true) }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                    Button("전체 해제") { editor.setAllDetectedSceneCutsSelected(false) }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                }

                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(Array(editor.detectedSceneCuts.enumerated()), id: \.element.id) { idx, cut in
                            cutRow(index: idx, cut: cut)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 210, maxHeight: 340)
            }

            // 분할 시 전환 효과 자동 적용 옵션
            HStack(spacing: 10) {
                Text("분할 경계 자동 전환 효과")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("자동 전환", selection: $editor.sceneCutAutoTransition) {
                    ForEach(VideoTransitionType.allCases) { tType in
                        Text(tType.title).tag(tType)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 190)
                Spacer()
            }

            Divider()

            HStack {
                Spacer()
                Button(editor.isDetectingSceneCuts ? "백그라운드에서 계속" : "닫기") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    editor.applySelectedSceneCutsToTimeline()
                } label: {
                    Label("선택한 \(selectedCount)개 컷 타임라인에 분할 적용", systemImage: "scissors")
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedCount == 0 || editor.isDetectingSceneCuts || editor.sceneCutsAreStale)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 580)
    }

    @ViewBuilder
    private func cutRow(index: Int, cut: AutoDetectedSceneCut) -> some View {
        HStack(spacing: 10) {
            Button {
                editor.toggleDetectedSceneCut(id: cut.id)
            } label: {
                Image(systemName: cut.isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(cut.isSelected ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)

            if let thumb = editor.sceneCutThumbnails[cut.id] {
                Image(nsImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 72, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.secondary.opacity(0.18))
                    .frame(width: 72, height: 40)
                    .overlay(Image(systemName: "film").font(.caption).foregroundStyle(.secondary))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("#\(index + 1)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(VideoEditorModel.formatTimestamp(cut.timelineTime))
                        .font(.callout.weight(.semibold).monospacedDigit())
                    Text(cut.reason)
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Text("변화 강도 \(Int((cut.confidence * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                editor.seek(to: max(0, cut.timelineTime - 0.5))
            } label: {
                Label("위치 확인", systemImage: "play.circle")
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help("플레이헤드를 이 컷 지점 직전으로 이동합니다")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(cut.isSelected ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(cut.isSelected ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}
