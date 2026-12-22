import Foundation
import VideoLingoCore

/// 편집 프로젝트 목록입니다. 창마다 편집기는 따로지만 목록은 하나를 함께 봅니다.
@MainActor @Observable final class EditProjectLibrary {
    static let shared = EditProjectLibrary(store: EditProjectStore(directory: defaultDirectory))
    static let untitled = String(localized: "새 편집 프로젝트")

    let store: EditProjectStore
    /// 지운 것까지 모두, 최근에 연 순서입니다.
    private(set) var records: [EditProjectRecord]
    @ObservationIgnored private var searchedMedia: Set<String> = []

    var projects: [EditProjectRecord] { records.filter { $0.deletedAt == nil } }
    var deleted: [EditProjectRecord] {
        records.filter { $0.deletedAt != nil }.sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    /// 점검용 실행 파일(번들 없음)은 사용자의 프로젝트 목록을 건드리지 않게 따로 저장합니다.
    private static var defaultDirectory: URL {
        guard Bundle.main.bundleIdentifier == nil else { return .applicationSupportDirectory.appending(path: "VideoLingo/EditProjects") }
        if let path = ProcessInfo.processInfo.environment["VIDEOLINGO_PROJECTS_DIR"] { return URL(filePath: path) }
        return .temporaryDirectory.appending(path: "VideoLingoProjects-\(ProcessInfo.processInfo.processIdentifier)")
    }

    init(store: EditProjectStore) {
        self.store = store
        records = store.records()
    }

    // MARK: 찾기

    func record(_ id: UUID) -> EditProjectRecord? { records.first { $0.id == id } }

    private func record(file: URL) -> EditProjectRecord? {
        let path = file.standardizedFileURL.path(percentEncoded: false)
        return records.first { $0.fileURL.standardizedFileURL.path(percentEncoded: false) == path }
    }

    func uniqueTitle(_ base: String, except id: UUID? = nil) -> String {
        EditProjectStore.uniqueTitle(base, among: projects.filter { $0.id != id }.map(\.title))
    }

    /// 다른 앱(이전 버전이나 다른 빌드)이 바꾼 목록을 다시 읽습니다.
    func reload() async {
        let store = store
        let fresh = await Task.detached(priority: .userInitiated) { store.records() }.value
        if fresh != records { records = fresh }
    }

    // MARK: 기록

    @discardableResult
    private func put(_ record: EditProjectRecord) -> Bool {
        records.removeAll { $0.id == record.id }
        records.insert(record, at: records.firstIndex { $0.openedAt <= record.openedAt } ?? records.endIndex)
        do { try store.save(record); return true } catch { return false }
    }

    private func change(_ id: UUID, _ edit: (inout EditProjectRecord) -> Void) {
        guard var record = record(id) else { return }
        let old = record
        edit(&record)
        if record != old { put(record) }
    }

    func opened(_ id: UUID, media: String?) {
        change(id) { $0.openedAt = .now }
        try? store.save(EditProjectStore.Session(projectID: id, mediaPath: media))
    }

    /// 아직 저장하지 않은 새 프로젝트를 열었습니다. 편집하기 전에는 목록에 올리지 않습니다.
    func started(_ id: UUID, media: String?) {
        try? store.save(EditProjectStore.Session(projectID: record(id) == nil ? nil : id, mediaPath: media))
    }

    func saved(_ project: VideoEditProject, file: URL, source: URL?, playhead: Double, media: String?) {
        let sourcePath = source?.path(percentEncoded: false) ?? project.clips.first?.sourcePath
        if var known = record(project.id) {
            known.describe(project)
            known.modifiedAt = .now
            known.playhead = playhead
            // 영상 옆에 있는 프로젝트는 타임라인을 바꿔도 그 영상의 프로젝트입니다.
            if store.manages(known) || known.sourcePath == nil { known.sourcePath = sourcePath }
            put(known)
        } else {
            // 파일이 사라졌던 자리에 새로 저장했으면 옛 항목은 뺍니다. 두 항목이 한 파일을 가리키지 않게 합니다.
            while let stale = record(file: file) {
                records.removeAll { $0.id == stale.id }
                store.forget(stale.id)
            }
            var new = EditProjectRecord(project: project, file: file, sourcePath: sourcePath)
            new.playhead = playhead
            put(new)
            try? store.save(EditProjectStore.Session(projectID: project.id, mediaPath: media))
        }
    }

    func setPlayhead(_ time: Double, for id: UUID) { change(id) { $0.playhead = time.isFinite ? max(0, time) : 0 } }
    func setDeleted(_ id: UUID, _ isDeleted: Bool) { change(id) { $0.deletedAt = isDeleted ? .now : nil } }

    func create(title: String) throws -> (record: EditProjectRecord, project: VideoEditProject) {
        let project = VideoEditProject(title: title)
        let file = store.file(for: project.id)
        try EditProjectStore.write(project, to: file)
        let record = EditProjectRecord(project: project, file: file, sourcePath: nil)
        put(record)
        return (record, project)
    }

    func load(_ record: EditProjectRecord) async throws -> VideoEditProject {
        let store = store
        return try await Task.detached(priority: .userInitiated) { try store.load(record) }.value
    }

    func duplicate(_ record: EditProjectRecord) async throws -> EditProjectRecord {
        let store = store, title = uniqueTitle(String(localized: "\(record.title) 사본"))
        let copy = try await Task.detached(priority: .userInitiated) { try store.duplicate(record, title: title) }.value
        put(copy)
        return copy
    }

    func rename(_ record: EditProjectRecord, to title: String) async throws {
        let before = try await load(record)
        var after = before
        after.title = title
        after.updatedAt = .now
        let save = DeskSave(project: after, before: before, kind: .edit, file: record.fileURL, serial: DeskSave.nextSerial())
        do { try await DeskHistory.shared.write(save) } catch DeskHistoryError.historyNotSaved {}
        change(record.id) { $0.title = title; $0.modifiedAt = .now }
    }

    /// 지운 프로젝트의 파일과 편집 기록을 휴지통으로 옮깁니다. 원본 영상은 그대로입니다.
    func moveToTrash(_ record: EditProjectRecord) async throws {
        let store = store
        try await Task.detached(priority: .userInitiated) { try store.moveToTrash(record) }.value
        records.removeAll { $0.id == record.id }
    }

    // MARK: 영상과 프로젝트

    struct Place {
        /// 이어서 열 프로젝트. 없으면 `file`에 새로 만듭니다.
        var saved: (record: EditProjectRecord, project: VideoEditProject)?
        var file: URL
        var id: UUID
        var problem: String?
    }

    /// 이 영상을 열 때 쓸 프로젝트를 고릅니다. 이 영상으로 만든 프로젝트 중 마지막에 연 것이 먼저이고, 예전부터 영상 옆에 있던 편집도 포함합니다.
    func place(for media: URL) -> Place {
        let path = media.path(percentEncoded: false)
        let main = (MediaSidecarStore.existingResultsDirectoryURL(for: media) ?? MediaSidecarStore.directoryURL(for: media))
            .appending(path: EditProjectStore.projectFilename)
        // 결과 폴더가 나중에 앱 관리 폴더로 바뀌어도, 영상 옆에 먼저 저장한 편집을 놓치지 않습니다.
        let beside = MediaSidecarStore.directoryURL(for: media).appending(path: EditProjectStore.projectFilename)
        var problem: String?
        for file in [main, beside] where exists(file) && record(file: file) == nil {
            if let project = try? EditProjectStore.read(file) {
                adopt(project, file: file, sourcePath: path)
            } else {
                problem = String(localized: "이 영상의 저장된 편집 파일을 읽을 수 없어 새 프로젝트로 시작했습니다. 원래 파일은 그대로 두었습니다: \(file.path(percentEncoded: false))")
            }
        }
        for record in projects where record.sourcePath == path && exists(record.fileURL) {
            guard let project = try? store.load(record) else {
                problem = problem ?? EditProjectStore.Failure.damaged(record.title).localizedDescription
                continue
            }
            // 영상 옆의 빈 프로젝트에는 예전처럼 영상을 불러와 시작합니다.
            if project.clips.isEmpty, !store.manages(record) { return Place(file: record.fileURL, id: record.id, problem: problem) }
            return Place(saved: (record, project), file: record.fileURL, id: record.id, problem: problem)
        }
        let id = UUID()
        let usesMain = !exists(main) && canWrite(near: main)
        return Place(file: usesMain ? main : store.file(for: id), id: id, problem: problem)
    }

    /// 목록이 생기기 전에 영상 옆에 저장된 편집을 목록에 올립니다. 편집 파일은 바꾸지 않습니다.
    private func adopt(_ saved: VideoEditProject, file: URL, sourcePath: String?) {
        var project = saved
        if var known = record(project.id) {
            if !exists(known.fileURL) {
                // 영상과 결과 폴더를 함께 옮겼습니다.
                known.file = file.path(percentEncoded: false)
                known.sourcePath = sourcePath
                known.describe(project)
                put(known)
                return
            }
            // 폴더째 복사한 편집입니다. 둘이 채팅과 기록을 나눠 쓰지 않게 따로 셉니다.
            project.id = UUID()
        }
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false)))?[.modificationDate] as? Date
        put(EditProjectRecord(project: project, file: file, sourcePath: sourcePath, date: modified ?? project.updatedAt))
    }

    /// 예전 버전에서 편집한 영상들을 찾아 목록에 올립니다. 이미 살펴본 영상은 다시 보지 않습니다.
    func findOlderProjects(near media: [String]) async {
        let media = Set(media).subtracting(searchedMedia)
        searchedMedia.formUnion(media)
        let known = Set(records.map { $0.fileURL.standardizedFileURL.path(percentEncoded: false) })
        let found = await Task.detached(priority: .utility) { () -> [(VideoEditProject, URL, String?)] in
            var result: [(VideoEditProject, URL, String?)] = []
            var seen = known
            func look(_ file: URL, _ source: String?) {
                guard seen.insert(file.standardizedFileURL.path(percentEncoded: false)).inserted,
                      FileManager.default.fileExists(atPath: file.path(percentEncoded: false)),
                      let project = try? EditProjectStore.read(file), !project.clips.isEmpty else { return }
                result.append((project, file, source ?? project.clips.first?.sourcePath))
            }
            for path in media {
                look(MediaSidecarStore.directoryURL(for: URL(filePath: path)).appending(path: EditProjectStore.projectFilename), path)
            }
            let managed = (try? FileManager.default.contentsOfDirectory(at: MediaSidecarStore.managedResultsRootURL(), includingPropertiesForKeys: nil)) ?? []
            for folder in managed { look(folder.appending(path: EditProjectStore.projectFilename), nil) }
            return result
        }.value
        for (project, file, source) in found where record(file: file) == nil { adopt(project, file: file, sourcePath: source) }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    private func canWrite(near file: URL) -> Bool {
        var folder = file.deletingLastPathComponent()
        while !exists(folder), folder.pathComponents.count > 1 { folder.deleteLastPathComponent() }
        return FileManager.default.isWritableFile(atPath: folder.path(percentEncoded: false))
    }

    // MARK: 채팅과 기억

    /// `owner` 프로젝트에서 만든 대화나 기억을 `project`에서도 쓸지 봅니다.
    /// 목록에 없는 예전 대화만 같은 영상으로 잇고, 같은 영상의 다른 프로젝트끼리는 나누지 않습니다.
    func shares(owner: UUID, ownerPath: String?, with project: UUID, path: String?) -> Bool {
        if owner == project { return true }
        guard let path, ownerPath == path, record(owner) == nil else { return false }
        return record(project).map { !store.manages($0) } ?? true
    }
}

