import Foundation
import Observation
import Security
import VideoLingoCore

struct RemoteWorkerConfiguration: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var baseURL: URL
    var authenticationToken: String
    var usesAuthentication: Bool
    var isEnabled: Bool
    /// 번역을 맡길지 직접 고른 값입니다. 고르지 않았으면 nil이고, 그래픽카드가 있는 서버에만 맡깁니다.
    var translates: Bool?

    init(id: UUID = UUID(), name: String, baseURL: URL, authenticationToken: String, usesAuthentication: Bool = true, isEnabled: Bool = true) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.authenticationToken = authenticationToken
        self.usesAuthentication = usesAuthentication
        self.isEnabled = isEnabled
    }

    /// 이름을 비워 둔 서버도 알아볼 수 있게 호스트로 대체합니다.
    var displayName: String { name.isEmpty ? (baseURL.host() ?? baseURL.absoluteString) : name }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, authenticationToken, usesAuthentication, isEnabled, translates
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        baseURL = try container.decode(URL.self, forKey: .baseURL)
        authenticationToken = try container.decode(String.self, forKey: .authenticationToken)
        // 기존 설정은 이전과 동일하게 인증을 사용하도록 마이그레이션합니다.
        usesAuthentication = try container.decodeIfPresent(Bool.self, forKey: .usesAuthentication) ?? true
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        translates = try container.decodeIfPresent(Bool.self, forKey: .translates)
    }
}

enum RemoteWorkerConnectionState: Equatable {
    case unchecked
    case checking
    case available(RemoteWorkerStatus)
    case unavailable(String)
}

@MainActor
@Observable
final class RemoteWorkerPool {
    static let shared = RemoteWorkerPool()

    private(set) var workers: [RemoteWorkerConfiguration] = []
    private(set) var states: [UUID: RemoteWorkerConnectionState] = [:]
    private let defaultsKey = "remoteWorkerConfigurations.v1"
    private let credentialStore = RemoteServerCredentialStore()
    private var activeLeases: [Lease: Int] = [:]
    private var cooldownUntil: [UUID: Date] = [:]
    private(set) var recoveringWorkerIDs: Set<UUID> = []
    @ObservationIgnored private var recoveryTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var hasDefaultAuthenticationToken = false
    /// 다시 시작하기 전에 하던 일만 마치게 한 서버입니다. 새 작업을 맡기지 않습니다. 앱을 다시 켜면 풀립니다.
    private(set) var pausedWorkerIDs: Set<UUID> = []

    private init() {
        hasDefaultAuthenticationToken = credentialStore.hasToken
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([RemoteWorkerConfiguration].self, from: data) else { return }
        workers = decoded
    }

    var availableWorkers: [(RemoteWorkerConfiguration, RemoteWorkerStatus)] {
        workers.compactMap { worker in
            guard worker.isEnabled, case let .available(status) = states[worker.id] else { return nil }
            guard cooldownUntil[worker.id, default: .distantPast] <= .now,
                  !recoveringWorkerIDs.contains(worker.id), !pausedWorkerIDs.contains(worker.id) else { return nil }
            // 서버 자체 대기열이 모든 STT·번역 슬롯을 차지한 경우 새 요청을 보내지 않습니다.
            let combinedSlots = max(1, status.capabilities.sttSlots + status.capabilities.translationSlots)
            guard status.activeJobs < combinedSlots else { return nil }
            return (worker, status)
        }
    }

    /// 사용자가 이 작업에 쓰기로 한 서버 중 지금 쓸 수 있는 서버입니다.
    func availableWorkers(in selection: WorkerSelection) -> [(RemoteWorkerConfiguration, RemoteWorkerStatus)] {
        availableWorkers.filter { selection.allows($0.0.id) }
    }

    /// 선택한 서버의 연결 상태를 모아 작업이 어디서 처리될지 알려 줍니다.
    func selectionStatus(for selection: WorkerSelection) -> WorkerSelectionStatus {
        // 사용 중지한 서버는 직접 골라 둔 경우에만 ‘쓸 수 없음’으로 알립니다.
        let relevant = workers.filter { $0.isEnabled || selection.mode == .selected }
        return WorkerSelectionStatus(selection: selection, workers: relevant.map { worker in
            let connection: WorkerSelectionStatus.Connection
            if !worker.isEnabled {
                connection = .unavailable
            } else {
                switch states[worker.id] ?? .unchecked {
                case .available: connection = recoveringWorkerIDs.contains(worker.id) ? .unavailable : .ready
                // 복구 감시가 30초마다 다시 확인하는 동안 문구가 깜빡이지 않게 합니다.
                case .checking, .unchecked: connection = recoveringWorkerIDs.contains(worker.id) ? .unavailable : .checking
                case .unavailable: connection = .unavailable
                }
            }
            return .init(id: worker.id, name: worker.displayName, connection: connection)
        })
    }

