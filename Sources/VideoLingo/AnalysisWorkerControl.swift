import SwiftUI
import VideoLingoCore

/// 영상 분석을 맡을 워커를 고르는 메뉴와 상태 한 줄입니다. 분석을 시작하는 화면마다 같은 것을 씁니다.
struct AnalysisWorkerControl: View {
    let kind: WorkerAnalysisKind
    @State private var center = AnalysisWorkerCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Menu {
                Picker("분석 위치", selection: Binding(
                    get: { center.selection.mode },
                    set: { center.selection.setMode($0, registered: center.workers.map(\.id)) }
                )) {
                    Text("이 Mac만").tag(WorkerSelection.Mode.localOnly)
                    Text("선택한 워커만").tag(WorkerSelection.Mode.selected)
                    Text("모든 워커").tag(WorkerSelection.Mode.all)
                }
                .pickerStyle(.inline)
                Section("워커") {
                    ForEach(center.workers) { worker in
                        Toggle(worker.name, isOn: Binding(
                            get: { center.selection.allows(worker.id) },
                            set: { center.selection.set(worker.id, used: $0, registered: center.workers.map(\.id)) }
                        ))
                    }
                }
            } label: {
                Label(title, systemImage: "network")
            }
            .fixedSize()
            .controlSize(.small)
            .disabled(center.workers.isEmpty)
            .help(center.workers.isEmpty
                ? "배포 센터에서 다른 Mac을 연결하면 분석을 맡길 수 있습니다"
                : "영상 분석을 맡을 워커를 고릅니다. 원본 영상을 같은 네트워크의 워커로 보내 분석합니다")
            if let line {
                Label(line.text, systemImage: line.warns ? "exclamationmark.triangle.fill" : "info.circle")
                    .font(.caption)
                    .foregroundStyle(line.warns ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if center.selection.mode != .localOnly, !center.notes.isEmpty {
                Text("지난 분석: \(center.notes.joined(separator: " · "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: center.selection) {
            // 화면에 보이는 동안만 확인합니다.
            while !Task.isCancelled, center.selection.mode != .localOnly {
                await center.refresh()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private var title: String {
        switch center.selection.mode {
        case .localOnly: return String(localized: "분석: 이 Mac만")
        case .all: return String(localized: "분석: 모든 워커")
        case .selected:
            let count = center.workers.count { center.selection.allows($0.id) }
            return String(localized: "분석: 선택한 워커 \(count)대")
        }
    }

    private var line: (text: String, warns: Bool)? {
        switch center.status(for: kind) {
        case .localOnly, .noWorkers: nil
        case .nothingSelected: (String(localized: "선택한 워커가 없어 이 Mac에서 분석합니다."), true)
        case .checking: (String(localized: "선택한 워커의 연결을 확인하는 중…"), false)
        case let .ready(count, unavailable) where unavailable.isEmpty:
            (String(localized: "워커 \(count)대가 분석합니다."), false)
        case let .ready(count, unavailable):
            (String(localized: "쓸 수 없는 워커: \(unavailable.joined(separator: ", ")) · 나머지 \(count)대가 분석합니다."), true)
        case let .allUnavailable(names):
            (String(localized: "쓸 수 없는 워커: \(names.joined(separator: ", ")) · 이 Mac이 대신 분석합니다."), true)
        }
    }
}
