import AVFoundation
import AppKit
import Darwin
import dnssd
import CryptoKit
import CoreWLAN
import Network
import Observation
import UniformTypeIdentifiers
import VideoLingoCore

struct PlaybackNetwork: Hashable {
    let name: String
    let address: String
    let mask: UInt32

    func contains(_ remote: IPv4Address) -> Bool {
        guard let local = IPv4Address(address) else { return false }
        return remote.rawValue.loadUnalignedUInt32 & mask == local.rawValue.loadUnalignedUInt32 & mask
    }

    static var available: [Self] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let list else { return [] }
        defer { freeifaddrs(list) }
        var results: [Self] = []
        for entry in sequence(first: list, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("en"), let addr = item.ifa_addr, let netmask = item.ifa_netmask,
                  addr.pointee.sa_family == AF_INET, item.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let numeric = UInt32(bigEndian: ip.s_addr)
            guard mask != 0, numeric >> 24 == 10 || numeric >> 20 == 0xac1 || numeric >> 16 == 0xc0a8 else { continue }
            results.append(Self(name: name, address: String(cString: inet_ntoa(ip)), mask: mask))
        }
        let wifi = CWWiFiClient.shared().interface()?.interfaceName
        return results.sorted { ($0.name == wifi ? 0 : 1, $0.name) < ($1.name == wifi ? 0 : 1, $1.name) }
    }

    var label: String {
        let wifi = CWWiFiClient.shared().interface()?.interfaceName
        return "\(name == wifi ? "Wi-Fi" : name) · \(address)"
    }
}

private extension Data {
    var loadUnalignedUInt32: UInt32 { withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
}

struct SharedMovie: Encodable, Sendable {
    let id: String
    let url: URL
    let title: String
    let translated: Bool
    let folders: [String]
    let sizeBytes: Int64
    let ext: String
    let modifiedAt: Double?
    enum CodingKeys: CodingKey { case id, title, translated, folders, sizeBytes, ext, modifiedAt }

    init(
        url: URL,
        translated: Bool,
        root: URL? = nil,
        rootLabel: String? = nil,
        sizeBytes: Int64? = nil,
        modifiedAt: Date? = nil
    ) {
        self.url = url
        self.translated = translated
        title = url.deletingPathExtension().lastPathComponent
        id = Self.id(for: url)
        var labels = PlaybackFolders.labels(for: url, root: root)
        if let rootLabel { labels[0] = rootLabel }
        folders = labels
        ext = url.pathExtension.uppercased()
        if let sizeBytes {
            self.sizeBytes = sizeBytes
            self.modifiedAt = modifiedAt?.timeIntervalSince1970
        } else {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            self.sizeBytes = Int64(values?.fileSize ?? 0)
            self.modifiedAt = (modifiedAt ?? values?.contentModificationDate)?.timeIntervalSince1970
        }
    }

