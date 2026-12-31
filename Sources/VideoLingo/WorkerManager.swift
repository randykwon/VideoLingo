import Foundation
import Observation
import Synchronization
import VideoLingoCore

/// 관리 화면에 한 줄로 보이는 컴퓨터입니다. 연결된 관리 프로그램과 그 컴퓨터의 번역 서버를 묶습니다.
struct ManagedWorker: Identifiable, Equatable {
    var node: PairedWorkerNode?
    var servers: [RemoteWorkerConfiguration]
    var address: String

    var id: String { node?.id.uuidString ?? address }
    var name: String { node?.name ?? servers.first?.displayName ?? address }
}

/// 분산 워커의 상태를 살피고, 모델 설치·삭제와 다시 시작, 버전 바꾸기를 맡습니다.
///
/// 모델은 번역 서버의 관리 API로 다뤄 Windows도 똑같이 됩니다. 다시 시작과 컴퓨터 상태는 관리 프로그램이 있는 Mac·Linux만 됩니다.
@MainActor
@Observable
final class WorkerManager {
    static let shared = WorkerManager()

    struct ServerState: Equatable {
        var report: STTServerReport?
        var models: [STTServerModelEntry] = []
        var downloads: [STTServerDownload] = []
        var errors: [STTServerErrorEntry] = []
        var problem: String?
    }

    enum Activity: Equatable {
        case working(String)
        case failed(String)
    }

    enum Agent: Equatable {
        case checking, offline
        /// 켜져 있지만 관리 기능이 없는 예전 버전입니다.
        case outdated
        case ready(WorkerMachineReport)

        var report: WorkerMachineReport? { if case let .ready(report) = self { report } else { nil } }
    }

    private struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private(set) var agents: [UUID: Agent] = [:]
    private(set) var servers: [UUID: ServerState] = [:]
    private(set) var activities: [String: Activity] = [:]
    private(set) var history: [String: WorkerHistory] = [:]
    private(set) var events: [WorkerEvent] = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var monitor: Task<Void, Never>?
    /// 관리 화면이 열려 있는 동안에는 자주 확인합니다.
    @ObservationIgnored var isWatched = false
    @ObservationIgnored var pollInterval: Duration = .seconds(2)
    private var deploy: WorkerDeployServer { .shared }
    private var pool: RemoteWorkerPool { .shared }

    private let eventsURL = URL.applicationSupportDirectory.appending(path: "VideoLingo/WorkerDeploy/worker-events.json")

    private init() {
        if let data = try? Data(contentsOf: eventsURL) { events = (try? JSONDecoder().decode([WorkerEvent].self, from: data)) ?? [] }
    }

    var workers: [ManagedWorker] {
        var rest = pool.workers
        var out: [ManagedWorker] = deploy.pairedWorkers.map { node in
            let own = rest.filter { $0.baseURL.host() == node.address }
            rest.removeAll { $0.baseURL.host() == node.address }
            return ManagedWorker(node: node, servers: own, address: node.address)
        }
        for server in rest {
            let host = server.baseURL.host() ?? server.baseURL.absoluteString
            if let index = out.firstIndex(where: { $0.node == nil && $0.address == host }) { out[index].servers.append(server) }
            else { out.append(ManagedWorker(node: nil, servers: [server], address: host)) }
        }
        return out
    }

    func isOnline(_ worker: ManagedWorker) -> Bool? { history[worker.id]?.samples.last?.online }

    func activity(_ worker: ManagedWorker) -> Activity? {
        let setup = worker.node.flatMap { TranslationServerSetup.shared.states[$0.id] }
        if case .working(let text) = setup { return .working(text) }
        if let own = activities[worker.id] { return own }
        if case .failed(let text) = setup { return .failed(text) }
        return nil
    }

    func isWorking(_ worker: ManagedWorker) -> Bool { if case .working = activity(worker) { true } else { false } }

