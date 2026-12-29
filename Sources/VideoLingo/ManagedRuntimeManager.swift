import Darwin
import Foundation
import Observation
import VideoLingoCore

struct ManagedRuntimeTransfer: Sendable {
    var progress: Double = 0
    var phase: String = "다운로드 중"
}

enum ManagedRuntimeServerPhase: String, Sendable {
    case stopping = "중지 중"
    case stopped = "중지됨"
    case starting = "모델 로딩 중"
    case ready = "실행 중"
    case failed = "오류"
    case unresponsive = "응답 없음"
}

struct ManagedRuntimeServerStatus: Sendable {
    var phase: ManagedRuntimeServerPhase = .stopped
    var pid: Int32?
    var startedAt: Date?
    var cpu: Double = 0
    var memoryMB: Double = 0
    var optimizedMemory = false
    var requests: Int = 0
    var lastLatencyMS: Int?
    var error: String?
}

/// STT, 번역 및 편집 서버의 수명과 공용 모델 저장소를 관리합니다.
@MainActor
@Observable
final class ManagedRuntimeManager {
    static let shared = ManagedRuntimeManager()

    private static let hubKey = "VideoLingo.hubGGUF.v1"
    private static let customModelsKey = "VideoLingo.customManagedModelsV1"
    private static let editingKey = "aiEdit.managedModelID"
    private static let contextKey = "aiEdit.contextSize"
    static let contextOptions = [8192, 16384, 32768]
    private(set) var editingContext: Int
    private(set) var selectedEditing: String
    private static let selectedSTTKey = "VideoLingo.managedSTTModel"
    private static let selectedTranslationKey = "VideoLingo.managedTranslationModel"

    private(set) var installed: Set<String> = []
    private(set) var hubFiles: [HubGGUF] = []
    private(set) var customModels: [CustomManagedRuntimeModel] = []
    private(set) var transfers: [String: ManagedRuntimeTransfer] = [:]
    private(set) var servers: [ManagedRuntimeRole: ManagedRuntimeServerStatus] = [:]
    private(set) var logs: [ManagedRuntimeRole: String] = [:]
    var lastError: String?
    private(set) var selectedSTT: String
    private(set) var selectedTranslation: String

    private(set) var store: ManagedRuntimeModelStore
    /// 사용자가 모델 폴더를 옮기지 않았을 때의 위치.
    let standardRoot: URL
    /// 모델 폴더를 옮기는 중이면 진행 상태.
    private(set) var moving: ManagedRuntimeTransfer?
    private var moveTask: Task<Void, Error>?
    private static let folderKey = "VideoLingo.managedModelsFolder"
    /// 마지막으로 확인한 설치 모델. 다음 실행에서 디스크를 기다리지 않고 먼저 씁니다.
    private static let installedKey = "VideoLingo.managedInstalledModels"
    @ObservationIgnored private var installedScan: Task<Void, Never>?
    @ObservationIgnored private var installedRevision = 0
    private let defaults: UserDefaults
    private var downloads: [String: ManagedRuntimeModelDownload] = [:]
    private var processes: [ManagedRuntimeRole: Process] = [:]
    private var generations: [ManagedRuntimeRole: UUID] = [:]
    private var keys: [ManagedRuntimeRole: String] = [:]
    private var startIDs: [ManagedRuntimeRole: UUID] = [:]
    private var starts: [ManagedRuntimeRole: Task<Void, Error>] = [:]
    private var cpuSamples: [ManagedRuntimeRole: (pid: Int32, cpuNS: Double, at: Date)] = [:]
    private var monitor: Task<Void, Never>?

