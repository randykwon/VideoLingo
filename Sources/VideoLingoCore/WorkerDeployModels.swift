import CommonCrypto
import Foundation

// MARK: - 마스터 주도 분산 워커 웹 배포 & 중앙 OTA 업데이터 코어 모델

public enum WorkerDeployPlatform: String, Codable, Sendable, CaseIterable, Identifiable, Hashable {
    case macosArm64 = "macos-arm64"
    case windowsX64 = "windows-x64"
    case linuxX64 = "linux-x64"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .macosArm64: "macOS (Apple Silicon)"
        case .windowsX64: "Windows (64-bit / NVIDIA GPU)"
        case .linuxX64: "Linux (64-bit)"
        }
    }

    public var archiveFilename: String {
        switch self {
        case .macosArm64: "vautolang-worker-macos-arm64.zip"
        case .windowsX64: "vautolang-worker-windows-x64.zip"
        case .linuxX64: "vautolang-worker-linux-x64.tar.gz"
        }
    }
}

public enum WorkerAutoUpdatePolicy: String, Codable, Sendable, CaseIterable, Identifiable {
    case masterPush
    case autoSync

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .masterPush: "마스터 수동 푸시 (권장)"
        case .autoSync: "자동 동기화 (10분 폴링)"
        }
    }
}

public struct WorkerArtifactDescriptor: Codable, Sendable, Equatable, Hashable {
    public var url: String
    public var sha256: String
    public var sizeBytes: Int64
    public var signature: String

    public init(url: String, sha256: String, sizeBytes: Int64, signature: String) {
        self.url = url
        self.sha256 = sha256
        self.sizeBytes = max(0, sizeBytes)
        self.signature = signature
    }
}

/// 배포 버전 번호 규칙입니다.
public enum WorkerReleaseVersion {
    /// "1.2" 또는 "1.2.3"만 받습니다. 폴더 이름과 주소에도 그대로 쓰입니다.
    public static func parse(_ text: String) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
              parts.allSatisfy({ (1...6).contains($0.count) && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        return numbers + Array(repeating: 0, count: 3 - numbers.count)
    }

    public static func isOlder(_ a: String, than b: String) -> Bool {
        (parse(a) ?? [0, 0, 0]).lexicographicallyPrecedes(parse(b) ?? [0, 0, 0])
    }

    /// 앱 버전이 배포한 것보다 새로우면 그 버전을, 아니면 마지막 배포 버전의 끝자리를 하나 올려 제안합니다.
    public static func next(app: String, published: [String]) -> String {
        guard let last = published.compactMap(parse).max(by: { $0.lexicographicallyPrecedes($1) }) else {
            return parse(app) == nil ? "1.0.0" : app
        }
        if let current = parse(app), last.lexicographicallyPrecedes(current) { return app }
        return "\(last[0]).\(last[1]).\(last[2] + 1)"
    }

    /// 배포할 수 없는 번호면 이유를 돌려줍니다.
    public static func problem(_ version: String, published: [String]) -> String? {
        guard let parsed = parse(version) else { return "버전은 1.2.0처럼 숫자와 점으로 적어 주세요." }
        if published.contains(where: { parse($0) == parsed }) { return "v\(version)은(는) 이미 배포했습니다. 다른 번호를 적어 주세요." }
        return nil
    }
}

public struct WorkerReleaseManifest: Codable, Sendable, Equatable, Identifiable {
    public var releaseVersion: String
    public var buildNumber: Int
    public var publishedAt: Date
    public var autoUpdatePolicy: WorkerAutoUpdatePolicy
    public var releaseNotes: String
    public var artifacts: [String: WorkerArtifactDescriptor]
    /// 다른 Mac에 설치하는 전체 앱입니다. 예전에 만든 배포본에는 없습니다.
    public var app: WorkerArtifactDescriptor?
    /// 배포한 앱이 빌드된 시각입니다. 지금 실행 중인 앱을 이미 배포했는지 가려냅니다.
    public var appBuiltAt: Date?

    /// 배포본 폴더 이름이자 구분값입니다.
    public var id: String { "\(releaseVersion)-b\(buildNumber)" }

