import CoreWLAN
import SwiftUI
import CoreImage.CIFilterBuiltins
import UniformTypeIdentifiers

struct LibrarySharingButton: View {
    @Environment(\.openWindow) private var openWindow
    var selection: [URL] = []

    var body: some View {
        Button("웹으로 영상 공유…", systemImage: LibraryWebServer.shared.active ? "wifi.circle.fill" : "wifi") {
            LibraryWebServer.shared.prepare(selection)
            openWindow(id: "library-share")
        }
        .help("같은 네트워크의 PC와 스마트폰에서 영상과 번역 자막 보기")
    }
}

struct LibrarySharingView: View {
    @State private var server = LibraryWebServer.shared
    @State private var library = MediaLibrary.shared
    @State private var networks = PlaybackNetwork.available
    @State private var network: PlaybackNetwork?
    @State private var copied: URL?
    @State private var confirmRotation = false
    private let wifi = CWWiFiClient.shared().interface()?.interfaceName

    private var candidates: [URL] {
        let urls: [URL]
        switch server.scope {
        case .open: urls = AppModel.openVideoURLs
        case .library: urls = library.items.filter { library.isFolderEnabled($0.rootURL) }.map(\.videoURL)
        case .selected: urls = server.selection
        }
        var seen = Set<URL>()
        return urls.map(\.standardizedFileURL).filter { $0.isFileURL && seen.insert($0).inserted }
    }

    var body: some View {
        @Bindable var server = server
        let urls = server.active ? server.movies.map(\.url) : candidates
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("웹으로 영상 공유", systemImage: "play.rectangle.on.rectangle").font(.title2.bold())
                Spacer()
                Text(server.link != nil ? "공유 중" : server.active ? "시작 중…" : "중지됨")
                    .foregroundStyle(server.active ? Color.green : Color.secondary)
            }
            if !server.active {
                Picker("공유 범위", selection: $server.scope) {
                    ForEach(LibraryWebServer.Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                HStack {
                    Picker("네트워크", selection: $network) {
                        if networks.isEmpty { Text("연결 없음").tag(nil as PlaybackNetwork?) }
                        ForEach(networks, id: \.self) { Text("\($0.name == wifi ? "Wi-Fi" : $0.name) · \($0.address)").tag(Optional($0)) }
                    }
                    Button("네트워크 새로 고침", systemImage: "arrow.clockwise") { refresh() }.labelStyle(.iconOnly)
                    Spacer()
                    Button("파일 선택…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.movie, .video]
                        panel.allowsMultipleSelection = true
                        if panel.runModal() == .OK { server.prepare(panel.urls) }
                    }
                }
                if network == nil { Text("Wi-Fi 또는 유선 사설 네트워크에 연결한 뒤 새로 고침하세요.").foregroundStyle(.orange) }
                if let failure = server.failure { Text(failure).foregroundStyle(.red) }
            } else if let link = server.link {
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
                            if let ip = server.ipLink, ip != link {
                                Button(copied == ip ? "IP 복사됨" : "IP 링크 복사") { copy(ip) }
                                    .help("고정 이름을 찾지 못하는 기기에서 사용하세요. " + ip.absoluteString)
                            }
                            Button("브라우저에서 열기") { NSWorkspace.shared.open(link) }
                        }.controlSize(.small)
                        if server.nameUnavailable {
                            Text("고정 이름을 등록하지 못해 IP 주소를 표시합니다.").font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            } else { ProgressView().controlSize(.small) }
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
                if server.active {
                    Text("공유를 다시 시작해도 같은 링크를 사용합니다.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("공유 중지", role: .destructive) { server.stop(); copied = nil; refresh() }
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
                    Button("공유 시작") {
                        guard let network else { return }
                        let selection = SharedMovie.catalog(urls, library: library.items)
                        server.start(selection, on: network)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(network == nil || urls.isEmpty || (server.scope == .library && library.isScanning))
                }
            }
        }
        .padding(22)
        .frame(minWidth: 540, minHeight: 520)
        .onAppear { refresh() }
        .task { await server.launchIfRequested() }
    }

    private func copy(_ link: URL) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(link.absoluteString, forType: .string) { copied = link }
    }

    private func refresh() {
        networks = PlaybackNetwork.available
        if !networks.contains(where: { $0 == network }) { network = networks.first }
    }

    private func qrCode(_ url: URL) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: output.extent.size)
    }
}