    func dismiss(_ worker: ManagedWorker) {
        if case .failed = activities[worker.id] { activities[worker.id] = nil }
        if let node = worker.node { TranslationServerSetup.shared.dismiss(node) }
    }

    func activeJobs(_ worker: ManagedWorker) -> Int {
        worker.servers.reduce(worker.node?.activeJobs ?? 0) {
            $0 + max(servers[$1.id]?.report?.activeJobs ?? 0, pool.activeLeaseCount(for: $1.id))
        }
    }

    func problems(_ worker: ManagedWorker) -> [String] {
        let machine = worker.node.flatMap { agents[$0.id]?.report }
        return WorkerManagementRules.problems(machine: machine, server: worker.servers.lazy.compactMap { self.servers[$0.id]?.report }.first)
    }

    // MARK: - 살펴보기

    /// 앱이 켜져 있는 동안 1분마다, 관리 화면이 열려 있으면 5초마다 확인합니다.
    func startMonitoring() {
        guard monitor == nil else { return }
        monitor = Task {
            var last = Date.distantPast
            while !Task.isCancelled {
                if isWatched || Date.now.timeIntervalSince(last) >= 60 {
                    last = .now
                    await refreshAll()
                }
                try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
            }
        }
    }

    func refreshAll() async {
        let targets = workers
        await withTaskGroup(of: Void.self) { group in
            for worker in targets { group.addTask { await self.refresh(worker) } }
        }
        let known = Set(workers.map(\.id)), nodes = Set(deploy.pairedWorkers.map(\.id)), registered = Set(pool.workers.map(\.id))
        history = history.filter { known.contains($0.key) }
        agents = agents.filter { nodes.contains($0.key) }
        servers = servers.filter { registered.contains($0.key) }
    }