// MARK: - 프로젝트 전환

enum EditProjectTarget: Equatable {
    case project(UUID)
    /// 플레이어에서 연 영상의 프로젝트.
    case video(URL)
    case blank
    case newFromVideo(URL)
    case duplicate(UUID)
}

struct EditProjectProblem: Equatable {
    var message: String
    /// 저장이 실패해 멈춘 전환입니다. 있으면 저장하지 않고 바꿀지 물어봅니다.
    var unsavedTarget: EditProjectTarget?
}

struct EditProjectNamePrompt: Equatable {
    var id: UUID
    var title: String
}

extension VideoEditorModel {
    var runningJobs: [EditorJob] { EditorJob.allCases.filter { $0.state(self).running } }
}

extension AppModel {
    /// 편집 모드에 들어오거나 플레이어 영상이 바뀌었을 때 알맞은 프로젝트를 엽니다. 목록에서 고른 프로젝트는 바꾸지 않습니다.
    func syncEditor() {
        editor.readPreferences(from: self)
        let media = mediaURL?.standardizedFileURL
        if didSyncEditor {
            guard let media, media != syncedMedia else { return }
        } else if restoreLastProject(media) {
            return
        }
        guard let media else { return }
        didSyncEditor = true
        if editor.projectFile == nil, editor.project.clips.isEmpty {
            syncedMedia = media
            editor.syncFromAppModel(self)
        } else if editor.primarySourceURL == media {
            syncedMedia = media
        } else {
            requestProject(.video(media))
        }
    }