    /// 원격 STT 경로로 보내기로 예약한 건수입니다. 추출이 끝나기 전에도 세어야
    /// 원격 자리를 초과해 몰리지 않고, 남는 항목이 내장 서버로 흘러갑니다.
    private var sttReservations = 0

    /// 원격 경로 자리를 예약합니다. 실패하면 호출자는 내장 서버로 처리해야 합니다.
    /// 추출이 진행되는 동안 서버가 굶지 않도록 요청 배수만큼 대기열을 유지합니다.
    func reserveRemoteSTT(queueMultiplier: Int = 1, selection: WorkerSelection = .all) -> Bool {
        let slots = sttSlots(in: selection)
        guard slots > 0 else { return false }
        let reservationLimit = slots * min(4, max(1, queueMultiplier))
        guard sttReservations < reservationLimit else { return false }
        sttReservations += 1
        return true
    }

    func releaseRemoteSTTReservation() {
        sttReservations = max(0, sttReservations - 1)
    }

    var remoteSTTReservationCount: Int { sttReservations }

    var totalSTTSlots: Int { sttSlots(in: .all) }
    var totalTranslationSlots: Int { translationSlots(in: .all) }

    func sttSlots(in selection: WorkerSelection) -> Int {
        availableWorkers(in: selection).reduce(0) { $0 + $1.1.capabilities.sttSlots }
    }

    func translationSlots(in selection: WorkerSelection) -> Int {
        availableWorkers(in: selection).reduce(0) { $0 + slots(for: .translation, worker: $1.0, status: $1.1) }
    }

    /// 이 엔진으로 번역 음성을 만들 수 있는 서버입니다. 받아쓰기·번역으로 바빠도 음성은 따로 맡길 수 있습니다.
    func speechWorkers(in selection: WorkerSelection = .all, engine: SpeechEngine = .chosen) -> [SpeechWorker] {
        workers.compactMap { worker in
            guard worker.isEnabled, selection.allows(worker.id), !pausedWorkerIDs.contains(worker.id),
                  case let .available(status) = states[worker.id], status.capabilities.makesSpeech == true,
                  (status.capabilities.speechEngines ?? [.qwen]).contains(engine),
                  let ready = authorized(worker.id) else { return nil }
            return SpeechWorker(name: ready.displayName, baseURL: ready.baseURL, token: ready.usesAuthentication ? ready.authenticationToken : "", engine: engine,
                                madeVoices: MadeVoices.shared.usable(status.capabilities.madeVoices))
        }
    }

    /// 더빙 목소리를 만들어 둔 서버들입니다.
    private var voiceOffers: [(worker: SpeechWorker, offered: [String: String])] {
        workers.compactMap { worker in
            guard worker.isEnabled, case let .available(status) = states[worker.id], let offered = status.capabilities.madeVoices, !offered.isEmpty,
                  let ready = authorized(worker.id) else { return nil }
            return (SpeechWorker(name: ready.displayName, baseURL: ready.baseURL, token: ready.usesAuthentication ? ready.authenticationToken : ""), offered)
        }
    }

    /// 번역 모드의 받아쓰기나 번역을 맡길 서버입니다. 지금 바빠도 자리가 나면 쓰도록 넣습니다.
    func aiWorkers(for purpose: Purpose) -> [AIWorker] {
        workers.compactMap { worker in
            guard worker.isEnabled, !pausedWorkerIDs.contains(worker.id), case let .available(status) = states[worker.id],
                  let ready = authorized(worker.id) else { return nil }
            let count = slots(for: purpose, worker: worker, status: status)
            let model = (purpose == .stt ? status.capabilities.sttModels : status.capabilities.translationModels).first ?? ""
            guard count > 0, purpose == .stt || !model.isEmpty else { return nil }
            return AIWorker(name: ready.displayName, baseURL: ready.baseURL, token: ready.usesAuthentication ? ready.authenticationToken : "", slots: count, model: model)
        }
    }