    /// `detail`이면 모델 목록과 최근 오류까지 받습니다.
    func refresh(_ worker: ManagedWorker, detail: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            if let node = worker.node, node.platform != .windowsX64 { group.addTask { await self.refreshAgent(node) } }
            for server in worker.servers { group.addTask { await self.refreshServer(server.id, detail: detail) } }
        }
        guard workers.contains(where: { $0.id == worker.id }) else { return }
        let agent = worker.node.flatMap { agents[$0.id] }
        let agentUp: Bool = switch agent { case .ready, .outdated: true; default: false }
        let online = agentUp || worker.servers.contains { servers[$0.id]?.report != nil }
        let changed = history[worker.id, default: .init()].add(.init(
            online: online, cpu: agent?.report.map { min(1, $0.cpuLoad) }, memory: agent?.report?.memoryFraction, jobs: activeJobs(worker)))
        if changed { log(worker, online ? .connected : .disconnected, online ? String(localized: "다시 연결됨") : String(localized: "연결 끊김")) }
    }

    private func refreshAgent(_ node: PairedWorkerNode) async {
        let now: Agent
        do {
            let (data, status) = try await send("GET", node.adminBaseURL + "/v1/admin/machine", token: node.workerToken, timeout: 8)
            now = switch status {
            case 200: .ready(try JSONDecoder().decode(WorkerMachineReport.self, from: data))
            case 404: .outdated
            default: .offline
            }
        } catch { now = .offline }
        agents[node.id] = now
    }

    private func refreshServer(_ id: UUID, detail: Bool) async {
        guard let server = pool.authorized(id) else { return }
        var state = servers[id] ?? .init()
        do {
            state.report = try await get(STTServerReport.self, "/v1/system", server)
        } catch {
            state.report = nil
            state.problem = error.localizedDescription
            servers[id] = state
            return
        }
        do {
            state.problem = nil
            if detail || state.models.isEmpty { state.models = try await get(STTServerModelList.self, "/v1/models", server).data }
            if detail || state.downloads.contains(where: \.isActive) {
                struct Jobs: Decodable { var jobs: [STTServerDownload] }
                state.downloads = try await get(Jobs.self, "/v1/models/downloads", server).jobs
            }
            if detail {
                struct Errors: Decodable { var errors: [STTServerErrorEntry] }
                state.errors = (try? await get(Errors.self, "/v1/admin/errors", server).errors) ?? []
            }
        } catch {
            state.problem = error.localizedDescription
        }
        servers[id] = state
    }

    // MARK: - 모델

    /// 모델을 내려받아 설치하고, `use`면 다 받은 뒤 그 모델을 기본으로 바꿉니다.
    func deployModel(_ model: STTServerModelEntry, to serverID: UUID, on worker: ManagedWorker, use: Bool) {
        run(worker, String(localized: "\(model.title) 설치 준비 중")) { [self] in
            struct Reply: Decodable { var job: STTServerDownload }
            var job = try decode(Reply.self, await request("POST", "/v1/models/download", serverID, body: ["model": model.id])).job
            var misses = 0
            while job.isActive {
                let amount = job.totalGb.map { "\((job.downloadedGb ?? 0).formatted(.number.precision(.fractionLength(1))))/\($0.formatted(.number.precision(.fractionLength(1))))GB" } ?? ""
                activities[worker.id] = .working(String(localized: "\(model.title) 내려받는 중 \(amount)"))
                do {
                    try await Task.sleep(for: pollInterval)
                    job = try decode(STTServerDownload.self, await request("GET", "/v1/models/downloads/\(job.jobId)", serverID))
                    misses = 0
                } catch {
                    if Task.isCancelled {
                        let id = job.jobId
                        Task { _ = try? await request("POST", "/v1/models/downloads/\(id)/cancel", serverID) }
                        throw CancellationError()
                    }
                    misses += 1
                    if misses >= 15 { throw Failure(String(localized: "내려받는 동안 연결이 끊겼습니다: \(error.localizedDescription)")) }
                }
            }
            if job.state == "cancelled" { return }
            guard job.state == "completed" else { throw Failure(job.error ?? String(localized: "모델을 받지 못했습니다")) }
            log(worker, .action, String(localized: "\(model.title) 설치함"))
            if use {
                if !model.isSTT { try await leaveQwen4(serverID, worker) }
                try await setDefault(model, on: serverID, worker)
            }
            await refresh(worker, detail: true)
        }
    }

    func cancelDownload(_ job: STTServerDownload, on serverID: UUID, _ worker: ManagedWorker) async {
        _ = try? await request("POST", "/v1/models/downloads/\(job.jobId)/cancel", serverID)
        await refresh(worker, detail: true)
    }

    /// 새 작업부터 이 모델을 씁니다. 서버를 다시 켜도 유지됩니다.
    func useModel(_ model: STTServerModelEntry, on serverID: UUID, _ worker: ManagedWorker) {
        run(worker, String(localized: "\(model.title)(으)로 바꾸는 중")) { [self] in
            if !model.isSTT { try await leaveQwen4(serverID, worker) }
            try await setDefault(model, on: serverID, worker)
            await refresh(worker, detail: true)
        }
    }

    // MARK: 중앙 모델 보내기

    /// 이 Mac에 받아 둔 번역 모델입니다. 외장 디스크를 읽을 수 있어 화면을 막지 않게 따로 찾습니다.
    func centralModels() async -> [CentralModel] {
        let runtime = ManagedRuntimeManager.shared
        let store = runtime.store, ggufs = runtime.models(for: .translation)
        let folder = (try? AppPaths().models)?.appending(path: "models", directoryHint: .isDirectory)
        return await Task.detached(priority: .userInitiated) {
            ggufs.filter(store.installed).compactMap { CentralModel.gguf(name: $0.name, at: store.file($0), repository: $0.repository) } + (folder.map(CentralModel.mlxModels(in:)) ?? [])
        }.value.sorted { $0.bytes < $1.bytes }
    }

    /// 이 Mac의 모델을 보내 설치합니다. `use`면 시험 번역을 해 보고 잘 될 때만 기본 모델로 바꿉니다.
    func sendModel(_ model: CentralModel, to serverID: UUID, on worker: ManagedWorker, use: Bool) {
        run(worker, String(localized: "\(model.name) 보낼 준비를 하는 중")) { [self] in
            try await prepareEngine(for: model, serverID, worker)
            let known = servers[serverID]?.models ?? []
            // 서버의 기본 목록에 같은 이름이 있으면 그 이름으로는 등록할 수 없습니다.
            let id = known.contains { $0.id == model.remoteID && !$0.isFromCentral } ? "mac-" + model.remoteID : model.remoteID
            if !known.contains(where: { $0.id == id && $0.installed }) {
                guard let server = pool.authorized(serverID) else { throw Failure(String(localized: "서버가 목록에서 지워졌습니다")) }
                let sender = CentralModelSender(base: server.baseURL, token: server.usesAuthentication ? server.authenticationToken : "")
                let key = worker.id, name = model.name, began = ContinuousClock.now
                let first = Mutex<Int64?>(nil)
                try await sender.send(model, id: id) { sent, total in
                    let start = first.withLock { value in value = value ?? sent; return value ?? sent }
                    let seconds = Double((ContinuousClock.now - began).components.seconds)
                    let speed = seconds >= 3 ? Double(sent - start) / seconds : 0
                    await self.showSending(name, sent, total, speed, on: key)
                }
                log(worker, .action, String(localized: "이 Mac의 \(model.name)을(를) 보냄"))
            }
            await refresh(worker, detail: true)
            guard use else { return }
            guard let entry = servers[serverID]?.models.first(where: { $0.id == id }) else { throw Failure(String(localized: "보낸 모델을 서버에서 찾지 못했습니다")) }
            try await tryOut(entry, serverID, worker)
            try await leaveQwen4(serverID, worker)
            try await setDefault(entry, on: serverID, worker)
            await refresh(worker, detail: true)
        }
    }

    private func showSending(_ name: String, _ sent: Int64, _ total: Int64, _ speed: Double, on key: String) {
        guard tasks[key] != nil else { return }
        let gb = { (bytes: Int64) in (Double(bytes) / 1e9).formatted(.number.precision(.fractionLength(1))) }
        let rate = speed > 0 ? " · " + String(localized: "초당 \(Int64(speed).formatted(.byteCount(style: .file)))") : ""
        activities[key] = .working(String(localized: "\(name) 보내는 중 \(gb(sent))/\(gb(total))GB") + rate)
    }

    /// Mac에 예전에 깐 서버에는 GGUF 엔진이 없어 서버 파일을 한 번 새로 깝니다.
    private func prepareEngine(for model: CentralModel, _ serverID: UUID, _ worker: ManagedWorker) async throws {
        await refresh(worker, detail: true)
        func fit() -> CentralModelFit {
            CentralModelFit.of(model, models: servers[serverID]?.models ?? [], platform: worker.node?.platform, ramGB: worker.node?.ramGB ?? 0,
                               serverIsCurrent: serverIsCurrent(worker))
        }
        guard servers[serverID]?.report != nil else { throw Failure(String(localized: "연결할 수 없습니다. 그 컴퓨터가 켜져 있는지 확인하세요.")) }
        switch fit() {
        case .ready, .installed: return
        case .unavailable(let reason): throw Failure(reason)
        case .needsServerUpdate:
            guard let node = worker.node else { throw Failure(String(localized: "배포 센터에 연결된 Mac에만 GGUF 모델을 보낼 수 있습니다")) }
            try await reinstall(node, model: nil, worker)
            await refresh(worker, detail: true)
            guard fit() == .ready else {
                throw Failure(String(localized: "그 컴퓨터에 GGUF 엔진을 설치하지 못했습니다. 인터넷 연결을 확인하고 다시 시도하세요."))
            }
        }
    }

    /// 번역 서버에 음성 합성을 더합니다. 받아쓰기·번역 모델은 그대로 둡니다.
    func installSpeech(_ engine: SpeechEngine, on worker: ManagedWorker) {
        guard let node = worker.node else { return }
        run(worker, String(localized: "\(engine.title)를 설치하는 중")) { [self] in
            try await reinstall(node, model: nil, speech: engine, worker)
            await refresh(worker, detail: true)
            guard worker.servers.contains(where: { servers[$0.id]?.report?.runtime?.tts?.engines.contains(engine) == true }) else {
                throw Failure(String(localized: "설치는 끝났지만 음성 합성이 켜지지 않았습니다. 서버 기록을 확인하세요."))
            }
            log(worker, .action, String(localized: "\(engine.title)를 설치함"))
        }
    }

    /// 번역 서버에 그림 읽는 모델을 더합니다. 받아쓰기·번역 모델은 그대로 둡니다.
    func installVision(_ model: VisionModel, on worker: ManagedWorker) {
        guard let node = worker.node else { return }
        run(worker, String(localized: "\(model.title)를 설치하는 중")) { [self] in
            try await reinstall(node, model: nil, vision: model, worker)
            await refresh(worker, detail: true)
            guard worker.servers.contains(where: { servers[$0.id]?.report?.runtime?.vision?.installed.contains(model) == true }) else {
                throw Failure(String(localized: "설치는 끝났지만 그림 읽기가 켜지지 않았습니다. 서버 기록을 확인하세요."))
            }
            log(worker, .action, String(localized: "\(model.title)를 설치함"))
        }
    }

    /// 번역 서버에 목소리를 구별하는 성문 모델을 더합니다. 나머지 모델은 그대로 둡니다.
    func installVoiceprint(on worker: ManagedWorker) {
        guard let node = worker.node else { return }
        run(worker, String(localized: "성문 모델을 설치하는 중")) { [self] in
            try await reinstall(node, model: nil, voiceprint: true, worker)
            await refresh(worker, detail: true)
            guard worker.servers.contains(where: { servers[$0.id]?.report?.runtime?.voiceprint != nil }) else {
                throw Failure(String(localized: "설치는 끝났지만 성문 모델이 켜지지 않았습니다. 서버 기록을 확인하세요."))
            }
            log(worker, .action, String(localized: "성문 모델을 설치함"))
        }
    }

    /// 서버가 잠깐 꺼지므로 하던 일이 끝나기를 기다렸다가 합니다.
    private func reinstall(_ node: PairedWorkerNode, model: STTServerModel?, speech: SpeechEngine? = nil, vision: VisionModel? = nil, voiceprint: Bool = false, _ worker: ManagedWorker) async throws {
        let ids = worker.servers.map(\.id)
        defer { ids.forEach { pool.setPaused(false, for: $0) } }
        ids.forEach { pool.setPaused(true, for: $0) }
        try await waitUntilIdle(worker)
        activities[worker.id] = .working(String(localized: "서버를 준비하는 중"))
        let setup = TranslationServerSetup.shared
        await setup.install(on: node, model: model, speech: speech, vision: vision, voiceprint: voiceprint)
        if case .failed(let reason) = setup.states[node.id] {
            setup.dismiss(node)
            throw Failure(reason)
        }
        for id in ids { await pool.refresh(id) }
    }

    /// Qwen 4로 도는 서버는 켤 때마다 Qwen 4를 기본으로 삼으므로, 다른 모델을 쓰려면 먼저 되돌립니다.
    private func leaveQwen4(_ serverID: UUID, _ worker: ManagedWorker) async throws {
        guard servers[serverID]?.report?.defaults?.llmModel == STTServerModel.qwen4ID else { return }
        guard let node = worker.node else { throw Failure(String(localized: "배포 센터에 연결된 컴퓨터에서만 Qwen 4를 다른 모델로 바꿀 수 있습니다")) }
        try await reinstall(node, model: .automatic, worker)
    }

    /// 짧은 번역을 시켜 봅니다. 안 되면 쓰던 모델을 그대로 둡니다.
    private func tryOut(_ model: STTServerModelEntry, _ serverID: UUID, _ worker: ManagedWorker) async throws {
        struct Body: Encodable { var text: [String]; var target_lang = "ko"; var model: String }
        struct Reply: Decodable { struct Item: Decodable { var text: String }; var translations: [Item] }
        activities[worker.id] = .working(String(localized: "\(model.title) 시험 번역 중"))
        let reply: Reply
        do {
            reply = try decode(Reply.self, await request("POST", "/v1/translate", serverID,
                body: Body(text: ["The weather is nice today.", "Please call me tomorrow."], model: model.id), timeout: 900))
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Failure(String(localized: "보낸 모델이 그 컴퓨터에서 돌아가지 않아 쓰던 모델을 그대로 둡니다. (\(error.localizedDescription))"))
        }
        guard !reply.translations.isEmpty, reply.translations.allSatisfy({ $0.text.contains { ("가"..."힣").contains($0) } }) else {
            throw Failure(String(localized: "보낸 모델의 시험 번역이 올바르지 않아 쓰던 모델을 그대로 둡니다."))
        }
    }

    private func setDefault(_ model: STTServerModelEntry, on serverID: UUID, _ worker: ManagedWorker) async throws {
        struct Patch: Encodable { var default_stt_model: String?; var default_llm_model: String?; var persist = true }
        let patch = model.isSTT ? Patch(default_stt_model: model.id) : Patch(default_llm_model: model.id)
        _ = try await request("PATCH", "/v1/admin/defaults", serverID, body: patch)
        // 대량 번역이 서버마다 재 둔 속도는 모델 이름으로 나뉘므로 새 이름을 바로 알려 줍니다.
        await pool.refresh(serverID)
        log(worker, .action, String(localized: "기본 모델을 \(model.title)(으)로 바꿈"))
    }

    func removeModel(_ model: STTServerModelEntry, from serverID: UUID, on worker: ManagedWorker) {
        run(worker, String(localized: "\(model.title) 지우는 중")) { [self] in
            if model.id == STTServerModel.qwen4ID {
                // 서버는 이 모델의 목록 정보만 지웁니다. 28.7GB 파일은 관리 프로그램이 지웁니다.
                guard let node = worker.node else { throw Failure(String(localized: "배포 센터에 연결된 컴퓨터에서만 Qwen 4를 지울 수 있습니다")) }
                try await TranslationServerSetup.shared.post("/v1/translation/remove-qwen4", to: node, timeout: 60)
            }
            _ = try await request("DELETE", "/v1/models/\(model.id)", serverID, timeout: 60)
            log(worker, .action, String(localized: "\(model.title) 지움"))
            await refresh(worker, detail: true)
        }
    }

    /// 파일은 두고 메모리만 비웁니다. 다음 작업 때 다시 올립니다.
    func unloadModel(_ model: STTServerModelEntry, on serverID: UUID, _ worker: ManagedWorker) {
        run(worker, String(localized: "메모리에서 내리는 중")) { [self] in
            _ = try await request("DELETE", "/v1/models/\(model.id)/loaded", serverID, timeout: 60)
            await refresh(worker, detail: true)
        }
    }

    // MARK: - 다시 시작

    /// `waits`면 새 작업을 그만 맡기고 하던 일이 끝난 뒤 다시 시작합니다.
    func restartServer(_ worker: ManagedWorker, waits: Bool) {
        guard let node = worker.node else { return }
        run(worker, String(localized: "서버를 다시 시작하는 중")) { [self] in
            let ids = worker.servers.map(\.id)
            defer { ids.forEach { pool.setPaused(false, for: $0) } }
            ids.forEach { pool.setPaused(true, for: $0) }
            if waits { try await waitUntilIdle(worker) }
            activities[worker.id] = .working(String(localized: "서버를 다시 시작하는 중"))
            await TranslationServerSetup.shared.restart(node)
            if case .failed(let reason) = TranslationServerSetup.shared.states[node.id] {
                TranslationServerSetup.shared.dismiss(node)
                throw Failure(reason)
            }
            for id in ids { await pool.refresh(id) }
            log(worker, .action, String(localized: "번역 서버를 다시 시작함"))
            await refresh(worker, detail: true)
        }
    }

    private func waitUntilIdle(_ worker: ManagedWorker) async throws {
        while true {
            await refresh(worker)
            let left = worker.servers.reduce(0) { $0 + max(servers[$1.id]?.report?.activeJobs ?? 0, pool.activeLeaseCount(for: $1.id)) }
            if left == 0 { return }
            activities[worker.id] = .working(String(localized: "작업 \(left)건이 끝나기를 기다리는 중"))
            try await Task.sleep(for: pollInterval)
        }
    }

    /// 업데이트와 영상 분석을 맡는 관리 프로그램만 다시 켭니다. 번역 서버는 그대로 돕니다.
    func restartAgent(_ worker: ManagedWorker) {
        guard let node = worker.node else { return }
        run(worker, String(localized: "관리 프로그램을 다시 시작하는 중")) { [self] in
            struct Body: Encodable { var force = true }
            let asked = Date.now
            let (_, status) = try await send("POST", node.adminBaseURL + "/v1/admin/restart", token: node.workerToken, body: Body(), timeout: 10)
            if status == 404 { throw Failure(String(localized: "그 컴퓨터의 관리 프로그램이 예전 버전입니다. 먼저 업데이트하세요.")) }
            guard status == 202 else { throw Failure(String(localized: "업데이트나 설치가 이미 진행 중입니다. 잠시 뒤 다시 누르세요.")) }
            for _ in 0..<30 {
                try await Task.sleep(for: pollInterval)
                await refreshAgent(node)
                // 부탁한 뒤에 켜진 프로그램이 답해야 다시 시작된 것입니다.
                if let report = agents[node.id]?.report, Date.now.addingTimeInterval(-report.agentSeconds) > asked {
                    log(worker, .action, String(localized: "관리 프로그램을 다시 시작함"))
                    return
                }
            }
            throw Failure(String(localized: "관리 프로그램이 다시 켜지지 않았습니다. 그 컴퓨터를 확인하세요."))
        }
    }

    /// 기다리는 중이거나 내려받는 중인 일을 그만둡니다. 원격에서 이미 시작한 다시 시작은 끝까지 갑니다.
    func cancel(_ worker: ManagedWorker) { tasks[worker.id]?.cancel() }

    /// 취소할 수 있는 일인지입니다.
    func canCancel(_ worker: ManagedWorker) -> Bool {
        if let node = worker.node, case .working = TranslationServerSetup.shared.states[node.id] { return false }
        if case .working = activities[worker.id] { return true }
        return false
    }

    // MARK: - 버전

    /// `release`가 nil이면 고정을 풀고 배포 중인 버전을 따릅니다.
    func pin(_ worker: ManagedWorker, to release: WorkerReleaseManifest?) {
        guard let node = worker.node else { return }
        deploy.pinRelease(release?.id, for: node.id)
        log(worker, .action, release.map { String(localized: "v\($0.releaseVersion)에 고정함") } ?? String(localized: "버전 고정을 해제함"))
    }

    func update(_ worker: ManagedWorker) {
        guard let node = worker.node, let release = deploy.release(for: node) else { return }
        deploy.pushUpdate(to: node.id)
        log(worker, .action, String(localized: "v\(release.releaseVersion) 업데이트를 보냄"))
    }

    /// 새 서버 파일이 있으면 true, 설치된 버전을 모르면 nil입니다.
    func serverNeedsUpdate(_ worker: ManagedWorker) -> Bool? {
        guard let report = worker.node.flatMap({ agents[$0.id]?.report }), report.serverInstalled, !report.serverRevision.isEmpty,
              let package = deploy.sttPackage else { return nil }
        return report.serverRevision != package.revision
    }

    /// 그 컴퓨터의 서버 파일이 이 앱의 것과 같은 것을 확인했으면 true입니다.
    func serverIsCurrent(_ worker: ManagedWorker) -> Bool { serverNeedsUpdate(worker) == false && !deploy.sttPackageIsOutdated }

    func logText(_ name: String, of worker: ManagedWorker) async throws -> String {
        guard let node = worker.node else { return "" }
        let (data, status) = try await send("GET", node.adminBaseURL + "/v1/admin/logs/\(name)", token: node.workerToken, timeout: 15)
        guard status == 200 else { throw Failure(String(localized: "그 컴퓨터의 관리 프로그램이 예전 버전입니다. 먼저 업데이트하세요.")) }
        return (try JSONDecoder().decode([String: String].self, from: data))["text"] ?? ""
    }

    // MARK: - 기록과 통신

    func clearEvents() {
        events = []
        saveEvents()
    }

    private func log(_ worker: ManagedWorker, _ kind: WorkerEvent.Kind, _ text: String) {
        events.insert(.init(machine: worker.name, kind: kind, text: text), at: 0)
        events = Array(events.prefix(WorkerEvent.limit))
        saveEvents()
    }

    private func saveEvents() {
        try? FileManager.default.createDirectory(at: eventsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(events).write(to: eventsURL, options: .atomic)
    }

    private func run(_ worker: ManagedWorker, _ message: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard tasks[worker.id] == nil, !isWorking(worker) else { return }
        dismiss(worker)
        activities[worker.id] = .working(message)
        tasks[worker.id] = Task {
            do {
                try await work()
                activities[worker.id] = nil
            } catch {
                if Task.isCancelled {
                    activities[worker.id] = nil
                } else {
                    activities[worker.id] = .failed(error.localizedDescription)
                    log(worker, .failure, error.localizedDescription)
                }
            }
            tasks[worker.id] = nil
        }
    }

    private func get<T: Decodable>(_ type: T.Type, _ path: String, _ server: RemoteWorkerConfiguration) async throws -> T {
        try decode(type, await request("GET", path, server))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T { try STTServerReport.decoder.decode(type, from: data) }

    private func request(_ method: String, _ path: String, _ serverID: UUID, body: (any Encodable)? = nil, timeout: TimeInterval = 15) async throws -> Data {
        guard let server = pool.authorized(serverID) else { throw Failure(String(localized: "서버가 목록에서 지워졌습니다")) }
        return try await request(method, path, server, body: body, timeout: timeout)
    }

    private func request(_ method: String, _ path: String, _ server: RemoteWorkerConfiguration, body: (any Encodable)? = nil,
                         timeout: TimeInterval = 8) async throws -> Data {
        let base = server.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let (data, status) = try await send(method, base + path, token: server.usesAuthentication ? server.authenticationToken : "", body: body, timeout: timeout)
        guard (200...299).contains(status) else {
            struct Problem: Decodable { struct Detail: Decodable { var message: String }; var error: Detail }
            if status == 401 { throw Failure(String(localized: "API 키가 맞지 않습니다")) }
            if status == 403 { throw Failure(String(localized: "이 API 키에는 관리 권한이 없습니다")) }
            throw Failure((try? JSONDecoder().decode(Problem.self, from: data))?.error.message ?? "HTTP \(status)")
        }
        return data
    }

    private func send(_ method: String, _ address: String, token: String, body: (any Encodable)? = nil, timeout: TimeInterval) async throws -> (Data, Int) {
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? -1)
    }
}
