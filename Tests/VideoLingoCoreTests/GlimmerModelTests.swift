import CryptoKit
import Foundation
import Testing
@testable import VideoLingoCore

/// `general.architecture`가 적힌 GGUF 머리말입니다. 앞에 다른 항목이 하나 더 있어도 찾아야 합니다.
private func gguf(_ architecture: String) -> Data {
    func number(_ value: UInt64, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }) }
    func text(_ value: String) -> Data { number(UInt64(value.utf8.count), 8) + Data(value.utf8) }
    return Data("GGUF".utf8) + number(3, 4) + number(0, 8) + number(2, 8)
        + text("general.quantization_version") + number(4, 4) + number(2, 4)
        + text("general.architecture") + number(8, 4) + text(architecture)
}

@Suite struct GlimmerModelTests {
    @Test func catalogPinsTheOfficialFile() throws {
        let model = try #require(ManagedRuntimeModelCatalog.model("muse-glimmer15-30b-q4"))
        #expect(model.role == .translation && model.repository == "meta-models/Muse-Glimmer-1.5-30B-GGUF")
        #expect(model.url.absoluteString == "https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B-GGUF/resolve/\(model.revision)/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf")
        #expect(model.revision.count == 40 && model.sha256.count == 64)
        #expect(Set(ManagedRuntimeModelCatalog.all.map(\.id)).count == ManagedRuntimeModelCatalog.all.count)
    }

    @Test func readsTheArchitectureFromTheHeader() {
        #expect(GGUFHeader.architecture(in: gguf("muse-glimmer")) == "muse-glimmer" && GGUFHeader.alwaysThinks("muse-glimmer"))
        #expect(GGUFHeader.architecture(in: gguf("qwen3")) == "qwen3" && !GGUFHeader.alwaysThinks("qwen3") && !GGUFHeader.alwaysThinks(nil))
        #expect(GGUFHeader.architecture(in: gguf("muse-glimmer").dropLast(3)) == nil)
        #expect(GGUFHeader.architecture(in: Data("GGUF".utf8)) == nil && GGUFHeader.architecture(in: Data("없음".utf8)) == nil)
    }

    @Test func tellsAnOldEngineFromOtherFailures() {
        let old = "I srv  llama_server: initializing ...\nE llama_model_load: error loading model: error loading model vocabulary: unknown pre-tokenizer type: 'inkling2'\n"
        #expect(GGUFHeader.engineLacksModel(log: old))
        #expect(!GGUFHeader.engineLacksModel(log: old + "I srv  llama_server: initializing ...\nE ggml_metal: out of memory\n"))
        #expect(!GGUFHeader.engineLacksModel(log: ""))
    }

    @Test func workerServerReadsTheSameHeaderAndEndsThinking() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["muse-glimmer", "qwen3"] { try gguf(name).write(to: root.appending(path: name)) }
        let scripts = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../tools/RemoteWorker").standardizedFileURL
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = ["-B", "-c", """
            import sys; sys.path.insert(0, sys.argv[1])
            import qwen4_server as s
            for n in ("muse-glimmer", "qwen3"): print(s.architecture(sys.argv[2] + "/" + n), *s.gguf_args(sys.argv[2] + "/" + n))
            """, scripts.path, root.path]
        process.standardOutput = pipe
        try process.run()
        let lines = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        process.waitUntilExit()
        #expect(lines.count == 2)
        #expect(lines.first?.hasPrefix("muse-glimmer ") == true && lines.first?.contains("--reasoning-effort low --reasoning-budget 0") == true && lines.first?.contains("--reasoning off") == false)
        #expect(lines.last?.hasPrefix("qwen3 ") == true && lines.last?.contains("--reasoning off") == true)
    }

    @Test func workersThatCannotRunItSayWhy() {
        func entry(_ backend: String, _ available: Bool) -> STTServerModelEntry {
            .init(id: backend, kind: "llm", displayName: backend, sizeGb: 1, minRamGb: 1, installed: false, fitsMemory: true, backendAvailable: available, backend: backend, repo: "")
        }
        let glimmer = CentralModel(name: "Glimmer", format: .gguf, files: [.init(name: "a", url: URL(filePath: "/a"), size: 15_686_273_440)], architecture: "muse-glimmer")
        func fit(_ platform: WorkerDeployPlatform?, _ ram: Int, engine: Bool = true, current: Bool = true) -> CentralModelFit {
            .of(glimmer, models: [entry("llama_cpp", engine)], platform: platform, ramGB: ram, serverIsCurrent: current)
        }
        func reason(_ fit: CentralModelFit) -> String { if case .unavailable(let text) = fit { text } else { "" } }
        #expect(fit(.macosArm64, 32) == .ready && fit(.macosArm64, 24) == .ready)
        #expect(fit(.macosArm64, 32, current: false) == .needsServerUpdate && fit(.macosArm64, 32, engine: false) == .needsServerUpdate)
        #expect(reason(fit(.macosArm64, 16)).contains("메모리 18GB") && reason(fit(.linuxX64, 64)).contains("지원하지 않습니다"))
        #expect(reason(fit(nil, 0)).contains("배포 센터"))
        // 다른 모델은 예전 서버 파일에서도 그대로 돕니다.
        var other = glimmer; other.architecture = "qwen3"
        #expect(CentralModelFit.of(other, models: [entry("llama_cpp", true)], platform: .linuxX64, ramGB: 32, serverIsCurrent: false) == .ready)
    }
}