    public init(
        releaseVersion: String,
        buildNumber: Int,
        publishedAt: Date = .now,
        autoUpdatePolicy: WorkerAutoUpdatePolicy = .masterPush,
        releaseNotes: String = "",
        artifacts: [String: WorkerArtifactDescriptor] = [:],
        app: WorkerArtifactDescriptor? = nil,
        appBuiltAt: Date? = nil
    ) {
        self.releaseVersion = releaseVersion
        self.buildNumber = buildNumber
        self.publishedAt = publishedAt
        self.autoUpdatePolicy = autoUpdatePolicy
        self.releaseNotes = releaseNotes
        self.artifacts = artifacts
        self.app = app
        self.appBuiltAt = appBuiltAt
    }

    public var totalBytes: Int64 {
        artifacts.values.reduce(app?.sizeBytes ?? 0) { $0 + $1.sizeBytes }
    }

    public func artifact(for platform: WorkerDeployPlatform) -> WorkerArtifactDescriptor? {
        artifacts[platform.rawValue]
    }
}

/// 설치 주소에 들어가는 비밀 값입니다. 시간이 지나도 끝나지 않고, 새 주소를 만들 때만 바뀝니다.
public struct WorkerBootstrapToken: Sendable, Equatable {
    public var token: String

    public init(token: String = WorkerDeployCrypto.randomHexToken(byteCount: 16)) {
        self.token = token
    }

    /// 저장해 둔 값을 읽습니다. 없거나 손상됐으면 새로 만들어 이 사용자만 읽을 수 있게 저장합니다.
    public static func load(from file: URL) -> Self {
        if let saved = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           saved.count == 32, saved.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            return Self(token: saved)
        }
        return create(at: file)
    }

    public static func create(at file: URL) -> Self {
        let fresh = Self()
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? Data(fresh.token.utf8).write(to: file, options: .atomic)) != nil {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        return fresh
    }

    public func isValid(matching candidate: String) -> Bool {
        !candidate.isEmpty && WorkerDeployCrypto.constantTimeEquals(token, candidate)
    }
}

public struct WorkerPairRequest: Codable, Sendable, Equatable {
    public var bootstrapToken: String
    public var name: String
    public var platform: WorkerDeployPlatform
    public var workerPort: Int
    public var gpuSummary: String
    public var ramGB: Int
    public var installedVersion: String

    public init(
        bootstrapToken: String,
        name: String,
        platform: WorkerDeployPlatform,
        workerPort: Int = 8891,
        gpuSummary: String = "",
        ramGB: Int = 0,
        installedVersion: String = "0.0.0"
    ) {
        self.bootstrapToken = bootstrapToken
        self.name = name
        self.platform = platform
        self.workerPort = workerPort
        self.gpuSummary = gpuSummary
        self.ramGB = max(0, ramGB)
        self.installedVersion = installedVersion
    }
}

public struct WorkerPairResponse: Codable, Sendable, Equatable {
    public var workerID: UUID
    public var workerToken: String
    public var masterBaseURL: String
    public var signingKeyFingerprint: String
    public var manifestURL: String

    public init(
        workerID: UUID,
        workerToken: String,
        masterBaseURL: String,
        signingKeyFingerprint: String,
        manifestURL: String
    ) {
        self.workerID = workerID
        self.workerToken = workerToken
        self.masterBaseURL = masterBaseURL
        self.signingKeyFingerprint = signingKeyFingerprint
        self.manifestURL = manifestURL
    }
}

public enum WorkerNodeUpdateState: String, Codable, Sendable, Equatable {
    case idle
    case draining
    case downloading
    case restarting
    case updated
    case rolledBack
    case failed

    public var title: String {
        switch self {
        case .idle: "대기"
        case .draining: "작업 마무리 중"
        case .downloading: "패키지 다운로드 중"
        case .restarting: "재시작 · 헬스체크"
        case .updated: "업데이트 완료"
        case .rolledBack: "자동 롤백됨"
        case .failed: "업데이트 실패"
        }
    }
}

public struct WorkerHeartbeatPayload: Codable, Sendable, Equatable {
    public var workerID: UUID
    public var installedVersion: String
    public var buildNumber: Int
    public var activeJobs: Int
    public var gpuSummary: String
    public var ramGB: Int
    public var updateState: WorkerNodeUpdateState
    public var lastError: String?

