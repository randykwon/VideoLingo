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
    /// 켜 두면 앱을 열 때 배포 서버도 함께 시작합니다.
    var startsWithApp = UserDefaults.standard.bool(forKey: "workerDeployStartsWithApp") {
        didSet { UserDefaults.standard.set(startsWithApp, forKey: "workerDeployStartsWithApp") }
    }
    private(set) var isRunning = false
    private(set) var availableLANAddresses: [NetworkInterfaceAddress] = []
    var lanAddress: String = "127.0.0.1"
    private(set) var bootstrapToken: WorkerBootstrapToken
    /// 지금 배포 중인(워커가 받을) 버전입니다.
    private(set) var manifest: WorkerReleaseManifest?
    /// 보관 중인 모든 배포본, 최근 것부터.
    private(set) var releases: [WorkerReleaseManifest] = []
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
    /// 다른 컴퓨터에 나눠 줄 대량번역 서버 파일입니다.
    struct STTPackage: Codable, Equatable {
        var revision: String
        var updatedAt: Date
        var sha256: String
    }
    private(set) var sttPackage: STTPackage?
    private(set) var isFetchingSTT = false
    var isPackaging = false
    var isRollingUpdating = false
    var statusMessage = ""
    var lastError: String?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private let queue = DispatchQueue(label: "com.vvv.VideoLingo.workerDeployServer", qos: .userInitiated)
    @ObservationIgnored private var signingKey: String
    @ObservationIgnored private var sttInstalls: [STTServerInstall] = []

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

    private var installTokenFileURL: URL {
        rootDirectory.appending(path: "install-token")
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

    var sttUnixCommand: String {
        "curl -fsSL \"\(masterBaseURL)/stt/install.sh?token=\(bootstrapToken.token)\" | bash"
    }

    func sttInstallURL(model: STTServerModel? = nil, speech: SpeechEngine? = nil, vision: VisionModel? = nil, voiceprint: Bool = false) -> String {
        "\(masterBaseURL)/stt/install.sh?token=\(bootstrapToken.token)" + (model.map { "&model=\($0.rawValue)" } ?? "") + (speech.map { "&speech=\($0.rawValue)" } ?? "") + (vision.map { "&vision=\($0.rawValue)" } ?? "") + (voiceprint ? "&voiceprint=1" : "")
    }

    /// 설치 스크립트가 앱에 들어 있어, 앱을 바꾸면 예전에 만든 묶음은 낡은 것입니다.
    var sttPackageIsOutdated: Bool {
        guard let sttPackage else { return true }
        return runningAppBuiltAt.map { sttPackage.updatedAt < $0 } ?? false
    }

    var sttWindowsCommand: String {
        "irm \"\(masterBaseURL)/stt/install.ps1?token=\(bootstrapToken.token)\" | iex"
    }

    var outdatedOnlineWorkers: [PairedWorkerNode] {
        pairedWorkers.filter { $0.isOnline() && $0.needsUpdate(comparedTo: release(for: $0)) }
    }

    /// 이 워커가 받을 버전입니다. 따로 고정하지 않았으면 배포 중인 버전입니다.
    func release(for worker: PairedWorkerNode) -> WorkerReleaseManifest? {
        worker.pinnedRelease.flatMap { id in releases.first { $0.id == id } } ?? manifest
    }

    /// 이 워커만 다른 버전에 고정하거나(nil이면 해제) 그 버전으로 바로 바꿉니다. 다시 켜져도 고정한 버전을 지킵니다.
    func pinRelease(_ id: String?, for workerID: UUID) {
        guard let index = pairedWorkers.firstIndex(where: { $0.id == workerID }),
              id == nil || releases.contains(where: { $0.id == id }) else { return }
        pairedWorkers[index].pinnedRelease = id
        savePairedWorkers()
        if pairedWorkers[index].needsUpdate(comparedTo: release(for: pairedWorkers[index])) { pushUpdate(to: workerID) }
    }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = support.appending(path: "VideoLingo/WorkerDeploy", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 앱을 다시 켜도 이미 나눠 준 설치 주소가 그대로 열리게 합니다.
        bootstrapToken = .load(from: dir.appending(path: "install-token"))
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
                        self.statusMessage = "배포 웹서비스를 시작했습니다."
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
            if sttPackageIsOutdated { Task { await fetchSTTServer() } }
        } catch {
            lastError = "배포 웹서버를 시작하지 못했습니다: \(error.localizedDescription)"
        }
    }

    /// 앱을 열 때 한 번 부릅니다.
    func startWithAppIfNeeded() {
        if startsWithApp { start() }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        statusMessage = "배포 웹서비스를 중지했습니다."
    }

    func regenerateBootstrapToken() {
        bootstrapToken = .create(at: installTokenFileURL)
        statusMessage = "새 설치 주소를 만들었습니다. 이전 주소와 명령은 더 이상 쓸 수 없습니다."
    }

    func removePairedWorker(id: UUID) {
        pairedWorkers.removeAll { $0.id == id }
        savePairedWorkers()
        statusMessage = "선택한 워커의 페어링을 해제했습니다."
    }

    // MARK: - 대량번역 서버 파일

    private var sttDirectory: URL { rootDirectory.appending(path: "stt-server", directoryHint: .isDirectory) }
    var sttZipURL: URL { sttDirectory.appending(path: "VAutoLang-STT-Server.zip") }

    /// 서버 소스를 이 Mac의 GitHub 로그인으로 받아 설치 묶음을 만듭니다. 저장소가 비공개라 다른 컴퓨터는 직접 받을 수 없습니다.
    @discardableResult
    func fetchSTTServer(
        from repository: String = "https://github.com/randykwon/STTLMMServer.git",
        scripts: URL? = Bundle.main.resourceURL?.appending(path: "RemoteWorker")
    ) async -> Bool {
        guard !isFetchingSTT else { return false }
        isFetchingSTT = true
        defer { isFetchingSTT = false }
        lastError = nil
        statusMessage = "대량번역 서버 파일을 받는 중…"
        let directory = sttDirectory
        do {
            sttPackage = try await Task.detached(priority: .userInitiated) {
                try Self.makeSTTPackage(from: repository, scripts: scripts, in: directory)
            }.value
            statusMessage = "대량번역 서버 파일을 준비했습니다."
            return true
        } catch {
            statusMessage = ""
            lastError = "대량번역 서버 파일을 받지 못했습니다: \(error.localizedDescription)"
            return false
        }
    }

    nonisolated private static func makeSTTPackage(from repository: String, scripts: URL?, in directory: URL) throws -> STTPackage {
        let fm = FileManager.default
        guard let scripts, fm.fileExists(atPath: scripts.appending(path: "install.sh").path) else {
            throw VideoLingoError.modelUnavailable("앱에 설치 스크립트가 없습니다")
        }
        try fm.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        let work = directory.deletingLastPathComponent().appending(path: ".stt-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: work) }
        let clone = work.appending(path: "source"), output = work.appending(path: "output")
        let folder = work.appending(path: "package/VAutoLang-STT-Server")
        for made in [output, folder] { try fm.createDirectory(at: made, withIntermediateDirectories: true) }

        try runTool("/usr/bin/git", ["-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=30", "clone", "--quiet", "--depth", "1", repository, clone.path],
                    failure: "GitHub에서 받지 못했습니다. 인터넷 연결과 이 Mac의 GitHub 로그인을 확인하세요")
        for item in try fm.contentsOfDirectory(at: scripts, includingPropertiesForKeys: nil) where item.lastPathComponent != ".DS_Store" {
            try fm.copyItem(at: item, to: folder.appending(path: item.lastPathComponent))
        }
        // 저장소의 config에는 API 키 목록이 있어 실행에 필요한 소스만 넣습니다.
        try runTool("/usr/bin/git", ["-C", clone.path, "archive", "--format=tar.gz", "-o", folder.appending(path: "server.tar.gz").path,
                                     "HEAD", "pyproject.toml", "README.md", "src"], failure: "서버 파일을 묶지 못했습니다")
        let head = try String(contentsOf: clone.appending(path: ".git/HEAD"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let revision = head.hasPrefix("ref: ")
            ? (try? String(contentsOf: clone.appending(path: ".git/" + head.dropFirst(5)), encoding: .utf8)) ?? "" : head

        let archive = output.appending(path: "package.tar.gz")
        try runTool("/usr/bin/tar", ["--no-xattrs", "--no-mac-metadata", "-czf", archive.path, "-C", folder.path, "."], failure: "설치 묶음을 만들지 못했습니다")
        try runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--keepParent", folder.path, output.appending(path: "VAutoLang-STT-Server.zip").path],
                    failure: "설치 묶음을 만들지 못했습니다")
        // 설치 스크립트만 바뀌어도 워커가 새 파일이 있는 것을 알도록 스크립트의 지문을 함께 적습니다.
        let names = try fm.contentsOfDirectory(atPath: scripts.path).filter { $0 != ".DS_Store" }.sorted()
        let contents = names.reduce(into: Data()) { $0 += Data($1.utf8) + ((try? Data(contentsOf: scripts.appending(path: $1))) ?? Data()) }
        let package = STTPackage(revision: String(revision.prefix(7)) + WorkerDeployCrypto.sha256Hex(of: contents).prefix(5), updatedAt: .now,
                                 sha256: WorkerDeployCrypto.sha256Hex(of: try Data(contentsOf: archive)))
        try isoEncoder.encode(package).write(to: output.appending(path: "info.json"))
        if fm.fileExists(atPath: directory.path) {
            _ = try fm.replaceItemAt(directory, withItemAt: output)
        } else {
            try fm.moveItem(at: output, to: directory)
        }
        return package
    }

    private func beginSTTInstall() -> STTServerInstall {
        let install = STTServerInstall()
        sttInstalls.removeAll { Date.now.timeIntervalSince($0.createdAt) > 24 * 3600 }
        sttInstalls = Array(sttInstalls.suffix(49)) + [install]
        // 앱을 다시 켜도 진행 중이던 설치가 등록되도록 이 사용자만 읽을 수 있게 저장합니다.
        let url = rootDirectory.appending(path: "stt_installs.json")
        if let data = try? Self.isoEncoder.encode(sttInstalls), (try? data.write(to: url, options: .atomic)) != nil {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        return install
    }

    // MARK: - 버전별 배포

    /// 지금 실행 중인 앱의 빌드 시각입니다.
    let runningAppBuiltAt = WorkerDeployServer.builtAt(Bundle.main.bundleURL)

    var suggestedVersion: String {
        let app = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        return WorkerReleaseVersion.next(app: app, published: releases.map(\.releaseVersion))
    }

    /// 실행 중인 앱과 같은 빌드로 만든 배포본입니다.
    var releaseOfRunningApp: WorkerReleaseManifest? {
        guard let built = runningAppBuiltAt else { return nil }
        return releases.first { release in
            release.app != nil && release.appBuiltAt.map { abs($0.timeIntervalSince(built)) < 1 } == true
        }
    }

    /// 앱을 새 버전으로 묶어 배포 목록에 올리고, 워커가 받을 버전으로 정합니다.
    @discardableResult
    func publishRelease(version: String, notes: String, app: URL = Bundle.main.bundleURL) async -> Bool {
        guard !isPackaging else { return false }
        let version = version.trimmingCharacters(in: .whitespaces)
        if let problem = WorkerReleaseVersion.problem(version, published: releases.map(\.releaseVersion)) {
            lastError = problem
            return false
        }
        isPackaging = true
        defer { isPackaging = false }
        lastError = nil
        statusMessage = "v\(version) 배포본을 만드는 중…"
        let build = (releases.map(\.buildNumber).max() ?? 0) + 1
        let notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = releasesDirectory, key = signingKey, policy = autoUpdatePolicy
        do {
            let release = try await Task.detached(priority: .userInitiated) {
                try Self.makeRelease(version: version, build: build, notes: notes, policy: policy, app: app, key: key, in: directory)
            }.value
            releases.insert(release, at: 0)
            manifest = release
            saveManifest(release)
            statusMessage = "v\(version) (Build \(build)) 배포를 시작했습니다."
            return true
        } catch {
            statusMessage = ""
            lastError = "배포본 생성 실패: \(error.localizedDescription)"
            return false
        }
    }

    /// 예전 버전이나 새 버전 중 워커가 받을 버전을 고릅니다. 실제 설치는 업데이트 단추를 누를 때 합니다.
    func activateRelease(_ id: String) {
        guard var release = releases.first(where: { $0.id == id }), release.id != manifest?.id else { return }
        release.autoUpdatePolicy = autoUpdatePolicy
        manifest = release
        saveManifest(release)
        lastError = nil
        statusMessage = "이제 워커는 v\(release.releaseVersion) (Build \(release.buildNumber))을(를) 받습니다."
    }

    func deleteRelease(_ id: String) {
        guard let release = releases.first(where: { $0.id == id }), release.id != manifest?.id else { return }
        if let user = pairedWorkers.first(where: { $0.pinnedRelease == id }) {
            lastError = "'\(user.name)'이(가) v\(release.releaseVersion)에 고정되어 있어 지울 수 없습니다. 워커 관리에서 고정을 먼저 해제하세요."
            return
        }
        do {
            try FileManager.default.removeItem(at: releasesDirectory.appending(path: release.id))
            releases.removeAll { $0.id == id }
            lastError = nil
            statusMessage = "v\(release.releaseVersion) 배포본을 지웠습니다."
        } catch {
            lastError = "배포본을 지우지 못했습니다: \(error.localizedDescription)"
        }
    }

    nonisolated private static func builtAt(_ app: URL) -> Date? {
        guard let binary = Bundle(url: app)?.executableURL else { return nil }
        // Debug 빌드는 실제 코드가 옆의 debug.dylib에 있습니다.
        let code = binary.appendingPathExtension("debug.dylib")
        let url = FileManager.default.fileExists(atPath: code.path) ? code : binary
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// 임시 폴더에서 다 만든 뒤 한 번에 옮겨, 중간에 실패해도 반쪽짜리 버전이 남지 않습니다.
    nonisolated private static func makeRelease(
        version: String, build: Int, notes: String, policy: WorkerAutoUpdatePolicy, app: URL, key: String, in directory: URL
    ) throws -> WorkerReleaseManifest {
        guard app.pathExtension == "app", let built = builtAt(app) else {
            throw VideoLingoError.modelUnavailable("배포할 앱을 찾지 못했습니다")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let work = directory.appending(path: ".making-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: work) }
        let output = work.appending(path: "output"), common = work.appending(path: "common")
        let mac = work.appending(path: "mac"), full = work.appending(path: "full")
        for folder in [output, common, full] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }

        if let bundled = Bundle(url: app)?.resourceURL?.appending(path: "RemoteWorker"), fm.fileExists(atPath: bundled.path) {
            for item in try fm.contentsOfDirectory(at: bundled, includingPropertiesForKeys: nil) {
                try fm.copyItem(at: item, to: common.appending(path: item.lastPathComponent))
            }
        }
        let meta = #"{"version":"\#(version)","buildNumber":\#(build),"builtAt":"\#(ISO8601DateFormatter().string(from: .now))"}"#
        try meta.write(to: common.appending(path: "worker_version.json"), atomically: true, encoding: .utf8)

        // 다른 Mac에 설치하는 전체 앱입니다. 배포 버전을 적고 바깥 서명만 고칩니다.
        let copy = full.appending(path: "VAutoLang.app")
        try runTool("/usr/bin/ditto", ["--norsrc", "--noextattr", app.path, copy.path])
        let plist = copy.appending(path: "Contents/Info.plist").path
        try runTool("/usr/libexec/PlistBuddy", ["-c", "Set :CFBundleShortVersionString \(version)", "-c", "Set :CFBundleVersion \(build)", plist])
        try runTool("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", "--preserve-metadata=identifier,entitlements,flags", copy.path])
        try runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", copy.path])

        // Mac 워커에는 영상 분석용으로 앱을 함께 보냅니다. 받아쓰기·번역 모델 서비스는 쓰지 않아 뺍니다.
        try fm.copyItem(at: common, to: mac)
        try WorkerWatchdogScript.source.write(to: mac.appending(path: "watchdog.py"), atomically: true, encoding: .utf8)
        try addAnalysisApp(from: copy, to: mac)

        let id = "\(version)-b\(build)"
        func artifact(_ name: String, _ platform: WorkerDeployPlatform) throws -> WorkerArtifactDescriptor {
            let data = try Data(contentsOf: output.appending(path: name), options: .mappedIfSafe)
            let hash = WorkerDeployCrypto.sha256Hex(of: data)
            return WorkerArtifactDescriptor(
                url: "/releases/\(id)/\(name)", sha256: hash, sizeBytes: Int64(data.count),
                signature: WorkerDeployCrypto.signArtifact(version: version, platform: platform, sha256: hash, signingKey: key))
        }
        // 실행 권한과 심볼릭 링크를 지키려면 ditto로 묶어야 합니다.
        func pack(_ folder: URL, _ name: String) throws {
            try runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", folder.path, output.appending(path: name).path])
        }
        let appName = "VAutoLang-\(version).zip"
        try pack(full, appName)
        try pack(mac, WorkerDeployPlatform.macosArm64.archiveFilename)
        try pack(common, WorkerDeployPlatform.windowsX64.archiveFilename)
        var artifacts: [String: WorkerArtifactDescriptor] = [:]
        for platform in [WorkerDeployPlatform.macosArm64, .windowsX64] {
            artifacts[platform.rawValue] = try artifact(platform.archiveFilename, platform)
        }
        let release = WorkerReleaseManifest(
            releaseVersion: version, buildNumber: build, autoUpdatePolicy: policy, releaseNotes: notes,
            artifacts: artifacts, app: try artifact(appName, .macosArm64), appBuiltAt: built)
        try isoEncoder.encode(release).write(to: output.appending(path: "manifest.json"))
        let final = directory.appending(path: id)
        // 목록에 없는 같은 이름의 폴더는 예전 방식이 남긴 것이라 덮어쓰지 않고 알립니다.
        guard !fm.fileExists(atPath: final.path) else {
            throw VideoLingoError.modelUnavailable("같은 이름의 배포 폴더가 이미 있습니다(\(id))")
        }
        try fm.moveItem(at: output, to: final)
        return release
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

    nonisolated private static func runTool(_ path: String, _ arguments: [String], failure: String? = nil) throws {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        // 화면이 없는 곳에서 비밀번호를 물으며 멈추지 않게 합니다.
        process.environment = ProcessInfo.processInfo.environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { $1 }
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw VideoLingoError.modelUnavailable(failure ?? "워커용 앱 준비 실패(\(URL(filePath: path).lastPathComponent))")
        }
    }

    // MARK: - 중앙 마스터 푸시 & 롤링 OTA 업데이트 오케스트레이터

    func pushUpdate(to workerID: UUID) {
        guard let idx = pairedWorkers.firstIndex(where: { $0.id == workerID }) else { return }
        guard let manifest = release(for: pairedWorkers[idx]) else {
            lastError = "먼저 배포 센터에서 앱을 새 버전으로 배포해 주세요."
            return
        }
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
        guard manifest != nil else { return }
        isRollingUpdating = true
        lastError = nil
        let manifestURL = "\(masterBaseURL)/v1/deploy/manifest.json"

        Task { [weak self] in
            guard let self else { return }
            var okCount = 0
            for (idx, worker) in targets.enumerated() {
                guard let release = self.release(for: worker) else { continue }
                let cmd = WorkerAdminUpdateCommand(targetVersion: release.releaseVersion, buildNumber: release.buildNumber,
                                                   manifestURL: manifestURL, drainTimeoutSeconds: 60)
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
                // 설치 명령은 이 Mac 화면의 주소나 QR로 연 사람에게만 보여 줍니다.
                bootstrapToken: bootstrapToken.isValid(matching: query["token"] ?? "") ? bootstrapToken.token : nil,
                sttPackage: sttPackage,
                manifest: manifest,
                releases: releases
            )
            await sendHTTP(conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(page.utf8))
            return
        }

        if method == "GET" && path == "/install.sh" {
            let tok = query["token"] ?? ""
            guard bootstrapToken.isValid(matching: tok) else {
                await sendHTTP(conn, status: "403 Forbidden", contentType: "text/plain; charset=utf-8", body: Data("설치 주소가 바뀌었습니다. 배포 센터에서 새 명령을 복사하세요.\n".utf8))
                return
            }
            let script = WorkerInstallerScriptBuilder.buildUnixInstallScript(masterBaseURL: requestBaseURL, bootstrapToken: tok)
            await sendHTTP(conn, status: "200 OK", contentType: "text/x-shellscript; charset=utf-8", body: Data(script.utf8))
            return
        }

        if method == "GET" && path == "/install.ps1" {
            let tok = query["token"] ?? ""
            guard bootstrapToken.isValid(matching: tok) else {
                await sendHTTP(conn, status: "403 Forbidden", contentType: "text/plain; charset=utf-8", body: Data("This install address is no longer valid. Copy a new command from the deploy center.\n".utf8))
                return
            }
            let script = WorkerInstallerScriptBuilder.buildWindowsInstallScript(masterBaseURL: requestBaseURL, bootstrapToken: tok)
            await sendHTTP(conn, status: "200 OK", contentType: "text/plain; charset=utf-8", body: Data(script.utf8))
            return
        }

        if method == "GET" && path.hasPrefix("/stt/") {
            let text = "text/plain; charset=utf-8"
            guard bootstrapToken.isValid(matching: query["token"] ?? "") else {
                await sendHTTP(conn, status: "403 Forbidden", contentType: text, body: Data("설치 주소가 바뀌었습니다. 배포 센터에서 새 명령을 복사하세요.\n".utf8))
                return
            }
            guard let sttPackage else {
                await sendHTTP(conn, status: "503 Service Unavailable", contentType: text, body: Data("배포 센터에서 대량번역 서버 파일을 먼저 받아 주세요.\n".utf8))
                return
            }
            let token = bootstrapToken.token
            switch path {
            case "/stt/install.sh":
                let script = STTServerInstallScript.unix(masterBaseURL: requestBaseURL, token: token, install: beginSTTInstall(), sha256: sttPackage.sha256,
                                                         model: query["model"].flatMap(STTServerModel.init), speech: query["speech"].flatMap(SpeechEngine.init), vision: query["vision"].flatMap(VisionModel.init), voiceprint: query["voiceprint"] == "1", revision: sttPackage.revision)
                await sendHTTP(conn, status: "200 OK", contentType: text, body: Data(script.utf8))
            case "/stt/install.ps1":
                let script = STTServerInstallScript.windows(masterBaseURL: requestBaseURL, token: token, install: beginSTTInstall(), sha256: sttPackage.sha256)
                await sendHTTP(conn, status: "200 OK", contentType: text, body: Data(script.utf8))
            case "/stt/package.tar.gz", "/stt/VAutoLang-STT-Server.zip":
                let file = try? Data(contentsOf: sttDirectory.appending(path: String(path.dropFirst("/stt/".count))))
                await sendHTTP(conn, status: file == nil ? "404 Not Found" : "200 OK", contentType: "application/octet-stream", body: file ?? Data())
            default:
                await sendHTTP(conn, status: "404 Not Found", contentType: text, body: Data("Not Found".utf8))
            }
            return
        }

        if method == "POST" && path == "/v1/deploy/stt-ready" {
            let text = "text/plain; charset=utf-8"
            let auth = headers["authorization"] ?? ""
            guard let ready = try? JSONDecoder().decode(STTServerReady.self, from: bodyData), (1...65_535).contains(ready.port),
                  let install = sttInstalls.first(where: { $0.id == ready.id }),
                  auth.hasPrefix("Bearer "), install.accepts(key: String(auth.dropFirst("Bearer ".count))) else {
                await sendHTTP(conn, status: "401 Unauthorized", contentType: text, body: Data("설치 정보가 만료되었습니다. 새 설치 명령으로 다시 실행하세요.".utf8))
                return
            }
            do {
                try await RemoteWorkerPool.shared.registerInstalled(name: ready.name, address: "http://\(peerIP):\(ready.port)", token: install.apiKey)
                statusMessage = "대량번역 서버 '\(ready.name)' (\(peerIP):\(ready.port))을(를) 등록했습니다."
                await sendHTTP(conn, status: "200 OK", contentType: text, body: Data("ok".utf8))
            } catch {
                lastError = "대량번역 서버 '\(ready.name)' (\(peerIP):\(ready.port)) 연결 실패: \(error.localizedDescription)"
                await sendHTTP(conn, status: "200 OK", contentType: text, body: Data("이 컴퓨터에 연결하지 못했습니다(\(error.localizedDescription))".utf8))
            }
            return
        }

        if method == "GET" && path == "/v1/deploy/manifest.json" {
            // 예전 관리 프로그램은 번호를 보내지 않아 주소로 알아봅니다.
            let worker = pairedWorkers.first { $0.id.uuidString == headers["x-worker-id"]?.uppercased() }
                ?? (headers["x-worker-id"] == nil ? pairedWorkers.first { $0.address == peerIP } : nil)
            guard let served = worker.flatMap({ release(for: $0) }) ?? manifest, let data = try? Self.isoEncoder.encode(served) else {
                await sendHTTP(conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"no_manifest\"}".utf8))
                return
            }
            await sendHTTP(conn, status: "200 OK", contentType: "application/json", body: data)
            return
        }

        if method == "GET" && path.hasPrefix("/releases/") {
            let rel = String(path.dropFirst("/releases/".count))
            guard !rel.contains(".."), !rel.hasPrefix("/"), !rel.hasPrefix(".") else {
                await sendHTTP(conn, status: "400 Bad Request", contentType: "text/plain", body: Data("invalid path".utf8))
                return
            }
            let fileURL = releasesDirectory.appending(path: rel)
            guard let fileData = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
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
            let known = pairedWorkers.first { $0.address == peerIP && $0.name == req.name }
            let newWorkerID = known?.id ?? UUID()
            let newToken = WorkerDeployCrypto.randomHexToken(byteCount: 24)
            var node = PairedWorkerNode(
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
            node.pinnedRelease = known?.pinnedRelease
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
            // 재부팅하면 공유기가 다른 IP를 줄 수 있습니다. 연결 토큰이 맞는 신호이므로 보낸 주소를 새 주소로 씁니다.
            let oldAddress = pairedWorkers[idx].address
            let moved = oldAddress != peerIP && !peerIP.contains(":")
            if moved {
                pairedWorkers[idx].address = peerIP
                statusMessage = "'\(pairedWorkers[idx].name)'의 주소가 바뀌어 다시 연결합니다 (\(oldAddress) → \(peerIP))"
            }
            savePairedWorkers()
            if moved { RemoteWorkerPool.shared.move(from: oldAddress, to: peerIP) }
            await sendHTTP(conn, status: "200 OK", contentType: "application/json", body: Data("{\"ok\":true}".utf8))
            return
        }

        await sendHTTP(conn, status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8))
    }

    // MARK: - Persistence & Networking Helpers

    nonisolated private static var isoEncoder: JSONEncoder {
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
        if let data = try? Data(contentsOf: sttDirectory.appending(path: "info.json")) {
            sttPackage = try? Self.isoDecoder.decode(STTPackage.self, from: data)
        }
        sttInstalls = SafeFile.load([STTServerInstall].self, from: rootDirectory.appending(path: "stt_installs.json"), decoder: Self.isoDecoder) ?? []
        let folders = (try? FileManager.default.contentsOfDirectory(at: releasesDirectory, includingPropertiesForKeys: nil)) ?? []
        releases = folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appending(path: "manifest.json")),
                  let release = try? Self.isoDecoder.decode(WorkerReleaseManifest.self, from: data),
                  release.id == folder.lastPathComponent else { return nil }
            return release
        }
        // 예전 방식으로 만든 배포본은 폴더에 정보가 없어, 지금 배포 중인 것만 목록에 올립니다.
        if let manifest, !releases.contains(where: { $0.id == manifest.id }) { releases.append(manifest) }
        releases.sort { $0.buildNumber > $1.buildNumber }
        if let loaded = SafeFile.load([PairedWorkerNode].self, from: pairedWorkersFileURL, decoder: Self.isoDecoder) {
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