    /// 앱을 다시 켰을 때 마지막 프로젝트를 엽니다. 그 뒤로 플레이어에서 다른 영상을 열었으면 그 영상을 따릅니다.
    private func restoreLastProject(_ media: URL?) -> Bool {
        let library = EditProjectLibrary.shared
        guard restoresLastProject, editor.projectFile == nil, editor.project.clips.isEmpty,
              let last = library.store.session(), let id = last.projectID,
              media == nil || media?.path(percentEncoded: false) == last.mediaPath,
              let record = library.record(id), record.deletedAt == nil, otherEditor(showing: id) == nil else { return false }
        do {
            let project = try library.store.load(record)
            didSyncEditor = true
            syncedMedia = media
            editor.sessionMediaPath = media?.path(percentEncoded: false)
            editor.openProject(project, record: record, source: source(of: record))
            return true
        } catch {
            restoresLastProject = false
            projectProblem = EditProjectProblem(message: error.localizedDescription)
            return false
        }
    }

    private func source(of record: EditProjectRecord) -> URL? {
        record.sourcePath.map { URL(filePath: $0).standardizedFileURL }
    }

    /// 프로젝트를 바꿔 달라는 모든 요청이 여기로 옵니다. 돌고 있는 작업이 있으면 먼저 물어봅니다.
    func requestProject(_ target: EditProjectTarget) {
        guard !isSwitchingProject else { return }
        if case .project(let id) = target, id == editor.project.id, editor.projectFile != nil {
            isShowingProjects = false
            enterEditing()
            return
        }
        guard editor.runningJobs.isEmpty else {
            pendingProjectTarget = target
            return
        }
        switchProject(to: target)
    }

