import Foundation
import Observation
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
        run(worker, String(localized: "\(model.displayName) 설치 준비 중")) { [self] in
            struct Reply: Decodable { var job: STTServerDownload }
            var job = try decode(Reply.self, await request("POST", "/v1/models/download", serverID, body: ["model": model.id])).job
            var misses = 0
            while job.isActive {
                let amount = job.totalGb.map { "\((job.downloadedGb ?? 0).formatted(.number.precision(.fractionLength(1))))/\($0.formatted(.number.precision(.fractionLength(1))))GB" } ?? ""
                activities[worker.id] = .working(String(localized: "\(model.displayName) 내려받는 중 \(amount)"))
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
            log(worker, .action, String(localized: "\(model.displayName) 설치함"))
            if use { try await setDefault(model, on: serverID, worker) }
            await refresh(worker, detail: true)
        }
    }

    func cancelDownload(_ job: STTServerDownload, on serverID: UUID, _ worker: ManagedWorker) async {
        _ = try? await request("POST", "/v1/models/downloads/\(job.jobId)/cancel", serverID)
        await refresh(worker, detail: true)
    }

    /// 새 작업부터 이 모델을 씁니다. 서버를 다시 켜도 유지됩니다.
    func useModel(_ model: STTServerModelEntry, on serverID: UUID, _ worker: ManagedWorker) {
        run(worker, String(localized: "\(model.displayName)(으)로 바꾸는 중")) { [self] in
            try await setDefault(model, on: serverID, worker)
            await refresh(worker, detail: true)
        }
    }

    private func setDefault(_ model: STTServerModelEntry, on serverID: UUID, _ worker: ManagedWorker) async throws {
        struct Patch: Encodable { var default_stt_model: String?; var default_llm_model: String?; var persist = true }
        let patch = model.isSTT ? Patch(default_stt_model: model.id) : Patch(default_llm_model: model.id)
        _ = try await request("PATCH", "/v1/admin/defaults", serverID, body: patch)
        // 대량 번역이 서버마다 재 둔 속도는 모델 이름으로 나뉘므로 새 이름을 바로 알려 줍니다.
        await pool.refresh(serverID)
        log(worker, .action, String(localized: "기본 모델을 \(model.displayName)(으)로 바꿈"))
    }

    func removeModel(_ model: STTServerModelEntry, from serverID: UUID, on worker: ManagedWorker) {
        run(worker, String(localized: "\(model.displayName) 지우는 중")) { [self] in
            if model.id == STTServerModel.qwen4ID {
                // 서버는 이 모델의 목록 정보만 지웁니다. 28.7GB 파일은 관리 프로그램이 지웁니다.
                guard let node = worker.node else { throw Failure(String(localized: "배포 센터에 연결된 컴퓨터에서만 Qwen 4를 지울 수 있습니다")) }
                try await TranslationServerSetup.shared.post("/v1/translation/remove-qwen4", to: node, timeout: 60)
            }
            _ = try await request("DELETE", "/v1/models/\(model.id)", serverID, timeout: 60)
            log(worker, .action, String(localized: "\(model.displayName) 지움"))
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
