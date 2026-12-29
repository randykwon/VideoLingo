import Foundation

// MARK: - 중앙 모델: 이 Mac에 받아 둔 모델을 다른 컴퓨터로 보내기

/// 워커로 보낼 수 있는, 이 Mac에 있는 번역 모델 하나입니다.
public struct CentralModel: Identifiable, Sendable, Equatable {
    public enum Format: String, Sendable {
        case gguf, mlx
        /// STTLMMServer가 부르는 엔진 이름입니다.
        public var backend: String { self == .gguf ? "llama_cpp" : "mlx_lm" }
    }

    public struct File: Sendable, Equatable {
        public var name: String
        public var url: URL
        public var size: Int64
    }

    public var name: String
    public var format: Format
    public var files: [File]
    /// 인터넷의 원래 저장소입니다. 워커가 같은 모델을 이미 받았는지 가릴 때 씁니다.
    public var repository: String
    /// GGUF 머리말에 적힌 모델 구조입니다.
    public var architecture: String?

    public var id: String { remoteID }
    public var bytes: Int64 { files.reduce(0) { $0 + $1.size } }
    /// 메모리에 올렸을 때 대략 차지하는 크기입니다.
    public var memoryGB: Double { Double(bytes) / 1_073_741_824 * 1.15 + 1 }

    /// 워커에 등록할 이름입니다. 서버는 소문자와 숫자, `-` `.` `_`만 그대로 씁니다.
    public var remoteID: String {
        let safe = Self.safe(name.lowercased()).trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        return safe.isEmpty ? "model" : safe
    }

    static func safe(_ text: String) -> String {
        String(text.map { $0.isASCII && ($0.isLetter || $0.isNumber) || "-._".contains($0) ? $0 : "_" })
    }

    public init(name: String, format: Format, files: [File], repository: String = "", architecture: String? = nil) {
        self.name = name
        self.format = format
        self.files = files
        self.repository = repository
        self.architecture = architecture
    }

    /// 파일 하나짜리 GGUF입니다. 파일이 없거나 GGUF가 아니면 nil입니다.
    public static func gguf(name: String, at url: URL, repository: String = "") -> CentralModel? {
        guard let size = size(of: url), let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.read(upToCount: 4)) == Data("GGUF".utf8) else { return nil }
        return CentralModel(name: name, format: .gguf, files: [.init(name: safe(name) + ".gguf", url: url, size: size)], repository: repository,
                            architecture: GGUFHeader.architecture(of: url))
    }

    /// `models/<작성자>/<모델>` 폴더에서 다 받아진 MLX 번역 모델을 찾습니다.
    public static func mlxModels(in root: URL) -> [CentralModel] {
        let fm = FileManager.default
        func folders(_ url: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        return folders(root).flatMap { owner in folders(owner).compactMap { mlx(at: $0, repository: "\(owner.lastPathComponent)/\($0.lastPathComponent)") } }
    }

    static func mlx(at folder: URL, repository: String) -> CentralModel? {
        struct Config: Decodable { var architectures: [String]?; var model_type: String? }
        struct Index: Decodable { var weight_map: [String: String] }
        // 음성 인식 모델도 같은 자리에 있어, 글을 만드는 모델만 고릅니다.
        guard let data = try? Data(contentsOf: folder.appending(path: "config.json")),
              let config = try? JSONDecoder().decode(Config.self, from: data),
              config.architectures?.contains(where: { $0.hasSuffix("ForCausalLM") }) == true else { return nil }
        let names = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .map(\.lastPathComponent).filter { name in [".json", ".safetensors", ".txt", ".jinja", ".model"].contains { name.hasSuffix($0) } }.sorted()
        // 덜 받은 모델은 빼놓습니다.
        var needed = Set<String>()
        if let data = try? Data(contentsOf: folder.appending(path: "model.safetensors.index.json")),
           let index = try? JSONDecoder().decode(Index.self, from: data) { needed = Set(index.weight_map.values) }
        guard names.contains(where: { $0.hasSuffix(".safetensors") }), needed.isSubset(of: names), names.contains("tokenizer.json") || names.contains("tokenizer.model") else { return nil }
        // 서버는 빈 파일을 다 받지 않은 것으로 봅니다.
        let files = names.compactMap { name in
            let url = folder.appending(path: name)
            return size(of: url).map { File(name: safe(name), url: url, size: $0) }
        }
        return CentralModel(name: folder.lastPathComponent, format: .mlx, files: files, repository: repository)
    }

    private static func size(of url: URL) -> Int64? {
        // 모델 폴더가 다른 디스크를 가리키는 링크일 수 있습니다.
        let size = (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)[.size] as? NSNumber)?.int64Value ?? 0
        return size > 0 ? size : nil
    }
}