    init(root: URL? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let defaultRoot = appSupport.appendingPathComponent("VideoLingo/ManagedModels", isDirectory: true)
        self.standardRoot = root ?? defaultRoot
        let chosen = defaults.string(forKey: Self.folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
        self.store = ManagedRuntimeModelStore(root: chosen ?? root ?? defaultRoot)
        self.selectedEditing = defaults.string(forKey: Self.editingKey) ?? ""
        let context = defaults.integer(forKey: Self.contextKey)
        self.editingContext = Self.contextOptions.contains(context) ? context : 8192
        self.selectedSTT = defaults.string(forKey: Self.selectedSTTKey) ?? "whisper-large-v3-turbo-q5"
        self.selectedTranslation = defaults.string(forKey: Self.selectedTranslationKey) ?? "gemma3-4b-q4"
        if let data = defaults.data(forKey: Self.customModelsKey),
           let loaded = try? JSONDecoder().decode([CustomManagedRuntimeModel].self, from: data) {
            self.customModels = loaded
        }
        if let data = defaults.data(forKey: Self.hubKey),
           let files = try? JSONDecoder().decode([HubGGUF].self, from: data) {
            var seen = Set(ManagedRuntimeModelCatalog.all.map(\.sha256))
            hubFiles = files.filter { $0.isValid && seen.insert($0.sha256).inserted }
        }
        // 모델 폴더가 외장 디스크에 있으면 확인이 오래 걸리거나 접근 허가를 기다릴 수 있습니다. 창이 뜨는 것을 막지 않습니다.
        installed = Set(defaults.stringArray(forKey: Self.installedKey) ?? []).intersection(allModels.map(\.id))
        scanInstalledInBackground()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await self?.poll()
            }
        }
    }

    var allModels: [ManagedRuntimeModel] {
        ManagedRuntimeModelCatalog.all + customModels.map(\.asManagedModel) + hubFiles.map(\.model)
    }

    func models(for role: ManagedRuntimeRole) -> [ManagedRuntimeModel] {
        allModels.filter { $0.role == role.catalogRole }
    }

    func selected(_ role: ManagedRuntimeRole) -> ManagedRuntimeModel? {
        let catalog = models(for: role)
        if role == .editing {
            let available = catalog.filter { installed.contains($0.id) }
            return available.first { $0.id == selectedEditing }
                ?? available.first { $0.id == selectedTranslation }
                ?? available.first
        }
        let id = role == .stt ? selectedSTT : selectedTranslation
        return catalog.first { $0.id == id }
    }

    var usesStandardFolder: Bool { store.root.path == standardRoot.path }

    /// 옮겨 둔 모델 폴더가 보이지 않으면(드라이브를 뺐으면) 그 이유.
    var missingFolder: String? {
        guard !usesStandardFolder, !FileManager.default.fileExists(atPath: store.root.path) else { return nil }
        return "모델 폴더를 찾을 수 없습니다: \(store.root.path). 드라이브를 연결하거나 저장 위치를 바꿔 주세요."
    }

    /// 모델 파일을 새 폴더로 옮기고 앞으로 그곳에 내려받습니다. 실패하거나 취소하면 지금 위치를 그대로 씁니다.
    func moveModels(to folder: URL) async throws {
        guard moving == nil else { throw VideoLingoError.modelUnavailable("이미 모델을 옮기는 중입니다.") }
        guard downloads.isEmpty else { throw VideoLingoError.modelUnavailable("모델을 내려받는 중에는 옮길 수 없습니다. 끝난 뒤 다시 해 주세요.") }
        if let missingFolder { throw VideoLingoError.modelUnavailable(missingFolder) }
        let from = store.root, standard = standardRoot
        let returning = folder.standardizedFileURL.path == standard.standardizedFileURL.path
        // 기본 위치로 돌아올 때는 그 자리에 둔 연결을 먼저 거둡니다.
        let unlinked = returning && ModelFolderMove.isLink(standard)
        if unlinked { try FileManager.default.removeItem(at: standard) }
        moving = .init(progress: 0, phase: "옮기는 중")
        lastError = nil
        do {
            if let problem = ModelFolderMove.problem(from: from, to: folder) { throw VideoLingoError.modelUnavailable(problem) }
            for role in ManagedRuntimeRole.allCases where processes[role] != nil { await stop(role) }
            let items = ModelFolderMove.items(in: from)
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                var last = Date.distantPast
                try ModelFolderMove.copy(items, from: from, to: folder, progress: { value in
                    guard Date().timeIntervalSince(last) > 0.2 else { return }
                    last = Date()
                    Task { @MainActor in if self?.moving != nil { self?.moving = .init(progress: value, phase: "옮기고 확인하는 중") } }
                }, cancelled: { Task.isCancelled })
            }
            moveTask = task
            try await task.value
            // 여기부터는 새 위치가 진짜입니다.
            store = ManagedRuntimeModelStore(root: returning ? standard : folder)
            if returning { defaults.removeObject(forKey: Self.folderKey) } else { defaults.set(folder.path, forKey: Self.folderKey) }
            await Task.detached(priority: .utility) {
                ModelFolderMove.removeOriginals(items, from: from, copiedTo: folder)
                if !returning { ModelFolderMove.link(standard, to: folder) }
            }.value
            moveTask = nil
            moving = nil
            refreshInstalled()
        } catch {
            if unlinked, !ModelFolderMove.isLink(standard) { ModelFolderMove.link(standard, to: from) }
            moveTask = nil
            moving = nil
            refreshInstalled()
            throw error
        }
    }

    func cancelMove() { moveTask?.cancel() }

    func setEditingContext(_ size: Int) async throws {
        guard Self.contextOptions.contains(size), size != editingContext else { return }
        editingContext = size
        defaults.set(size, forKey: Self.contextKey)
        if processes[.editing] != nil { try await restart(.editing) }
    }

    func refreshInstalled() {
        applyInstalled(Set(allModels.filter { store.installed($0) }.map(\.id)))
    }

    private func scanInstalledInBackground() {
        let models = allModels, store = store, revision = installedRevision
        installedScan = Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) {
                Set(models.filter { store.installed($0) }.map(\.id))
            }.value
            // 그 사이 다시 확인했으면(다운로드·폴더 이동 등) 그 결과가 더 새것입니다.
            guard let self, installedRevision == revision else { return }
            applyInstalled(found)
        }
    }

    private func applyInstalled(_ found: Set<String>) {
        installedRevision += 1
        installed = found
        defaults.set(found.sorted(), forKey: Self.installedKey)
        if !installed.contains(selectedEditing), let fallback = selected(.editing) {
            selectedEditing = fallback.id
            defaults.set(fallback.id, forKey: Self.editingKey)
        }
    }

    func executableURL(for role: ManagedRuntimeRole) -> URL? {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let candidates: [URL] = [
            (Bundle.main.resourceURL ?? URL(fileURLWithPath: ".")).appendingPathComponent("ManagedRuntime/\(role.executable)"),
            appSupport.appendingPathComponent("VideoLingo/ManagedRuntime/\(role.executable)"),
            URL(fileURLWithPath: "/Applications/VAutoLang.app/Contents/Resources/ManagedRuntime/\(role.executable)"),
            URL(fileURLWithPath: "/Applications/SpikDoum.app/Contents/Resources/ManagedRuntime/\(role.executable)")
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func hasRuntimeExecutable(for role: ManagedRuntimeRole) -> Bool {
        executableURL(for: role) != nil
    }

    @discardableResult
    func importCustomModel(from sourceURL: URL, role: ManagedRuntimeRole) async throws -> ManagedRuntimeModel {
        let role = role.catalogRole
        let ext = sourceURL.pathExtension.lowercased()
        let required = role.customFileExtension
        guard ext == required else {
            throw VideoLingoError.modelUnavailable("\(role.title) 모델은 .\(required) 파일만 추가할 수 있습니다.")
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw VideoLingoError.modelUnavailable("비어 있는 모델 파일은 추가할 수 없습니다.")
        }

        guard moving == nil else { throw VideoLingoError.modelUnavailable("모델 폴더를 옮기는 중입니다. 끝난 뒤 추가해 주세요.") }
        if let missingFolder { throw VideoLingoError.modelUnavailable(missingFolder) }
        let customFolder = store.root.appendingPathComponent("custom", isDirectory: true)
        try FileManager.default.createDirectory(at: customFolder, withIntermediateDirectories: true)
        let sanitizedBase = sourceURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        let uniqueFilename = "\(sanitizedBase.isEmpty ? "model" : sanitizedBase)-\(UUID().uuidString.prefix(6)).\(required)"
        let destination = customFolder.appendingPathComponent(uniqueFilename)
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.copyItem(at: sourceURL, to: destination)
        }.value

        let entry = CustomManagedRuntimeModel(
            id: "custom-\(role.rawValue)-\(UUID().uuidString.prefix(8).lowercased())",
            name: sourceURL.deletingPathExtension().lastPathComponent,
            role: role,
            filename: uniqueFilename,
            bytes: size
        )
        customModels.append(entry)
        saveCustomModels()
        refreshInstalled()
        return entry.asManagedModel
    }

    private func saveCustomModels() {
        if let data = try? JSONEncoder().encode(customModels) {
            defaults.set(data, forKey: Self.customModelsKey)
        }
    }

    func select(_ model: ManagedRuntimeModel, for target: ManagedRuntimeRole? = nil) async {
        let role = target ?? model.role
        guard role.catalogRole == model.role else { return }
        guard installed.contains(model.id) else {
            lastError = "모델을 먼저 다운로드해주세요."
            return
        }
        if selected(role)?.id != model.id { await stop(role) }
        if role == .editing {
            selectedEditing = model.id
            defaults.set(model.id, forKey: Self.editingKey)
        } else if role == .stt {
            selectedSTT = model.id
            defaults.set(model.id, forKey: Self.selectedSTTKey)
        } else {
            selectedTranslation = model.id
            defaults.set(model.id, forKey: Self.selectedTranslationKey)
        }
    }

    func addHubModel(_ file: HubGGUF) async throws {
        guard file.isValid else {
            throw VideoLingoError.modelUnavailable("검증할 수 없는 모델 파일입니다.")
        }
        let model: ManagedRuntimeModel
        if let existing = models(for: .editing).first(where: { $0.sha256 == file.sha256 }) {
            model = existing
        } else {
            hubFiles.insert(file, at: 0)
            saveHubFiles()
            model = file.model
        }
        try await download(model)
    }

    private func saveHubFiles() {
        if let data = try? JSONEncoder().encode(hubFiles) {
            defaults.set(data, forKey: Self.hubKey)
        }
    }

    func download(_ model: ManagedRuntimeModel) async throws {
        guard downloads[model.id] == nil else {
            throw VideoLingoError.modelUnavailable("이미 다운로드 중입니다.")
        }
        if store.installed(model) {
            refreshInstalled()
            return
        }
        guard moving == nil else { throw VideoLingoError.modelUnavailable("모델 폴더를 옮기는 중입니다. 끝난 뒤 내려받아 주세요.") }
        if let missingFolder {
            lastError = missingFolder
            throw VideoLingoError.modelUnavailable(missingFolder)
        }
        lastError = nil
        transfers[model.id] = ManagedRuntimeTransfer()
        let folder = store
        let download = ManagedRuntimeModelDownload(model: model, store: folder)
        downloads[model.id] = download
        if await Task.detached(priority: .userInitiated, operation: { folder.lacksSpace(for: model) }).value {
            downloads[model.id] = nil
            transfers[model.id] = nil
            let error = VideoLingoError.modelUnavailable("모델 폴더의 저장 공간이 부족합니다. 모델 크기는 \(model.sizeLabel)입니다.")
            lastError = error.localizedDescription
            throw error
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            download.progress = { [weak self] value, verifying in
                Task { @MainActor in
                    guard let self, self.downloads[model.id] != nil else { return }
                    self.transfers[model.id] = ManagedRuntimeTransfer(
                        progress: value,
                        phase: verifying ? "SHA-256 검증 중" : "다운로드 중"
                    )
                }
            }
            download.completion = { [weak self] result in
                Task { @MainActor in
                    self?.downloads[model.id] = nil
                    self?.transfers[model.id] = nil
                    self?.refreshInstalled()
                    if case .failure(let error) = result,
                       !(error is CancellationError),
                       (error as? URLError)?.code != .cancelled {
                        self?.lastError = error.localizedDescription
                    }
                    continuation.resume(with: result)
                }
            }
            download.start()
        }
    }

    func cancelDownload(_ id: String) {
        downloads[id]?.cancel()
    }

    func remove(_ model: ManagedRuntimeModel) async {
        guard downloads[model.id] == nil, moving == nil else { return }
        for role in ManagedRuntimeRole.allCases where selected(role)?.id == model.id {
            await stop(role)
        }
        do {
            try store.remove(model)
            if model.isCustom || model.remotePath != nil {
                if model.isCustom {
                    customModels.removeAll { $0.id == model.id }
                    saveCustomModels()
                } else {
                    hubFiles.removeAll { $0.id == model.id }
                    saveHubFiles()
                }
                if model.role == .stt && selectedSTT == model.id {
                    selectedSTT = "whisper-large-v3-turbo-q5"
                    defaults.set(selectedSTT, forKey: Self.selectedSTTKey)
                } else if model.role == .translation && selectedTranslation == model.id {
                    selectedTranslation = "gemma3-4b-q4"
                    defaults.set(selectedTranslation, forKey: Self.selectedTranslationKey)
                }
            }
            refreshInstalled()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func ensureReady(_ role: ManagedRuntimeRole) async throws {
        if let starting = starts[role] {
            return try await starting.value
        }
        if let process = processes[role], process.isRunning {
            guard servers[role]?.phase == .ready else {
                throw VideoLingoError.modelUnavailable("\(role.title) 서버가 아직 준비되지 않았습니다. 모델·서버 관리에서 상태를 확인해주세요.")
            }
            return
        }
        guard servers[role]?.phase != .stopping else {
            throw VideoLingoError.modelUnavailable("서버를 중지 중입니다. 잠시 후 다시 시도해주세요.")
        }
        let id = UUID()
        startIDs[role] = id
        let task = Task {
            await installedScan?.value
            try await self.launch(role)
        }
        starts[role] = task
        defer {
            if startIDs[role] == id {
                starts[role] = nil
                startIDs[role] = nil
            }
        }
        try await task.value
    }

    /// 자체 서버를 쓰는 작업이면 서버를 켜고, 지금의 주소와 키를 작업에 넣습니다. 앱을 다시 켜면 키가 바뀝니다.
    func prepare(_ options: inout ProcessingOptions, onStart: (String) -> Void) async throws {
        if options.effectiveSTTEngine == .managedWhisper {
            if servers[.stt]?.phase != .ready { onStart(String(localized: "이 Mac의 받아쓰기 서버를 켜는 중…")) }
            try await ensureReady(.stt)
            options.managedSTTURL = ManagedRuntimeRole.stt.baseURL.absoluteString
            options.managedSTTAPIKey = authorization(for: .stt)
        }
        // 받아쓰기만 하는 작업은 번역 언어가 비어 있어 번역 서버가 필요 없습니다.
        if options.effectiveTranslationEngine == .managedLlama, !options.targetLanguages.isEmpty {
            if servers[.translation]?.phase != .ready { onStart(String(localized: "이 Mac의 번역 서버를 켜는 중…")) }
            try await ensureReady(.translation)
            options.managedTranslationURL = ManagedRuntimeRole.translation.baseURL.appendingPathComponent("v1/chat/completions").absoluteString
            options.managedTranslationAPIKey = authorization(for: .translation)
        }
    }

    func authorization(for role: ManagedRuntimeRole) -> String {
        keys[role] ?? ""
    }

    private func launch(_ role: ManagedRuntimeRole, optimized: Bool = true) async throws {
        guard moving == nil else { throw VideoLingoError.modelUnavailable("모델 폴더를 옮기는 중입니다. 끝난 뒤 다시 시도해 주세요.") }
        if let missingFolder { throw VideoLingoError.modelUnavailable(missingFolder) }
        guard let model = selected(role), store.installed(model) else {
            throw VideoLingoError.modelUnavailable("자체 모델·서버 관리에서 \(role.title) 모델을 먼저 다운로드하고 적용해주세요.")
        }
        guard let executable = executableURL(for: role) else {
            throw VideoLingoError.modelUnavailable("\(role.executable) 실행 파일을 찾지 못했습니다. ./scripts/build_managed_runtimes.sh를 실행해 런타임을 준비하세요.")
        }
        if !Self.portAvailable(role.standardPort) {
            await Self.reclaimOrphanProcess(for: role)
        }
        // 다른 앱의 서버가 기본 포트를 쓰고 있으면 끄지 않고 옆 포트에 띄웁니다.
        guard let port = role.candidatePorts.first(where: Self.portAvailable) else {
            throw VideoLingoError.modelUnavailable("로컬 포트 \(role.standardPort)와 예비 포트가 모두 사용 중입니다. 다른 VAutoLang을 종료한 뒤 다시 시도해 주세요.")
        }
        role.usePort(port)
        let file = store.file(model)
        let alwaysThinks = role == .stt ? false : await Task.detached(priority: .userInitiated) {
            GGUFHeader.alwaysThinks(GGUFHeader.architecture(of: file))
        }.value
        try Task.checkCancellation()
        let generation = UUID()
        generations[role] = generation
        var status = ManagedRuntimeServerStatus()
        status.phase = .starting
        status.optimizedMemory = role != .stt && optimized
        servers[role] = status

        let process = Process()
        process.executableURL = executable
        process.arguments = Self.arguments(role: role, model: file, editingContext: editingContext, optimized: optimized, alwaysThinks: alwaysThinks)
        let key = UUID().uuidString + UUID().uuidString
        keys[role] = key

        var environment = ProcessInfo.processInfo.environment
        let parentPID = String(ProcessInfo.processInfo.processIdentifier)
        environment["VIDEOLINGO_PARENT_PID"] = parentPID
        environment["VIDEOLINGO_API_KEY"] = key
        environment["SPIKDOUM_PARENT_PID"] = parentPID
        environment["SPIKDOUM_API_KEY"] = key
        environment["LLAMA_API_KEY"] = key
        process.environment = environment

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor in
                guard let self, self.generations[role] == generation else { return }
                self.logs[role] = String(((self.logs[role] ?? "") + text).suffix(24_000))
            }
        }
        process.terminationHandler = { [weak self] terminated in
            Task { @MainActor in
                guard let self, self.generations[role] == generation else { return }
                self.processes[role] = nil
                var updated = self.servers[role] ?? ManagedRuntimeServerStatus()
                updated.phase = .failed
                updated.error = "서버 종료 · 코드 \(terminated.terminationStatus)"
                updated.pid = nil
                self.servers[role] = updated
            }
        }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        processes[role] = process
        status.pid = process.processIdentifier
        status.startedAt = Date()
        servers[role] = status

        do {
            // 외장 드라이브에서 큰 모델을 읽으면 오래 걸립니다. 초당 15MB로 읽어도 끝날 만큼 기다립니다(15.7GB는 약 17분).
            let attempts = usesStandardFolder ? (role == .stt ? 120 : 360) : max(600, Int(model.bytes / 7_500_000))
            for _ in 0..<attempts {
                try Task.checkCancellation()
                guard generations[role] == generation, process.isRunning else {
                    throw VideoLingoError.modelUnavailable("\(role.title) 서버가 시작 중 종료되었습니다. 로그를 확인해주세요.")
                }
                if await Self.healthy(role) {
                    guard generations[role] == generation, process.isRunning else { throw CancellationError() }
                    servers[role]?.phase = .ready
                    servers[role]?.error = nil
                    return
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw VideoLingoError.modelUnavailable("\(role.title) 모델 로딩 시간이 초과되었습니다. 로그를 확인하고 재시작해주세요.")
        } catch {
            // Older runtimes and some GGUF architectures reject quantized KV buffers.
            // Never retry a cancellation, timeout, or a process killed by the OS.
            if status.optimizedMemory, generations[role] == generation, !Task.isCancelled,
               !process.isRunning, process.terminationReason == .exit, process.terminationStatus != 0 {
                logs[role, default: ""] += "\n메모리 절약 설정으로 시작 실패 · 기본 설정으로 한 번 재시도합니다.\n"
                return try await launch(role, optimized: false)
            }
            var error = error
            if !(error is CancellationError), GGUFHeader.engineLacksModel(log: logs[role] ?? "") {
                error = VideoLingoError.modelUnavailable("이 Mac의 실행 엔진(llama-server)이 오래되어 \(model.name) 모델을 열지 못합니다. scripts/build_managed_runtimes.sh로 엔진을 업데이트하거나 다른 모델을 고르세요.")
            }
            if generations[role] == generation {
                await stop(role)
                servers[role]?.phase = .failed
                servers[role]?.error = error.localizedDescription
            }
            throw error
        }
    }

    nonisolated static func arguments(role: ManagedRuntimeRole, model: URL, editingContext: Int = 8192,
                                      optimized: Bool = true, alwaysThinks: Bool = false) -> [String] {
        let common = ["-m", model.path, "--host", "127.0.0.1", "--port", String(role.port)]
        if role == .stt { return common + ["-l", "auto", "-t", "4"] }
        let base = common + ["-c", role == .editing ? String(editingContext) : "4096",
                             "-ngl", "99", "-t", "4", "--parallel", "1"]
            // 생각을 끌 수 없는 모델은 가장 짧게 줄입니다. 한도 0은 새 엔진에서만 듣고 예전 엔진은 무시합니다.
            + (alwaysThinks ? ["--reasoning-effort", "low", "--reasoning-budget", "0"] : ["--reasoning", "off"])
        guard optimized else { return base }
        // Keep the advertised context intact. Bound prompt history separately from the live KV cache.
        return base + ["-b", "512", "-ub", "128", "--cache-ram", "128",
                       "-fa", "on", "-ctk", "q8_0", "-ctv", "q8_0", "--sleep-idle-seconds", "300"]
    }

    func stop(_ role: ManagedRuntimeRole) async {
        if servers[role]?.phase == .stopping { return }
        servers[role]?.phase = .stopping
        starts[role]?.cancel()
        startIDs[role] = nil
        generations[role] = UUID()
        let process = processes.removeValue(forKey: role)
        if let process, process.isRunning {
            process.terminate()
            for _ in 0..<30 {
                if !process.isRunning { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
        }
        starts[role] = nil
        cpuSamples[role] = nil
        servers[role] = ManagedRuntimeServerStatus()
    }

    func restart(_ role: ManagedRuntimeRole) async throws {
        await stop(role)
        try await ensureReady(role)
    }

    func shutdown() {
        monitor?.cancel()
        for download in downloads.values { download.cancel() }
        for role in ManagedRuntimeRole.allCases {
            starts[role]?.cancel()
            generations[role] = UUID()
            if let process = processes[role], process.isRunning {
                process.terminate()
            }
        }
        processes = [:]
    }

    private func poll() async {
        for role in ManagedRuntimeRole.allCases {
            guard let process = processes[role], process.isRunning else { continue }
            let pid = process.processIdentifier
            let generation = generations[role]
            let now = Date()
            let metrics = Self.processMetrics(pid)
            let isHealthy = await Self.healthy(role)
            guard generations[role] == generation, processes[role]?.processIdentifier == pid else { continue }
            if let metrics {
                var cpuPercent = servers[role]?.cpu ?? 0
                if let previous = cpuSamples[role], previous.pid == pid {
                    let elapsed = now.timeIntervalSince(previous.at)
                    if elapsed > 0.05 {
                        cpuPercent = max(0, (metrics.cpuNS - previous.cpuNS) / (elapsed * 1_000_000_000) * 100)
                    }
                }
                cpuSamples[role] = (pid, metrics.cpuNS, now)
                servers[role]?.cpu = cpuPercent
                servers[role]?.memoryMB = metrics.memoryMB
            }
            if servers[role]?.phase != .starting {
                servers[role]?.phase = isHealthy ? .ready : .unresponsive
            }
        }
    }

    nonisolated private static func processMetrics(_ pid: Int32) -> (cpuNS: Double, memoryMB: Double)? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let scale = timebase.denom == 0 ? 1.0 : Double(timebase.numer) / Double(timebase.denom)
        let cpuNS = Double(info.pti_total_user &+ info.pti_total_system) * scale
        let memoryMB = Double(info.pti_resident_size) / (1024 * 1024)
        return (cpuNS, memoryMB)
    }

    nonisolated private static func healthy(_ role: ManagedRuntimeRole) async -> Bool {
        var request = URLRequest(url: role.baseURL.appendingPathComponent("health"))
        request.timeoutInterval = 1
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// 이전 앱 인스턴스가 비정상 종료되며 남아 포트를 점유한 자체 런타임(llama-server / whisper-server) 고아 프로세스를 정리합니다.
    /// 비정상 종료한 앱이 남긴 서버만 정리합니다. 주인 앱이 살아 있는 서버는 건드리지 않습니다.
    nonisolated private static func reclaimOrphanProcess(for role: ManagedRuntimeRole) async {
        func orphans() -> [pid_t] {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/ps")
            task.arguments = ["-ax", "-ww", "-o", "pid=,ppid=,command="]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            guard (try? task.run()) != nil else { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return role.orphans(in: String(decoding: data, as: UTF8.self))
        }
        for (signal, tries) in [(SIGTERM, 15), (SIGKILL, 10)] {
            // 그 사이 번호가 다른 프로세스에 넘어갔을 수 있으므로 보내기 직전에 다시 봅니다.
            let found = orphans()
            guard !found.isEmpty else { return }
            for pid in found { kill(pid, signal) }
            for _ in 0..<tries {
                if portAvailable(role.standardPort) { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    nonisolated private static func portAvailable(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
}
