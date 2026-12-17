import SwiftUI
import CoreImage.CIFilterBuiltins

struct LibrarySharingButton: View {
    @Environment(\.openWindow) private var openWindow
    @State private var server = LibraryWebServer.shared
    @State private var daemon = StreamingDaemonManager.shared
    var selection: [URL] = []

    private var isServing: Bool { server.active || daemon.isRunning }

    var body: some View {
        Button("웹으로 영상 공유…", systemImage: isServing ? "wifi.circle.fill" : "wifi") {
            LibraryWebServer.shared.prepare(selection)
            openWindow(id: "library-share")
        }
        .help(daemon.isRunning ? "백그라운드 스트리밍 서버 상시 실행 중" : "같은 네트워크의 PC와 스마트폰에서 영상과 번역 자막 보기")
    }
}

struct LibrarySharingView: View {
    @State private var server = LibraryWebServer.shared
    @State private var daemon = StreamingDaemonManager.shared
    @State private var library = MediaLibrary.shared
    @State private var copied: URL?
    @State private var confirmRotation = false

    private var isServing: Bool { server.active || daemon.isRunning }

    private var activeLink: URL? {
        if server.active { return server.link }
        if daemon.isRunning, let str = daemon.status?.link { return URL(string: str) }
        return nil
    }

    private var activeIPLinks: [URL] {
        if server.active { return server.sortedIPLinks }
        if daemon.isRunning { return (daemon.status?.ipLinks ?? []).compactMap(URL.init(string:)) }
        return []
    }

    private var activeNameUnavailable: Bool {
        server.active ? server.nameUnavailable : (daemon.status?.nameUnavailable ?? false)
    }

    private var activeFailure: String? {
        daemon.lastError ?? (server.active ? server.failure : daemon.status?.failure ?? server.failure)
    }

    private var displayedURLs: [URL] {
        if server.active { return server.movies.map(\.url) }
        if daemon.isRunning, let paths = daemon.status?.moviePaths {
            return paths.map { URL(fileURLWithPath: $0) }
        }
        return server.candidates
    }