    public init(
        workerID: UUID,
        installedVersion: String,
        buildNumber: Int = 1,
        activeJobs: Int = 0,
        gpuSummary: String = "",
        ramGB: Int = 0,
        updateState: WorkerNodeUpdateState = .idle,
        lastError: String? = nil
    ) {
        self.workerID = workerID
        self.installedVersion = installedVersion
        self.buildNumber = buildNumber
        self.activeJobs = max(0, activeJobs)
        self.gpuSummary = gpuSummary
        self.ramGB = max(0, ramGB)
        self.updateState = updateState
        self.lastError = lastError
    }
}

public struct PairedWorkerNode: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var platform: WorkerDeployPlatform
    public var address: String
    public var workerPort: Int
    public var workerToken: String
    public var installedVersion: String
    public var installedBuild: Int
    public var gpuSummary: String
    public var ramGB: Int
    public var activeJobs: Int
    public var updateState: WorkerNodeUpdateState
    public var lastError: String?
    public var pairedAt: Date
    public var lastSeenAt: Date
    /// 이 컴퓨터에만 따로 정해 둔 배포본(`WorkerReleaseManifest.id`)입니다. 없으면 배포 중인 버전을 따릅니다.
    public var pinnedRelease: String?

    public init(
        id: UUID = UUID(),
        name: String,
        platform: WorkerDeployPlatform,
        address: String,
        workerPort: Int = 8891,
        workerToken: String,
        installedVersion: String = "1.0.0",
        installedBuild: Int = 1,
        gpuSummary: String = "",
        ramGB: Int = 0,
        activeJobs: Int = 0,
        updateState: WorkerNodeUpdateState = .idle,
        lastError: String? = nil,
        pairedAt: Date = .now,
        lastSeenAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.platform = platform
        self.address = address
        self.workerPort = workerPort
        self.workerToken = workerToken
        self.installedVersion = installedVersion
        self.installedBuild = installedBuild
        self.gpuSummary = gpuSummary
        self.ramGB = ramGB
        self.activeJobs = activeJobs
        self.updateState = updateState
        self.lastError = lastError
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
    }

    public var adminBaseURL: String {
        "http://\(address):\(workerPort)"
    }

    public func isOnline(at now: Date = .now, timeoutSeconds: TimeInterval = 45) -> Bool {
        now.timeIntervalSince(lastSeenAt) <= timeoutSeconds
    }

    public func needsUpdate(comparedTo manifest: WorkerReleaseManifest?) -> Bool {
        guard let manifest else { return false }
        return installedVersion != manifest.releaseVersion || installedBuild != manifest.buildNumber
    }
}

public struct WorkerAdminUpdateCommand: Codable, Sendable, Equatable {
    public var targetVersion: String
    public var buildNumber: Int
    public var manifestURL: String
    public var drainTimeoutSeconds: Int

    public init(targetVersion: String, buildNumber: Int, manifestURL: String, drainTimeoutSeconds: Int = 60) {
        self.targetVersion = targetVersion
        self.buildNumber = buildNumber
        self.manifestURL = manifestURL
        self.drainTimeoutSeconds = max(5, drainTimeoutSeconds)
    }
}

// MARK: - SHA-256 · HMAC-SHA256 무결성 검증 유틸리티

public enum WorkerDeployCrypto {

