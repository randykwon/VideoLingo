import Darwin
import Foundation
import Network
import Observation
import VideoLingoCore

/// 마스터 노트북에서 분산 워커 배포 웹서비스(:8890)와 중앙 OTA 업데이트 오케스트레이션을 총괄합니다.
@MainActor
@Observable
final class WorkerDeployServer {
    static let shared = WorkerDeployServer()

    struct NetworkInterfaceAddress: Identifiable, Hashable, Sendable {
        let interfaceName: String
        let ip: String
        var id: String { "\(interfaceName)-\(ip)" }
        var label: String { "\(interfaceName) (\(ip))" }
    }

    var port: UInt16 = 8890
    private(set) var isRunning = false
    private(set) var availableLANAddresses: [NetworkInterfaceAddress] = []
    var lanAddress: String = "127.0.0.1"
    private(set) var bootstrapToken = WorkerBootstrapToken()
    private(set) var manifest: WorkerReleaseManifest?
    private(set) var pairedWorkers: [PairedWorkerNode] = []
    var autoUpdatePolicy: WorkerAutoUpdatePolicy = .masterPush {
        didSet {
            if autoUpdatePolicy != oldValue, var m = manifest, m.autoUpdatePolicy != autoUpdatePolicy {
                m.autoUpdatePolicy = autoUpdatePolicy
                manifest = m
                saveManifest(m)
            }
        }
    }
    var isPackaging = false
    var isRollingUpdating = false
    var statusMessage = ""
    var lastError: String?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private let queue = DispatchQueue(label: "com.vvv.VideoLingo.workerDeployServer", qos: .userInitiated)
    @ObservationIgnored private var signingKey: String

