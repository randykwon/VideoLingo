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
    enum CodingKeys: CodingKey { case id, title, translated, folders }

    init(url: URL, translated: Bool, root: URL? = nil, rootLabel: String? = nil) {
        self.url = url
        self.translated = translated
        title = url.deletingPathExtension().lastPathComponent
        id = SHA256.hash(data: Data(url.path.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        var labels = PlaybackFolders.labels(for: url, root: root)
        if let rootLabel { labels[0] = rootLabel }
        folders = labels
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
            return SharedMovie(url: url, translated: (item?.resultSummary.translationFileCount ?? 0) > 0,
                               root: root, rootLabel: aliases[root.path])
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
    private var launchPending = launchLibrary

    func launchIfRequested() async {
        guard launchPending else { return }
        launchPending = false
        scope = .library
        let library = MediaLibrary.shared
        while library.isScanning {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        guard !active, let network = PlaybackNetwork.available.first else { return }
        let items = library.items.filter { library.isFolderEnabled($0.rootURL) }
        let selection = SharedMovie.catalog(items.map(\.videoURL), library: items)
        guard !selection.isEmpty else { failure = "공유할 라이브러리 영상이 없습니다."; return }
        start(selection, on: network)
        while active && link == nil {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        // Bonjour 주소가 등록된 후 브라우저와 QR 코드에 같은 주소를 사용합니다.
        for _ in 0..<30 where active && link == ipLink && !nameUnavailable {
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

    func startCandidates(on network: PlaybackNetwork) {
        start(SharedMovie.catalog(candidates, library: MediaLibrary.shared.items), on: network)
    }

    func prepare(_ urls: [URL]) {
        guard !active else { return }
        if !urls.isEmpty {
            selection = urls
            scope = .selected
        }
    }
    private(set) var ipLink: URL?
    private(set) var link: URL?
    private(set) var nameUnavailable = false
    @ObservationIgnored private var registration: DNSServiceRef?
    private let address = PlaybackAddress()

    func rotateLink() {
        guard !active else { return }
        do {
            try address.rotate()
            failure = nil
        } catch { failure = error.localizedDescription }
    }

    // 등록 범위를 선택한 LAN 인터페이스 하나로 한정합니다.
    private func publishName(for network: PlaybackNetwork) {
        let index = if_nametoindex(network.name)
        var ip = in_addr()
        var service: DNSServiceRef?
        var record: DNSRecordRef?
        guard index != 0, inet_pton(AF_INET, network.address, &ip) == 1,
              DNSServiceCreateConnection(&service) == 0, let service else { nameUnavailable = true; return }
        registration = service
        guard DNSServiceSetDispatchQueue(service, .main) == 0,
              DNSServiceRegisterRecord(service, &record, UInt32(kDNSServiceFlagsUnique), index,
                PlaybackAddress.hostname + ".", UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN),
                4, &ip, 60, { _, _, _, error, _ in
                    MainActor.assumeIsolated { LibraryWebServer.shared.nameRegistered(error == 0) }
                }, nil) == 0 else {
            nameUnavailable = true
            DNSServiceRefDeallocate(service)
            registration = nil
            return
        }
    }

    private func nameRegistered(_ success: Bool) {
        guard let ipLink else { return }
        nameUnavailable = !success
        var parts = URLComponents(url: ipLink, resolvingAgainstBaseURL: false)
        parts?.host = PlaybackAddress.hostname
        link = success ? parts?.url ?? ipLink : ipLink
    }
    private(set) var active = false
    private(set) var failure: String?
    private(set) var movies: [SharedMovie] = []
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var clients: [UUID: NWConnection] = [:]
    @ObservationIgnored private let queue = DispatchQueue(label: "VideoLingo.LibraryWeb", qos: .utility)
    @ObservationIgnored private var session: PlaybackSession?

    func start(_ selection: [SharedMovie], on network: PlaybackNetwork) {
        guard !active, !selection.isEmpty else { return }
        failure = nil
        do {
            let token = try address.load()
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(network.address), port: PlaybackAddress.port)
            let incoming = try NWListener(using: params)
            let session = PlaybackSession(movies: selection, token: token)
            self.session = session
            incoming.stateUpdateHandler = { [weak self, weak incoming] state in
                Task { @MainActor in
                    guard let self, let incoming, self.listener === incoming else { return }
                    switch state {
                    case .ready:
                        guard let port = incoming.port else { self.stop(); return }
                        guard self.ipLink == nil else { return }
                        self.ipLink = URL(string: "http://\(network.address):\(port)/\(token)/")
                        self.link = self.ipLink
                        self.publishName(for: network)
                    case .failed(let error), .waiting(let error):
                        self.stop()
                        self.failure = error == .posix(.EADDRINUSE)
                            ? "고정 포트 54917을 다른 프로그램이 사용 중입니다. 해당 프로그램을 종료한 뒤 다시 시도하세요."
                            : error.localizedDescription
                    default: break
                    }
                }
            }
            incoming.newConnectionHandler = { [weak self, weak incoming] connection in
                Task { @MainActor in
                    guard let self, let incoming, self.listener === incoming, self.clients.count < 48,
                          case .hostPort(.ipv4(let remote), _) = connection.endpoint, network.contains(remote),
                          let port = incoming.port else { connection.cancel(); return }
                    let id = UUID()
                    self.clients[id] = connection
                    connection.start(queue: self.queue)
                    let host = "\(network.address):\(port)"
                    Task.detached(priority: .utility) {
                        await PlaybackClient(connection: connection).serve(session, host: host)
                        connection.cancel()
                        await self.finished(id)
                    }
                }
            }
            listener = incoming
            movies = selection
            active = true
            incoming.start(queue: queue)
        } catch { failure = error.localizedDescription }
    }

    private func finished(_ id: UUID) { clients[id] = nil }

    func stop() {
        if let registration { DNSServiceRefDeallocate(registration) }
        registration = nil
        ipLink = nil
        nameUnavailable = false
        listener?.cancel()
        listener = nil
        for client in clients.values { client.forceCancel() }
        clients.removeAll()
        session?.stop()
        session = nil
        movies = []
        link = nil
        active = false
    }
}

private final class PlaybackSession: Sendable {
    let prefix: String
    let index: Data
    let movies: [String: URL]
    let previews = WebPreviews()
    init(movies: [SharedMovie], token: String) {
        prefix = "/\(token)/"
        index = (try? JSONEncoder().encode(movies)) ?? Data("[]".utf8)
        self.movies = Dictionary(movies.map { ($0.id, $0.url) }, uniquingKeysWith: { first, _ in first })
    }
    func stop() { Task { await previews.stop() } }
}

private struct PlaybackClient: Sendable {
    let connection: NWConnection

    func serve(_ session: PlaybackSession, host: String) async {
        let timeout = Task {
            try await Task.sleep(for: .seconds(12))
            connection.forceCancel()
        }
        defer { timeout.cancel() }
        do {
            var data = Data()
            let delimiter = Data("\r\n\r\n".utf8)
            while data.range(of: delimiter) == nil {
                guard data.count < 16384, let part = await receive(), !part.isEmpty else { return }
                data.append(part)
            }
            timeout.cancel()
            let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if line.isEmpty { break }
                let pair = line.split(separator: ":", maxSplits: 1)
                if pair.count == 2 { headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
            }
            guard let authority = headers["host"]?.lowercased(),
                  authority == host || authority == "\(PlaybackAddress.hostname):\(PlaybackAddress.port)" else {
                return try await reply("404 Not Found")
            }
            let conversion = first.first == "POST" && headers["x-playback"] == "convert"
                && headers["origin"]?.lowercased() == "http://" + authority
            guard first.count == 3, first[0] == "GET" || first[0] == "HEAD" || conversion,
                  first[1].hasPrefix(session.prefix) else {
                return try await reply("404 Not Found")
            }
            let head = first[0] == "HEAD"
            let path = String(first[1].dropFirst(session.prefix.count))
            if conversion && !path.hasPrefix("compatible/") { return try await reply("405 Method Not Allowed") }
            if path.isEmpty {
                return try await reply("200 OK", "text/html; charset=utf-8", Data(LibraryWebPage.html.utf8), head)
            }
            if path == "list" { return try await reply("200 OK", "application/json", session.index, head) }
            let route = path.split(separator: "/", omittingEmptySubsequences: false)
            guard route.count == 2, let url = session.movies[String(route[1])] else {
                return try await reply("404 Not Found")
            }
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
                return try await reply("404 Not Found")
            }
            switch route[0] {
            case "video":
                try await stream(url, range: headers["range"], head: head)
            case "poster":
                guard let image = await session.previews.poster(url) else { return try await reply("404 Not Found") }
                try await reply("200 OK", "image/jpeg", image, head)
            case "captions":
                let (live, translated) = await AppModel.liveCaptions(for: url)
                let captions = MediaSidecarStore.playbackCaptions(for: url, live: live, translated: translated)
                try await reply("200 OK", "application/json", JSONEncoder().encode(captions), head)
            case "compatible":
                switch await session.previews.compatible(url, start: conversion) {
                case .ready(let result):
                    if conversion { return try await reply("200 OK") }
                    try await stream(result, range: headers["range"], head: head)
                case .working: try await reply("202 Accepted")
                case .busy: try await reply("409 Conflict")
                case .failed: try await reply("422 Unprocessable Content")
                }
            default: try await reply("404 Not Found")
            }
        } catch { return }
    }

    private func receive() async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { bytes, _, _, _ in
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

    private func header(_ status: String, _ type: String, _ length: UInt64, extra: String = "") async throws {
        let fields = ["HTTP/1.1 " + status, "Content-Type: " + type, "Content-Length: \(length)",
                      "Referrer-Policy: no-referrer", "Cache-Control: private, no-store", "Connection: close",
                      "X-Content-Type-Options: nosniff", "Cross-Origin-Resource-Policy: same-origin",
                      "Content-Security-Policy: default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'"]
        try await send(Data((fields.joined(separator: "\r\n") + "\r\n" + extra + "\r\n").utf8))
    }

    private func reply(_ status: String, _ type: String = "text/plain", _ data: Data = Data(), _ head: Bool = false) async throws {
        try await header(status, type, UInt64(data.count))
        if !head && !data.isEmpty { try await send(data) }
    }

    private func stream(_ url: URL, range: String?, head: Bool) async throws {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let file = try? FileHandle(forReadingFrom: url) else { return try await reply("404 Not Found") }
        defer { try? file.close() }
        let length = try file.seekToEnd()
        var bounds = UInt64(0)..<length
        var extra = "Accept-Ranges: bytes\r\n"
        if let range {
            guard let parsed = PlaybackRange.parse(range, length: length) else {
                return try await header("416 Range Not Satisfiable", "text/plain", 0, extra: "Content-Range: bytes */\(length)\r\n")
            }
            bounds = parsed
            extra += "Content-Range: bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/\(length)\r\n"
        }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        var remaining = bounds.upperBound - bounds.lowerBound
        try await header(range == nil ? "200 OK" : "206 Partial Content", mime, remaining, extra: extra)
        guard !head else { return }
        try file.seek(toOffset: bounds.lowerBound)
        while remaining > 0 {
            guard let chunk = try file.read(upToCount: Int(min(remaining, 256 * 1024))), !chunk.isEmpty else { break }
            try await send(chunk)
            remaining -= UInt64(chunk.count)
        }
    }
}

/// 원본은 변경하지 않고 브라우저가 직접 재생할 수 없는 영상만 임시 변환합니다.
private actor WebPreviews {
    enum Conversion { case ready(URL), working, busy, failed }
    private let cache = NSCache<NSURL, NSData>()
    private let directory = URL.temporaryDirectory.appending(path: "VAutoLang-\(UUID())", directoryHint: .isDirectory)
    private var files: [URL: URL] = [:]
    private var current: (URL, Process)?
    private var stopped = false
    private var generating = 0

    init() { cache.totalCostLimit = 24 * 1024 * 1024 }

    func poster(_ url: URL) async -> Data? {
        if let image = cache.object(forKey: url as NSURL) { return image as Data }
        while generating >= 2 && !stopped { try? await Task.sleep(for: .milliseconds(80)) }
        guard !stopped else { return nil }
        generating += 1
        defer { generating -= 1 }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        guard let result = try? await generator.image(at: .zero),
              let data = NSBitmapImageRep(cgImage: result.image).representation(using: .jpeg, properties: [.compressionFactor: 0.76]) else { return nil }
        cache.setObject(data as NSData, forKey: url as NSURL, cost: data.count)
        return data
    }

    func compatible(_ url: URL, start: Bool) -> Conversion {
        guard !stopped else { return .failed }
        if let file = files[url] { return .ready(file) }
        if let current { return current.0 == url ? .working : .busy }
        guard start, let tool = FFmpegToolLocator.executable(named: "ffmpeg") else { return .failed }
        let output = directory.appending(path: "\(UUID()).mp4")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let process = Process()
            process.executableURL = tool
            process.arguments = ["-nostdin", "-v", "error", "-protocol_whitelist", "file,pipe", "-i", url.path,
                "-map", "0:v:0", "-map", "0:a:0?", "-vf", "scale=w='min(1280,iw)':h=-2:force_divisible_by=2,format=yuv420p",
                "-c:v", "h264_videotoolbox", "-allow_sw", "1", "-b:v", "3500k", "-c:a", "aac", "-ac", "2",
                "-movflags", "+faststart", output.path]
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] task in
                let ok = task.terminationStatus == 0
                Task { await self?.finished(url, output: output, success: ok) }
            }
            try process.run()
            current = (url, process)
            return .working
        } catch { return .failed }
    }

    private func finished(_ url: URL, output: URL, success: Bool) {
        current = nil
        if !stopped && success { files[url] = output }
        else { try? FileManager.default.removeItem(at: output) }
    }

    func stop() {
        stopped = true
        if let process = current?.1, process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: directory)
    }
}
