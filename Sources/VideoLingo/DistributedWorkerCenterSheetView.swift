import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import VideoLingoCore

/// 마스터 노트북에서 분산 워커 웹 배포 포털(:8890)과 중앙 OTA 업데이트를 관리하는 창입니다.
struct DistributedWorkerCenterSheetView: View {
    @Bindable private var server = WorkerDeployServer.shared
    @State private var analysis = AnalysisWorkerCenter.shared
    @State private var copiedLabel: String?
    @State private var newVersion = ""
    @State private var newNotes = ""
    @State private var releaseToDelete: WorkerReleaseManifest?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar

            if let err = server.lastError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    deployPortalCard
                    releasePackagingCard
                    pairedWorkersCard
                }
            }

            Divider()

            HStack {
                if !server.statusMessage.isEmpty {
                    Text(server.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if let copied = copiedLabel {
                    Label("\(copied) 복사됨", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 760, minHeight: 560)
        .task {
            while !Task.isCancelled {
                await analysis.refresh(all: true)
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    // MARK: - 상단 헤더

    private var headerBar: some View {
        HStack(spacing: 10) {
            Label("분산 워커 · 배포 센터 (마스터)", systemImage: "server.rack")
                .font(.title3.weight(.semibold))
            Text(server.isRunning ? "배포 웹서비스 실행 중 (:\(String(server.port)))" : "배포 웹서비스 중지됨")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (server.isRunning ? Color.green : Color.secondary).opacity(0.16),
                    in: Capsule()
                )
                .foregroundStyle(server.isRunning ? .green : .secondary)
            Spacer()
            Button(server.isRunning ? "배포 서버 중지" : "배포 웹서비스 시작") {
                if server.isRunning { server.stop() } else { server.start() }
            }
            .buttonStyle(.borderedProminent)
            .tint(server.isRunning ? .orange : Color.accentColor)
        }
    }

    // MARK: - 1. 배포 웹서비스 & 1줄 설치 포털 카드

    private var deployPortalCard: some View {
        GroupBox("1. 최초 설치용 배포 웹서비스 (다른 노트북 브라우저에서 접속)") {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    if server.availableLANAddresses.count > 1 {
                        HStack(spacing: 8) {
                            Text("접속 네트워크")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Picker("접속 네트워크", selection: $server.lanAddress) {
                                ForEach(server.availableLANAddresses) { item in
                                    Text(item.label).tag(item.ip)
                                }
                            }
                            .labelsHidden()
                            .controlSize(.small)
                            .frame(width: 195)
                            Button("새로고침", systemImage: "arrow.clockwise") {
                                server.refreshNetworkAddresses()
                            }
                            .labelStyle(.iconOnly)
                            .controlSize(.small)
                            .buttonStyle(.borderless)
                            Spacer()
                        }
                    }

                    HStack(spacing: 8) {
                        Text(server.deployPortalURL)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("주소 복사") {
                            copyToClipboard(server.deployPortalURL, label: "포털 주소")
                        }
                        .controlSize(.small)
                        Button("브라우저 열기") {
                            if let url = URL(string: server.deployPortalURL) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                        .disabled(!server.isRunning)
                    }

                    HStack(spacing: 8) {
                        Button("macOS / Linux 1줄 설치 복사", systemImage: "terminal") {
                            copyToClipboard(server.unixOneLineInstallCommand, label: "macOS/Linux 명령")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("Windows PowerShell 1줄 설치 복사", systemImage: "pc") {
                            copyToClipboard(server.windowsOneLineInstallCommand, label: "Windows 명령")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer()

                        Button("설치 토큰 재발급", systemImage: "arrow.clockwise") {
                            server.regenerateBootstrapToken()
                        }
                        .controlSize(.small)
                    }

                    Text("1회용 부트스트랩 토큰은 15분간 유효합니다. 설치 스크립트 실행 시 페어링·자동 시작·Watchdog 업데이터가 한 번에 구성됩니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let qr = makeQRCodeImage(for: server.deployPortalURL) {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 84, height: 84)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 6))
                        .help("다른 노트북이나 스마트폰으로 스캔해 배포 포털 열기")
                }
            }
            .padding(6)
        }
    }

    // MARK: - 2. 버전별 배포 카드

    private var releasePackagingCard: some View {
        GroupBox("2. 앱 버전별 배포") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    if let m = server.manifest {
                        Label("배포 중: v\(m.releaseVersion) (Build \(m.buildNumber))", systemImage: "shippingbox.fill")
                            .font(.callout.weight(.semibold))
                    } else {
                        Label("아직 배포한 버전이 없습니다", systemImage: "shippingbox")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("업데이트 정책", selection: $server.autoUpdatePolicy) {
                        ForEach(WorkerAutoUpdatePolicy.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    .controlSize(.small)
                    .frame(width: 260)
                }

                HStack(spacing: 8) {
                    TextField("버전", text: $newVersion, prompt: Text(server.suggestedVersion))
                        .frame(width: 80)
                    TextField("변경 내용", text: $newNotes, prompt: Text("변경 내용 (선택)"))
                        .onSubmit(publish)
                    Button(action: publish) {
                        if server.isPackaging {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("새 버전 배포", systemImage: "shippingbox.and.arrow.backward")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(server.isPackaging)
                    .help("지금 실행 중인 앱을 이 버전으로 묶어 배포합니다")
                }
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

                runningAppLine

                if !server.releases.isEmpty {
                    Divider()
                    ForEach(server.releases) { releaseRow($0) }
                }
            }
            .padding(6)
        }
        .confirmationDialog(
            "v\(releaseToDelete?.releaseVersion ?? "") 배포본을 지울까요?",
            isPresented: Binding(get: { releaseToDelete != nil }, set: { if !$0 { releaseToDelete = nil } }),
            presenting: releaseToDelete
        ) { release in
            Button("지우기", role: .destructive) { server.deleteRelease(release.id) }
        } message: { _ in
            Text("다시 내려받거나 이 버전으로 되돌릴 수 없게 됩니다.")
        }
    }

    /// 지금 실행 중인 앱을 이미 배포했는지 알려 줍니다.
    private var runningAppLine: some View {
        let built = server.runningAppBuiltAt?.formatted(date: .abbreviated, time: .shortened) ?? "?"
        return Group {
            if let release = server.releaseOfRunningApp {
                Label("실행 중인 앱(\(built) 빌드)은 v\(release.releaseVersion)(으)로 배포했습니다", systemImage: "checkmark.circle")
            } else {
                Label("실행 중인 앱(\(built) 빌드)은 아직 배포하지 않았습니다", systemImage: "info.circle")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func releaseRow(_ release: WorkerReleaseManifest) -> some View {
        let current = release.id == server.manifest?.id
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("v\(release.releaseVersion)").font(.callout.weight(.semibold))
                    if current {
                        Label("배포 중", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
                Text("Build \(release.buildNumber) · \(release.publishedAt.formatted(date: .abbreviated, time: .shortened)) · \(release.totalBytes.formatted(.byteCount(style: .file)))\(release.app == nil ? " · 앱 없음" : "")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if !release.releaseNotes.isEmpty {
                    Text(release.releaseNotes).font(.caption).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if let app = release.app {
                Button("앱 주소 복사") {
                    copyToClipboard(server.masterBaseURL + app.url, label: "v\(release.releaseVersion) 앱 주소")
                }
                .help("배포 웹서비스가 켜져 있을 때 다른 Mac에서 이 주소로 앱을 내려받습니다")
            }
            if !current {
                Button("이 버전으로 배포") { server.activateRelease(release.id) }
                    .help("워커가 받을 버전을 바꿉니다. 아래 업데이트 단추를 눌러야 설치됩니다")
                Button("배포본 지우기", systemImage: "trash", role: .destructive) { releaseToDelete = release }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("배포본 지우기")
            }
        }
        .controlSize(.small)
        .disabled(server.isPackaging || server.isRollingUpdating)
    }

    private func publish() {
        let version = newVersion.isEmpty ? server.suggestedVersion : newVersion
        Task {
            if await server.publishRelease(version: version, notes: newNotes) {
                newVersion = ""
                newNotes = ""
            }
        }
    }

    // MARK: - 3. 연결된 분산 워커 클러스터 & 중앙 일괄 업데이트

    private var pairedWorkersCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("연결된 분산 워커 (\(server.pairedWorkers.count)대)")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    let outdatedCount = server.outdatedOnlineWorkers.count
                    Button {
                        server.rollingUpdateAllOutdatedWorkers()
                    } label: {
                        Label(
                            server.isRollingUpdating ? "롤링 업데이트 진행 중…" : "전체 롤링 업데이트 (\(outdatedCount)대)",
                            systemImage: "arrow.triangle.2.circlepath.circle.fill"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(outdatedCount == 0 || server.isRollingUpdating || server.manifest == nil)
                }

                if server.pairedWorkers.isEmpty {
                    ContentUnavailableView(
                        "아직 페어링된 워커 노트북이 없습니다",
                        systemImage: "laptopcomputer.and.arrow.down",
                        description: Text("상단에서 ‘배포 웹서비스 시작’을 켠 뒤, 보조 노트북에서 배포 URL을 열거나 1줄 설치 명령을 실행하면 자동으로 여기에 등록됩니다.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    ForEach(server.pairedWorkers) { worker in
                        let online = worker.isOnline()
                        let needsUp = worker.needsUpdate(comparedTo: server.manifest)
                        HStack(spacing: 10) {
                            Circle()
                                .fill(online ? Color.green : Color.gray)
                                .frame(width: 8, height: 8)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(worker.name)
                                        .font(.callout.weight(.semibold))
                                    Text(worker.platform.rawValue)
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(.quaternary, in: Capsule())
                                    Text("v\(worker.installedVersion) (b\(worker.installedBuild))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(needsUp ? .orange : .green)
                                }
                                Text("\(worker.address):\(worker.workerPort) · \(worker.gpuSummary.isEmpty ? "GPU 정보 대기" : worker.gpuSummary)\(worker.ramGB > 0 ? " · \(worker.ramGB)GB RAM" : "") · 상태: \(worker.updateState.title)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if worker.platform == .macosArm64 { analysisLine(worker) }
                                if let err = worker.lastError, !err.isEmpty {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .lineLimit(1)
                                }
                            }

                            Spacer()

                            Button("업데이트") {
                                server.pushUpdate(to: worker.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!online || server.manifest == nil || server.isRollingUpdating)

                            Button("연결 해제", systemImage: "trash", role: .destructive) {
                                server.removePairedWorker(id: worker.id)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        }
                        .padding(8)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .padding(4)
        }
    }

    /// 이 워커가 영상 분석을 맡을 수 있는지, 아니면 무엇을 해야 하는지 알려 줍니다.
    private func analysisLine(_ worker: PairedWorkerNode) -> some View {
        let state = analysis.readiness(worker.id, for: .scenes)
        let text = switch state {
        case .ready: String(localized: "영상 분석 가능")
        case .needsReinstall: String(localized: "영상 분석: 그 Mac에서 설치 명령을 한 번 더 실행해야 합니다")
        case .failed(let reason) where !reason.isEmpty: String(localized: "영상 분석 불가: \(reason)")
        default: String(localized: "영상 분석: \(AnalysisWorkerCenter.reason(state) ?? "")")
        }
        return Text(text)
            .font(.caption2)
            .foregroundStyle(state == .ready ? Color.green : state == .checking ? .secondary : .orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func copyToClipboard(_ value: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedLabel = label
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copiedLabel == label { copiedLabel = nil }
        }
    }

    private func makeQRCodeImage(for string: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 120, height: 120))
    }
}
