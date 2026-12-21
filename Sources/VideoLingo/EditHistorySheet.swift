import SwiftUI
import VideoLingoCore

/// 원본 영상의 편집 기록을 훑어보고 이전 시점으로 되돌리는 시트입니다.
struct EditHistorySheet: View {
    let editor: VideoEditorModel
    @Environment(\.dismiss) private var dismiss

    private struct Day: Identifiable {
        let id: Date
        var entries: [EditHistoryEntry]
    }

    private struct Request {
        let entry: EditHistoryEntry
        let side: EditHistoryStore.Side
    }

    @State private var days: [Day]?
    @State private var currentID: UUID?
    @State private var selection: UUID?
    @State private var request: Request?
    @State private var isRestoring = false
    @State private var errorText: String?

    private var selected: EditHistoryEntry? {
        days?.lazy.flatMap(\.entries).first { $0.id == selection }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("편집 기록").font(.headline)
                Text("앱을 다시 켜도 남습니다. 원본 영상 파일은 바뀌지 않습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 540, height: 560)
        .task { await reload() }
        .confirmationDialog(
            "이 시점으로 되돌릴까요?",
            isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }),
            presenting: request
        ) { request in
            Button("현재 편집을 바꾸고 복원", role: .destructive) { restore(request) }
            Button("취소", role: .cancel) {}
        } message: { request in
            Text("현재 타임라인이 \(request.entry.date.formatted(date: .abbreviated, time: .standard)) "
                + (request.side == .after ? "상태로" : "편집 직전 상태로")
                + " 바뀝니다. 지금 상태도 기록에 남아 다시 돌아올 수 있습니다.")
        }
    }

    @ViewBuilder private var content: some View {
        if let days {
            if days.isEmpty {
                ContentUnavailableView(
                    "아직 편집 기록이 없습니다",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("클립·자막·효과를 편집하면 여기에 자동으로 쌓입니다.")
                )
            } else {
                List(selection: $selection) {
                    ForEach(days) { day in
                        Section(day.id.formatted(date: .complete, time: .omitted)) {
                            ForEach(day.entries) { entry in
                                EditHistoryRow(entry: entry, isCurrent: entry.id == currentID)
                                    .contextMenu { restoreButtons(entry) }
                            }
                        }
                    }
                }
            }
        } else if errorText != nil {
            ContentUnavailableView {
                Label("기록을 불러오지 못했습니다", systemImage: "exclamationmark.triangle")
            } actions: {
                Button("다시 시도") { Task { await reload() } }
            }
        } else {
            ProgressView("편집 기록 불러오는 중…")
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if isRestoring { ProgressView().controlSize(.small) }
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
            Spacer(minLength: 8)
            Button("닫기", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("이 시점으로 복원…") {
                if let selected { request = Request(entry: selected, side: .after) }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(isRestoring || selected == nil || selection == currentID)
            .help(selection == currentID ? "현재 상태입니다. 이전 시점을 선택하세요" : "선택한 편집 직후 상태로 되돌립니다")
        }
        .padding(16)
    }

    @ViewBuilder private func restoreButtons(_ entry: EditHistoryEntry) -> some View {
        Button("이 시점으로 복원…") { request = Request(entry: entry, side: .after) }
            .disabled(isRestoring || entry.id == currentID)
        Button("이 편집 직전으로 복원…") { request = Request(entry: entry, side: .before) }
            .disabled(isRestoring || entry.before == nil)
    }

    private func reload() async {
        errorText = nil
        do {
            let entries = try await editor.editHistory()
            currentID = entries.last?.id
            var result: [Day] = []
            for entry in entries.reversed() {
                let day = Calendar.current.startOfDay(for: entry.date)
                if result.last?.id == day { result[result.count - 1].entries.append(entry) }
                else { result.append(Day(id: day, entries: [entry])) }
            }
            days = result
            if selected == nil { selection = currentID }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func restore(_ request: Request) {
        isRestoring = true
        errorText = nil
        Task {
            defer { isRestoring = false }
            do {
                try await editor.restoreHistory(request.entry, side: request.side)
                dismiss()
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

private struct EditHistoryRow: View {
    let entry: EditHistoryEntry
    let isCurrent: Bool

    private var symbol: String {
        switch entry.kind {
        case .checkpoint: "flag"
        case .edit: "pencil"
        case .undo: "arrow.uturn.backward"
        case .redo: "arrow.uturn.forward"
        case .restore: "clock.arrow.circlepath"
        }
    }

    private var title: String {
        let first = entry.changes.first ?? "프로젝트 변경"
        switch entry.kind {
        case .undo: return "실행 취소: \(first)"
        case .redo: return "다시 실행: \(first)"
        case .checkpoint, .edit, .restore: return first
        }
    }

    private var length: String {
        Duration.seconds(entry.duration).formatted(.time(pattern: .hourMinuteSecond))
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).lineLimit(2)
                if entry.changes.count > 1 {
                    Text(entry.changes.dropFirst().joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text("클립 \(entry.clipCount) · 자막 \(entry.cueCount) · \(length)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Text(entry.date.formatted(date: .omitted, time: .standard))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if isCurrent {
                    Label("현재", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