    /// 작업을 멈추지 않기로 했으면 지금 프로젝트에 머뭅니다.
    func keepCurrentProject() {
        if case .video(let url) = pendingProjectTarget ?? projectProblem?.unsavedTarget { syncedMedia = url }
        pendingProjectTarget = nil
        projectProblem = nil
    }

    func switchProject(to target: EditProjectTarget, discardingUnsaved: Bool = false) {
        pendingProjectTarget = nil
        projectProblem = nil
        if case .video(let url) = target {
            // 영상 열기는 이어지는 화면 동작이 새 편집기를 바로 쓰므로 그 자리에서 바꿉니다.
            if !discardingUnsaved {
                do { try editor.flushNow() } catch {
                    projectProblem = EditProjectProblem(message: saveFailure(error), unsavedTarget: target)
                    return
                }
            }
            syncedMedia = url
            replaceEditor { $0.syncFromAppModel(self) }
            return
        }
        guard !isSwitchingProject else { return }
        isSwitchingProject = true
        Task {
            defer { isSwitchingProject = false }
            await changeProject(to: target, discardingUnsaved: discardingUnsaved)
        }
    }

    private func saveFailure(_ error: any Error) -> String {
        String(localized: "지금 프로젝트를 저장하지 못해 바꾸지 않았습니다. \(error.localizedDescription)")
    }

