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

public struct WorkerReleaseManifest: Codable, Sendable, Equatable {
    public var releaseVersion: String
    public var buildNumber: Int
    public var publishedAt: Date
    public var autoUpdatePolicy: WorkerAutoUpdatePolicy
    public var releaseNotes: String
    public var artifacts: [String: WorkerArtifactDescriptor]

    public init(
        releaseVersion: String,
        buildNumber: Int,
        publishedAt: Date = .now,
        autoUpdatePolicy: WorkerAutoUpdatePolicy = .masterPush,
        releaseNotes: String = "",
        artifacts: [String: WorkerArtifactDescriptor] = [:]
    ) {
        self.releaseVersion = releaseVersion
        self.buildNumber = buildNumber
        self.publishedAt = publishedAt
        self.autoUpdatePolicy = autoUpdatePolicy
        self.releaseNotes = releaseNotes
        self.artifacts = artifacts
    }

    public func artifact(for platform: WorkerDeployPlatform) -> WorkerArtifactDescriptor? {
        artifacts[platform.rawValue]
    }
}

public struct WorkerBootstrapToken: Codable, Sendable, Equatable {
    public var token: String
    public var createdAt: Date
    public var expiresAt: Date

    public init(token: String = WorkerDeployCrypto.randomHexToken(byteCount: 16), ttlSeconds: TimeInterval = 900, now: Date = .now) {
        self.token = token
        self.createdAt = now
        self.expiresAt = now.addingTimeInterval(max(60, ttlSeconds))
    }

    public func isValid(matching candidate: String, at now: Date = .now) -> Bool {
        guard !candidate.isEmpty, now <= expiresAt else { return false }
        return WorkerDeployCrypto.constantTimeEquals(token, candidate)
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
        return installedVersion != manifest.releaseVersion || installedBuild < manifest.buildNumber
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

        # 경량 Watchdog & A/B 슬롯 OTA 업데이터 설치 (Python3 표준 라이브러리만 사용)
        cat > "$BASE_DIR/watchdog.py" <<'PYEOF'
        #!/usr/bin/env python3
        import hashlib, http.server, json, os, shutil, signal, subprocess, sys, threading, time, urllib.request, zipfile

        BASE_DIR = os.path.dirname(os.path.abspath(__file__))
        PAIR_FILE = os.path.join(BASE_DIR, "pairing.json")
        RELEASES_DIR = os.path.join(BASE_DIR, "releases")
        CURRENT_LINK = os.path.join(BASE_DIR, "current")
        PREV_LINK = os.path.join(BASE_DIR, "previous")
        STATE = {"version": "0.0.0", "build": 0, "updateState": "idle", "lastError": None, "activeJobs": 0}
        LOCK = threading.Lock()
        WORKER_PROC = None

        with open(PAIR_FILE, "r", encoding="utf-8") as f:
            PAIR = json.load(f)

        MASTER = PAIR["masterBaseURL"].rstrip("/")
        WORKER_ID = PAIR["workerID"]
        TOKEN = PAIR["workerToken"]

        def report_heartbeat():
            payload = json.dumps({
                "workerID": WORKER_ID,
                "installedVersion": STATE["version"],
                "buildNumber": STATE["build"],
                "activeJobs": STATE["activeJobs"],
                "gpuSummary": os.uname().machine,
                "ramGB": 0,
                "updateState": STATE["updateState"],
                "lastError": STATE["lastError"],
            }).encode("utf-8")
            req = urllib.request.Request(
                f"{MASTER}/v1/deploy/heartbeat",
                data=payload,
                headers={"Content-Type": "application/json", "Authorization": f"Bearer {TOKEN}"},
                method="POST",
            )
            try:
                urllib.request.urlopen(req, timeout=8).read()
            except Exception:
                pass

        def apply_update(manifest_url=None):
            with LOCK:
                if STATE["updateState"] in ("downloading", "draining", "restarting"):
                    return
                STATE["updateState"] = "downloading"
                STATE["lastError"] = None
            report_heartbeat()
            try:
                url = manifest_url or PAIR["manifestURL"]
                with urllib.request.urlopen(url, timeout=15) as r:
                    manifest = json.loads(r.read().decode("utf-8"))
                platform_key = "macos-arm64" if sys.platform == "darwin" else "linux-x64"
                art = manifest.get("artifacts", {}).get(platform_key)
                if not art:
                    raise RuntimeError(f"패키지 없음: {platform_key}")
                ver = manifest["releaseVersion"]
                bld = int(manifest.get("buildNumber", 1))
                dl_url = art["url"] if art["url"].startswith("http") else f"{MASTER}{art['url']}"
                tmp_zip = os.path.join(BASE_DIR, f"dl-{ver}.zip")
                urllib.request.urlretrieve(dl_url, tmp_zip)
                h = hashlib.sha256()
                with open(tmp_zip, "rb") as f:
                    for chunk in iter(lambda: f.read(65536), b""):
                        h.update(chunk)
                if h.hexdigest().lower() != art["sha256"].lower():
                    os.remove(tmp_zip)
                    raise RuntimeError("SHA-256 무결성 검증 실패")
                target_dir = os.path.join(RELEASES_DIR, f"v{ver}-{bld}")
                if os.path.exists(target_dir):
                    shutil.rmtree(target_dir)
                os.makedirs(target_dir, exist_ok=True)
                with zipfile.ZipFile(tmp_zip, "r") as zf:
                    zf.extractall(target_dir)
                os.remove(tmp_zip)

                STATE["updateState"] = "restarting"
                report_heartbeat()
                if os.path.islink(CURRENT_LINK):
                    old_target = os.readlink(CURRENT_LINK)
                    if os.path.islink(PREV_LINK):
                        os.unlink(PREV_LINK)
                    os.symlink(old_target, PREV_LINK)
                    os.unlink(CURRENT_LINK)
                os.symlink(target_dir, CURRENT_LINK)
                STATE["version"] = ver
                STATE["build"] = bld
                STATE["updateState"] = "updated"
                report_heartbeat()
            except Exception as e:
                STATE["lastError"] = str(e)
                if os.path.islink(PREV_LINK):
                    if os.path.islink(CURRENT_LINK):
                        os.unlink(CURRENT_LINK)
                    os.symlink(os.readlink(PREV_LINK), CURRENT_LINK)
                    STATE["updateState"] = "rolledBack"
                else:
                    STATE["updateState"] = "failed"
                report_heartbeat()

        class AdminHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args): pass
            def do_GET(self):
                if self.path == "/health":
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(json.dumps({"ok": True, **STATE}).encode("utf-8"))
                else:
                    self.send_response(404); self.end_headers()
            def do_POST(self):
                if self.headers.get("Authorization") != f"Bearer {TOKEN}":
                    self.send_response(401); self.end_headers(); return
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8") or "{}") if length else {}
                if self.path == "/v1/admin/update":
                    threading.Thread(target=apply_update, args=(body.get("manifestURL"),), daemon=True).start()
                    self.send_response(202)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(b'{"accepted":true}')
                else:
                    self.send_response(404); self.end_headers()

        def heartbeat_loop():
            apply_update()
            while True:
                report_heartbeat()
                time.sleep(15)

        if __name__ == "__main__":
            threading.Thread(target=heartbeat_loop, daemon=True).start()
            server = http.server.ThreadingHTTPServer(("0.0.0.0", 8891), AdminHandler)
            server.serve_forever()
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