    static func id(for url: URL) -> String {
        SHA256.hash(data: Data(url.path.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func catalog(_ urls: [URL], library: [MediaLibraryItem]) -> [SharedMovie] {
        let entries = Dictionary(library.map { ($0.videoURL.path, $0) }, uniquingKeysWith: { first, _ in first })
        var aliases: [String: String] = [:]
        var used = Set<String>()
        return urls.map { url in
            let item = entries[url.path]
            let root = item?.rootURL ?? url.deletingLastPathComponent()
            if aliases[root.path] == nil {
                let base = PlaybackFolders.labels(for: url, root: root)[0]
                var label = base
                var suffix = 1
                while !used.insert(label).inserted {
                    suffix += 1
                    label = "\(base) (\(suffix))"
                }
                aliases[root.path] = label
            }
            return SharedMovie(
                url: url,
                translated: (item?.resultSummary.translationFileCount ?? 0) > 0,
                root: root,
                rootLabel: aliases[root.path],
                sizeBytes: item?.size,
                modifiedAt: item?.modifiedAt
            )
        }
    }
}

/// 공유 주소의 비공개 경로는 사용자별로 한 번만 생성합니다.
struct PlaybackAddress {
    static let port: NWEndpoint.Port = 54917
    static let hostname = "vautolang.local"
    let directory: URL
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "VideoLingo/WebSharing", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    private var file: URL { directory.appending(path: "link-id") }
    var progressFile: URL { directory.appending(path: "progress.json") }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func load() throws -> String {
        if !FileManager.default.fileExists(atPath: file.path) {
            try prepareDirectory()
            try Data(UUID().uuidString.utf8).write(to: file, options: .withoutOverwriting)
        }
        let value = try String(contentsOf: file, encoding: .utf8)
        guard let id = UUID(uuidString: value) else { throw CocoaError(.fileReadCorruptFile) }
        return id.uuidString
    }

    func rotate() throws {
        try prepareDirectory()
        try Data(UUID().uuidString.utf8).write(to: file, options: .atomic)
    }
}

@MainActor @Observable
final class LibraryWebServer {
    static let shared = LibraryWebServer()
    private init() {}
    static let launchLibrary = CommandLine.arguments.contains("--share-library")
    static let isDaemonProcess = CommandLine.arguments.contains(StreamingLaunchAgentPlist.daemonArgument)
    private var launchPending = launchLibrary

    /// `--streaming-daemon` 백그라운드 프로세스 전용 실행 루프입니다.
    /// Mac 재부팅 직후 네트워크·라이브러리 준비를 기다리고, IP 변경 시 자동으로 재바인딩하며 상태를 기록합니다.
    func runDaemonLoop() async {
        let daemon = StreamingDaemonManager.shared
        let library = MediaLibrary.shared
        let config = daemon.loadConfig()

        daemon.writeDaemonStatus(StreamingDaemonStatus(
            pid: getpid(),
            link: nil,
            ipLinks: [],
            movieCount: 0,
            moviePaths: [],
            failure: nil
        ))

        // 1) 라이브러리 스캔 완료 대기
        while library.isScanning {
            try? await Task.sleep(for: .milliseconds(250))
        }

        // 2) 재부팅 직후 Wi-Fi/유선 IP 할당 대기 (최대 60초)
        for _ in 0..<30 {
            refreshNetworks()
            if !networks.isEmpty { break }
            daemon.writeDaemonStatus(StreamingDaemonStatus(
                pid: getpid(),
                link: nil,
                ipLinks: [],
                movieCount: 0,
                moviePaths: [],
                failure: "네트워크 연결을 기다리는 중…"
            ))
            try? await Task.sleep(for: .seconds(2))
        }

        var lastNetworkSet = Set<PlaybackNetwork>()

        func buildCatalog() -> [SharedMovie] {
            let items = library.items.filter { library.isFolderEnabled($0.rootURL) }
            switch config.mode {
            case .selected where !config.selectedPaths.isEmpty:
                let urls = config.selectedPaths
                    .map { URL(fileURLWithPath: $0).standardizedFileURL }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                return SharedMovie.catalog(urls, library: items)
            default:
                return SharedMovie.catalog(items.map(\.videoURL), library: items)
            }
        }

        func targetNetworks() -> [PlaybackNetwork] {
            refreshNetworks()
            if let preferred = config.preferredNetworkName,
               let match = networks.first(where: { $0.name == preferred }) {
                return [match]
            }
            return networks
        }

        func publishStatus() {
            daemon.writeDaemonStatus(StreamingDaemonStatus(
                pid: getpid(),
                link: link?.absoluteString,
                ipLinks: sortedIPLinks.map(\.absoluteString),
                movieCount: movies.count,
                moviePaths: movies.map(\.url.path),
                nameUnavailable: nameUnavailable,
                failure: failure
            ))
        }

        let initialCatalog = buildCatalog()
        let initialNetworks = targetNetworks()
        if initialCatalog.isEmpty {
            failure = "공유할 라이브러리 영상이 없습니다."
            publishStatus()
        } else if initialNetworks.isEmpty {
            failure = "사용 가능한 사설 네트워크가 없습니다."
            publishStatus()
        } else {
            lastNetworkSet = Set(initialNetworks)
            start(initialCatalog, on: initialNetworks)
            for _ in 0..<25 where active && !hasRegisteredName && !nameUnavailable {
                publishStatus()
                try? await Task.sleep(for: .milliseconds(200))
            }
            publishStatus()
        }

        // 3) 네트워크 변경 감지 및 상태 주기 갱신 루프
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(12))
            let currentTargets = targetNetworks()
            let currentSet = Set(currentTargets)
            if currentSet != lastNetworkSet && !currentTargets.isEmpty {
                let catalog = buildCatalog()
                if !catalog.isEmpty {
                    stop()
                    try? await Task.sleep(for: .milliseconds(300))
                    lastNetworkSet = currentSet
                    start(catalog, on: currentTargets)
                    for _ in 0..<20 where active && !hasRegisteredName && !nameUnavailable {
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
            publishStatus()
        }
    }

    func launchIfRequested() async {
        guard launchPending else { return }
        launchPending = false
        scope = .library
        let library = MediaLibrary.shared
        while library.isScanning {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        refreshNetworks()
        guard !active, !networks.isEmpty else { return }
        let items = library.items.filter { library.isFolderEnabled($0.rootURL) }
        let selection = SharedMovie.catalog(items.map(\.videoURL), library: items)
        guard !selection.isEmpty else { failure = "공유할 라이브러리 영상이 없습니다."; return }
        start(selection, on: networks)
        while active && link == nil {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        // Bonjour 주소가 등록된 후 브라우저와 QR 코드에 같은 주소를 사용합니다.
        for _ in 0..<30 where active && !hasRegisteredName && !nameUnavailable {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        if let link { NSWorkspace.shared.open(link) }
    }
    enum Scope: String, CaseIterable { case open = "현재 열린 영상", library = "라이브러리 전체", selected = "선택한 파일" }
    var scope = Scope.open
    private(set) var selection: [URL] = []

    /// 현재 공유 범위에 해당하는 영상입니다. 공유 창과 설정에서 함께 사용합니다.
    var candidates: [URL] {
        let urls: [URL]
        switch scope {
        case .open: urls = AppModel.openVideoURLs
        case .library:
            let library = MediaLibrary.shared
            urls = library.items.filter { library.isFolderEnabled($0.rootURL) }.map(\.videoURL)
        case .selected: urls = selection
        }
        var seen = Set<URL>()
        return urls.map(\.standardizedFileURL).filter { $0.isFileURL && seen.insert($0).inserted }
    }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { prepare(panel.urls) }
    }

    func startCandidates() {
        refreshNetworks()
        start(SharedMovie.catalog(candidates, library: MediaLibrary.shared.items), on: network.map { [$0] } ?? networks)
    }

    func prepare(_ urls: [URL]) {
        guard !active else { return }
        if !urls.isEmpty {
            selection = urls
            scope = .selected
        }
    }
    /// 수신 중인 네트워크별 IP 주소입니다.
    private(set) var ipLinks: [PlaybackNetwork: URL] = [:]
    var sortedIPLinks: [URL] { sharedNetworks.compactMap { ipLinks[$0] } }
    /// 고정 이름이 등록되면 이름 주소를, 아니면 첫 번째 IP 주소를 사용합니다.
    var link: URL? {
        guard let first = sortedIPLinks.first else { return nil }
        guard hasRegisteredName, var parts = URLComponents(url: first, resolvingAgainstBaseURL: false) else { return first }
        parts.host = PlaybackAddress.hostname
        return parts.url ?? first
    }
    private(set) var networks = PlaybackNetwork.available
    /// nil이면 사용할 수 있는 모든 네트워크에서 접속을 받습니다.
    var network: PlaybackNetwork?
    private var sharedNetworks: [PlaybackNetwork] = []
    private var hasRegisteredName = false
    private(set) var nameUnavailable = false
    @ObservationIgnored private var registration: DNSServiceRef?
    @ObservationIgnored private var records: [PlaybackNetwork: DNSRecordRef] = [:]
    private let address = PlaybackAddress()

    func rotateLink() {
        guard !active else { return }
        do {
            try address.rotate()
            failure = nil
        } catch { failure = error.localizedDescription }
    }

    func refreshNetworks() {
        networks = PlaybackNetwork.available
        if let network, !networks.contains(network) { self.network = nil }
    }

    // 등록 범위를 실제로 수신 중인 LAN 인터페이스로 한정합니다.
    private func publishName(for network: PlaybackNetwork) {
        let index = if_nametoindex(network.name)
        var ip = in_addr()
        var record: DNSRecordRef?
        if registration == nil {
            var service: DNSServiceRef?
            guard DNSServiceCreateConnection(&service) == 0, let service else { nameUnavailable = true; return }
            guard DNSServiceSetDispatchQueue(service, .main) == 0 else {
                DNSServiceRefDeallocate(service)
                nameUnavailable = true
                return
            }
            registration = service
        }
        // 공유 레코드는 IPv6 조회에 부재 응답을 보내지 않아 접속이 5초씩 지연되므로 고유 레코드를 사용합니다.
        guard index != 0, inet_pton(AF_INET, network.address, &ip) == 1,
              DNSServiceRegisterRecord(registration, &record, UInt32(kDNSServiceFlagsUnique), index,
                PlaybackAddress.hostname + ".", UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN),
                4, &ip, 60, { _, _, _, error, _ in
                    MainActor.assumeIsolated { LibraryWebServer.shared.nameRegistered(error == 0) }
                }, nil) == 0 else {
            nameUnavailable = !hasRegisteredName
            return
        }
        records[network] = record
    }

    private func nameRegistered(_ success: Bool) {
        guard active else { return }
        if success { hasRegisteredName = true }
        nameUnavailable = !hasRegisteredName
    }
    private(set) var active = false
    private(set) var failure: String?
    private(set) var movies: [SharedMovie] = []
    @ObservationIgnored private var listeners: [PlaybackNetwork: NWListener] = [:]
    @ObservationIgnored private var clients: [UUID: NWConnection] = [:]
    @ObservationIgnored private let queue = DispatchQueue(label: "VideoLingo.LibraryWeb", qos: .userInitiated)
    @ObservationIgnored private var session: PlaybackSession?

    func start(_ selection: [SharedMovie], on networks: [PlaybackNetwork]) {
        guard !active, !selection.isEmpty, !networks.isEmpty else { return }
        failure = nil
        do {
            let token = try address.load()
            let session = PlaybackSession(movies: selection, token: token, progressFile: address.progressFile)
            for network in networks {
                listeners[network] = try listener(on: network, session: session, token: token)
            }
            self.session = session
            sharedNetworks = networks
            movies = selection
            active = true
            for listener in listeners.values { listener.start(queue: queue) }
        } catch {
            listeners.removeAll()
            failure = error.localizedDescription
        }
    }

    private func listener(on network: PlaybackNetwork, session: PlaybackSession, token: String) throws -> NWListener {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(network.address), port: PlaybackAddress.port)
        let incoming = try NWListener(using: params)
        incoming.stateUpdateHandler = { [weak self, weak incoming] state in
            Task { @MainActor in
                guard let self, let incoming, self.listeners[network] === incoming else { return }
                switch state {
                case .ready:
                    guard let port = incoming.port, self.ipLinks[network] == nil else { return }
                    self.ipLinks[network] = URL(string: "http://\(network.address):\(port)/\(token)/")
                    self.publishName(for: network)
                case .failed(let error), .waiting(let error):
                    self.listenerFailed(on: network, error)
                default: break
                }
            }
        }
        incoming.newConnectionHandler = { [weak self, weak incoming] connection in
            Task { @MainActor in
                guard let self, let incoming, self.listeners[network] === incoming, self.clients.count < 96,
                      case .hostPort(.ipv4(let remote), _) = connection.endpoint, network.contains(remote),
                      let port = incoming.port else { connection.cancel(); return }
                let id = UUID()
                self.clients[id] = connection
                connection.start(queue: self.queue)
                let host = "\(network.address):\(port)"
                Task.detached(priority: .userInitiated) {
                    await PlaybackClient(connection: connection).serve(session, host: host)
                    connection.cancel()
                    await self.finished(id)
                }
            }
        }
        return incoming
    }

    /// 한 네트워크에서 실패해도 나머지 네트워크의 공유는 유지합니다.
    private func listenerFailed(on network: PlaybackNetwork, _ error: NWError) {
        listeners.removeValue(forKey: network)?.cancel()
        ipLinks[network] = nil
        if let registration, let record = records.removeValue(forKey: network) {
            DNSServiceRemoveRecord(registration, record, 0)
        }
        if listeners.isEmpty { stop() }
        let reason = error == .posix(.EADDRINUSE)
            ? "고정 포트 \(PlaybackAddress.port)을 다른 프로그램이 사용 중입니다. 해당 프로그램을 종료한 뒤 다시 시도하세요."
            : error.localizedDescription
        failure = "\(network.address): \(reason)"
    }

    private func finished(_ id: UUID) { clients[id] = nil }

    func stop() {
        if let registration { DNSServiceRefDeallocate(registration) }
        registration = nil
        records.removeAll()
        ipLinks.removeAll()
        sharedNetworks = []
        hasRegisteredName = false
        nameUnavailable = false
        for listener in listeners.values { listener.cancel() }
        listeners.removeAll()
        for client in clients.values { client.forceCancel() }
        clients.removeAll()
        session?.stop()
        session = nil
        movies = []
        failure = nil
        active = false
    }
}

/// 기기 간 LAN 이어보기 진행률을 영구 저장·동기화하는 액터입니다.
private actor WebProgressStore {
    private let fileURL: URL
    private var entries: [String: PlaybackWatchProgress] = [:]

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: PlaybackWatchProgress].self, from: data) {
            self.entries = decoded
        }
    }

    func snapshotJSON() -> Data {
        (try? JSONEncoder().encode(entries)) ?? Data("{}".utf8)
    }

    func update(movieID: String, progress: PlaybackWatchProgress) {
        if let existing = entries[movieID], existing.updatedAt > progress.updatedAt {
            return
        }
        entries[movieID] = progress
        if entries.count > 2000 {
            let trimmed = entries.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(1500)
            entries = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(entries) {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

private final class PlaybackSession: Sendable {
    let prefix: String
    let index: Data
    let indexETag: String
    let htmlData: Data
    let htmlETag: String
    let movieCount: Int
    let movies: [String: URL]
    let previews = WebPreviews()
    let progressStore: WebProgressStore
    let requests: WebTranslationMailbox

    init(movies: [SharedMovie], token: String, progressFile: URL) {
        prefix = "/\(token)/"
        let encoded = (try? JSONEncoder().encode(movies)) ?? Data("[]".utf8)
        index = encoded
        indexETag = Self.etag(for: encoded)
        let page = Data(LibraryWebPage.html.utf8)
        htmlData = page
        htmlETag = Self.etag(for: page)
        movieCount = movies.count
        self.movies = Dictionary(movies.map { ($0.id, $0.url) }, uniquingKeysWith: { first, _ in first })
        self.progressStore = WebProgressStore(fileURL: progressFile)
        self.requests = WebTranslationMailbox(directory: progressFile.deletingLastPathComponent())
    }

    static func etag(for data: Data) -> String {
        let hash = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\"\(hash)\""
    }

    func stop() { Task { await previews.stop() } }
}

private struct PlaybackClient: Sendable {
    let connection: NWConnection

    private static let cachedAppIconPNG: Data? = {
        let candidate: NSImage? =
            NSImage(named: NSImage.Name("AppIcon"))
            ?? Bundle.main.url(forResource: "AppIcon", withExtension: "icns").flatMap { NSImage(contentsOf: $0) }
            ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        guard let image = candidate else { return nil }
        let side = 256
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: side,
            pixelsHigh: side,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1.0)
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }()

    func serve(_ session: PlaybackSession, host: String) async {
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        var servedCount = 0

        // HTTP/1.1 Keep-Alive: 동일 TCP 연결에서 최대 64건까지 재사용해 썸네일·자막·Range 요청 지연을 대폭 줄입니다.
        while servedCount < 64 {
            let idleSeconds = servedCount == 0 ? 12 : 18
            let conn = connection
            let timeout = Task {
                try await Task.sleep(for: .seconds(idleSeconds))
                conn.forceCancel()
            }
            defer { timeout.cancel() }

            do {
                while buffer.range(of: delimiter) == nil {
                    guard buffer.count < 24576, let part = await receive(), !part.isEmpty else { return }
                    buffer.append(part)
                }
                timeout.cancel()

                guard let headerRange = buffer.range(of: delimiter) else { return }
                let headerBytes = buffer.subdata(in: 0..<headerRange.lowerBound)
                buffer.removeSubrange(0..<headerRange.upperBound)

                let lines = String(decoding: headerBytes, as: UTF8.self).components(separatedBy: "\r\n")
                guard let requestLine = lines.first else { return }
                let first = requestLine.split(separator: " ")
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if line.isEmpty { break }
                    let pair = line.split(separator: ":", maxSplits: 1)
                    if pair.count == 2 { headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
                }

                let contentLength = Int(headers["content-length"] ?? "") ?? 0
                var body = Data()
                if contentLength > 0 {
                    guard contentLength <= 8192 else {
                        try await reply("413 Content Too Large", keepAlive: false)
                        return
                    }
                    while buffer.count < contentLength {
                        guard let part = await receive(), !part.isEmpty else { return }
                        buffer.append(part)
                    }
                    body = buffer.subdata(in: 0..<contentLength)
                    buffer.removeSubrange(0..<contentLength)
                }

                let wantsClose = headers["connection"]?.lowercased().contains("close") == true
                let keepAlive = !wantsClose && servedCount < 63
                servedCount += 1

                guard let authority = headers["host"]?.lowercased(),
                      authority == host || authority == "\(PlaybackAddress.hostname):\(PlaybackAddress.port)" else {
                    try await reply("404 Not Found", keepAlive: false)
                    return
                }

                let method = first.first.map(String.init) ?? ""
                let rawTarget = first.count >= 2 ? String(first[1]) : ""
                let targetParts = rawTarget.split(separator: "?", maxSplits: 1)
                let rawPath = targetParts.first.map(String.init) ?? ""
                let queryString = targetParts.count > 1 ? String(targetParts[1]) : ""
                let query = parseQuery(queryString)

                let sameOrigin = headers["origin"]?.lowercased() == "http://" + authority
                let isConvertPost = method == "POST" && headers["x-playback"] == "convert" && sameOrigin
                let isProgressPost = method == "POST" && headers["x-playback"] == "progress" && sameOrigin

                let isTranslatePost = method == "POST" && headers["x-playback"] == "translate" && sameOrigin

                guard first.count == 3,
                      method == "GET" || method == "HEAD" || isConvertPost || isProgressPost || isTranslatePost,
                      rawPath.hasPrefix(session.prefix) else {
                    try await reply("404 Not Found", keepAlive: false)
                    return
                }

                let head = method == "HEAD"
                let path = String(rawPath.dropFirst(session.prefix.count))
                let ifNoneMatch = headers["if-none-match"]

                if isConvertPost && !path.hasPrefix("compatible/") {
                    try await reply("405 Method Not Allowed", keepAlive: keepAlive)
                    if !keepAlive { return }
                    continue
                }
                if isTranslatePost && !path.hasPrefix("translate/") {
                    try await reply("405 Method Not Allowed", keepAlive: keepAlive)
                    if !keepAlive { return }
                    continue
                }
                if isProgressPost && !path.hasPrefix("progress/") {
                    try await reply("405 Method Not Allowed", keepAlive: keepAlive)
                    if !keepAlive { return }
                    continue
                }

                if path.isEmpty {
                    if PlaybackETag.matches(ifNoneMatch: ifNoneMatch, etag: session.htmlETag) {
                        try await replyNotModified(etag: session.htmlETag, cacheControl: "private, no-cache", keepAlive: keepAlive)
                    } else {
                        try await reply("200 OK", "text/html; charset=utf-8", session.htmlData, head,
                                        etag: session.htmlETag, cacheControl: "private, no-cache", keepAlive: keepAlive)
                    }
                } else if path == "app-icon.png" || path == "favicon.ico" || path == "apple-touch-icon.png" {
                    if let iconData = Self.cachedAppIconPNG {
                        try await reply("200 OK", "image/png", iconData, head,
                                        cacheControl: "public, max-age=86400", keepAlive: keepAlive)
                    } else {
                        try await reply("404 Not Found", keepAlive: keepAlive)
                    }
                } else if path == "ping" {
                    let payload = Data("{\"ok\":true,\"count\":\(session.movieCount)}".utf8)
                    try await reply("200 OK", "application/json", payload, head, keepAlive: keepAlive)
                } else if path == "list" {
                    if PlaybackETag.matches(ifNoneMatch: ifNoneMatch, etag: session.indexETag) {
                        try await replyNotModified(etag: session.indexETag, cacheControl: "private, no-cache", keepAlive: keepAlive)
                    } else {
                        try await reply("200 OK", "application/json", session.index, head,
                                        etag: session.indexETag, cacheControl: "private, no-cache", keepAlive: keepAlive)
                    }
                } else if path == "requests" {
                    let payload = try JSONEncoder().encode(session.requests.statuses())
                    try await reply("200 OK", "application/json", payload, head, keepAlive: keepAlive)
                } else if path == "progress" {
                    let payload = await session.progressStore.snapshotJSON()
                    try await reply("200 OK", "application/json", payload, head, keepAlive: keepAlive)
                } else {
                    let route = path.split(separator: "/", omittingEmptySubsequences: false)
                    guard route.count >= 2, let url = session.movies[String(route[1])] else {
                        try await reply("404 Not Found", keepAlive: keepAlive)
                        if !keepAlive { return }
                        continue
                    }
                    guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
                        try await reply("404 Not Found", keepAlive: keepAlive)
                        if !keepAlive { return }
                        continue
                    }

                    switch route[0] {
                    case "video":
                        try await stream(url, range: headers["range"], ifRange: headers["if-range"], ifNoneMatch: ifNoneMatch, head: head, downloadName: nil, keepAlive: keepAlive)
                    case "download":
                        try await stream(url, range: headers["range"], ifRange: headers["if-range"], ifNoneMatch: ifNoneMatch, head: head, downloadName: url.lastPathComponent, keepAlive: false)
                        return
                    case "poster":
                        guard let image = await session.previews.poster(url) else {
                            try await reply("404 Not Found", keepAlive: keepAlive)
                            break
                        }
                        let etag = PlaybackSession.etag(for: image)
                        if PlaybackETag.matches(ifNoneMatch: ifNoneMatch, etag: etag) {
                            try await replyNotModified(etag: etag, cacheControl: "private, max-age=3600", keepAlive: keepAlive)
                        } else {
                            try await reply("200 OK", "image/jpeg", image, head,
                                            etag: etag, cacheControl: "private, max-age=3600", keepAlive: keepAlive)
                        }
                    case "captions":
                        let (live, translated) = await AppModel.liveCaptions(for: url)
                        let captions = MediaSidecarStore.playbackCaptions(for: url, live: live, translated: translated)
                        let encoded = try JSONEncoder().encode(captions)
                        let etag = PlaybackSession.etag(for: encoded)
                        if PlaybackETag.matches(ifNoneMatch: ifNoneMatch, etag: etag) {
                            try await replyNotModified(etag: etag, cacheControl: "private, no-cache", keepAlive: keepAlive)
                        } else {
                            try await reply("200 OK", "application/json", encoded, head,
                                            etag: etag, cacheControl: "private, no-cache", keepAlive: keepAlive)
                        }
                    case "vtt", "srt":
                        let mode = route.count >= 3
                            ? (String(route[2]).removingPercentEncoding ?? String(route[2]))
                            : (query["mode"] ?? "original")
                        let (live, translated) = await AppModel.liveCaptions(for: url)
                        let captions = MediaSidecarStore.playbackCaptions(for: url, live: live, translated: translated)
                        let isSRT = route[0] == "srt"
                        let subtitle = Data((isSRT ? captions.srt(for: mode) : captions.webVTT(for: mode)).utf8)
                        if isSRT && subtitle.isEmpty {
                            try await reply("404 Not Found", keepAlive: keepAlive)
                            break
                        }
                        var extra = ""
                        if query["dl"] == "1" {
                            let name = url.deletingPathExtension().lastPathComponent + "." + String(route[0])
                            extra = "Content-Disposition: \(PlaybackDownload.disposition(filename: name))\r\n"
                        }
                        try await reply("200 OK", isSRT ? "application/x-subrip; charset=utf-8" : "text/vtt; charset=utf-8", subtitle, head, extra: extra, keepAlive: keepAlive)
                    case "progress":
                        guard isProgressPost,
                              let decoded = try? JSONDecoder().decode(PlaybackWatchProgress.self, from: body) else {
                            try await reply("400 Bad Request", keepAlive: keepAlive)
                            break
                        }
                        await session.progressStore.update(movieID: String(route[1]), progress: decoded)
                        try await reply("204 No Content", keepAlive: keepAlive)
                    case "translate":
                        guard isTranslatePost else {
                            try await reply("405 Method Not Allowed", keepAlive: keepAlive)
                            break
                        }
                        try session.requests.submit(id: String(route[1]), video: url)
                        try await reply("202 Accepted", keepAlive: keepAlive)
                    case "compatible":
                        let quality = PlaybackTranscodeQuality(rawValue: query["q"] ?? "") ?? .p720
                        switch await session.previews.compatible(url, quality: quality, start: isConvertPost) {
                        case .ready(let result):
                            if isConvertPost {
                                try await reply("200 OK", keepAlive: keepAlive)
                            } else {
                                let name = query["dl"] == "1" ? url.deletingPathExtension().lastPathComponent + " (\(quality.rawValue)p).mp4" : nil
                                try await stream(result, range: headers["range"], ifRange: headers["if-range"], ifNoneMatch: ifNoneMatch, head: head, downloadName: name, keepAlive: keepAlive)
                            }
                        case .working(let progress):
                            let pct = String(format: "%.3f", min(0.99, max(0, progress)))
                            try await reply("202 Accepted", extra: "X-Convert-Progress: \(pct)\r\n", keepAlive: keepAlive)
                        case .busy:
                            try await reply("409 Conflict", keepAlive: keepAlive)
                        case .failed:
                            try await reply("422 Unprocessable Content", keepAlive: keepAlive)
                        }
                    default:
                        try await reply("404 Not Found", keepAlive: keepAlive)
                    }
                }

                if !keepAlive { return }
            } catch { return }
        }
    }

    private func parseQuery(_ query: String) -> [String: String] {
        guard !query.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            let key = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : ""
            result[key] = value
        }
        return result
    }

    private func receive() async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { bytes, _, _, _ in
                continuation.resume(returning: bytes)
            }
        }
    }