/// 인터넷 대신 정해 둔 내용을 돌려줍니다. `cutAfter`만큼 보내고 끊을 수 있습니다.
private final class FakeHub: URLProtocol, @unchecked Sendable {
    struct Plan { var body = Data(); var cutAfter: Int?; var ignoresRange = false; var status: Int?; var hangs = false; var ranges: [String?] = [] }
    nonisolated(unsafe) static var plans: [String: Plan] = [:]
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let key = request.url!.lastPathComponent, range = request.value(forHTTPHeaderField: "Range")
        let plan = Self.lock.withLock { Self.plans[key]!.ranges.append(range); return Self.plans[key]! }
        let start = plan.ignoresRange ? 0 : range.flatMap { Int($0.dropFirst(6).dropLast()) } ?? 0
        let status = plan.status ?? (start > 0 ? 206 : 200)
        let headers = status == 206 ? ["Content-Range": "bytes \(start)-\(plan.body.count - 1)/\(plan.body.count)"] : [:]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: plan.body[start..<min(plan.body.count, plan.cutAfter ?? plan.body.count)])
        if plan.hangs { return }
        // 받은 내용이 전달된 뒤에 끊습니다.
        if plan.cutAfter != nil { Thread.sleep(forTimeInterval: 0.5) }
        if plan.cutAfter != nil { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) } else { client?.urlProtocolDidFinishLoading(self) }
    }
}

@Suite struct ManagedModelDownloadTests {
    private let body = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    private let store = ManagedRuntimeModelStore(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))

    private func model(_ name: String, sha: String? = nil) -> ManagedRuntimeModel {
        .init(id: name, name: name, role: .translation, repository: "o/r", revision: "v", filename: name, bytes: Int64(body.count),
              sha256: sha ?? SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(), note: "")
    }
    private func plan(_ name: String, _ change: (inout FakeHub.Plan) -> Void = { _ in }) {
        FakeHub.lock.withLock {
            var plan = FakeHub.Plan(); plan.body = body; plan.ranges = FakeHub.plans[name]?.ranges ?? []
            change(&plan); FakeHub.plans[name] = plan
        }
    }
    private func ranges(_ name: String) -> [String?] { FakeHub.lock.withLock { FakeHub.plans[name]!.ranges } }
    private func run(_ model: ManagedRuntimeModel, cancelsOnProgress: Bool = false) async -> Error? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeHub.self]
        let download = ManagedRuntimeModelDownload(model: model, store: store, configuration: configuration)
        return await withCheckedContinuation { done in
            download.completion = { if case .failure(let error) = $0 { done.resume(returning: error) } else { done.resume(returning: nil) } }
            if cancelsOnProgress { download.progress = { [weak download] _, _ in download?.cancel() } }
            download.start()
        }
    }
    private func has(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func resumesInTheModelFolderAfterADrop() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let item = model("resume.gguf")
        plan("resume.gguf") { $0.cutAfter = 100_000 }
        let dropped = await run(item)
        #expect(dropped?.localizedDescription.contains("이어집니다") == true && !store.installed(item))
        let kept = try Data(contentsOf: store.partial(item)).count
        #expect(kept > 0 && kept <= 100_000)
        plan("resume.gguf")
        #expect(await run(item) == nil)
        #expect(ranges("resume.gguf") == [nil, "bytes=\(kept)-"])
        #expect(store.installed(item) && !has(store.partial(item)))
        #expect(try Data(contentsOf: store.file(item)) == body)
    }

    @Test func startsOverWhenTheServerIgnoresTheRange() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let item = model("whole.gguf")
        try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 5_000).write(to: store.partial(item))
        plan("whole.gguf") { $0.ignoresRange = true }
        #expect(await run(item) == nil)
        #expect(try Data(contentsOf: store.file(item)) == body)
    }

    @Test func damagedOrRefusedFilesAreNotInstalled() async {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let bad = model("bad.gguf", sha: String(repeating: "0", count: 64))
        plan("bad.gguf")
        #expect(await run(bad)?.localizedDescription.contains("SHA-256") == true)
        #expect(!has(store.partial(bad)) && !store.installed(bad))
        let missing = model("missing.gguf")
        plan("missing.gguf") { $0.status = 404 }
        #expect(await run(missing)?.localizedDescription.contains("HTTP 404") == true)
    }

    @Test func cancellingRemovesThePartialFile() async {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let item = model("cancel.gguf")
        plan("cancel.gguf") { $0.cutAfter = 100_000; $0.hangs = true }
        #expect(await run(item, cancelsOnProgress: true) is CancellationError)
        #expect(!has(store.partial(item)) && !store.installed(item))
    }
}