    private var rootDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appending(path: "VideoLingo/WorkerDeploy", directoryHint: .isDirectory)
    }

    private var releasesDirectory: URL {
        rootDirectory.appending(path: "releases", directoryHint: .isDirectory)
    }

    private var manifestFileURL: URL {
        rootDirectory.appending(path: "manifest.json")
    }

    private var pairedWorkersFileURL: URL {
        rootDirectory.appending(path: "paired_workers.json")
    }

    private var signingKeyFileURL: URL {
        rootDirectory.appending(path: "signing.key")
    }

    var masterBaseURL: String {
        "http://\(lanAddress):\(port)"
    }

    var deployPortalURL: String {
        "\(masterBaseURL)/deploy?token=\(bootstrapToken.token)"
    }

    var unixOneLineInstallCommand: String {
        "curl -fsSL \"\(masterBaseURL)/install.sh?token=\(bootstrapToken.token)\" | bash"
    }

    var windowsOneLineInstallCommand: String {
        "irm \"\(masterBaseURL)/install.ps1?token=\(bootstrapToken.token)\" | iex"
    }

    var outdatedOnlineWorkers: [PairedWorkerNode] {
        pairedWorkers.filter { $0.isOnline() && $0.needsUpdate(comparedTo: manifest) }
    }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = support.appending(path: "VideoLingo/WorkerDeploy", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let keyURL = dir.appending(path: "signing.key")
        if let existing = try? String(contentsOf: keyURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            signingKey = existing
        } else {
            let fresh = WorkerDeployCrypto.randomHexToken(byteCount: 32)
            try? fresh.write(to: keyURL, atomically: true, encoding: .utf8)
            signingKey = fresh
        }
        refreshNetworkAddresses()
        loadPersistedState()
    }

    func refreshNetworkAddresses() {
        let found = Self.detectAllLANIPv4()
        availableLANAddresses = found
        if !found.contains(where: { $0.ip == lanAddress }) {
            // 192.168.x.x (일반 공유기 Wi-Fi/LAN) 우선 선택, 없으면 첫 번째 활성 인터페이스
            lanAddress = found.first(where: { $0.ip.hasPrefix("192.168.") })?.ip
                ?? found.first?.ip
                ?? "127.0.0.1"
        }
    }

    // MARK: - 서버 시작 / 중지

    func start() {
        guard !isRunning else { return }
        lastError = nil
        refreshNetworkAddresses()
        if Date.now >= bootstrapToken.expiresAt {
            bootstrapToken = WorkerBootstrapToken()
        }
        do {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw VideoLingoError.invalidPayload
            }
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: params, on: nwPort)
            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.statusMessage = "배포 웹서비스 실행 중 (\(self.masterBaseURL)/deploy)"
                    case .failed(let err):
                        self.isRunning = false
                        self.lastError = "배포 서버 오류: \(err.localizedDescription)"
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                conn.start(queue: self?.queue ?? .global())
                Task { [weak self] in
                    await self?.handleConnection(conn)
                }
            }
            newListener.start(queue: queue)
            listener = newListener
        } catch {
            lastError = "배포 웹서버를 시작하지 못했습니다: \(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        statusMessage = "배포 웹서비스를 중지했습니다."
    }

    func regenerateBootstrapToken() {
        bootstrapToken = WorkerBootstrapToken(ttlSeconds: 900)
        statusMessage = "새 15분 설치 부트스트랩 토큰을 발급했습니다."
    }

    func removePairedWorker(id: UUID) {
        pairedWorkers.removeAll { $0.id == id }
        savePairedWorkers()
        statusMessage = "선택한 워커의 페어링을 해제했습니다."
    }

    // MARK: - 원클릭 워커 릴리즈 패키징 (마스터에서 최신 배포본 생성)

    func buildReleasePackagesFromCurrentApp() {
        guard !isPackaging else { return }
        isPackaging = true
        lastError = nil
        statusMessage = "현재 마스터 앱에서 분산 워커 배포 패키지를 생성 중…"

        let nextBuild = (manifest?.buildNumber ?? 0) + 1
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let releasesDir = releasesDirectory
        let key = signingKey
        let policy = autoUpdatePolicy
        let appBundle = Bundle.main.bundleURL

        Task.detached(priority: .userInitiated) {
            do {
                let versionDir = releasesDir.appending(path: "\(appVersion)-b\(nextBuild)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: versionDir, withIntermediateDirectories: true)

                // 배포 소스: 번들 내 RemoteWorker 리소스 우선, 없으면 기본 워커 메타데이터 패키징
                let stagingDir = FileManager.default.temporaryDirectory
                    .appending(path: "vl-worker-pkg-\(UUID().uuidString)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: stagingDir) }

                if let resURL = Bundle.main.resourceURL?.appending(path: "RemoteWorker"),
                   FileManager.default.fileExists(atPath: resURL.path) {
                    let items = (try? FileManager.default.contentsOfDirectory(at: resURL, includingPropertiesForKeys: nil)) ?? []
                    for item in items {
                        let dst = stagingDir.appending(path: item.lastPathComponent)
                        try? FileManager.default.copyItem(at: item, to: dst)
                    }
                }
                let versionMeta = """
                {"version":"\(appVersion)","buildNumber":\(nextBuild),"builtAt":"\(ISO8601DateFormatter().string(from: .now))"}
                """
                try versionMeta.write(to: stagingDir.appending(path: "worker_version.json"), atomically: true, encoding: .utf8)

                // Mac에는 영상 분석용으로 이 앱을 함께 보냅니다. 받아쓰기·번역 모델 서비스는 쓰지 않아 뺍니다.
                let macStaging = stagingDir.appendingPathExtension("mac")
                defer { try? FileManager.default.removeItem(at: macStaging) }
                try FileManager.default.copyItem(at: stagingDir, to: macStaging)
                try WorkerWatchdogScript.source.write(to: macStaging.appending(path: "watchdog.py"), atomically: true, encoding: .utf8)
                try Self.addAnalysisApp(from: appBundle, to: macStaging)

                var artifacts: [String: WorkerArtifactDescriptor] = [:]
                for platform in [WorkerDeployPlatform.macosArm64, .windowsX64] {
                    let archiveURL = versionDir.appending(path: platform.archiveFilename)
                    try? FileManager.default.removeItem(at: archiveURL)
                    let proc = Process()
                    if platform == .macosArm64 {
                        // 실행 권한과 심볼릭 링크를 지키려면 ditto로 묶어야 합니다.
                        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                        proc.arguments = ["-c", "-k", "--norsrc", macStaging.path, archiveURL.path]
                    } else {
                        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
                        proc.currentDirectoryURL = stagingDir
                        proc.arguments = ["-r", "-q", archiveURL.path, "."]
                    }
                    try proc.run()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else {
                        throw VideoLingoError.modelUnavailable("워커 ZIP 패키징 실패(\(platform.rawValue))")
                    }
                    let data = try Data(contentsOf: archiveURL)
                    let hash = WorkerDeployCrypto.sha256Hex(of: data)
                    let sig = WorkerDeployCrypto.signArtifact(version: appVersion, platform: platform, sha256: hash, signingKey: key)
                    artifacts[platform.rawValue] = WorkerArtifactDescriptor(
                        url: "/releases/\(appVersion)-b\(nextBuild)/\(platform.archiveFilename)",
                        sha256: hash,
                        sizeBytes: Int64(data.count),
                        signature: sig
                    )
                }

                let newManifest = WorkerReleaseManifest(
                    releaseVersion: appVersion,
                    buildNumber: nextBuild,
                    publishedAt: .now,
                    autoUpdatePolicy: policy,
                    releaseNotes: "마스터 노트북에서 생성된 워커 릴리즈 v\(appVersion) (Build \(nextBuild))",
                    artifacts: artifacts
                )

                await MainActor.run {
                    self.manifest = newManifest
                    self.saveManifest(newManifest)
                    self.isPackaging = false
                    self.statusMessage = "✅ 워커 배포 패키지 v\(appVersion) (Build \(nextBuild)) 생성 및 서명 완료"
                }
            } catch {
                await MainActor.run {
                    self.isPackaging = false
                    self.lastError = "패키지 생성 실패: \(error.localizedDescription)"
                }
            }
        }
    }

    /// 앱을 복사해 분석에 필요 없는 부분을 빼고 다시 서명합니다. 내용이 바뀐 앱은 서명을 고쳐야 다른 Mac에서 실행됩니다.
    nonisolated static func addAnalysisApp(from app: URL, to folder: URL) throws {
        guard app.pathExtension == "app" else { return }
        let copy = folder.appending(path: "VAutoLang.app")
        try runTool("/usr/bin/ditto", ["--norsrc", "--noextattr", app.path, copy.path])
        for unused in ["Contents/XPCServices", "Contents/Resources/ManagedRuntime/llama-server", "Contents/Resources/ManagedRuntime/whisper-server"] {
            let url = copy.appending(path: unused)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        try runTool("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", copy.path])
    }

    nonisolated private static func runTool(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw VideoLingoError.modelUnavailable("워커용 앱 준비 실패(\(URL(filePath: path).lastPathComponent))")
        }
    }

    // MARK: - 중앙 마스터 푸시 & 롤링 OTA 업데이트 오케스트레이터

    func pushUpdate(to workerID: UUID) {
        guard let manifest else {
            lastError = "먼저 ‘최신 워커 패키지 생성’으로 배포 패키지를 만들어 주세요."
            return
        }
        guard let idx = pairedWorkers.firstIndex(where: { $0.id == workerID }) else { return }
        let worker = pairedWorkers[idx]
        pairedWorkers[idx].updateState = .downloading
        pairedWorkers[idx].lastError = nil
        savePairedWorkers()

        let manifestURL = "\(masterBaseURL)/v1/deploy/manifest.json"
        let cmd = WorkerAdminUpdateCommand(
            targetVersion: manifest.releaseVersion,
            buildNumber: manifest.buildNumber,
            manifestURL: manifestURL,
            drainTimeoutSeconds: 60
        )

        Task { [weak self] in
            guard let self else { return }
            do {
                try await Self.sendAdminUpdate(to: worker, command: cmd)
                self.statusMessage = "워커 '\(worker.name)'에 v\(manifest.releaseVersion) (Build \(manifest.buildNumber)) 업데이트 명령을 전송했습니다."
            } catch {
                if let i = self.pairedWorkers.firstIndex(where: { $0.id == workerID }) {
                    self.pairedWorkers[i].updateState = .failed
                    self.pairedWorkers[i].lastError = error.localizedDescription
                    self.savePairedWorkers()
                }
                self.lastError = "워커 '\(worker.name)' 업데이트 요청 실패: \(error.localizedDescription)"
            }
        }
    }

    func rollingUpdateAllOutdatedWorkers() {
        let targets = outdatedOnlineWorkers
        guard !targets.isEmpty else {
            statusMessage = "업데이트가 필요한 온라인 워커가 없습니다."
            return
        }
        guard let manifest else { return }
        isRollingUpdating = true
        lastError = nil
        let manifestURL = "\(masterBaseURL)/v1/deploy/manifest.json"
        let cmd = WorkerAdminUpdateCommand(
            targetVersion: manifest.releaseVersion,
            buildNumber: manifest.buildNumber,
            manifestURL: manifestURL,
            drainTimeoutSeconds: 60
        )

        Task { [weak self] in
            guard let self else { return }
            var okCount = 0
            for (idx, worker) in targets.enumerated() {
                self.statusMessage = "롤링 업데이트 진행 중 (\(idx + 1)/\(targets.count)): '\(worker.name)'…"
                if let i = self.pairedWorkers.firstIndex(where: { $0.id == worker.id }) {
                    self.pairedWorkers[i].updateState = .downloading
                }
                do {
                    try await Self.sendAdminUpdate(to: worker, command: cmd)
                    okCount += 1
                    try? await Task.sleep(for: .seconds(2))
                } catch {
                    if let i = self.pairedWorkers.firstIndex(where: { $0.id == worker.id }) {
                        self.pairedWorkers[i].updateState = .failed
                        self.pairedWorkers[i].lastError = error.localizedDescription
                    }
                }
            }
            self.savePairedWorkers()
            self.isRollingUpdating = false
            self.statusMessage = "롤링 업데이트 요청 완료 (\(okCount)/\(targets.count)대 수락)"
        }
    }

    private static func sendAdminUpdate(to worker: PairedWorkerNode, command: WorkerAdminUpdateCommand) async throws {
        guard let url = URL(string: "\(worker.adminBaseURL)/v1/admin/update") else {
            throw VideoLingoError.invalidPayload
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(worker.workerToken)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONEncoder().encode(command)
        let (_, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw VideoLingoError.modelUnavailable("워커 응답 오류 (HTTP \(code))")
        }
    }

    // MARK: - HTTP 요청 처리기

    private func handleConnection(_ conn: NWConnection) async {
        defer { conn.cancel() }
        guard let rawRequest = await receiveRequest(on: conn), !rawRequest.isEmpty else { return }
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerEnd = rawRequest.range(of: delimiter) else { return }
        let headerStr = String(decoding: rawRequest[..<headerEnd.lowerBound], as: UTF8.self)
        let bodyData = Data(rawRequest[headerEnd.upperBound...])
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let rawTarget = String(parts[1])
        let targetSplit = rawTarget.split(separator: "?", maxSplits: 1)
        let path = String(targetSplit[0])
        let query = targetSplit.count > 1 ? parseQuery(String(targetSplit[1])) : [:]

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 {
                headers[kv[0].lowercased()] = kv[1].trimmingCharacters(in: .whitespaces)
            }
        }
        let peerIP = Self.extractIPv4(from: conn.endpoint) ?? "127.0.0.1"
        let requestBaseURL: String = {
            if let hostHeader = headers["host"], !hostHeader.isEmpty {
                return "http://\(hostHeader)"
            }
            return masterBaseURL
        }()

        if method == "GET" && (path == "/" || path == "/deploy") {
            let page = WorkerDeployWebPage.html(
                masterBaseURL: requestBaseURL,
                bootstrapToken: bootstrapToken.token,
                expiresAt: bootstrapToken.expiresAt,
                manifest: manifest
            )
            await sendHTTP(conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(page.utf8))
            return
        }

        if method == "GET" && path == "/install.sh" {
            let tok = query["token"] ?? ""
            guard bootstrapToken.isValid(matching: tok) else {
                await sendHTTP(conn, status: "403 Forbidden", contentType: "text/plain; charset=utf-8", body: Data("설치 토큰이 만료되었거나 유효하지 않습니다. 마스터에서 새 링크를 확인하세요.\n".utf8))
                return
            }
            let script = WorkerInstallerScriptBuilder.buildUnixInstallScript(masterBaseURL: requestBaseURL, bootstrapToken: tok)
            await sendHTTP(conn, status: "200 OK", contentType: "text/x-shellscript; charset=utf-8", body: Data(script.utf8))
            return
        }

        if method == "GET" && path == "/install.ps1" {
            let tok = query["token"] ?? ""
            guard bootstrapToken.isValid(matching: tok) else {
                await sendHTTP(conn, status: "403 Forbidden", contentType: "text/plain; charset=utf-8", body: Data("Bootstrap token expired or invalid.\n".utf8))
                return
            }
            let script = WorkerInstallerScriptBuilder.buildWindowsInstallScript(masterBaseURL: requestBaseURL, bootstrapToken: tok)
            await sendHTTP(conn, status: "200 OK", contentType: "text/plain; charset=utf-8", body: Data(script.utf8))
            return
        }

        if method == "GET" && path == "/v1/deploy/manifest.json" {
            guard let manifest, let data = try? Self.isoEncoder.encode(manifest) else {
                await sendHTTP(conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"no_manifest\"}".utf8))
                return
            }
            await sendHTTP(conn, status: "200 OK", contentType: "application/json", body: data)
            return
        }

        if method == "GET" && path.hasPrefix("/releases/") {
            let rel = String(path.dropFirst("/releases/".count))
            guard !rel.contains(".."), !rel.hasPrefix("/") else {
                await sendHTTP(conn, status: "400 Bad Request", contentType: "text/plain", body: Data("invalid path".utf8))
                return
            }
            let fileURL = releasesDirectory.appending(path: rel)
            guard let fileData = try? Data(contentsOf: fileURL) else {
                await sendHTTP(conn, status: "404 Not Found", contentType: "text/plain", body: Data("artifact not found".utf8))
                return
            }
            await sendHTTP(conn, status: "200 OK", contentType: "application/octet-stream", body: fileData)
            return
        }

        if method == "POST" && path == "/v1/deploy/pair" {
            guard let req = try? JSONDecoder().decode(WorkerPairRequest.self, from: bodyData) else {
                await sendHTTP(conn, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"invalid_json\"}".utf8))
                return
            }
            guard bootstrapToken.isValid(matching: req.bootstrapToken) else {
                await sendHTTP(conn, status: "403 Forbidden", contentType: "application/json", body: Data("{\"error\":\"invalid_bootstrap_token\"}".utf8))
                return
            }
            // 같은 기기를 다시 설치하면 번호를 이어 써서 워커 선택이 풀리지 않게 합니다.
            let newWorkerID = pairedWorkers.first { $0.address == peerIP && $0.name == req.name }?.id ?? UUID()
            let newToken = WorkerDeployCrypto.randomHexToken(byteCount: 24)
            let node = PairedWorkerNode(
                id: newWorkerID,
                name: req.name.isEmpty ? "워커 (\(peerIP))" : req.name,
                platform: req.platform,
                address: peerIP,
                workerPort: req.workerPort,
                workerToken: newToken,
                installedVersion: req.installedVersion,
                installedBuild: 0,
                gpuSummary: req.gpuSummary,
                ramGB: req.ramGB,
                activeJobs: 0,
                updateState: .idle
            )
            pairedWorkers.removeAll { $0.address == peerIP && $0.name == node.name }
            pairedWorkers.append(node)
            savePairedWorkers()
            statusMessage = "새 분산 워커 '\(node.name)' (\(peerIP)) 페어링 완료"

            let resp = WorkerPairResponse(
                workerID: newWorkerID,
                workerToken: newToken,
                masterBaseURL: requestBaseURL,
                signingKeyFingerprint: String(WorkerDeployCrypto.sha256Hex(of: Data(signingKey.utf8)).prefix(16)),
                manifestURL: "\(requestBaseURL)/v1/deploy/manifest.json"
            )
            let payload = (try? JSONEncoder().encode(resp)) ?? Data()
            await sendHTTP(conn, status: "200 OK", contentType: "application/json", body: payload)
            return
        }

        if method == "POST" && path == "/v1/deploy/heartbeat" {
            let auth = headers["authorization"] ?? ""
            let bearer = auth.hasPrefix("Bearer ") ? String(auth.dropFirst("Bearer ".count)) : ""
            guard let hb = try? JSONDecoder().decode(WorkerHeartbeatPayload.self, from: bodyData),
                  let idx = pairedWorkers.firstIndex(where: { $0.id == hb.workerID }),
                  WorkerDeployCrypto.constantTimeEquals(pairedWorkers[idx].workerToken, bearer) else {
                await sendHTTP(conn, status: "401 Unauthorized", contentType: "application/json", body: Data("{\"error\":\"unauthorized\"}".utf8))
                return
            }
            pairedWorkers[idx].installedVersion = hb.installedVersion
            pairedWorkers[idx].installedBuild = hb.buildNumber
            pairedWorkers[idx].activeJobs = hb.activeJobs
            if !hb.gpuSummary.isEmpty { pairedWorkers[idx].gpuSummary = hb.gpuSummary }
            if hb.ramGB > 0 { pairedWorkers[idx].ramGB = hb.ramGB }
            pairedWorkers[idx].updateState = hb.updateState
            pairedWorkers[idx].lastError = hb.lastError
            pairedWorkers[idx].lastSeenAt = .now
            savePairedWorkers()
            await sendHTTP(conn, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8))
            return
        }

        await sendHTTP(conn, status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8))
    }

    // MARK: - Persistence & Networking Helpers

    private static var isoEncoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    private static var isoDecoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private func loadPersistedState() {
        if let data = try? Data(contentsOf: manifestFileURL),
           let loaded = try? Self.isoDecoder.decode(WorkerReleaseManifest.self, from: data) {
            manifest = loaded
            autoUpdatePolicy = loaded.autoUpdatePolicy
        }
        if let data = try? Data(contentsOf: pairedWorkersFileURL),
           let loaded = try? Self.isoDecoder.decode([PairedWorkerNode].self, from: data) {
            pairedWorkers = loaded
        }
    }

    private func saveManifest(_ m: WorkerReleaseManifest) {
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        if let data = try? Self.isoEncoder.encode(m) {
            try? data.write(to: manifestFileURL, options: .atomic)
        }
    }

    private func savePairedWorkers() {
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        if let data = try? Self.isoEncoder.encode(pairedWorkers) {
            try? data.write(to: pairedWorkersFileURL, options: .atomic)
        }
    }

    private func receiveRequest(on conn: NWConnection) async -> Data? {
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        while buffer.count < 262_144 {
            let chunk: Data? = await withCheckedContinuation { continuation in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, _ in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
            guard let chunk, !chunk.isEmpty else { break }
            buffer.append(chunk)
            if let headerEnd = buffer.range(of: delimiter) {
                let headerStr = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
                let contentLength = headerStr.components(separatedBy: "\r\n").compactMap { line -> Int? in
                    let kv = line.split(separator: ":", maxSplits: 1)
                    guard kv.count == 2, kv[0].lowercased() == "content-length" else { return nil }
                    return Int(kv[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
                let bodyCount = buffer.count - headerEnd.upperBound
                if bodyCount >= contentLength { break }
            }
        }
        return buffer.isEmpty ? nil : buffer
    }

    private func sendHTTP(_ conn: NWConnection, status: String, contentType: String, body: Data) async {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
        try? await Task.sleep(for: .milliseconds(80))
    }

    private func parseQuery(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        for pair in raw.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                let v = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                out[k] = v
            }
        }
        return out
    }

    private static func extractIPv4(from endpoint: NWEndpoint) -> String? {
        if case .hostPort(let host, _) = endpoint {
            let raw = "\(host)"
            if let pct = raw.firstIndex(of: "%") { return String(raw[..<pct]) }
            return raw.replacingOccurrences(of: "::ffff:", with: "")
        }
        return nil
    }

    private static func detectAllLANIPv4() -> [NetworkInterfaceAddress] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var out: [NetworkInterfaceAddress] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            if (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
               (flags & IFF_LOOPBACK) == 0,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    let name = String(cString: current.pointee.ifa_name)
                    if !ip.hasPrefix("169.254.") {
                        out.append(NetworkInterfaceAddress(interfaceName: name, ip: ip))
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return out.sorted { lhs, rhs in
            let lPref = lhs.ip.hasPrefix("192.168.") ? 0 : (lhs.interfaceName.hasPrefix("en") ? 1 : 2)
            let rPref = rhs.ip.hasPrefix("192.168.") ? 0 : (rhs.interfaceName.hasPrefix("en") ? 1 : 2)
            if lPref != rPref { return lPref < rPref }
            return lhs.interfaceName < rhs.interfaceName
        }
    }
}