/// 이 Mac의 모델을 워커가 받을 수 있는지, 이미 있는지입니다.
public enum CentralModelFit: Sendable, Equatable {
    case ready
    /// 서버를 한 번 업데이트하면 받을 수 있습니다.
    case needsServerUpdate
    case installed(String)
    case unavailable(String)

    /// `serverIsCurrent`는 그 컴퓨터의 서버 파일이 이 앱의 것과 같은지입니다. 모르면 false입니다.
    public static func of(_ model: CentralModel, models: [STTServerModelEntry], platform: WorkerDeployPlatform?, ramGB: Int,
                          serverIsCurrent: Bool = true) -> CentralModelFit {
        if let same = models.first(where: { $0.installed && ($0.id == model.remoteID || (!model.repository.isEmpty && $0.repo == model.repository && $0.backend == model.format.backend)) }) {
            return .installed(same.id)
        }
        if ramGB > 0, model.memoryGB > Double(ramGB) * 0.8 {
            return .unavailable(String(localized: "메모리 \(Int(model.memoryGB.rounded(.up)))GB가 필요해 이 컴퓨터에는 너무 큽니다"))
        }
        if GGUFHeader.alwaysThinks(model.architecture) {
            // ‘생각’을 줄이는 설정은 배포 센터가 Mac에 까는 llama-server에만 있습니다.
            guard platform == .macosArm64 else {
                return .unavailable(platform == nil
                    ? String(localized: "이 모델은 배포 센터에 연결된 Apple Silicon Mac에만 보낼 수 있습니다")
                    : String(localized: "이 컴퓨터의 엔진은 이 모델을 지원하지 않습니다. Apple Silicon Mac에서만 돌아갑니다"))
            }
            if !serverIsCurrent { return .needsServerUpdate }
        }
        if models.contains(where: { $0.backend == model.format.backend && $0.backendAvailable == true }) { return .ready }
        if model.format == .mlx { return .unavailable(String(localized: "MLX 모델은 Apple Silicon Mac에서만 돌아갑니다")) }
        return platform == .macosArm64 ? .needsServerUpdate : .unavailable(String(localized: "이 컴퓨터의 서버에 GGUF 엔진이 없습니다. 서버를 다시 설치하세요"))
    }
}

/// 받고 있는 모델입니다(`/v1/models/local/uploads`).
public struct CentralModelUpload: Decodable, Sendable, Equatable {
    public struct File: Decodable, Sendable, Equatable {
        public var name: String
        public var size: Int64
        public var received: Int64
    }
    public var uploadId: String
    public var modelId: String
    public var files: [File]

    /// 앱을 껐다 켜도 이어 보낼 수 있는, 같은 모델을 받던 자리인지입니다.
    public func matches(_ model: CentralModel, id: String) -> Bool {
        modelId == id && files.count == model.files.count
            && model.files.allSatisfy { file in files.contains { $0.name == file.name && $0.size == file.size } }
    }
}

/// 모델 파일을 나눠 보냅니다. 연결이 끊기면 서버가 받은 곳부터 이어 갑니다.
public struct CentralModelSender: Sendable {
    public struct Problem: LocalizedError, Equatable {
        public var status: Int
        public var code = ""
        public var message: String
        public var errorDescription: String? { message }

        /// 다시 보내도 소용없는 거절인지입니다. 조각이 어긋났으면 받은 자리를 다시 물어 몇 번 더 해 봅니다.
        func isFinal(resuming: Bool, failures: Int) -> Bool {
            if status == 507 { return true }
            if code == "chunk_rejected", resuming, failures < 3 { return false }
            return (400..<500).contains(status)
        }
    }

    public var base: URL
    public var token: String
    public var chunkSize = 16 << 20
    public var retryDelay: Duration = .seconds(3)
    /// 이만큼 잇달아 실패하면 그만둡니다. 그사이 한 조각이라도 가면 다시 셉니다.
    public var maxFailures = 40
    private let session: URLSession

    public init(base: URL, token: String) {
        self.base = base
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 90
        session = URLSession(configuration: configuration)
    }