    /// 그림을 읽는 모델이 켜진 서버입니다. 사진은 이 서버에만 보냅니다.
    func visionServers(_ model: VisionModel) -> [(name: String, configuration: ExternalLLMClient.Configuration)] {
        workers.compactMap { worker in
            guard worker.isEnabled, !pausedWorkerIDs.contains(worker.id), case let .available(status) = states[worker.id],
                  status.capabilities.visionModels?.contains(model) == true, let ready = authorized(worker.id),
                  let configuration = ExternalLLMClient.Configuration(endpoint: ready.baseURL.appending(path: "v1/vision/chat/completions").absoluteString, model: model.rawValue,
                                                                      apiKey: ready.usesAuthentication ? ready.authenticationToken : nil) else { return nil }
            return (ready.displayName, configuration)
        }
    }

    /// 성문 모델이 켜진 서버입니다. 대사의 소리는 이 서버에만 보냅니다.
    var voiceprintServer: VoiceprintServer? {
        workers.lazy.compactMap { worker in
            guard worker.isEnabled, !self.pausedWorkerIDs.contains(worker.id), case let .available(status) = self.states[worker.id],
                  status.capabilities.makesVoiceprints == true, let ready = self.authorized(worker.id) else { return nil }
            return VoiceprintServer(name: ready.displayName, baseURL: ready.baseURL, token: ready.usesAuthentication ? ready.authenticationToken : "")
        }.first
    }

    /// CPU만 쓰는 서버는 번역이 수십 배 느려(실측) 따로 켜지 않으면 받아쓰기만 맡깁니다.
    func handlesTranslation(_ worker: RemoteWorkerConfiguration, status: RemoteWorkerStatus) -> Bool {
        worker.translates ?? !status.version.lowercased().hasSuffix("cpu")
    }

    func setTranslates(_ translates: Bool, for id: UUID) {
        guard let index = workers.firstIndex(where: { $0.id == id }) else { return }
        workers[index].translates = translates
        persist()
    }

    private func slots(for purpose: Purpose, worker: RemoteWorkerConfiguration, status: RemoteWorkerStatus) -> Int {
        if purpose == .translation, !handlesTranslation(worker, status: status) { return 0 }
        return purpose.slots(in: status.capabilities)
    }

    /// 임대 용도입니다. STT와 번역은 서버에서 쓰는 자원과 동시 처리 수가 다르므로 따로 셉니다.
    enum Purpose: Hashable {
        case stt, translation

        func slots(in capabilities: RemoteWorkerCapabilities) -> Int {
            switch self {
            case .stt: capabilities.sttSlots
            case .translation: capabilities.translationSlots
            }
        }
    }

    /// 여러 서버에 고르게 분산합니다. 용도별 빈 자리가 있는 서버 중 가장 한가한 곳을 고릅니다.
    /// 예전에는 STT·번역 중 작은 쪽으로 용량을 잡아 서버의 절반만 쓰기도 했습니다.
    /// 사용자가 고르지 않은 서버는 빈 자리가 있어도 후보에 넣지 않습니다.
    func acquire(
        for purpose: Purpose,
        excluding excluded: Set<UUID> = [],
        selection: WorkerSelection = .all,
        kind: String = LLMSpeedBoard.bulk
    ) -> RemoteWorkerConfiguration? {
        let available = availableWorkers
        let candidates = available.filter { slots(for: purpose, worker: $0.0, status: $0.1) > 0 }.map { worker, status in
            WorkerDispatch.Candidate(
                id: worker.id,
                slots: slots(for: purpose, worker: worker, status: status),
                leases: activeLeases[Lease(worker: worker.id, purpose: purpose), default: 0],
                totalLeases: totalLeases(for: worker.id),
                seconds: purpose == .translation ? secondsPerUnit(worker.id, kind: kind) : nil
            )
        }
        guard let id = WorkerDispatch.pick(from: candidates, selection: selection, excluding: excluded),
              let selected = available.first(where: { $0.0.id == id })?.0 else {
            return nil
        }
        activeLeases[Lease(worker: selected.id, purpose: purpose), default: 0] += 1
        return workerUsingDefaultTokenIfNeeded(selected)
    }