    private func send(_ bytes: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func header(
        _ status: String,
        _ type: String,
        _ length: UInt64,
        cacheControl: String = "private, no-store",
        etag: String? = nil,
        extra: String = "",
        keepAlive: Bool = true
    ) async throws {
        var fields = [
            "HTTP/1.1 " + status,
            "Content-Type: " + type,
            "Content-Length: \(length)",
            "Referrer-Policy: no-referrer",
            "Cache-Control: " + cacheControl,
            "Connection: " + (keepAlive ? "keep-alive" : "close"),
            "X-Content-Type-Options: nosniff",
            "Cross-Origin-Resource-Policy: same-origin",
            "Content-Security-Policy: default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'"
        ]
        if keepAlive {
            fields.append("Keep-Alive: timeout=18, max=64")
        }
        if let etag {
            fields.append("ETag: \(etag)")
        }
        try await send(Data((fields.joined(separator: "\r\n") + "\r\n" + extra + "\r\n").utf8))
    }

    private func replyNotModified(etag: String, cacheControl: String, keepAlive: Bool) async throws {
        try await header("304 Not Modified", "text/plain", 0, cacheControl: cacheControl, etag: etag, keepAlive: keepAlive)
    }

    private func reply(
        _ status: String,
        _ type: String = "text/plain",
        _ data: Data = Data(),
        _ head: Bool = false,
        etag: String? = nil,
        cacheControl: String = "private, no-store",
        extra: String = "",
        keepAlive: Bool = true
    ) async throws {
        try await header(status, type, UInt64(data.count), cacheControl: cacheControl, etag: etag, extra: extra, keepAlive: keepAlive)
        if !head && !data.isEmpty { try await send(data) }
    }

    private func stream(
        _ url: URL,
        range requestedRange: String?,
        ifRange: String?,
        ifNoneMatch: String?,
        head: Bool,
        downloadName: String?,
        keepAlive: Bool
    ) async throws {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
              values.isRegularFile == true,
              let file = try? FileHandle(forReadingFrom: url) else {
            return try await reply("404 Not Found", keepAlive: keepAlive)
        }
        defer { try? file.close() }
        let length = try file.seekToEnd()
        let mtime = Int64(values.contentModificationDate?.timeIntervalSince1970 ?? 0)
        let etag = "\"\(length)-\(mtime)\""
        let range = PlaybackDownload.honorsRange(ifRange: ifRange, etag: etag) ? requestedRange : nil
        if range == nil, downloadName == nil, PlaybackETag.matches(ifNoneMatch: ifNoneMatch, etag: etag) {
            return try await replyNotModified(etag: etag, cacheControl: "private, no-cache", keepAlive: keepAlive)
        }

        var bounds = UInt64(0)..<length
        var extra = "Accept-Ranges: bytes\r\n"
        if let downloadName {
            extra += "Content-Disposition: \(PlaybackDownload.disposition(filename: downloadName))\r\n"
        }
        if let range {
            guard let parsed = PlaybackRange.parse(range, length: length) else {
                return try await header("416 Range Not Satisfiable", "text/plain", 0,
                                        extra: "Content-Range: bytes */\(length)\r\n", keepAlive: keepAlive)
            }
            bounds = parsed
            extra += "Content-Range: bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/\(length)\r\n"
        }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        var remaining = bounds.upperBound - bounds.lowerBound
        try await header(
            range == nil ? "200 OK" : "206 Partial Content",
            mime,
            remaining,
            // 내려받는 큰 파일이 브라우저 캐시에도 쌓이지 않게 합니다.
            cacheControl: downloadName == nil ? "private, max-age=3600" : "private, no-cache",
            etag: etag,
            extra: extra,
            keepAlive: keepAlive
        )
        guard !head else { return }
        try file.seek(toOffset: bounds.lowerBound)
        while remaining > 0 {
            guard let chunk = try file.read(upToCount: Int(min(remaining, 512 * 1024))), !chunk.isEmpty else { break }
            try await send(chunk)
            remaining -= UInt64(chunk.count)
        }
    }
}

/// 원본은 변경하지 않고 브라우저가 직접 재생할 수 없는 영상만 임시 변환하며, 썸네일을 병렬·중복제거 캐싱합니다.
private actor WebPreviews {
    enum Conversion { case ready(URL), working(Double), busy, failed }
    private struct TranscodeKey: Hashable {
        let url: URL
        let quality: PlaybackTranscodeQuality
    }

    private let cache = NSCache<NSURL, NSData>()
    private var inFlightPosters: [URL: Task<Data?, Never>] = [:]
    private let directory = URL.temporaryDirectory.appending(path: "VAutoLang-\(UUID())", directoryHint: .isDirectory)
    private var files: [TranscodeKey: URL] = [:]
    private var current: (key: TranscodeKey, process: Process, durationSec: Double, progress: Double)?
    private var stopped = false
    private var generating = 0

    init() { cache.totalCostLimit = 64 * 1024 * 1024 }

    func poster(_ url: URL) async -> Data? {
        if let image = cache.object(forKey: url as NSURL) { return image as Data }
        if let existing = inFlightPosters[url] {
            return await existing.value
        }
        guard !stopped else { return nil }

        let task = Task<Data?, Never> {
            await self.generatePoster(url)
        }
        inFlightPosters[url] = task
        let data = await task.value
        inFlightPosters[url] = nil
        return data
    }

    private func generatePoster(_ url: URL) async -> Data? {
        while generating >= 4 && !stopped { try? await Task.sleep(for: .milliseconds(50)) }
        guard !stopped else { return nil }
        generating += 1
        defer { generating -= 1 }

        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1.0, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1.0, preferredTimescale: 600)

        // 검정 인트로 프레임을 피하기 위해 전체 길이의 10% 지점(1~12초)을 우선 추출하고, 실패 시 0초로 폴백합니다.
        let targetTime: CMTime
        if let cmDur = try? await asset.load(.duration), cmDur.seconds.isFinite, cmDur.seconds > 2.5 {
            let sec = min(12.0, max(1.0, cmDur.seconds * 0.1))
            targetTime = CMTime(seconds: sec, preferredTimescale: 600)
        } else {
            targetTime = .zero
        }

        let cgImage: CGImage?
        if let first = try? await generator.image(at: targetTime) {
            cgImage = first.image
        } else if targetTime != .zero, let fallback = try? await generator.image(at: .zero) {
            cgImage = fallback.image
        } else {
            cgImage = nil
        }

        guard let cgImage,
              let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .jpeg, properties: [.compressionFactor: 0.78])
        else { return nil }
        cache.setObject(data as NSData, forKey: url as NSURL, cost: data.count)
        return data
    }

