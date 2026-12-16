import SwiftUI
import VideoLingoCore

struct HubGGUFPicker: View {
    @Environment(\.dismiss) private var dismiss
    let manager: ManagedRuntimeManager
    @State private var query = ""
    @State private var newest = false
    @State private var repositories: [String] = []
    @State private var repository: String?
    @State private var files: [HubGGUF] = []
    @State private var selectedID: String?
    @State private var message: String?
    @State private var request: Task<Void, Never>?

    private var selection: HubGGUF? { files.first { $0.id == selectedID } }

    private var existing: ManagedRuntimeModel? {
        guard let selection else { return nil }
        return manager.models(for: .editing).first { $0.sha256 == selection.sha256 }
    }

    private var downloadTitle: String {
        if let existing {
            if manager.installed.contains(existing.id) { return "설치됨" }
            if manager.transfers[existing.id] != nil { return "다운로드 중" }
        }
        if let selection { return "\(selection.model.sizeLabel) 다운로드" }
        return "다운로드"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("오픈웨이트 모델 추가").font(.title2.bold())
            if let repository {
                HStack {
                    Button("뒤로", systemImage: "chevron.left") {
                        self.repository = nil
                        files = []
                        selectedID = nil
                        message = nil
                    }
                    .disabled(request != nil)
                    Text(repository).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let url = URL(string: "https://huggingface.co/\(repository)") {
                        Link("모델 설명 및 라이선스 ↗", destination: url)
                    }
                }
            } else {
                HStack {
                    TextField("모델명, 작성자/모델명 또는 Hugging Face 저장소 주소", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { search() }
                    Picker("정렬", selection: $newest) {
                        Text("다운로드순").tag(false)
                        Text("최근 수정순").tag(true)
                    }
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: newest) { search() }
                    Button("검색", systemImage: "magnifyingglass") { search() }
                        .keyboardShortcut(.defaultAction)
                }
                .disabled(request != nil)
            }

            Group {
                if request != nil {
                    VStack(spacing: 12) {
                        ProgressView(repository == nil ? "저장소 검색 중…" : "GGUF 파일 확인 중…")
                        Button("요청 취소") { cancelRequest() }
                    }
                } else if let message {
                    VStack(spacing: 12) {
                        Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("다시 시도") { search(repository) }
                    }
                } else if repository != nil {
                    List(files, selection: $selectedID) { file in
                        HStack {
                            Text(file.path).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(file.model.sizeLabel).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .help(file.path)
                        .tag(file.id)
                    }
                } else if repositories.isEmpty {
                    ContentUnavailableView("Hugging Face에서 GGUF 찾기", systemImage: "magnifyingglass",
                        description: Text("Qwen, Gemma, Llama 등으로 검색하거나 검색어 없이 인기 모델을 살펴보세요."))
                } else {
                    List(repositories, id: \.self) { id in
                        Button {
                            search(id)
                        } label: {
                            HStack {
                                Text(id).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let existing, manager.installed.contains(existing.id) {
                Label("같은 파일이 ‘\(existing.name)’으로 설치되어 있습니다.", systemImage: "checkmark.circle")
                    .font(.caption)
            } else {
                Text("공개 단일 GGUF 파일만 지원합니다. 모델 설명과 사용 조건을 확인하고 채팅용 Instruct 모델을 선택하세요. 일부 모델은 내장 llama.cpp와 호환되지 않을 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Text("설치 후 편집용 LLM 탭에서 ‘편집에 적용’을 누르세요.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                if repository != nil {
                    Button(downloadTitle) {
                        guard let selection else { return }
                        let runtime = manager
                        Task {
                            do { try await runtime.addHubModel(selection) }
                            catch is CancellationError {}
                            catch let error as URLError where error.code == .cancelled {}
                            catch { runtime.lastError = error.localizedDescription }
                        }
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selection == nil || existing.map { manager.installed.contains($0.id) || manager.transfers[$0.id] != nil } == true)
                }
            }
        }
        .padding(20)
        .frame(width: 640, height: 490)
        .onDisappear { cancelRequest() }
    }

    private func cancelRequest() {
        request?.cancel()
        request = nil
        if files.isEmpty { repository = nil }
    }

    private func search(_ id: String? = nil) {
        guard request == nil else { return }
        message = nil
        selectedID = nil
        files = []
        repository = id ?? HuggingFaceGGUF.repositoryID(query)
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            do {
                if let repository {
                    let result = try await HuggingFaceGGUF.files(in: repository)
                    try Task.checkCancellation()
                    files = result
                    if result.isEmpty { message = "SHA-256을 확인할 수 있는 단일 GGUF 모델 파일이 없습니다." }
                } else {
                    let result = try await HuggingFaceGGUF.search(query, newest: newest)
                    try Task.checkCancellation()
                    repositories = result
                    if result.isEmpty { message = "검색 결과가 없습니다. 다른 모델명으로 검색하세요." }
                }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