    /// 서버가 잠시 가득 찼을 때 바로 내장 서버로 돌아가지 않고 빈 슬롯을 기다립니다.
    /// 연결 가능한 후보가 사라졌거나 모든 서버가 이미 실패 후보로 제외되면 즉시 반환합니다.
    func acquireWaiting(
        for purpose: Purpose,
        excluding excluded: Set<UUID> = [],
        timeout: Duration = .seconds(20),
        selection: @MainActor () -> WorkerSelection = { .all }
    ) async -> RemoteWorkerConfiguration? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !Task.isCancelled {
            // 기다리는 동안 선택을 바꾸면 바로 반영합니다.
            let selection = selection()
            if let worker = acquire(for: purpose, excluding: excluded, selection: selection) { return worker }
            let hasEligibleWorker = availableWorkers(in: selection).contains { worker, status in
                !excluded.contains(worker.id)
                    && cooldownUntil[worker.id, default: .distantPast] <= .now
                    && slots(for: purpose, worker: worker, status: status) > 0
            }
            guard hasEligibleWorker, clock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }

    /// 이 서버가 지금 쓰는 모델로 일 하나에 걸린 시간입니다. 재지 않았으면 nil입니다.
    func secondsPerUnit(_ id: UUID, kind: String) -> Double? {
        translationModel(id).flatMap { LLMSpeedBoard.shared.seconds(kind, worker: id, model: $0) }
    }

    func recordSpeed(_ id: UUID, kind: String, units: Double, seconds: Double) {
        guard let model = translationModel(id) else { return }
        LLMSpeedBoard.shared.record(kind, worker: id, model: model, units: units, seconds: seconds)
    }

    private func translationModel(_ id: UUID) -> String? {
        guard case let .available(status) = states[id] else { return nil }
        return status.capabilities.translationModels.first ?? ""
    }

    /// 지금 번역을 맡을 수 있는 서버와, 그 자리 수·빈 자리 수입니다.
    func translationSeats(in selection: WorkerSelection, excluding excluded: Set<UUID>) -> [(id: UUID, slots: Int, free: Int)] {
        availableWorkers(in: selection).compactMap { worker, status in
            let count = slots(for: .translation, worker: worker, status: status)
            guard count > 0, !excluded.contains(worker.id) else { return nil }
            return (worker.id, count, max(0, count - activeLeases[Lease(worker: worker.id, purpose: .translation), default: 0]))
        }
    }

    func release(_ id: UUID, purpose: Purpose) {
        let key = Lease(worker: id, purpose: purpose)
        activeLeases[key] = max(0, activeLeases[key, default: 0] - 1)
    }

    /// 제한 시간을 넘긴 서버를 잠시 배정 대상에서 제외해 같은 장애 서버로 즉시 재시도하지 않습니다.
    func quarantine(_ id: UUID, for duration: TimeInterval = 600) {
        cooldownUntil[id] = Date.now.addingTimeInterval(duration)
        recoveringWorkerIDs.insert(id)
        recoveryTasks[id]?.cancel()
        recoveryTasks[id] = Task { [weak self] in
            // 서버가 방금 취소된 작업을 정리할 시간을 준 뒤 30초마다 상태를 확인합니다.
            try? await Task.sleep(for: .seconds(30))
            while !Task.isCancelled {
                guard let self,
                      let worker = self.workers.first(where: { $0.id == id }),
                      worker.isEnabled else { break }
                await self.refresh(id)
                if case let .available(status) = self.states[id] {
                    let combinedSlots = max(1, status.capabilities.sttSlots + status.capabilities.translationSlots)
                    if status.activeJobs < combinedSlots {
                        self.cooldownUntil[id] = nil
                        self.recoveringWorkerIDs.remove(id)
                        self.recoveryTasks[id] = nil
                        return
                    }
                }
                // 접속 불가 또는 서버 대기열 포화면 자동 감시를 계속합니다.
                self.cooldownUntil[id] = Date.now.addingTimeInterval(60)
                try? await Task.sleep(for: .seconds(30))
            }
            self?.recoveringWorkerIDs.remove(id)
            self?.recoveryTasks[id] = nil
        }
    }

    func setPaused(_ paused: Bool, for id: UUID) {
        if paused { pausedWorkerIDs.insert(id) } else { pausedWorkerIDs.remove(id) }
    }

