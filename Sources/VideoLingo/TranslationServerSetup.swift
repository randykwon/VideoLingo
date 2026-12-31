import Foundation
import Observation
import VideoLingoCore

/// 배포 센터에 연결된 Mac·Linux에 대량번역 서버를 켜고 끕니다.
/// 명령을 받은 컴퓨터가 설치와 모델 내려받기를 하고, 끝나면 스스로 서버 목록에 등록됩니다.
@MainActor
@Observable
final class TranslationServerSetup {
    enum State: Equatable {
        case working(String)
        case failed(String)
    }

    private struct Health: Decodable {
        struct Translation: Decodable { var state: String; var message: String }
        var build: Int
        var updateState: String
        var activeJobs: Int
        var lastError: String?
        var translation: Translation?
    }

    private struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    static let shared = TranslationServerSetup()

    private(set) var states: [UUID: State] = [:]
    var pollInterval: Duration = .seconds(3)
    /// 고른 모델입니다. 실패한 뒤 다시 시도할 때 같은 모델로 합니다.
    @ObservationIgnored private var models: [UUID: STTServerModel] = [:]
    /// 음성 합성을 함께 설치할 컴퓨터입니다. 설치를 마치면 그 컴퓨터가 스스로 기억합니다.
    @ObservationIgnored private var wantsSpeech: [UUID: SpeechEngine] = [:]
    @ObservationIgnored private var wantsVision: [UUID: VisionModel] = [:]
    @ObservationIgnored private var wantsVoiceprint: Set<UUID> = []
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    private var deploy: WorkerDeployServer { .shared }
    private var pool: RemoteWorkerPool { .shared }

    /// 연결돼 있지만 아직 대량번역 서버로 등록되지 않은 컴퓨터입니다.
    var candidates: [PairedWorkerNode] {
        let hosts = Set(pool.workers.compactMap { $0.baseURL.host() })
        return deploy.pairedWorkers.filter { !hosts.contains($0.address) || states[$0.id] != nil }
    }

    /// 이 서버를 끌 수 있는 연결된 컴퓨터입니다.
    func pairedNode(for server: RemoteWorkerConfiguration) -> PairedWorkerNode? {
        deploy.pairedWorkers.first { $0.platform != .windowsX64 && $0.address == server.baseURL.host() }
    }

    /// 이 컴퓨터가 이미 대량번역 서버로 등록돼 있는지입니다. 모델을 바꾸는 동안에도 쓰던 서버는 계속 돕니다.
    func isRegistered(_ node: PairedWorkerNode) -> Bool { pool.workers.contains { $0.baseURL.host() == node.address } }

    /// Qwen 4를 올릴 수 있는 컴퓨터인지입니다.
    func canRunQwen4(_ node: PairedWorkerNode) -> Bool {
        node.platform == .macosArm64 && node.ramGB >= STTServerModel.qwen4MinimumRAM
    }

    /// 음성 합성을 올릴 수 있는 컴퓨터인지입니다.
    func canMakeSpeech(_ node: PairedWorkerNode) -> Bool {
        node.platform == .macosArm64 && node.ramGB >= STTServerSpeech.minimumRAM
    }

    /// 그림 읽는 모델을 올릴 수 있는 컴퓨터인지입니다.
    func canReadImages(_ node: PairedWorkerNode) -> Bool {
        node.platform == .macosArm64 && node.ramGB >= STTServerVision.minimumRAM
    }

    /// 성문 모델은 작아서 메모리를 따지지 않습니다.
    func canMakeVoiceprints(_ node: PairedWorkerNode) -> Bool { node.platform == .macosArm64 }

    /// 실패 안내를 지웁니다. 쓰던 서버는 그대로 둡니다.
    func dismiss(_ node: PairedWorkerNode) { if tasks[node.id] == nil { states[node.id] = nil } }

    func start(_ node: PairedWorkerNode, model: STTServerModel? = nil, speech: SpeechEngine? = nil, vision: VisionModel? = nil, voiceprint: Bool = false) {
        if let model { models[node.id] = model }
        if let speech { wantsSpeech[node.id] = speech }
        if let vision { wantsVision[node.id] = vision }
        if voiceprint { wantsVoiceprint.insert(node.id) }
        run(node, first: String(localized: "준비하는 중")) { try await self.install(on: node) }
    }

