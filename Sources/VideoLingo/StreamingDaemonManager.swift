import AppKit
import Darwin
import Foundation
import Observation
import VideoLingoCore

/// macOS `~/Library/LaunchAgents`를 통해 스트리밍 웹서버 백그라운드 데몬을 등록·제어하는 매니저입니다.
/// 앱이 종료·크래시되거나 Mac이 재부팅되어도 `launchd`가 데몬을 자동으로 시작·복구합니다.
@MainActor
@Observable
final class StreamingDaemonManager {
    static let shared = StreamingDaemonManager()

    private(set) var isInstalled = false
    private(set) var isRunning = false
    private(set) var status: StreamingDaemonStatus?
    private(set) var isBusy = false
    private(set) var lastError: String?

    private let address = PlaybackAddress()

    var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/LaunchAgents/\(StreamingLaunchAgentPlist.defaultLabel).plist")
    }

    var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Logs/VAutoLang-Streaming.log")
    }

    var configURL: URL { address.directory.appending(path: "daemon-config.json") }
    var statusURL: URL { address.directory.appending(path: "daemon-status.json") }

    private var domainTarget: String { "gui/\(getuid())" }
    private var serviceTarget: String { "\(domainTarget)/\(StreamingLaunchAgentPlist.defaultLabel)" }

    private init() {
        refreshStatus()
    }

    func loadConfig() -> StreamingDaemonConfig {
        guard let data = try? Data(contentsOf: configURL),
              let decoded = try? JSONDecoder().decode(StreamingDaemonConfig.self, from: data)
        else { return StreamingDaemonConfig() }
        return decoded
    }

    func saveConfig(_ config: StreamingDaemonConfig) throws {
        try FileManager.default.createDirectory(at: address.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(config)
        try data.write(to: configURL, options: .atomic)
    }

    func writeDaemonStatus(_ status: StreamingDaemonStatus) {
        try? FileManager.default.createDirectory(at: address.directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(status) {
            try? data.write(to: statusURL, options: .atomic)
        }
    }

    func clearDaemonStatus() {
        try? FileManager.default.removeItem(at: statusURL)
    }

    func refreshStatus() {
        isInstalled = FileManager.default.fileExists(atPath: plistURL.path)
        if let data = try? Data(contentsOf: statusURL),
           let decoded = try? JSONDecoder().decode(StreamingDaemonStatus.self, from: data),
           decoded.pid > 0,
           isProcessAlive(decoded.pid) {
            status = decoded
            isRunning = true
        } else {
            status = nil
            isRunning = false
        }
    }

    /// 현재 공유 설정으로 LaunchAgent를 설치하고 백그라운드 데몬을 즉시 시작합니다.
    func enableBackgroundDaemon(from server: LibraryWebServer) async {
        guard !isBusy else { return }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        // 인앱 서버가 포트 54917을 점유 중이면 먼저 중지해 충돌을 방지합니다.
        if server.active {
            server.stop()
            try? await Task.sleep(for: .milliseconds(250))
        }

        let config: StreamingDaemonConfig
        if server.scope == .selected && !server.selection.isEmpty {
            config = StreamingDaemonConfig(
                mode: .selected,
                selectedPaths: server.selection.map(\.standardizedFileURL.path),
                preferredNetworkName: server.network?.name
            )
        } else {
            config = StreamingDaemonConfig(
                mode: .library,
                selectedPaths: [],
                preferredNetworkName: server.network?.name
            )
        }

        do {
            try saveConfig(config)
            guard let execPath = Bundle.main.executablePath else {
                lastError = "앱 실행 파일 경로를 확인할 수 없습니다."
                return
            }

            let agentsDir = plistURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
            let logsDir = logURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)

            let xml = StreamingLaunchAgentPlist.render(
                executablePath: execPath,
                logPath: logURL.path,
                throttleInterval: 3
            )
            try Data(xml.utf8).write(to: plistURL, options: .atomic)

            // 기존 등록 해제 후 새 서비스 부트스트랩
            _ = await runLaunchctl(["bootout", serviceTarget])
            try? await Task.sleep(for: .milliseconds(200))

            let bootResult = await runLaunchctl(["bootstrap", domainTarget, plistURL.path])
            if bootResult.status != 0 {
                // 이미 로드된 상태라면 kickstart로 재시작
                let kick = await runLaunchctl(["kickstart", "-k", serviceTarget])
                if kick.status != 0 {
                    lastError = "LaunchAgent 시작 실패: \(bootResult.output.isEmpty ? kick.output : bootResult.output)"
                    refreshStatus()
                    return
                }
            }

            // 데몬이 기동되어 daemon-status.json을 기록할 때까지 최대 8초 대기
            for _ in 0..<40 {
                refreshStatus()
                if isRunning && (status?.link != nil || status?.failure != nil) { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            refreshStatus()
        } catch {
            lastError = error.localizedDescription
            refreshStatus()
        }
    }

    /// 라이브러리 변경 등을 반영하기 위해 백그라운드 데몬을 재시작합니다.
    func restartBackgroundDaemon(from server: LibraryWebServer? = nil) async {
        guard !isBusy, isInstalled else { return }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        if let server {
            let config = StreamingDaemonConfig(
                mode: server.scope == .selected && !server.selection.isEmpty ? .selected : .library,
                selectedPaths: server.scope == .selected ? server.selection.map(\.standardizedFileURL.path) : [],
                preferredNetworkName: server.network?.name
            )
            try? saveConfig(config)
        }

        clearDaemonStatus()
        let result = await runLaunchctl(["kickstart", "-k", serviceTarget])
        if result.status != 0 {
            lastError = "백그라운드 서버 재시작 실패: \(result.output)"
        }
        for _ in 0..<30 {
            refreshStatus()
            if isRunning && (status?.link != nil || status?.failure != nil) { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        refreshStatus()
    }

    /// LaunchAgent 등록을 해제하고 백그라운드 데몬을 완전히 중지합니다.
    func disableBackgroundDaemon() async {
        guard !isBusy else { return }
        isBusy = true
        lastError = nil
        defer { isBusy = false }

        _ = await runLaunchctl(["bootout", serviceTarget])
        try? FileManager.default.removeItem(at: plistURL)
        clearDaemonStatus()
        try? await Task.sleep(for: .milliseconds(250))
        refreshStatus()
    }

    private func isProcessAlive(_ pid: Int32) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func runLaunchctl(_ arguments: [String]) async -> (status: Int32, output: String) {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                process.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            } catch {
                return (-1, error.localizedDescription)
            }
        }.value
    }
}