    /// 관리 요청에 쓸 주소와 키입니다.
    func authorized(_ id: UUID) -> RemoteWorkerConfiguration? {
        workers.first { $0.id == id }.map(workerUsingDefaultTokenIfNeeded)
    }

    func cooldownRemaining(for id: UUID) -> TimeInterval {
        max(0, cooldownUntil[id, default: .distantPast].timeIntervalSinceNow)
    }

    func isRecovering(_ id: UUID) -> Bool { recoveringWorkerIDs.contains(id) }

    /// 화면에 서버별 현재 부하를 보여 주기 위한 값입니다.
    func activeLeaseCount(for id: UUID) -> Int { totalLeases(for: id) }

    private func totalLeases(for id: UUID) -> Int {
        activeLeases[Lease(worker: id, purpose: .stt), default: 0]
            + activeLeases[Lease(worker: id, purpose: .translation), default: 0]
    }

    struct Lease: Hashable {
        let worker: UUID
        let purpose: Purpose
    }

    func saveDefaultAuthenticationToken(_ token: String) throws {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw NSError(
                domain: "VideoLingo.STTLMMServer",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "저장할 API 키를 입력하세요."]
            )
        }
        try credentialStore.save(value)
        hasDefaultAuthenticationToken = true
    }

    func clearDefaultAuthenticationToken() throws {
        try credentialStore.clear()
        hasDefaultAuthenticationToken = false
    }

    func add(name: String, address: String, token: String, usesAuthentication: Bool = true) throws {
        let configuration = try configuration(name: name, address: address, token: token, usesAuthentication: usesAuthentication)
        workers.append(configuration)
        persist()
    }

    /// 별도 VideoLingo Worker 설치 없이 실행 중인 STTLMMServer를 확인한 뒤 저장합니다.
    @discardableResult
    func connectAndAdd(name: String, address: String, token: String, usesAuthentication: Bool = true) async throws -> RemoteWorkerStatus {
        let worker = try configuration(name: name, address: address, token: token, usesAuthentication: usesAuthentication)
        guard !workers.contains(where: { $0.baseURL == worker.baseURL }) else {
            throw NSError(
                domain: "VideoLingo.STTLMMServer",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "이미 추가된 STTLMMServer 주소입니다."]
            )
        }
        states[worker.id] = .checking
        do {
            let status = try await checkConnection(to: workerUsingDefaultTokenIfNeeded(worker))
            workers.append(worker)
            states[worker.id] = .available(status)
            persist()
            return status
        } catch {
            states[worker.id] = nil
            throw error
        }
    }

    /// 배포 센터로 설치한 서버를 등록합니다. 이미 있는 주소면 새 키로 바꿔 선택 상태를 지킵니다.
    func registerInstalled(name: String, address: String, token: String) async throws {
        let candidate = try configuration(name: name, address: address, token: token, usesAuthentication: true)
        guard let existing = workers.first(where: { $0.baseURL == candidate.baseURL }) else {
            try await connectAndAdd(name: name, address: address, token: token)
            return
        }
        var updated = existing
        updated.authenticationToken = candidate.authenticationToken
        updated.usesAuthentication = true
        let status = try await checkConnection(to: updated)
        guard let index = workers.firstIndex(where: { $0.id == existing.id }) else { return }
        workers[index] = updated
        states[updated.id] = .available(status)
        persist()
    }

    /// 컴퓨터의 IP가 바뀌면 그 컴퓨터의 서버 주소도 옮기고 바로 다시 연결합니다. 선택과 API 키는 그대로입니다.
    func move(from oldHost: String, to newHost: String) {
        for index in workers.indices where workers[index].baseURL.host() == oldHost {
            guard var components = URLComponents(url: workers[index].baseURL, resolvingAgainstBaseURL: false) else { continue }
            components.host = newHost
            guard let url = components.url, !workers.contains(where: { $0.baseURL == url }) else { continue }
            workers[index].baseURL = url
            let id = workers[index].id
            // 옛 주소에서 실패해 쉬던 시간을 기다리지 않습니다. 서버가 아직 켜지는 중이면 refresh가 30초마다 다시 봅니다.
            recoveryTasks[id]?.cancel()
            recoveryTasks[id] = nil
            recoveringWorkerIDs.remove(id)
            cooldownUntil[id] = nil
            Task { await refresh(id) }
        }
        persist()
    }

    func remove(_ id: UUID) {
        recoveryTasks[id]?.cancel()
        recoveryTasks[id] = nil
        recoveringWorkerIDs.remove(id)
        cooldownUntil[id] = nil
        workers.removeAll { $0.id == id }
        states[id] = nil
        persist()
    }

    /// 서버가 Qwen 4로 돌고 있는지입니다. 이 서버는 편집용 답 형식도 지킵니다.
    func usesQwen4(_ id: UUID) -> Bool {
        guard case let .available(status) = states[id] else { return false }
        return status.capabilities.translationModels.first == STTServerModel.qwen4ID
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = workers.firstIndex(where: { $0.id == id }) else { return }
        workers[index].isEnabled = enabled
        if !enabled {
            recoveryTasks[id]?.cancel()
            recoveryTasks[id] = nil
            recoveringWorkerIDs.remove(id)
            cooldownUntil[id] = nil
            states[id] = .unchecked
        }
        persist()
    }

    func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for worker in workers where worker.isEnabled {
                group.addTask { await self.refresh(worker.id) }
            }
        }
    }

    /// 연결된 서버는 그대로 두고 나머지만 확인합니다. 진행 중인 배정이 끊기지 않습니다.
    func refreshUnavailable() async {
        for worker in workers where worker.isEnabled {
            if case .available = states[worker.id] { continue }
            await refresh(worker.id)
        }
    }

    /// 앱을 켠 뒤 한 번도 확인하지 않은 서버만 확인합니다. 꺼진 서버는 복구 감시가 이어서 다시 확인합니다.
    func refreshUnchecked() async {
        await withTaskGroup(of: Void.self) { group in
            for worker in workers where worker.isEnabled && isUnchecked(worker.id) {
                group.addTask { await self.refresh(worker.id) }
            }
        }
    }

    /// 아직 결과를 모르는 서버가 있는지입니다. 이미 꺼진 것으로 확인한 서버를 다시 살피는 동안은 세지 않습니다.
    var isCheckingServers: Bool {
        workers.contains { worker in
            guard worker.isEnabled, !recoveringWorkerIDs.contains(worker.id) else { return false }
            if case .checking = states[worker.id] { return true }
            return isUnchecked(worker.id)
        }
    }

    private func isUnchecked(_ id: UUID) -> Bool {
        guard let state = states[id] else { return true }
        if case .unchecked = state { return true }
        return false
    }

    func refresh(_ id: UUID) async {
        guard let worker = workers.first(where: { $0.id == id }), worker.isEnabled else { return }
        states[id] = .checking
        do {
            let status = try await checkConnection(to: workerUsingDefaultTokenIfNeeded(worker))
            states[id] = .available(status)
            if status.capabilities.madeVoices?.isEmpty == false { Task { await MadeVoices.shared.update(from: voiceOffers) } }
            let combinedSlots = max(1, status.capabilities.sttSlots + status.capabilities.translationSlots)
            if status.activeJobs >= combinedSlots, !recoveringWorkerIDs.contains(id) {
                // 연결은 정상이지만 서버 내부 대기열이 가득 찬 경우도 주기적으로 다시 확인합니다.
                quarantine(id, for: 60)
            }
        } catch {
            states[id] = .unavailable(error.localizedDescription)
            if !recoveringWorkerIDs.contains(id) {
                // 시작 시 오프라인이었던 서버도 사용자가 수동으로 다시 연결할 필요가 없습니다.
                quarantine(id, for: 60)
            }
        }
    }

    private func configuration(name: String, address: String, token: String, usesAuthentication: Bool) throws -> RemoteWorkerConfiguration {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let suppliedScheme = value.contains("://")
        if !suppliedScheme { value = "http://\(value)" }
        guard var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              components.host != nil else {
            throw URLError(.badURL)
        }
        if !suppliedScheme && components.port == nil { components.port = 8848 }
        components.scheme = scheme
        guard let url = components.url else { throw URLError(.badURL) }
        return RemoteWorkerConfiguration(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: url,
            authenticationToken: usesAuthentication ? token.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            usesAuthentication: usesAuthentication
        )
    }

    private func checkConnection(to worker: RemoteWorkerConfiguration) async throws -> RemoteWorkerStatus {
        // STTLMMServer 자체의 공개 API만 사용하므로 VideoLingo용 Worker 설치가 필요 없습니다.
        var healthRequest = URLRequest(url: worker.baseURL.appending(path: "/health"))
        healthRequest.timeoutInterval = 5
        let (healthData, healthResponse) = try await URLSession.shared.data(for: healthRequest)
        guard let healthHTTP = healthResponse as? HTTPURLResponse, healthHTTP.statusCode == 200,
              let health = try JSONSerialization.jsonObject(with: healthData) as? [String: Any],
              let healthStatus = health["status"] as? String,
              healthStatus == "ok" || healthStatus == "degraded" else {
            throw NSError(domain: "VideoLingo.STTLMMServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "STTLMMServer /health 확인에 실패했습니다."])
        }

        var systemRequest = URLRequest(url: worker.baseURL.appending(path: "/v1/system"))
        systemRequest.timeoutInterval = 5
        if worker.usesAuthentication && !worker.authenticationToken.isEmpty {
            systemRequest.setValue("Bearer \(worker.authenticationToken)", forHTTPHeaderField: "Authorization")
        }
        let (systemData, systemResponse) = try await URLSession.shared.data(for: systemRequest)
        guard let systemHTTP = systemResponse as? HTTPURLResponse, systemHTTP.statusCode == 200,
              let system = try JSONSerialization.jsonObject(with: systemData) as? [String: Any] else {
            throw NSError(domain: "VideoLingo.STTLMMServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "STTLMMServer /v1/system 접근 또는 API 키를 확인하세요."])
        }
        let performance = system["effective_performance"] as? [String: Any] ?? [:]
        let runtime = system["runtime"] as? [String: Any] ?? [:]
        let inFlight = runtime["in_flight"] as? [String: Any] ?? [:]
        let sttActive = inFlight["stt_waiting"] as? Int ?? 0
        let llmActive = inFlight["llm_waiting"] as? Int ?? 0
        let defaults = system["defaults"] as? [String: Any] ?? [:]
        let version = health["version"] as? String ?? "STTLMMServer"
        let accelerator = health["accelerator"] as? String ?? "unknown"
        return RemoteWorkerStatus(
            workerID: worker.id,
            name: worker.name.isEmpty ? worker.baseURL.host() ?? "STTLMMServer" : worker.name,
            version: "\(version) · \(accelerator)",
            activeJobs: max(sttActive, llmActive),
            capabilities: RemoteWorkerCapabilities(
                sttSlots: performance["stt_concurrency"] as? Int ?? 1,
                translationSlots: performance["llm_concurrency"] as? Int ?? 1,
                sttModels: [defaults["stt_model"] as? String].compactMap { $0 },
                translationModels: [defaults["llm_model"] as? String].compactMap { $0 },
                makesSpeech: runtime["tts"] != nil,
                speechEngines: (runtime["tts"] as? [String: Any]).map { SpeechEngine.installed($0["models"] as? [String]) },
                madeVoices: (runtime["tts"] as? [String: Any])?["made_voices"] as? [String: String],
                visionModels: ((runtime["vision"] as? [String: Any])?["models"] as? [String])?.compactMap(VisionModel.init),
                makesVoiceprints: runtime["voiceprint"] != nil
            )
        )
    }

    private func workerUsingDefaultTokenIfNeeded(_ worker: RemoteWorkerConfiguration) -> RemoteWorkerConfiguration {
        guard worker.usesAuthentication, worker.authenticationToken.isEmpty,
              let token = credentialStore.load(), !token.isEmpty else { return worker }
        var authenticatedWorker = worker
        authenticatedWorker.authenticationToken = token
        return authenticatedWorker
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(workers) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

private struct RemoteServerCredentialStore {
    private let service = "com.vvv.VideoLingo.STTLMMServer"
    private let account = "default-api-key"

    var hasToken: Bool { load() != nil }

    func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(_ token: String) throws {
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [kSecValueData as String: Data(token.utf8)]
        let status = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = identity
            item[kSecValueData as String] = Data(token.utf8)
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw keychainError(addStatus) }
        } else if status != errSecSuccess {
            throw keychainError(status)
        }
    }

    func clear() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError(status) }
    }

    private func keychainError(_ status: OSStatus) -> NSError {
        NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: SecCopyErrorMessageString(status, nil) as String? ?? "Keychain 오류 \(status)"]
        )
    }
}