    /// 서버 파일을 새로 깔거나 모델을 바꾸고, 끝날 때까지 기다립니다.
    func install(on node: PairedWorkerNode, model: STTServerModel? = nil, speech: SpeechEngine? = nil, vision: VisionModel? = nil, voiceprint: Bool = false) async {
        start(node, model: model, speech: speech, vision: vision, voiceprint: voiceprint)
        await tasks[node.id]?.value
    }

    /// 설치된 서버를 껐다 켭니다. 모델과 설정은 그대로입니다.
    func restart(_ node: PairedWorkerNode) async {
        run(node, first: String(localized: "서버를 다시 시작하는 중")) {
            try await self.post("/v1/translation/restart", to: node, timeout: 15)
            try await self.waitUntilReady(node)
        }
        await tasks[node.id]?.value
    }

    /// 앱을 다시 켰을 때 다른 컴퓨터에서 계속되던 설치를 이어서 보여 줍니다.
    func resume() async {
        for node in candidates where node.platform != .windowsX64 && tasks[node.id] == nil {
            guard let running = try? await health(of: node).translation, running.state == "installing", tasks[node.id] == nil else { continue }
            run(node, first: running.message) { try await self.waitUntilReady(node) }
        }
    }

    /// 설치를 멈추거나, 켜져 있는 서버를 끄고 목록에서 지웁니다.
    func stop(_ node: PairedWorkerNode) async {
        tasks[node.id]?.cancel()
        tasks[node.id] = nil
        states[node.id] = .working(String(localized: "끄는 중"))
        do {
            try await post("/v1/translation/stop", to: node, timeout: 90)
            for server in pool.workers where server.baseURL.host() == node.address { pool.remove(server.id) }
            states[node.id] = nil
        } catch {
            states[node.id] = .failed(String(localized: "끄지 못했습니다: \(error.localizedDescription)"))
        }
    }

    // MARK: - 진행

    private func run(_ node: PairedWorkerNode, first message: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard tasks[node.id] == nil else { return }
        states[node.id] = .working(message)
        tasks[node.id] = Task {
            do {
                try await work()
                guard !Task.isCancelled else { return }
                states[node.id] = nil
            } catch {
                // 멈춘 작업은 stop()이 상태를 정리합니다.
                guard !Task.isCancelled else { return }
                states[node.id] = .failed(error.localizedDescription)
            }
            tasks[node.id] = nil
        }
    }

    private func install(on node: PairedWorkerNode) async throws {
        // 음성 합성을 못 까는 컴퓨터가 다음 설치까지 막지 않도록 한 번만 부탁합니다.
        defer { wantsSpeech[node.id] = nil; wantsVision[node.id] = nil; wantsVoiceprint.remove(node.id) }
        let now: Health
        do { now = try await health(of: node) } catch {
            throw Failure(String(localized: "연결할 수 없습니다. 그 컴퓨터가 켜져 있는지 확인하세요."))
        }
        try await startWebService()
        if now.translation == nil { try await updateAgent(on: node, now) }

        states[node.id] = .working(String(localized: "서버 파일을 준비하는 중"))
        while deploy.isFetchingSTT { try await Task.sleep(for: .milliseconds(300)) }
        // 설치 스크립트는 앱에 들어 있어, 앱보다 오래된 묶음은 다시 만듭니다.
        if deploy.sttPackageIsOutdated { await deploy.fetchSTTServer() }
        guard deploy.sttPackage != nil, !deploy.sttPackageIsOutdated else {
            throw Failure(deploy.lastError ?? String(localized: "서버 파일을 받지 못했습니다."))
        }
        try await post("/v1/translation/setup", body: ["url": deploy.sttInstallURL(model: models[node.id], speech: wantsSpeech[node.id], vision: wantsVision[node.id], voiceprint: wantsVoiceprint.contains(node.id))], to: node, timeout: 15)
        try await waitUntilReady(node)
    }

    private func startWebService() async throws {
        deploy.start()
        for _ in 0..<50 where !deploy.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        guard deploy.isRunning else { throw Failure(deploy.lastError ?? String(localized: "배포 웹서비스를 시작하지 못했습니다.")) }
    }

