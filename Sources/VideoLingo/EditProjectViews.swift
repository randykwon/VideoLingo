import SwiftUI
import VideoLingoCore

/// 편집 화면 왼쪽 위에 지금 프로젝트의 이름을 보여 주고, 최근 프로젝트로 바로 바꾸는 메뉴입니다.
struct EditProjectMenu: View {
    let model: AppModel

    var body: some View {
        Menu {
            EditProjectActions(model: model)
        } label: {
            Label {
                Text(model.editor.projectFile == nil ? String(localized: "프로젝트 없음") : model.editor.project.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: "film.stack")
            }
            .labelStyle(.titleAndIcon)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .frame(maxWidth: 220)
        .fixedSize(horizontal: true, vertical: false)
        .overlay(alignment: .trailing) {
            if model.isSwitchingProject { ProgressView().controlSize(.mini).offset(x: 18) }
        }
        .disabled(model.isSwitchingProject)
        .help(Text("편집 프로젝트: \(model.editor.project.title)"))
        .accessibilityLabel(Text("편집 프로젝트: \(model.editor.project.title)"))
    }
}

/// 편집 화면의 메뉴와 메뉴 막대가 함께 쓰는 프로젝트 명령입니다.
private struct EditProjectActions: View {
    let model: AppModel

    var body: some View {
        let library = EditProjectLibrary.shared
        let current = model.editor.projectFile == nil ? nil : model.editor.project.id
        let recent = library.projects.prefix(10)
        if !recent.isEmpty {
            Section("최근 프로젝트") {
                ForEach(recent) { record in
                    Toggle(isOn: Binding(get: { record.id == current }, set: { _ in model.requestProject(.project(record.id)) })) {
                        Text(record.title)
                    }
                }
            }
        }
        Section {
            Button("새 프로젝트", systemImage: "plus") { model.requestProject(.blank) }
            Button("현재 영상으로 새 프로젝트", systemImage: "plus.square.on.square") {
                if let url = model.mediaURL { model.requestProject(.newFromVideo(url.standardizedFileURL)) }
            }
            .disabled(model.mediaURL == nil)
        }
        Section {
            Button("이름 바꾸기…", systemImage: "pencil") {
                model.projectNamePrompt = EditProjectNamePrompt(id: model.editor.project.id, title: model.editor.project.title)
            }
            Button("복제해서 열기", systemImage: "doc.on.doc") { model.duplicateCurrentProject() }
            Button("삭제…", systemImage: "trash", role: .destructive) { model.askToDeleteCurrentProject() }
        }
        .disabled(current == nil)
        Section {
            Button("모든 프로젝트…", systemImage: "square.grid.2x2") { model.isShowingProjects = true }
        }
    }
}

/// 파일 메뉴의 편집 프로젝트 명령입니다.
struct EditProjectCommands: View {
    let model: AppModel?

    var body: some View {
        Divider()
        Button("새 편집 프로젝트", systemImage: "plus") { model?.requestProject(.blank) }
            .keyboardShortcut("n", modifiers: [.command, .option])
            .disabled(model == nil || model?.isSwitchingProject == true)
        Button("편집 프로젝트 열기…", systemImage: "square.grid.2x2") { model?.isShowingProjects = true }
            .keyboardShortcut("o", modifiers: [.command, .option])
            .disabled(model == nil)
        Menu("편집 프로젝트") {
            if let model { EditProjectActions(model: model) }
        }
        .disabled(model == nil || model?.isSwitchingProject == true)
        Divider()
    }
}

extension AppModel {
    /// 아직 저장하지 않은 프로젝트도 목록에 올린 뒤 이어 갑니다.
    private func withCurrentRecord(_ body: @escaping @MainActor (EditProjectRecord) -> Void) {
        Task {
            do {
                try await editor.finishSaving()
                if let record = EditProjectLibrary.shared.record(editor.project.id) { body(record) }
            } catch { projectProblem = EditProjectProblem(message: error.localizedDescription) }
        }
    }

    func duplicateCurrentProject() { withCurrentRecord { self.requestProject(.duplicate($0.id)) } }
    func askToDeleteCurrentProject() { withCurrentRecord { self.projectToDelete = $0 } }
}

/// 프로젝트 목록과 확인 창입니다. 프로젝트를 바꾸면 편집 화면이 새로 만들어지므로 그 바깥에 붙입니다.
struct EditProjectPresentation: ViewModifier {
    @Bindable var model: AppModel

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $model.isShowingProjects) {
                EditProjectsSheet(model: model).modifier(EditProjectDialogs(model: model, isActive: true))
            }
            .modifier(EditProjectDialogs(model: model, isActive: !model.isShowingProjects))
    }
}

private struct EditProjectDialogs: ViewModifier {
    @Bindable var model: AppModel
    /// 목록 시트가 떠 있으면 그 위에, 아니면 창에 보여 줍니다.
    let isActive: Bool
    @State private var name = ""