    func compatible(_ url: URL, quality: PlaybackTranscodeQuality, start: Bool) async -> Conversion {
        guard !stopped else { return .failed }
        let key = TranscodeKey(url: url, quality: quality)
        if let file = files[key] { return .ready(file) }
        if let current {
            return current.key == key ? .working(current.progress) : .busy
        }
        guard start, let tool = FFmpegToolLocator.executable(named: "ffmpeg") else { return .failed }

        let asset = AVURLAsset(url: url)
        let durationSec: Double = (try? await asset.load(.duration).seconds).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0

        let output = directory.appending(path: "\(UUID()).mp4")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let process = Process()
            let progressPipe = Pipe()
            process.executableURL = tool
            process.arguments = [
                "-nostdin", "-v", "error", "-progress", "pipe:1", "-nostats",
                "-protocol_whitelist", "file,pipe", "-i", url.path,
                "-map", "0:v:0", "-map", "0:a:0?",
                "-vf", "scale=w='min(\(quality.maxWidth),iw)':h=-2:force_divisible_by=2,format=yuv420p",
                "-c:v", "h264_videotoolbox", "-allow_sw", "1", "-b:v", quality.videoBitrate,
                "-c:a", "aac", "-ac", "2",
                "-movflags", "+faststart", output.path
            ]
            process.standardOutput = progressPipe
            process.standardError = FileHandle.nullDevice

            progressPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty, let text = String(data: chunk, encoding: .utf8) else { return }
                for line in text.split(separator: "\n") {
                    if line.hasPrefix("out_time_us="),
                       let us = Double(line.dropFirst("out_time_us=".count)),
                       durationSec > 0.1 {
                        let frac = min(0.99, max(0, (us / 1_000_000.0) / durationSec))
                        Task { await self?.updateProgress(for: key, progress: frac) }
                    }
                }
            }

            process.terminationHandler = { [weak self] task in
                progressPipe.fileHandleForReading.readabilityHandler = nil
                let ok = task.terminationStatus == 0
                Task { await self?.finished(key, output: output, success: ok) }
            }
            try process.run()
            current = (key: key, process: process, durationSec: durationSec, progress: 0.02)
            return .working(0.02)
        } catch { return .failed }
    }

    private func updateProgress(for key: TranscodeKey, progress: Double) {
        guard var current, current.key == key else { return }
        current.progress = max(current.progress, progress)
        self.current = current
    }

    private func finished(_ key: TranscodeKey, output: URL, success: Bool) {
        current = nil
        if !stopped && success { files[key] = output }
        else { try? FileManager.default.removeItem(at: output) }
    }

    func stop() {
        stopped = true
        for task in inFlightPosters.values { task.cancel() }
        inFlightPosters.removeAll()
        if let process = current?.process, process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: directory)
    }
}