    private func changeProject(to target: EditProjectTarget, discardingUnsaved: Bool) async {
        let library = EditProjectLibrary.shared
        editor.pause()
        // 바꾸기 전에 저장을 끝냅니다. 실패하면 지금 프로젝트에 그대로 있습니다.
        if !discardingUnsaved {
            do { try await editor.finishSaving() } catch {
                projectProblem = EditProjectProblem(message: saveFailure(error), unsavedTarget: target)
                return
            }
        }
        do {
            var next: (record: EditProjectRecord, project: VideoEditProject)?
            switch target {
            case .project(let id):
                guard let record = library.record(id) else { throw EditProjectStore.Failure.unknown }
                try checkNotOpenElsewhere(id)
                next = (record, try await library.load(record))
            case .duplicate(let id):
                guard let record = library.record(id) else { throw EditProjectStore.Failure.unknown }
                try await otherEditor(showing: id)?.finishSaving()
                let copy = try await library.duplicate(record)
                next = (copy, try await library.load(copy))
            case .blank:
                next = try library.create(title: library.uniqueTitle(EditProjectLibrary.untitled))
            case .newFromVideo, .video:
                break
            }
            // 불러오는 동안 더 고친 내용까지 저장한 뒤, 기다림 없이 한 번에 바꿉니다.
            if !discardingUnsaved {
                do { try editor.flushNow() } catch {
                    projectProblem = EditProjectProblem(message: saveFailure(error), unsavedTarget: target)
                    return
                }
            }
            replaceEditor { editor in
                if let next {
                    editor.openProject(next.project, record: next.record, source: source(of: next.record))
                } else if case .newFromVideo(let url) = target {
                    let id = UUID()
                    editor.startProject(from: self, media: url, file: library.store.file(for: id), id: id,
                                        title: library.uniqueTitle(url.deletingPathExtension().lastPathComponent))
                }
            }
            didSyncEditor = true
            syncedMedia = mediaURL?.standardizedFileURL
            isShowingProjects = false
            enterEditing()
            if case .newFromVideo = target { try await editor.finishSaving() }
        } catch {
            projectProblem = EditProjectProblem(message: error.localizedDescription)
        }
    }

    private func enterEditing() {
        if playerMode != .editing { playerMode = .editing }
    }

    private struct OpenElsewhere: LocalizedError {
        var errorDescription: String? { String(localized: "이 프로젝트는 다른 창에서 열려 있습니다. 그 창에서 편집하거나 창을 닫은 뒤 여세요.") }
    }

    private func checkNotOpenElsewhere(_ id: UUID) throws {
        if otherEditor(showing: id) != nil { throw OpenElsewhere() }
    }

    func renameProject(_ id: UUID, to name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if let open = id == editor.project.id ? editor : otherEditor(showing: id) {
            guard open.project.title != title else { return }
            open.mutateProject { $0.title = title }
            return
        }
        let library = EditProjectLibrary.shared
        guard let record = library.record(id), record.title != title else { return }
        Task {
            do { try await library.rename(record, to: title) }
            catch { projectProblem = EditProjectProblem(message: error.localizedDescription) }
        }
    }

    /// 목록에서만 복제합니다. 지금 편집 중인 프로젝트는 바뀌지 않습니다.
    func duplicateProject(_ id: UUID) async -> UUID? {
        let library = EditProjectLibrary.shared
        do {
            try await (id == editor.project.id ? editor : otherEditor(showing: id))?.finishSaving()
            guard let record = library.record(id) else { throw EditProjectStore.Failure.unknown }
            return try await library.duplicate(record).id
        } catch {
            projectProblem = EditProjectProblem(message: error.localizedDescription)
            return nil
        }
    }

    /// 목록에서 지웁니다. 파일은 남아 있어 ‘최근 삭제한 프로젝트’에서 되살릴 수 있습니다.
    func deleteProject(_ id: UUID) async {
        guard !isSwitchingProject else { return }
        isSwitchingProject = true
        defer { isSwitchingProject = false }
        let library = EditProjectLibrary.shared
        do {
            try checkNotOpenElsewhere(id)
            if id == editor.project.id, editor.projectFile != nil {
                try await editor.finishSaving()
                var next: (record: EditProjectRecord, project: VideoEditProject)?
                for record in library.projects where record.id != id && otherEditor(showing: record.id) == nil {
                    if let project = try? await library.load(record) { next = (record, project); break }
                }
                try editor.flushNow()
                replaceEditor { editor in
                    if let next { editor.openProject(next.project, record: next.record, source: source(of: next.record)) }
                }
                didSyncEditor = true
                syncedMedia = mediaURL?.standardizedFileURL
            }
            library.setDeleted(id, true)
        } catch {
            projectProblem = EditProjectProblem(message: error.localizedDescription)
        }
    }

    func trashProject(_ record: EditProjectRecord) async {
        do { try await EditProjectLibrary.shared.moveToTrash(record) }
        catch { projectProblem = EditProjectProblem(message: error.localizedDescription) }
    }

    /// 예전 편집을 찾을 때 살펴볼 영상들입니다.
    var knownMediaPaths: [String] {
        MediaLibrary.shared.items.map { $0.videoURL.path(percentEncoded: false) }
            + EditChatStore.shared.chats.compactMap(\.sourcePath)
            + [UserDefaults.standard.string(forKey: "lastMediaPath")].compactMap { $0 }
    }
}
