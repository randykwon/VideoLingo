import SwiftUI
import VideoLingoCore

/// 편집 모드에서 만들어진 클립(선택 클립 또는 전체 타임라인)의 음성을 인식해
/// 새로운 STT 원문 자막과 선택적 번역 자막을 생성하는 시트입니다.
struct EditorClipSTTSheetView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private var editor: VideoEditorModel { model.editor }

    private let sourceLanguages: [(code: String, label: String)] = [
        ("auto", "자동 감지"),
        ("ko", "한국어 (KO)"),
        ("en", "영어 (EN)"),
        ("ja", "일본어 (JA)"),
        ("zh", "중국어 (ZH)"),
        ("es", "스페인어 (ES)"),
        ("fr", "프랑스어 (FR)"),
        ("de", "독일어 (DE)")
    ]

    private let targetLanguages: [(code: String, label: String)] = [
        ("ko", "한국어 (KO)"),
        ("en", "영어 (EN)"),
        ("ja", "일본어 (JA)"),
        ("zh", "중국어 (ZH)")
    ]

    var body: some View {
        @Bindable var editor = editor
        VStack(alignment: .leading, spacing: 14) {
            // 헤더
            HStack(spacing: 8) {
                Image(systemName: "waveform.badge.mic")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("클립용 새 STT · 자막 생성")
                        .font(.headline)
                    Text("편집 타임라인의 클립 오디오를 직접 음성 인식해 새 자막(원문 + 번역)을 생성합니다.")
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

            // 대상 범위
            VStack(alignment: .leading, spacing: 6) {
                Text("음성 인식 대상")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Picker("대상", selection: $editor.clipSTTScope) {
                    Text("전체 타임라인 클립 (\(editor.project.clips.count)개)")
                        .tag(EditorClipSTTScope.allClips)
                    Text("선택한 클립만\(editor.selectedClip.map { " · \($0.displayName)" } ?? "")")
                        .tag(EditorClipSTTScope.selectedClip)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
            }

            // 음성 언어 & 번역 옵션
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("클립 음성 언어")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("음성 언어", selection: $editor.clipSTTSourceLanguage) {
                        ForEach(sourceLanguages, id: \.code) { item in
                            Text(item.label).tag(item.code)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("번역 목표 언어")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker("번역 언어", selection: $editor.clipSTTTargetLanguage) {
                        ForEach(targetLanguages, id: \.code) { item in
                            Text(item.label).tag(item.code)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(!editor.clipSTTIncludeTranslation)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Toggle("AI 번역 자막도 함께 생성", isOn: $editor.clipSTTIncludeTranslation)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.callout)

                Toggle(
                    editor.clipSTTScope == .selectedClip
                        ? "선택 클립 구간의 기존 자막만 교체 (나머지 유지)"
                        : "기존 '클립 STT' 자막 트랙 교체",
                    isOn: $editor.clipSTTReplaceExisting
                )
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            // 진행률 및 상태
            if editor.isGeneratingClipSTT || !editor.clipSTTStatus.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if editor.isGeneratingClipSTT {
                        ProgressView(value: editor.clipSTTProgress, total: 1.0)
                            .progressViewStyle(.linear)
                    }
                    HStack(spacing: 7) {
                        if editor.isGeneratingClipSTT {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        Text(editor.clipSTTStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer()
                        if editor.isGeneratingClipSTT {
                            Text("\(Int((editor.clipSTTProgress * 100).rounded()))%")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }

            if let error = editor.clipSTTError, !error.isEmpty {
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

            HStack {
                if editor.isGeneratingClipSTT {
                    Button("생성 중지") {
                        editor.cancelClipSTTGeneration()
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("닫기") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    editor.generateSTTForEditedClips(appModel: model)
                } label: {
                    Label("새 STT 자막 생성", systemImage: "waveform.badge.mic")
                }
                .buttonStyle(.borderedProminent)
                .disabled(editor.isGeneratingClipSTT || editor.project.clips.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 470)
    }
}