    /// 예전 관리 프로그램은 번역 서버를 켤 수 없어 먼저 업데이트합니다.
    private func updateAgent(on node: PairedWorkerNode, _ now: Health) async throws {
        let needsRelease = Failure(String(localized: "배포 센터에서 앱을 새 버전으로 배포한 뒤 다시 누르세요."))
        guard let release = deploy.manifest, now.build != release.buildNumber else { throw needsRelease }
        guard now.activeJobs == 0 else { throw Failure(String(localized: "영상 분석 중입니다. 끝난 뒤 다시 누르세요.")) }
        states[node.id] = .working(String(localized: "v\(release.releaseVersion)(으)로 업데이트하는 중"))
        deploy.pushUpdate(to: node.id)
        let deadline = Date.now.addingTimeInterval(900)
        // 명령이 닿기 전에는 지난번 실패가 아직 보일 수 있습니다.
        let grace = Date.now.addingTimeInterval(20)
        var settled = 0, began = false
        while Date.now < deadline {
            try await Task.sleep(for: pollInterval)
            if began || Date.now > grace, let paired = deploy.pairedWorkers.first(where: { $0.id == node.id }), paired.updateState == .failed {
                throw Failure(paired.lastError ?? String(localized: "업데이트하지 못했습니다."))
            }
            guard let latest = try? await health(of: node) else { continue }
            if ["downloading", "draining", "restarting"].contains(latest.updateState) { began = true }
            if latest.translation != nil, latest.build == release.buildNumber, latest.updateState == "updated" { return }
            if began || Date.now > grace, latest.updateState == "failed" { throw Failure(latest.lastError ?? String(localized: "업데이트하지 못했습니다.")) }
            // 새 버전이 되고도 기능이 없으면 배포한 앱이 예전 것입니다.
            if latest.build == release.buildNumber, latest.updateState == "updated" { settled += 1 }
            if settled >= 5 { throw needsRelease }
        }
        throw Failure(String(localized: "업데이트가 끝나지 않았습니다. 배포 센터에서 상태를 확인하세요."))
    }

    private func waitUntilReady(_ node: PairedWorkerNode) async throws {
        var lastAnswer = Date.now
        while true {
            try await Task.sleep(for: pollInterval)
            guard let progress = try? await health(of: node).translation else {
                try Task.checkCancellation()
                if Date.now.timeIntervalSince(lastAnswer) > 180 { throw Failure(String(localized: "설치하던 컴퓨터와 연결이 끊겼습니다.")) }
                continue
            }
            lastAnswer = .now
            switch progress.state {
            case "installing": states[node.id] = .working(progress.message)
            case "ready":
                guard let server = pool.workers.first(where: { $0.baseURL.host() == node.address }) else {
                    throw Failure(String(localized: "서버는 켜졌지만 등록되지 않았습니다. 다시 누르세요."))
                }
                // ‘선택한 서버만’ 쓰던 중이면 방금 켠 서버도 골라 둡니다.
                let batch = BatchProcessor.shared
                if batch.workerSelection.mode == .selected {
                    batch.workerSelection.set(server.id, used: true, registered: pool.workers.map(\.id))
                }
                return
            case "failed": throw Failure(progress.message)
            default: throw Failure(String(localized: "설치가 중단되었습니다. 다시 누르세요."))
            }
        }
    }

    // MARK: - 통신

    private func health(of node: PairedWorkerNode) async throws -> Health {
        guard let url = URL(string: node.adminBaseURL + "/health") else { throw URLError(.badURL) }
        let (data, _) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8))
        return try JSONDecoder().decode(Health.self, from: data)
    }

    func post(_ path: String, body: [String: String] = [:], to node: PairedWorkerNode, timeout: TimeInterval) async throws {
        guard let url = URL(string: node.adminBaseURL + path) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(node.workerToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(code) else {
            if code == 409 { throw Failure(String(localized: "업데이트나 설치가 이미 진행 중입니다. 잠시 뒤 다시 누르세요.")) }
            let detail = (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? ""
            if code == 404, detail == "not_found" { throw Failure(String(localized: "그 컴퓨터의 관리 프로그램이 예전 버전입니다. 먼저 업데이트하세요.")) }
            throw Failure(String(localized: "그 컴퓨터가 요청을 거절했습니다 (HTTP \(code)) \(detail)"))
        }
    }
}