    var body: some View {
        @Bindable var server = server
        let urls = displayedURLs
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("웹으로 영상 공유", systemImage: "play.rectangle.on.rectangle").font(.title2.bold())
                Spacer()
                if daemon.isRunning {
                    Label("백그라운드 상시 실행 중", systemImage: "bolt.shield.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.green)
                } else {
                    Text(server.link != nil ? "공유 중" : server.active ? "시작 중…" : "중지됨")
                        .foregroundStyle(server.active ? Color.green : Color.secondary)
                }
            }

            // 백그라운드 상시 실행(LaunchAgent) 카드
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("백그라운드 상시 실행 (자동 시작 · 자동 복구)")
                        .font(.callout.weight(.semibold))
                    Text(daemon.isInstalled
                         ? "앱이 종료·크래시되거나 Mac이 재부팅되어도 스트리밍 서버가 자동으로 유지됩니다."
                         : "LaunchAgent로 등록하면 앱을 닫거나 Mac을 재시동해도 웹 스트리밍이 계속 동작합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if daemon.isBusy {
                    ProgressView().controlSize(.small)
                } else if daemon.isInstalled {
                    Button("재시작") {
                        Task { await daemon.restartBackgroundDaemon(from: server) }
                    }
                    .controlSize(.small)
                    .help("라이브러리 변경사항을 백그라운드 서버에 반영합니다.")
                    Button("해제", role: .destructive) {
                        Task { await daemon.disableBackgroundDaemon() }
                    }
                    .controlSize(.small)
                } else {
                    Button("상시 실행 켜기") {
                        Task { await daemon.enableBackgroundDaemon(from: server) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(server.networks.isEmpty || (server.scope == .library && library.isScanning))
                }
            }
            .padding(10)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if !isServing {
                Picker("공유 범위", selection: $server.scope) {
                    ForEach(LibraryWebServer.Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                HStack {
                    PlaybackNetworkPicker(server: server)
                    Spacer()
                    Button("파일 선택…") { server.chooseFiles() }
                }
                if server.networks.isEmpty { Text("Wi-Fi 또는 유선 사설 네트워크에 연결한 뒤 새로 고침하세요.").foregroundStyle(.orange) }
            } else if let link = activeLink {
                HStack(spacing: 18) {
                    if let code = qrCode(link) {
                        Image(nsImage: code).interpolation(.none).resizable().frame(width: 148, height: 148)
                            .padding(12).background(.white, in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel("접속 링크 QR 코드")
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("같은 네트워크에서 QR 코드를 스캔하거나 아래 주소를 브라우저에서 여세요.")
                        Text(link.absoluteString).font(.callout.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button(copied == link ? "복사됨" : "링크 복사") { copy(link) }
                            ForEach(activeIPLinks.filter { $0 != link }, id: \.self) { ip in
                                Button(copied == ip ? "복사됨" : ip.host() ?? "IP 링크 복사") { copy(ip) }
                                    .help("고정 이름을 찾지 못하는 기기에서 사용하세요. " + ip.absoluteString)
                            }
                            Button("브라우저에서 열기") { NSWorkspace.shared.open(link) }
                        }.controlSize(.small)
                        if activeNameUnavailable {
                            Text("고정 이름을 등록하지 못해 IP 주소를 표시합니다.").font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            } else { ProgressView().controlSize(.small) }

            if let failure = activeFailure { Text(failure).font(.caption).foregroundStyle(.red) }
            Text("공유 영상 \(urls.count)개").font(.headline)
            if urls.isEmpty {
                ContentUnavailableView("공유할 영상이 없습니다", systemImage: "film",
                    description: Text("라이브러리를 선택하거나 영상 파일을 추가하세요."))
            } else {
                List(urls, id: \.self) { url in
                    Label(url.lastPathComponent, systemImage: "film").lineLimit(1).truncationMode(.middle).help(url.path)
                }.listStyle(.bordered)
            }
            Text("링크를 아는 같은 네트워크의 사용자는 영상과 자막을 보고 저장할 수 있습니다. HTTP 연결이므로 신뢰하는 네트워크에서만 사용하세요. 다음 공유에도 기존 링크가 유효합니다. 접근을 취소하려면 공유 중지 후 링크를 재발급하세요.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if daemon.isRunning {
                    Text("PID \(daemon.status?.pid ?? 0) · 앱을 종료해도 스트리밍이 계속됩니다.")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button("백그라운드 중지", role: .destructive) {
                        Task { await daemon.disableBackgroundDaemon(); copied = nil; server.refreshNetworks() }
                    }
                } else if server.active {
                    Text("공유를 다시 시작해도 같은 링크를 사용합니다.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("공유 중지", role: .destructive) { server.stop(); copied = nil; server.refreshNetworks() }
                } else {
                    Button("링크 재발급…") { confirmRotation = true }
                        .confirmationDialog("기존 링크를 만료하고 새 링크를 발급할까요?", isPresented: $confirmRotation, titleVisibility: .visible) {
                            Button("링크 재발급", role: .destructive) { server.rotateLink() }
                            Button("취소", role: .cancel) {}
                        } message: {
                            Text("이전에 공유한 링크와 QR 코드는 더 이상 사용할 수 없습니다.")
                        }
                    if library.isScanning { ProgressView().controlSize(.small); Text("라이브러리 검색 중…") }
                    Spacer()
                    Button("앱 내에서 임시 공유") {
                        server.startCandidates()
                    }
                    .buttonStyle(.bordered)
                    .disabled(server.networks.isEmpty || urls.isEmpty || (server.scope == .library && library.isScanning))
                }
            }
        }
        .padding(22)
        .frame(minWidth: 560, minHeight: 580)
        .onAppear {
            server.refreshNetworks()
            daemon.refreshStatus()
        }
        .task { await server.launchIfRequested() }
    }

    private func copy(_ link: URL) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(link.absoluteString, forType: .string) { copied = link }
    }

    private func qrCode(_ url: URL) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: output.extent.size)
    }
}

/// 접속을 받을 네트워크를 고릅니다. 기본값은 유선과 Wi-Fi를 모두 포함합니다.
private struct PlaybackNetworkPicker: View {
    @Bindable var server: LibraryWebServer

    var body: some View {
        Picker("네트워크", selection: $server.network) {
            Text(server.networks.isEmpty ? "연결 없음" : "모든 네트워크").tag(nil as PlaybackNetwork?)
            ForEach(server.networks, id: \.self) { Text(verbatim: $0.label).tag(Optional($0)) }
        }
        Button("네트워크 새로 고침", systemImage: "arrow.clockwise") { server.refreshNetworks() }.labelStyle(.iconOnly)
    }
}

/// 설정에서 스트리밍 웹서버를 시작·중단하고 백그라운드 상시 실행(LaunchAgent)을 관리하는 섹션입니다.
struct StreamingServerSettingsSection: View {
    @Environment(\.openWindow) private var openWindow
    @State private var server = LibraryWebServer.shared
    @State private var daemon = StreamingDaemonManager.shared
    @State private var library = MediaLibrary.shared
    @State private var videoCount = 0
    @State private var copied: URL?

    private var isPreparingLibrary: Bool { server.scope == .library && library.isScanning }
    private var isServing: Bool { server.active || daemon.isRunning }

    private var activeLink: URL? {
        if server.active { return server.link }
        if daemon.isRunning, let str = daemon.status?.link { return URL(string: str) }
        return nil
    }

    private var activeIPLinks: [URL] {
        if server.active { return server.sortedIPLinks }
        if daemon.isRunning { return (daemon.status?.ipLinks ?? []).compactMap(URL.init(string:)) }
        return []
    }

    var body: some View {
        @Bindable var server = server
        Section("스트리밍 웹서버") {
            HStack(spacing: 12) {
                Label(statusText, systemImage: activeLink != nil ? "checkmark.circle.fill" : isServing ? "clock" : "stop.circle")
                    .foregroundStyle(activeLink != nil ? Color.green : isServing ? Color.orange : Color.secondary)
                Spacer()
                if daemon.isRunning {
                    Button("재시작", systemImage: "arrow.clockwise") {
                        Task { await daemon.restartBackgroundDaemon(from: server) }
                    }
                    .disabled(daemon.isBusy)
                    Button("서버 중단", systemImage: "stop.fill", role: .destructive) {
                        Task { await daemon.disableBackgroundDaemon() }
                    }
                    .disabled(daemon.isBusy)
                } else if server.active {
                    Button("서버 중단", systemImage: "stop.fill", role: .destructive) { server.stop() }
                        .help("접속 중인 기기의 재생도 함께 끊깁니다.")
                } else {
                    Button("서버 시작", systemImage: "play.fill") {
                        server.startCandidates()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(server.networks.isEmpty || videoCount == 0 || isPreparingLibrary)
                }
            }

            Toggle(isOn: Binding(
                get: { daemon.isInstalled },
                set: { enabled in
                    Task {
                        if enabled {
                            await daemon.enableBackgroundDaemon(from: server)
                        } else {
                            await daemon.disableBackgroundDaemon()
                        }
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("백그라운드 상시 실행 (앱 종료·재부팅 시 자동 시작)")
                    Text("macOS LaunchAgent로 등록해 앱 크래시·종료·재부팅 후에도 스트리밍 서버를 자동 유지합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(daemon.isBusy)

            if let failure = daemon.lastError ?? daemon.status?.failure ?? server.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            if isServing {
                if let link = activeLink { linkRow("접속 주소", link) }
                ForEach(activeIPLinks.filter { $0 != activeLink }, id: \.self) { linkRow("IP 주소", $0) }
            } else {
                Picker("공유 범위", selection: $server.scope) {
                    ForEach(LibraryWebServer.Scope.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                if server.scope == .selected {
                    Button("파일 선택…") { server.chooseFiles() }
                }
                HStack {
                    PlaybackNetworkPicker(server: server)
                }
                if server.networks.isEmpty {
                    Text("Wi-Fi 또는 유선 사설 네트워크에 연결한 뒤 새로 고침하세요.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            LabeledContent("공유 영상") {
                if !isServing && isPreparingLibrary {
                    Text("라이브러리 검색 중…")
                } else if daemon.isRunning {
                    Text("\(daemon.status?.movieCount ?? 0)개")
                } else {
                    Text("\(server.active ? server.movies.count : videoCount)개")
                }
            }
            Button("QR 코드 및 공유 목록…", systemImage: "qrcode") { openWindow(id: "library-share") }
            Text(daemon.isInstalled
                 ? "백그라운드 상시 실행이 켜져 있어 앱을 종료하거나 Mac을 재부팅해도 스트리밍 웹서버가 자동으로 동작합니다."
                 : "링크를 아는 같은 네트워크의 사용자가 영상과 자막을 볼 수 있으므로 신뢰하는 네트워크에서만 사용하세요.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { refresh() }
        // 다른 창에서 영상을 열거나 네트워크가 바뀐 뒤 설정으로 돌아오면 다시 확인합니다.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refresh() }
        .onChange(of: server.candidates.count) { _, count in videoCount = count }
        .onChange(of: server.active) { copied = nil; refresh() }
    }

    private var statusText: LocalizedStringKey {
        if daemon.isRunning {
            return activeLink != nil ? "백그라운드 상시 실행 중" : "백그라운드 시작 중…"
        }
        return server.link != nil ? "실행 중" : server.active ? "시작 중…" : "중지됨"
    }

    private func linkRow(_ title: LocalizedStringKey, _ link: URL) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Text(verbatim: link.absoluteString).font(.caption.monospaced())
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(link.absoluteString)
                Button(copied == link ? "복사됨" : "링크 복사", systemImage: copied == link ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(link.absoluteString, forType: .string) { copied = link }
                }
                Button("브라우저에서 열기", systemImage: "safari") { NSWorkspace.shared.open(link) }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
        }
    }

    private func refresh() {
        server.refreshNetworks()
        daemon.refreshStatus()
        videoCount = server.candidates.count
    }
}