    /// 다 보내고 등록까지 마칩니다. 취소하면 서버에 받다 만 파일도 지웁니다.
    public func send(_ model: CentralModel, id: String, progress: @Sendable (_ sent: Int64, _ total: Int64) async -> Void) async throws {
        defer { session.finishTasksAndInvalidate() }
        var upload: CentralModelUpload?
        var failures = 0, restarts = 0, finishing = false
        do {
            while true {
                try Task.checkCancellation()
                do {
                    let now = if let upload { try await status(upload.uploadId) } else { try await open(model, id: id) }
                    upload = now
                    try await transfer(model, to: now, progress: progress) { failures = 0 }
                    finishing = true
                    _ = try await request("POST", "/v1/models/local/uploads/\(now.uploadId)/complete", body: Data("{}".utf8), timeout: 300)
                    return
                } catch let problem as Problem where finishing && problem.code == "model_id_taken" {
                    // 등록은 됐는데 그 답만 받지 못했습니다.
                    return
                } catch let problem as Problem where problem.status == 404 && upload != nil && restarts < 3 {
                    // 서버가 다시 켜지면 받던 자리가 사라집니다. 처음부터 다시 보냅니다.
                    upload = nil
                    restarts += 1
                } catch let problem as Problem where problem.isFinal(resuming: upload != nil, failures: failures) {
                    // 서버가 받지 않는 모델입니다. 받아 둔 파일이 자리를 차지하지 않게 지웁니다.
                    if let id = upload?.uploadId { discard(id) }
                    throw problem
                } catch is CentralFileChanged {
                    throw Problem(status: 0, message: String(localized: "이 Mac에서 모델 파일을 읽지 못했습니다. 모델이 있는 디스크가 연결되어 있는지 확인하세요."))
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    failures += 1
                    guard failures < maxFailures else {
                        throw Problem(status: 0, message: String(localized: "연결이 계속 끊겨 멈췄습니다. 다시 보내면 받은 곳부터 이어 갑니다. (\(error.localizedDescription))"))
                    }
                    try await Task.sleep(for: retryDelay)
                }
            }
        } catch {
            guard Task.isCancelled else { throw error }
            if let id = upload?.uploadId { discard(id) }
            throw CancellationError()
        }
    }

    private struct CentralFileChanged: Error {}

    private func open(_ model: CentralModel, id: String) async throws -> CentralModelUpload {
        struct List: Decodable { var uploads: [CentralModelUpload] }
        let list = try decode(List.self, await request("GET", "/v1/models/local/uploads"))
        if let same = list.uploads.first(where: { $0.matches(model, id: id) }) { return same }
        struct Body: Encodable {
            struct File: Encodable { var name: String; var size: Int64 }
            var model_id: String; var kind = "llm"; var backend: String; var files: [File]
        }
        let body = Body(model_id: id, backend: model.format.backend, files: model.files.map { .init(name: $0.name, size: $0.size) })
        return try decode(CentralModelUpload.self, await request("POST", "/v1/models/local/uploads", body: JSONEncoder().encode(body)))
    }

    private func status(_ id: String) async throws -> CentralModelUpload {
        try decode(CentralModelUpload.self, await request("GET", "/v1/models/local/uploads/\(id)"))
    }

    private func transfer(_ model: CentralModel, to upload: CentralModelUpload, progress: @Sendable (Int64, Int64) async -> Void, moved: () -> Void) async throws {
        var sent = upload.files.reduce(0) { $0 + $1.received }
        await progress(sent, model.bytes)
        for file in model.files {
            guard let remote = upload.files.first(where: { $0.name == file.name }), remote.received < file.size else { continue }
            var offset = remote.received
            guard let handle = try? FileHandle(forReadingFrom: file.url) else { throw CentralFileChanged() }
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            while offset < file.size {
                try Task.checkCancellation()
                let count = Int(min(Int64(chunkSize), file.size - offset))
                guard let chunk = try? handle.read(upToCount: count), chunk.count == count else { throw CentralFileChanged() }
                let boundary = "vringo-\(UUID().uuidString)"
                _ = try await request("POST", "/v1/models/local/uploads/\(upload.uploadId)/chunk",
                                      body: Self.form(boundary: boundary, name: file.name, offset: offset, chunk: chunk),
                                      type: "multipart/form-data; boundary=\(boundary)")
                offset += Int64(count)
                sent += Int64(count)
                moved()
                await progress(sent, model.bytes)
            }
        }
    }

    static func form(boundary: String, name: String, offset: Int64, chunk: Data) -> Data {
        var body = Data(capacity: chunk.count + 512)
        for (key, value) in [("name", name), ("offset", String(offset))] {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"chunk\"; filename=\"chunk\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(chunk)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// 취소된 뒤에도 정리 요청은 끝까지 보냅니다.
    private func discard(_ id: String) {
        var request = URLRequest(url: base.appending(path: "/v1/models/local/uploads/\(id)"), timeoutInterval: 15)
        request.httpMethod = "DELETE"
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let ready = request
        Task.detached { _ = try? await URLSession.shared.data(for: ready) }
    }

    private func request(_ method: String, _ path: String, body: Data? = nil, type: String = "application/json", timeout: TimeInterval = 90) async throws -> Data {
        var request = URLRequest(url: base.appending(path: path), timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = if let body { try await session.upload(for: request, from: body) } else { try await session.data(for: request) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(status) else {
            struct Reply: Decodable { struct Detail: Decodable { var message: String; var code: String? }; var error: Detail }
            let detail = (try? JSONDecoder().decode(Reply.self, from: data))?.error
            throw Problem(status: status, code: detail?.code ?? "", message: detail?.message ?? "HTTP \(status)")
        }
        return data
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T { try STTServerReport.decoder.decode(type, from: data) }
}