    private func shown(_ value: Bool, _ clear: @escaping () -> Void) -> Binding<Bool> {
        Binding(get: { isActive && value }, set: { if !$0, isActive { clear() } })
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog("진행 중인 작업을 멈추고 프로젝트를 바꿀까요?",
                                isPresented: shown(model.pendingProjectTarget != nil) { if model.pendingProjectTarget != nil { model.keepCurrentProject() } },
                                presenting: model.pendingProjectTarget) { target in
                Button("작업 멈추고 바꾸기", role: .destructive) { model.switchProject(to: target) }
                Button("취소", role: .cancel) { model.keepCurrentProject() }
            } message: { _ in
                Text("지금 진행 중: \(model.editor.runningJobs.map(\.rawValue).formatted(.list(type: .and)))\n편집 내용은 저장되지만, 멈춘 작업의 결과는 남지 않습니다.")
            }
            .confirmationDialog("‘\(model.projectToDelete?.title ?? "")’ 프로젝트를 삭제할까요?",
                                isPresented: shown(model.projectToDelete != nil) { model.projectToDelete = nil },
                                presenting: model.projectToDelete) { record in
                Button("프로젝트 삭제", role: .destructive) { Task { await model.deleteProject(record.id) } }
                Button("취소", role: .cancel) {}
            } message: { record in
                if record.id == model.editor.project.id, !model.editor.runningJobs.isEmpty { Text("이 프로젝트에서 진행 중인 작업도 멈춥니다.") }
                Text("원본 영상은 지워지지 않습니다. ‘모든 프로젝트’의 ‘최근 삭제한 프로젝트’에서 되살릴 수 있습니다.")
            }
            .alert("프로젝트 이름 바꾸기", isPresented: shown(model.projectNamePrompt != nil) { model.projectNamePrompt = nil },
                   presenting: model.projectNamePrompt) { prompt in
                TextField("프로젝트 이름", text: $name)
                Button("이름 바꾸기") { model.renameProject(prompt.id, to: name) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("취소", role: .cancel) {}
            }
            .alert("프로젝트 오류", isPresented: shown(model.projectProblem != nil) { if model.projectProblem != nil { model.keepCurrentProject() } },
                   presenting: model.projectProblem) { problem in
                if let target = problem.unsavedTarget {
                    Button("다시 시도") { model.switchProject(to: target) }
                    Button("저장하지 않고 바꾸기", role: .destructive) { model.switchProject(to: target, discardingUnsaved: true) }
                    Button("취소", role: .cancel) { model.keepCurrentProject() }
                } else {
                    Button("확인", role: .cancel) { model.projectProblem = nil }
                }
            } message: { Text($0.message) }
            .onChange(of: model.projectNamePrompt, initial: true) { _, prompt in if let prompt { name = prompt.title } }
    }
}

/// 모든 편집 프로젝트를 찾아 열고, 이름을 바꾸고, 복제하고, 지우는 창입니다.
struct EditProjectsSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?
    @State private var search = ""
    @State private var isLoading = true
    @State private var showsDeleted = false
    /// 파일이나 원본 영상이 없는 프로젝트의 안내 문구입니다.
    @State private var warnings: [UUID: String] = [:]
    @State private var trashing: EditProjectRecord?

    private var library: EditProjectLibrary { .shared }
    private var currentID: UUID? { model.editor.projectFile == nil ? nil : model.editor.project.id }

