import SwiftUI
import VideoLingoCore

/// 만들어진 클립 스토리(PersonStoryDraft)를 이름·메모·고정 상태와 함께 저장하고 관리하는 보관함 시트입니다.
struct SavedClipStoryManagerSheetView: View {
    let editor: VideoEditorModel
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var newNameDraft = ""
    @State private var newNoteDraft = ""
    @State private var editingStoryID: UUID?
    @State private var editNameText = ""
    @State private var editNoteText = ""

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private var filteredStories: [SavedClipStory] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return editor.savedClipStories }
        return editor.savedClipStories.filter { story in
            story.name.localizedCaseInsensitiveContains(q) ||
            story.note.localizedCaseInsensitiveContains(q) ||
            story.draft.summary.localizedCaseInsensitiveContains(q) ||
            story.uniqueSpeakerNames.contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 헤더
            HStack(spacing: 8) {
                Image(systemName: "books.vertical.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("클립 스토리 보관함")
                        .font(.headline)
                    Text("만들어진 인물·AI 클립 스토리를 영구 저장하고 언제든 불러오거나 타임라인에 바로 적용합니다.")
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

            // 현재 스토리보드 저장 카드
            if let currentDraft = editor.personStoryDraft, !currentDraft.beats.isEmpty {
                GroupBox("현재 스토리보드 저장 (\(currentDraft.beats.count)장면 · \(Int(currentDraft.totalDuration.rounded()))초)") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("스토리 이름 (비우면 '\(currentDraft.title)')", text: $newNameDraft)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)

                            Button {
                                editor.saveCurrentClipStory(name: newNameDraft, note: newNoteDraft)
                                newNameDraft = ""
                                newNoteDraft = ""
                            } label: {
                                Label("보관함에 저장", systemImage: "bookmark.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }

                        TextField("메모 (선택 사항 — 예: 유튜브 숏폼용 최종본)", text: $newNoteDraft)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.mini)
                    }
                    .padding(.top, 2)
                }
            }

            // 검색 바
            if !editor.savedClipStories.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    TextField("스토리 이름 · 메모 · 등장인물 검색…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.caption)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            }

            // 저장된 스토리 목록
            if filteredStories.isEmpty {
                ContentUnavailableView {
                    Label(
                        editor.savedClipStories.isEmpty ? "저장된 클립 스토리가 없습니다" : "검색 결과가 없습니다",
                        systemImage: "bookmark.slash"
                    )
                } description: {
                    Text(
                        editor.savedClipStories.isEmpty
                            ? "인물 스토리나 AI 스토리를 생성한 뒤 위 '보관함에 저장'을 누르면 여러 버전의 스토리를 저장·비교할 수 있습니다."
                            : "다른 검색어로 찾아보세요."
                    )
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filteredStories) { story in
                            storyRow(story)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 220, maxHeight: 370)
            }

            Divider()

            HStack {
                Text("총 \(editor.savedClipStories.count)개 스토리 보관 중")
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
        .frame(width: 580)
    }

    @ViewBuilder
    private func storyRow(_ story: SavedClipStory) -> some View {
        let isActive = editor.activeSavedClipStoryID == story.id
        let isEditing = editingStoryID == story.id

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    editor.togglePinSavedClipStory(id: story.id)
                } label: {
                    Image(systemName: story.isPinned ? "pin.fill" : "pin")
                        .font(.caption2)
                        .foregroundStyle(story.isPinned ? Color.orange : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(story.isPinned ? "상단 고정 해제" : "상단 고정")

                if isEditing {
                    TextField("스토리 이름", text: $editNameText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                } else {
                    Text(story.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)

                    Text(story.draft.template.shortTitle)
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                        .foregroundStyle(Color.accentColor)

                    if isActive {
                        Text("현재 열림")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.18), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }

                Spacer(minLength: 4)

                Text(Self.dateFormatter.string(from: story.updatedAt))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if isEditing {
                HStack(spacing: 6) {
                    TextField("메모", text: $editNoteText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.mini)
                    Button("저장") {
                        editor.renameSavedClipStory(id: story.id, name: editNameText, note: editNoteText)
                        editingStoryID = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    Button("취소") {
                        editingStoryID = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else {
                HStack(spacing: 8) {
                    Text("\(story.beatCount)장면 · \(String(format: "%.1f초", story.totalDuration))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if !story.uniqueSpeakerNames.isEmpty {
                        Text("· 출연: \(story.uniqueSpeakerNames.prefix(4).joined(separator: ", "))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }

                if !story.note.isEmpty {
                    Text(story.note)
                        .font(.caption)
                        .foregroundStyle(.primary.opacity(0.88))
                } else if !story.draft.summary.isEmpty {
                    Text(story.draft.summary)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                HStack(spacing: 5) {
                    Button("스토리보드 열기", systemImage: "doc.text.magnifyingglass") {
                        editor.loadSavedClipStory(id: story.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button("타임라인 적용", systemImage: "checkmark.rectangle.stack") {
                        editor.applySavedClipStoryToTimeline(id: story.id, replaceTimeline: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)

                    Spacer(minLength: 2)

                    Button("복제", systemImage: "plus.square.on.square") {
                        editor.duplicateSavedClipStory(id: story.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button("이름/메모", systemImage: "pencil") {
                        editingStoryID = story.id
                        editNameText = story.name
                        editNoteText = story.note
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button(role: .destructive) {
                        editor.deleteSavedClipStory(id: story.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("이 스토리 삭제")
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("이 스토리 삭제")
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