    public static func sha256Hex(of data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { bytes in
            _ = CC_SHA256(bytes.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func hmacSHA256Hex(message: String, key: String) -> String {
        let keyData = Data(key.utf8)
        let msgData = Data(message.utf8)
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        keyData.withUnsafeBytes { keyBytes in
            msgData.withUnsafeBytes { msgBytes in
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA256),
                    keyBytes.baseAddress, keyData.count,
                    msgBytes.baseAddress, msgData.count,
                    &mac
                )
            }
        }
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func signArtifact(version: String, platform: WorkerDeployPlatform, sha256: String, signingKey: String) -> String {
        let payload = "\(version)|\(platform.rawValue)|\(sha256)"
        return "hmac-sha256:" + hmacSHA256Hex(message: payload, key: signingKey)
    }

    public static func verifyArtifact(
        version: String,
        platform: WorkerDeployPlatform,
        sha256: String,
        signature: String,
        signingKey: String
    ) -> Bool {
        let expected = signArtifact(version: version, platform: platform, sha256: sha256, signingKey: signingKey)
        return constantTimeEquals(expected, signature)
    }

    public static func randomHexToken(byteCount: Int = 24) -> String {
        var bytes = [UInt8](repeating: 0, count: max(8, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in ab.indices { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }
}

// MARK: - OS별 1줄 자동 설치 + Watchdog A/B 슬롯 업데이터 스크립트 빌더

public enum WorkerInstallerScriptBuilder {

    /// macOS / Linux용 원클릭 설치 + 자동 페어링 + Watchdog A/B 슬롯 업데이터(`install.sh`)를 생성합니다.
    public static func buildUnixInstallScript(masterBaseURL: String, bootstrapToken: String) -> String {
        let base = masterBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return """
        #!/usr/bin/env bash
        set -euo pipefail

        MASTER_URL="\(base)"
        BOOTSTRAP_TOKEN="\(bootstrapToken)"
        OS_NAME="$(uname -s)"
        ARCH_NAME="$(uname -m)"
        if [ "$OS_NAME" = "Darwin" ]; then
          PLATFORM="macos-arm64"
          BASE_DIR="$HOME/Library/Application Support/VAutoLangWorker"
          if ! xcode-select -p >/dev/null 2>&1; then
            echo "✗ 명령줄 도구(Python 3 포함)가 필요합니다. 설치 창이 열리면 설치를 마친 뒤 이 명령을 다시 실행하세요." >&2
            xcode-select --install || true
            exit 1
          fi
        else
          PLATFORM="linux-x64"
          BASE_DIR="$HOME/.local/share/vautolang-worker"
        fi

        echo "==> [VAutoLang Worker] 마스터($MASTER_URL)에 자동 설치 및 페어링을 시작합니다..."
        mkdir -p "$BASE_DIR/releases" "$BASE_DIR/logs"

        HOST_LABEL="$(scutil --get ComputerName 2>/dev/null || hostname)"
        RAM_GB="$(sysctl -n hw.memsize 2>/dev/null | awk '{printf "%d", $1/1073741824}' || free -g 2>/dev/null | awk '/Mem:/{print $2}' || echo 0)"
        GPU_SUMMARY="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo "$ARCH_NAME")"

        PAIR_PAYLOAD=$(printf '{"bootstrapToken":"%s","name":"%s","platform":"%s","workerPort":8891,"gpuSummary":"%s","ramGB":%s,"installedVersion":"0.0.0"}' \\
          "$BOOTSTRAP_TOKEN" "$HOST_LABEL" "$PLATFORM" "$GPU_SUMMARY" "${RAM_GB:-0}")

        PAIR_RESP=$(curl -fsSL -X POST "$MASTER_URL/v1/deploy/pair" \\
          -H "Content-Type: application/json" \\
          -d "$PAIR_PAYLOAD")

        printf '%s\\n' "$PAIR_RESP" > "$BASE_DIR/pairing.json"
        chmod 600 "$BASE_DIR/pairing.json"

        # 관리 프로그램 설치: 업데이트와 영상 분석 작업을 받습니다 (Python3 표준 라이브러리만 사용)
        cat > "$BASE_DIR/watchdog.py" <<'PYEOF'
        \(WorkerWatchdogScript.source)
        PYEOF
        chmod +x "$BASE_DIR/watchdog.py"

        if [ "$OS_NAME" = "Darwin" ]; then
          PLIST="$HOME/Library/LaunchAgents/com.vvv.VideoLingo.worker.plist"
          mkdir -p "$HOME/Library/LaunchAgents"
          cat > "$PLIST" <<PLISTEOF
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>com.vvv.VideoLingo.worker</string>
          <key>ProgramArguments</key><array>
            <string>/usr/bin/python3</string>
            <string>$BASE_DIR/watchdog.py</string>
          </array>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><true/>
          <key>StandardOutPath</key><string>$BASE_DIR/logs/watchdog.out.log</string>
          <key>StandardErrorPath</key><string>$BASE_DIR/logs/watchdog.err.log</string>
        </dict></plist>
        PLISTEOF
          launchctl bootout "gui/$(id -u)/com.vvv.VideoLingo.worker" 2>/dev/null || true
          launchctl bootstrap "gui/$(id -u)" "$PLIST"
          echo "✅ macOS LaunchAgent 등록 및 워커 Watchdog 구동 완료!"
        else
          nohup python3 "$BASE_DIR/watchdog.py" > "$BASE_DIR/logs/watchdog.out.log" 2>&1 &
          echo "✅ Linux 백그라운드 워커 Watchdog 구동 완료!"
        fi
        echo "이제 마스터 노트북의 [분산 워커 & 배포 센터]에서 이 노트북을 중앙 관리·업데이트할 수 있습니다."
        """
    }

    /// Windows PowerShell용 원클릭 설치 + 자동 페어링 + Watchdog 업데이터(`install.ps1`)를 생성합니다.
    public static func buildWindowsInstallScript(masterBaseURL: String, bootstrapToken: String) -> String {
        let base = masterBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return """
        $ErrorActionPreference = "Stop"
        $MasterUrl = "\(base)"
        $BootstrapToken = "\(bootstrapToken)"
        $BaseDir = Join-Path $env:LOCALAPPDATA "VAutoLangWorker"
        New-Item -ItemType Directory -Force -Path (Join-Path $BaseDir "releases"), (Join-Path $BaseDir "logs") | Out-Null

        Write-Host "==> [VAutoLang Worker] 마스터($MasterUrl)에 자동 페어링 중..."
        $HostLabel = $env:COMPUTERNAME
        $RamGB = [int][math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
        $GpuName = (Get-CimInstance Win32_VideoController | Select-Object -First 1 -ExpandProperty Name)
        if (-not $GpuName) { $GpuName = "Windows GPU" }

        $Body = @{
            bootstrapToken = $BootstrapToken
            name = $HostLabel
            platform = "windows-x64"
            workerPort = 8891
            gpuSummary = $GpuName
            ramGB = $RamGB
            installedVersion = "0.0.0"
        } | ConvertTo-Json

        $PairResp = Invoke-RestMethod -Method Post -Uri "$MasterUrl/v1/deploy/pair" -ContentType "application/json" -Body $Body
        $PairResp | ConvertTo-Json | Set-Content -Path (Join-Path $BaseDir "pairing.json") -Encoding UTF8

        Write-Host "✅ 페어링 완료 (Worker ID: $($PairResp.workerID))"
        Write-Host "마스터의 [분산 워커 & 배포 센터]에서 이 Windows 노트북의 상태와 업데이트를 관리할 수 있습니다."
        """
    }
}

// MARK: - 대량번역 서버(STTLMMServer) 한 줄 설치

/// 설치 명령을 받아 간 컴퓨터 한 대입니다. 서버가 켜지면 이 키로 자신을 알려 자동 등록됩니다.
public struct STTServerInstall: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var apiKey: String
    public var createdAt: Date

    public init(id: String = WorkerDeployCrypto.randomHexToken(byteCount: 8), apiKey: String = WorkerDeployCrypto.randomHexToken(byteCount: 24), createdAt: Date = .now) {
        self.id = id
        self.apiKey = apiKey
        self.createdAt = createdAt
    }

    /// 느린 인터넷에서도 설치를 마칠 수 있게 하루 동안 받아 줍니다.
    public func accepts(key: String, at now: Date = .now) -> Bool {
        !key.isEmpty && now.timeIntervalSince(createdAt) < 24 * 3600 && WorkerDeployCrypto.constantTimeEquals(apiKey, key)
    }
}

/// 서버를 다 설치한 컴퓨터가 보내는 알림입니다.
public struct STTServerReady: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var port: Int

    public init(id: String, name: String, port: Int) {
        self.id = id
        self.name = name
        self.port = port
    }
}

/// 원격 서버가 번역과 편집에 쓸 모델입니다.
public enum STTServerModel: String, Sendable, CaseIterable {
    /// 그 컴퓨터의 메모리에 맞춰 서버가 고릅니다.
    case automatic = "auto"
    case qwen4

    /// 서버가 알려 주는 Qwen 4의 이름입니다(tools/RemoteWorker/qwen4_server.py의 MODEL_ID).
    public static let qwen4ID = "qwen4-35b-a3b"
    public static let qwen4MinimumRAM = 32
}

/// 번역 서버에 음성 합성을 더하는 조건입니다. tools/RemoteWorker/tts.sh와 같습니다.
public enum STTServerSpeech {
    public static let minimumRAM = 16
}

/// 그림 읽는 모델을 더하는 조건입니다. tools/RemoteWorker/vision.sh와 같습니다.
public enum STTServerVision {
    public static let minimumRAM = 16
}

public enum STTServerInstallScript {
    /// Mac·Linux: 내려받기 → 설치 → 자동 시작 등록 → VAutoLang에 등록까지 합니다. `model`이 없으면 쓰던 모델을 그대로 둡니다.
    public static func unix(masterBaseURL: String, token: String, install: STTServerInstall, sha256: String, model: STTServerModel? = nil,
                            speech: SpeechEngine? = nil, vision: VisionModel? = nil, voiceprint: Bool = false, revision: String = "") -> String {
        let base = masterBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return #"""
        #!/usr/bin/env bash
        set -euo pipefail
        # curl | bash 로 실행해도 중간에 끊기지 않도록 전체를 읽은 뒤 시작합니다.
        main() {
          MASTER_URL="\#(base)"
          API_KEY="\#(install.apiKey)"
          MODEL="\#(model?.rawValue ?? "")"
          SPEECH="\#(speech == .qwen ? "1" : "")"
          SPEECH_VOX="\#(speech == .vox ? "1" : "")"
          VISION_GEMMA="\#(vision == .gemma ? "1" : "")"
          VISION_QWEN="\#(vision == .qwen ? "1" : "")"
          VOICEPRINT="\#(voiceprint ? "1" : "")"
          DIR="${VAUTOLANG_STT_DIR:-$HOME/.vautolang-stt-server}"
          echo "==> [VAutoLang] 대량번역 서버를 설치합니다: $DIR"
          mkdir -p "$DIR"; chmod 700 "$DIR"; cd "$DIR"

          curl -fsSL "$MASTER_URL/stt/package.tar.gz?token=\#(token)" -o package.tar.gz
          if command -v shasum >/dev/null; then SUM="$(shasum -a 256 package.tar.gz)"; else SUM="$(sha256sum package.tar.gz)"; fi
          if [ "${SUM%% *}" != "\#(sha256)" ]; then echo "✗ 내려받은 파일이 손상되었습니다. 다시 실행하세요." >&2; exit 1; fi
          tar -xzf package.tar.gz; rm -f package.tar.gz
          # Qwen 4는 다 받아 시험 번역까지 되는지 본 뒤에 바꿉니다. 그동안 쓰던 서버는 켜 둡니다.
          [ -n "$MODEL" ] || MODEL="$(sed -n 's/^VAUTOLANG_LLM=//p' .env 2>/dev/null | tail -1 || true)"
          if [ "$MODEL" = qwen4 ]; then ./qwen4.sh; fi
          # 음성 합성도 시험까지 마친 뒤에 켭니다. 한 번 설치했으면 다시 설치할 때도 그대로 씁니다.
          [ -n "$SPEECH" ] || SPEECH="$(sed -n 's/^VAUTOLANG_TTS=//p' .env 2>/dev/null | tail -1 || true)"
          if [ "$SPEECH" = 1 ]; then ./tts.sh; fi
          [ -n "$SPEECH_VOX" ] || SPEECH_VOX="$(sed -n 's/^VAUTOLANG_TTS_VOX=//p' .env 2>/dev/null | tail -1 || true)"
          if [ "$SPEECH_VOX" = 1 ]; then ./tts.sh voxcpm2; fi
          # 그림 읽는 모델도 마찬가지입니다.
          [ -n "$VISION_GEMMA" ] || VISION_GEMMA="$(sed -n 's/^VAUTOLANG_VISION_GEMMA=//p' .env 2>/dev/null | tail -1 || true)"
          if [ "$VISION_GEMMA" = 1 ]; then ./vision.sh gemma3-4b; fi
          [ -n "$VISION_QWEN" ] || VISION_QWEN="$(sed -n 's/^VAUTOLANG_VISION_QWEN=//p' .env 2>/dev/null | tail -1 || true)"
          if [ "$VISION_QWEN" = 1 ]; then ./vision.sh qwen3-vl-4b; fi
          # 목소리를 구별하는 성문 모델도 마찬가지입니다.
          [ -n "$VOICEPRINT" ] || VOICEPRINT="$(sed -n 's/^VAUTOLANG_VOICEPRINT=//p' .env 2>/dev/null | tail -1 || true)"
          if [ "$VOICEPRINT" = 1 ]; then ./voiceprint.sh; fi
          ./service.sh stop >/dev/null 2>&1 || true

          # 다시 설치할 때는 쓰던 번호를 지켜 VAutoLang에 등록된 주소가 바뀌지 않게 합니다.
          # 다른 프로그램이 쓰고 있으면 다음 번호를 씁니다.
          PORT="$(sed -n 's/^STTLMM_PORT=//p' .env 2>/dev/null | tail -1 || true)"
          case "$PORT" in ''|*[!0-9]*) PORT=8848 ;; esac
          PORT="${VAUTOLANG_STT_PORT:-$PORT}"
          for _ in 1 2 3 4 5 6 7 8 9 10; do
            if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then PORT=$((PORT + 1)); else break; fi
          done
          [ -f .env ] || (umask 077; cp .env.example .env)
          chmod 600 .env
          sed -e "s|^STTLMM_API_KEY=.*|STTLMM_API_KEY=$API_KEY|" -e "s|^STTLMM_PORT=.*|STTLMM_PORT=$PORT|" -e '/^VAUTOLANG_LLM=/d' -e '/^VAUTOLANG_TTS=/d' -e '/^VAUTOLANG_TTS_VOX=/d' -e '/^VAUTOLANG_VISION_/d' -e '/^VAUTOLANG_VOICEPRINT=/d' .env > .env.new
          if [ "$MODEL" = qwen4 ]; then echo "VAUTOLANG_LLM=qwen4" >> .env.new; fi
          if [ "$SPEECH" = 1 ]; then echo "VAUTOLANG_TTS=1" >> .env.new; fi
          if [ "$SPEECH_VOX" = 1 ]; then echo "VAUTOLANG_TTS_VOX=1" >> .env.new; fi
          if [ "$VISION_GEMMA" = 1 ]; then echo "VAUTOLANG_VISION_GEMMA=1" >> .env.new; fi
          if [ "$VISION_QWEN" = 1 ]; then echo "VAUTOLANG_VISION_QWEN=1" >> .env.new; fi
          if [ "$VOICEPRINT" = 1 ]; then echo "VAUTOLANG_VOICEPRINT=1" >> .env.new; fi
          chmod 600 .env.new; mv .env.new .env

          ./install.sh
          # 워커 관리 화면이 새 서버 파일이 있는지 알 수 있게 합니다.
          echo "\#(revision.filter { $0.isASCII && ($0.isLetter || $0.isNumber) })" > package-revision
          ./service.sh start

          NAME="$( (scutil --get ComputerName 2>/dev/null || hostname) | tr -d '"\\' )"
          if RESULT="$(curl -sS -m 40 -X POST "$MASTER_URL/v1/deploy/stt-ready" \
              -H "Content-Type: application/json" -H "Authorization: Bearer $API_KEY" \
              -d "{\"id\":\"\#(install.id)\",\"name\":\"$NAME\",\"port\":$PORT}")" && [ "$RESULT" = "ok" ]; then
            echo "✅ 완료: VAutoLang의 대량번역 서버로 등록했습니다."
          else
            echo "⚠️ 서버는 켜졌지만 VAutoLang에 자동 등록하지 못했습니다. ${RESULT:-연결 실패}" >&2
            echo "   이 컴퓨터의 방화벽에서 TCP $PORT 를 허용한 뒤, VAutoLang의 설정 > 서버에서 직접 추가하세요." >&2
            echo "   주소: http://이-컴퓨터의-IP:$PORT  ·  API 키는 $DIR/.env 에 있습니다." >&2
          fi
          echo "끄려면: $DIR/service.sh stop"
        }
        main "$@" </dev/null
        """#
    }

    /// Windows: 내려받기 → 설치 → 로그인할 때 자동 시작 → VAutoLang에 등록까지 합니다.
    public static func windows(masterBaseURL: String, token: String, install: STTServerInstall, sha256: String) -> String {
        let base = masterBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return #"""
        & {
        $ErrorActionPreference = 'Stop'
        $MasterUrl = '\#(base)'
        $ApiKey = '\#(install.apiKey)'
        $Dir = Join-Path $env:LOCALAPPDATA 'VAutoLangSTTServer'
        Write-Host "==> [VAutoLang] 대량번역 서버를 설치합니다: $Dir"
        New-Item -ItemType Directory -Force -Path $Dir | Out-Null
        $Archive = Join-Path $Dir 'package.tar.gz'
        Invoke-WebRequest -UseBasicParsing -Uri "$MasterUrl/stt/package.tar.gz?token=\#(token)" -OutFile $Archive
        if ((Get-FileHash -Algorithm SHA256 -LiteralPath $Archive).Hash -ne '\#(sha256)') { throw '내려받은 파일이 손상되었습니다. 다시 실행하세요.' }

        # 다시 설치할 때는 돌고 있던 서버를 먼저 끕니다.
        $Python = Join-Path $Dir '.venv\Scripts\python.exe'
        Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -eq $Python -or $_.CommandLine -like "*$Dir\start.ps1*" } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
        & tar.exe -xzf $Archive -C $Dir
        if ($LASTEXITCODE -ne 0) { throw '압축을 풀지 못했습니다.' }
        Remove-Item -LiteralPath $Archive

        # 다시 설치할 때는 쓰던 번호를 지켜 VAutoLang에 등록된 주소가 바뀌지 않게 합니다.
        $EnvFile = Join-Path $Dir '.env'
        $Port = 8848
        if ((Test-Path -LiteralPath $EnvFile) -and ((Get-Content -LiteralPath $EnvFile -Raw) -match '(?m)^STTLMM_PORT=(\d+)')) { $Port = [int]$Matches[1] }
        $LastPort = $Port + 10
        while ($Port -lt $LastPort -and (Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)) { $Port++ }
        if (-not (Test-Path -LiteralPath $EnvFile)) { Copy-Item (Join-Path $Dir '.env.example') $EnvFile }
        (Get-Content -LiteralPath $EnvFile) -replace '^STTLMM_API_KEY=.*', "STTLMM_API_KEY=$ApiKey" -replace '^STTLMM_PORT=.*', "STTLMM_PORT=$Port" |
            Set-Content -LiteralPath $EnvFile -Encoding ASCII

        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Dir 'install.ps1')
        if ($LASTEXITCODE -ne 0) { throw '설치하지 못했습니다. 위의 안내를 확인하세요.' }

        $Run = "powershell.exe -NoProfile -WindowStyle Minimized -ExecutionPolicy Bypass -File `"$Dir\start.ps1`""
        Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'VAutoLangSTTServer' -Value $Run
        Start-Process powershell.exe -WindowStyle Minimized -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$Dir\start.ps1`""
        Write-Host '==> 서버가 켜지기를 기다리는 중'
        $Healthy = $false
        foreach ($i in 1..90) {
            try { Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 3 | Out-Null; $Healthy = $true; break } catch { Start-Sleep -Seconds 1 }
        }
        if (-not $Healthy) { throw "서버가 켜지지 않았습니다. $Dir\start.ps1 을 직접 실행해 오류를 확인하세요." }

        $Result = ''
        try {
            $Body = [Text.Encoding]::UTF8.GetBytes((@{ id = '\#(install.id)'; name = $env:COMPUTERNAME; port = $Port } | ConvertTo-Json))
            $Result = Invoke-RestMethod -Method Post -Uri "$MasterUrl/v1/deploy/stt-ready" -ContentType 'application/json' -Headers @{ Authorization = "Bearer $ApiKey" } -Body $Body -TimeoutSec 40
        } catch { $Result = $_.Exception.Message }
        if ($Result -eq 'ok') {
            Write-Host '완료: VAutoLang의 대량번역 서버로 등록했습니다.'
        } else {
            Write-Warning "서버는 켜졌지만 VAutoLang에 자동 등록하지 못했습니다. $Result"
            Write-Host '관리자 PowerShell에서 아래 명령으로 방화벽을 연 뒤, 설치 명령을 다시 실행하세요.'
            Write-Host "  New-NetFirewallRule -DisplayName 'VAutoLang STT' -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow -Profile Private"
        }
        }
        """#
    }
}