    private var shown: [EditProjectRecord] {
        let list = showsDeleted ? library.deleted : library.projects
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return list }
        return list.filter {
            $0.title.localizedCaseInsensitiveContains(query) || ($0.sourcePath.map { URL(filePath: $0).lastPathComponent.localizedCaseInsensitiveContains(query) } ?? false)
        }
    }
    private var selected: EditProjectRecord? { shown.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(width: 560, height: 520)
        .task { await refresh() }
        .onChange(of: showsDeleted) { selection = shown.first?.id }
        .confirmationDialog("‘\(trashing?.title ?? "")’ 프로젝트를 휴지통으로 옮길까요?",
                            isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } }), presenting: trashing) { record in
            Button("휴지통으로 이동", role: .destructive) { Task { await model.trashProject(record) } }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("프로젝트 파일과 편집 기록이 Finder 휴지통으로 갑니다. 원본 영상과 자막 결과는 그대로입니다.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("편집 프로젝트").font(.headline)
                Text("프로젝트를 바꿔도 각각 하던 곳에서 이어집니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Picker("보기", selection: $showsDeleted) {
                Text("프로젝트").tag(false)
                Text("최근 삭제한 프로젝트").tag(true)
            }
            .labelsHidden()
            .fixedSize()
            TextField("검색", text: $search)
                .textFieldStyle(.roundedBorder)
                .frame(width: 140)
        }
        .padding(16)
    }

    @ViewBuilder private var content: some View {
        if !shown.isEmpty {
            List(selection: $selection) {
                ForEach(shown) { record in
                    EditProjectRow(record: record, isCurrent: record.id == currentID,
                                   isOpenElsewhere: model.otherEditor(showing: record.id) != nil, warning: warnings[record.id])
                        .tag(record.id)
                }
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                if let record = shown.first(where: { ids.contains($0.id) }) { actions(record) }
            } primaryAction: { ids in
                if !showsDeleted, let id = ids.first { model.requestProject(.project(id)) }
            }
            .onDeleteCommand { if let selected { delete(selected) } }
        } else if isLoading {
            ProgressView("프로젝트 불러오는 중…")
        } else if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if showsDeleted {
            ContentUnavailableView("삭제한 프로젝트가 없습니다", systemImage: "trash")
        } else {
            ContentUnavailableView {
                Label("아직 편집 프로젝트가 없습니다", systemImage: "film.stack")
            } description: {
                Text("빈 프로젝트로 시작하거나 영상을 열어 편집하면 여기에 모입니다.")
            } actions: {
                Button("새 프로젝트") { model.requestProject(.blank) }.buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder private func actions(_ record: EditProjectRecord) -> some View {
        if showsDeleted {
            Button("되살리기", systemImage: "arrow.uturn.backward") { library.setDeleted(record.id, false) }
            Button("휴지통으로 이동…", systemImage: "trash", role: .destructive) { trashing = record }
        } else {
            Button("열기", systemImage: "arrow.up.forward.app") { model.requestProject(.project(record.id)) }
            Button("이름 바꾸기…", systemImage: "pencil") { model.projectNamePrompt = EditProjectNamePrompt(id: record.id, title: record.title) }
            Button("복제", systemImage: "doc.on.doc") { duplicate(record) }
            Divider()
            Button("삭제…", systemImage: "trash", role: .destructive) { delete(record) }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if showsDeleted {
                Button("휴지통으로 이동…") { trashing = selected }.disabled(selected == nil)
            } else {
                Button("새 프로젝트", systemImage: "plus") { model.requestProject(.blank) }
                Menu("작업") {
                    if let selected { actions(selected) }
                }
                .fixedSize()
                .disabled(selected == nil)
            }
            if model.isSwitchingProject || (isLoading && !shown.isEmpty) { ProgressView().controlSize(.small) }
            Spacer(minLength: 8)
            Button("닫기", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            if showsDeleted {
                Button("되살리기") { if let selected { library.setDeleted(selected.id, false) } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected == nil)
            } else {
                Button("열기") { if let selected { model.requestProject(.project(selected.id)) } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected == nil)
                    .help(selected == nil ? Text("열 프로젝트를 선택하세요") : Text("선택한 프로젝트를 하던 곳에서 이어서 엽니다"))
            }
        }
        .padding(16)
        .disabled(model.isSwitchingProject)
    }

    private func delete(_ record: EditProjectRecord) {
        if showsDeleted { trashing = record }
        else if record.id == currentID { model.askToDeleteCurrentProject() }
        else { model.projectToDelete = record }
    }

    private func duplicate(_ record: EditProjectRecord) {
        Task { if let id = await model.duplicateProject(record.id) { selection = id } }
    }

    private func refresh() async {
        // 방금 연 영상처럼 아직 파일이 없는 프로젝트도 목록에 보이게 합니다.
        do { try await model.editor.finishSaving() }
        catch { model.projectProblem = EditProjectProblem(message: error.localizedDescription) }
        await library.reload()
        if selection == nil { selection = currentID ?? shown.first?.id }
        await library.findOlderProjects(near: model.knownMediaPaths)
        let records = library.records
        warnings = await Task.detached(priority: .utility) {
            var found: [UUID: String] = [:]
            for record in records {
                if !FileManager.default.fileExists(atPath: record.file) {
                    found[record.id] = String(localized: "프로젝트 파일을 찾을 수 없음")
                } else if let source = record.sourcePath, !FileManager.default.fileExists(atPath: source) {
                    found[record.id] = String(localized: "원본 영상을 찾을 수 없음")
                }
            }
            return found
        }.value
        if selection == nil { selection = shown.first?.id }
        isLoading = false
    }
}

private struct EditProjectRow: View {
    let record: EditProjectRecord
    let isCurrent: Bool
    let isOpenElsewhere: Bool
    let warning: String?

    private var details: String {
        guard record.clipCount > 0 else { return String(localized: "빈 프로젝트") }
        let length = Duration.seconds(record.duration).formatted(.time(pattern: .hourMinuteSecond))
        let source = record.sourcePath.map { " · " + URL(filePath: $0).lastPathComponent } ?? ""
        return String(localized: "클립 \(record.clipCount)개 · \(length)") + source
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: record.clipCount > 0 ? "film.stack" : "square.dashed")
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(record.title).lineLimit(1).truncationMode(.middle)
                Text(details)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                Text((record.deletedAt ?? record.modifiedAt).formatted(.relative(presentation: .named)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isCurrent {
                    Label("현재", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                } else if isOpenElsewhere {
                    Label("다른 창에서 열림", systemImage: "macwindow").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
