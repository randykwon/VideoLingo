import SwiftUI
import VideoLingoCore

/// 타임라인의 각 클립 화면을 분석해 테마별 클립 소개 자막을 AI로 생성하는 시트입니다.
struct ClipIntroSubtitleSheetView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var replaceExistingTrack = true

    private var editor: VideoEditorModel { model.editor }

    private let durationChoices: [(label: String, value: Double)] = [
        ("2초", 2.0),
        ("3.5초", 3.5),
        ("5초", 5.0),
        ("클립 전체", 0.0)
    ]

    var body: some View {
        @Bindable var editor = editor
        VStack(alignment: .leading, spacing: 14) {
            // 헤더
            HStack(spacing: 8) {
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AI 클립 소개 자막 (테마별)")
                        .font(.headline)
                    Text("타임라인 클립 \(editor.project.clips.count)개의 실제 화면을 분석해 테마에 맞는 소개 자막을 자동 생성합니다.")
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

            // 테마 2열 선택 그리드
            VStack(alignment: .leading, spacing: 6) {
                Text("자막 테마")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(ClipIntroSubtitleTheme.allCases) { theme in
                        let isSelected = editor.selectedClipIntroTheme == theme
                        let accent = Color(subtitleHex: theme.accentHex)
                        Button {
                            editor.selectedClipIntroTheme = theme
                        } label: {
                            HStack(spacing: 9) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(accent.opacity(0.18))
                                        .frame(width: 30, height: 30)
                                    Image(systemName: theme.symbol)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(accent)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(theme.title)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(theme.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                        .font(.caption)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.5 : 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // 화면 배치 & 표시 시간
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("화면 표시 위치")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("위치", selection: $editor.clipIntroPositionZone) {
                        ForEach(ClipIntroPositionZone.allCases) { zone in
                            Text(zone.shortTitle).tag(zone)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .help("상단에 두면 하단 대화 자막과 겹치지 않습니다")
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("클립당 표시 시간")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("표시 시간", selection: $editor.clipIntroDisplayDuration) {
                        ForEach(durationChoices, id: \.value) { item in
                            Text(item.label).tag(item.value)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                }
            }

            // 추가 요청 (선택)
            VStack(alignment: .leading, spacing: 5) {
                Text("추가 스타일 요청 (선택)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("예: 유머러스한 1줄 카피, 장소 느낌 강조, 이모지 포함", text: $editor.clipIntroCustomInstruction)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
            }

            Toggle("기존 'AI 클립 소개' 트랙 교체하기", isOn: $replaceExistingTrack)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.caption)

            // 진행 상태 및 오류 배너
            if editor.isGeneratingClipIntroSubtitles || !editor.clipIntroSubtitleStatus.isEmpty {
                HStack(spacing: 8) {
                    if editor.isGeneratingClipIntroSubtitles {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    Text(editor.clipIntroSubtitleStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }

            if let error = editor.clipIntroSubtitleError, !error.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            // 하단 액션 바
            HStack {
                if editor.isGeneratingClipIntroSubtitles {
                    Button("생성 중지") {
                        editor.cancelClipIntroSubtitleGeneration()
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("닫기") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    editor.generateClipIntroSubtitles(
                        appModel: model,
                        replaceExistingIntroTrack: replaceExistingTrack
                    )
                } label: {
                    Label("화면 분석 후 소개 자막 생성", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .disabled(editor.isGeneratingClipIntroSubtitles || editor.project.clips.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 500)
    }
}
