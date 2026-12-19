import SwiftUI
import VideoLingoCore

/// 저장된 인물 스캔 결과 버전(v1, v2, v3…)을 조회·저장·복원·이름 변경·삭제하는 관리 시트입니다.
struct PersonScanVersionHistorySheetView: View {
    let editor: VideoEditorModel
    @Environment(\.dismiss) private var dismiss

    @State private var newLabelDraft = ""
    @State private var newNoteDraft = ""
    @State private var editingVersionID: UUID?
    @State private var editLabelText = ""
    @State private var editNoteText = ""

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 헤더
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("인물 스캔 버전 관리")
                        .font(.headline)
                    Text("얼굴·목소리 스캔 결과와 수동 병합·분리·매핑 상태를 버전별로 저장하고 언제든 복원합니다.")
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

            // 새 버전 저장 카드
            GroupBox("현재 스캔 결과를 새 버전(v\(editor.personScanNextVersionNumber))으로 저장") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("버전 이름 (예: 수동 병합 완료, 목소리 매핑 후)", text: $newLabelDraft)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)

                        Button {
                            editor.savePersonScanVersion(
                                label: newLabelDraft,
                                note: newNoteDraft,
                                isAutoSaved: false
                            )
                            newLabelDraft = ""
                            newNoteDraft = ""
                        } label: {
                            Label("v\(editor.personScanNextVersionNumber) 저장", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(editor.recognizedPeople.isEmpty || editor.isScanningPeople)
                    }

                    TextField("메모 (선택 사항)", text: $newNoteDraft)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.mini)
                }
                .padding(.top, 2)
            }

            // 저장된 버전 목록
            if editor.personScanVersions.isEmpty {
                ContentUnavailableView {
                    Label("저장된 스캔 버전이 없습니다", systemImage: "tray")
                } description: {
                    Text("인물 스캔을 완료하면 v1이 자동 저장되며, 병합·분리 후 위에서 새 버전을 남길 수 있습니다.")
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(editor.personScanVersions) { ver in
                            versionRow(ver)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 220, maxHeight: 360)
            }

            Divider()

            HStack {
                Text("총 \(editor.personScanVersions.count)개 버전 저장됨 (최대 \(PersonScanVersionArchive.maxStoredVersions)개 보관)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("닫기") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 560)
    }

    @ViewBuilder
    private func versionRow(_ ver: PersonScanVersion) -> some View {
        let isActive = editor.activePersonScanVersionID == ver.id
        let isEditing = editingVersionID == ver.id

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(ver.versionTag)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(isActive ? Color.accentColor : Color.secondary.opacity(0.2), in: Capsule())
                    .foregroundStyle(isActive ? Color.white : Color.primary)

                if isEditing {
                    TextField("버전 이름", text: $editLabelText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                } else {
                    Text(ver.label)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    if ver.isAutoSaved {
                        Text("자동")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.16), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    if isActive {
                        Text("현재 활성")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.18), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }

                Spacer(minLength: 4)

                Text(Self.dateFormatter.string(from: ver.createdAt))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if isEditing {
                HStack(spacing: 6) {
                    TextField("메모", text: $editNoteText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.mini)
                    Button("저장") {
                        editor.renamePersonScanVersion(id: ver.id, label: editLabelText, note: editNoteText)
                        editingVersionID = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    Button("취소") {
                        editingVersionID = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else {
                // 메타데이터 요약 행
                HStack(spacing: 10) {
                    Label(ver.recognitionMode.title, systemImage: ver.recognitionMode.symbol)
                    Text("인물 \(ver.personCount)명 · 구간 \(ver.totalAppearanceCount)개")
                    Text(String(format: "민감도 %.2f · %@", ver.sensitivity, ver.captureBoundaryMode.title))
                    Spacer()
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

                if !ver.note.isEmpty {
                    Text(ver.note)
                        .font(.caption)
                        .foregroundStyle(.primary.opacity(0.85))
                }

                // 등장인물 이름 미리보기 + 액션 버튼
                HStack(spacing: 6) {
                    let previewNames = ver.people.prefix(5).map(\.name).joined(separator: ", ")
                    Text(ver.people.count > 5 ? "\(previewNames) 외 \(ver.people.count - 5)명" : previewNames)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button("이름/메모", systemImage: "pencil") {
                        editingVersionID = ver.id
                        editLabelText = ver.label
                        editNoteText = ver.note
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button("이 버전 복원", systemImage: "arrow.uturn.backward.circle") {
                        editor.restorePersonScanVersion(id: ver.id)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isActive)

                    Button(role: .destructive) {
                        editor.deletePersonScanVersion(id: ver.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("이 버전 삭제")
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("이 버전 삭제")
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isActive ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isActive ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
