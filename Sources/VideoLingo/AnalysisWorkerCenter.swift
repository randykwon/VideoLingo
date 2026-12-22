import Foundation
import Observation
import VideoLingoCore

/// 영상 분석(장면·글자·인물)을 페어링한 Mac에 나눠 맡깁니다.
///
/// 원본은 워커에 보내 분석하고 결과만 받습니다. 워커를 못 쓰거나 도중에 끊기면 남은 원본은 이 Mac이 처리하므로 멈추지 않습니다.
@MainActor
@Observable
final class AnalysisWorkerCenter {
    static let shared = AnalysisWorkerCenter()
    nonisolated static let selectionKey = "analysisWorkerSelection.v1"

    /// 설정하지 않으면 예전처럼 이 Mac에서만 분석합니다.
    var selection = WorkerSelection.load(from: .standard, key: selectionKey, default: .init(mode: .localOnly)) {
        didSet { if selection != oldValue { selection.save(to: .standard, key: Self.selectionKey) } }
    }
    /// 마지막 분석에서 워커가 못 한 일입니다.
    private(set) var notes: [String] = []
    private var health: [UUID: WorkerAnalysisHealth] = [:]
    private var checked: Set<UUID> = []
    private var faceBackend: String?

    struct Order: Sendable {
        let url: URL
        let name: String
        let version: String
        let job: WorkerAnalysisJob

        init(url: URL, name: String, job: WorkerAnalysisJob) {
            self.url = url
            self.name = name
            self.job = job
            version = SceneCache.version(url)
        }
    }

    /// 분석은 Apple Vision을 쓰므로 Mac만 맡을 수 있습니다.
    var workers: [PairedWorkerNode] { WorkerDeployServer.shared.pairedWorkers.filter { $0.platform == .macosArm64 } }

    func readiness(_ id: UUID, for kind: WorkerAnalysisKind? = nil) -> WorkerAnalysisReadiness {
        guard checked.contains(id) else { return .checking }
        return .init(health: health[id], kind: kind, faceBackend: kind == .faces ? faceBackend : nil)
    }

    func status(for kind: WorkerAnalysisKind) -> WorkerSelectionStatus {
        .init(selection: selection, workers: workers.map {
            .init(id: $0.id, name: Self.describe($0.name, readiness($0.id, for: kind)), connection: readiness($0.id, for: kind).connection)
        })
    }

    /// 고른 워커에만 상태를 묻습니다. `all`이면 배포 센터 화면처럼 전체를 확인합니다.
    func refresh(all: Bool = false) async {
        let targets = workers.filter { all || selection.allows($0.id) }
        guard !targets.isEmpty else { return }
        faceBackend = await PersonRecognitionService.shared.activeBackendName()
        await withTaskGroup(of: (UUID, WorkerAnalysisHealth?).self) { group in
            for worker in targets {
                let client = AnalysisWorkerClient(worker)
                group.addTask { (client.id, await client.health()) }
            }
            for await (id, value) in group {
                health[id] = value
                checked.insert(id)
            }
        }
    }

    static func describe(_ name: String, _ state: WorkerAnalysisReadiness) -> String {
        guard let reason = reason(state) else { return name }
        return "\(name) (\(reason))"
    }

    static func reason(_ state: WorkerAnalysisReadiness) -> String? {
        switch state {
        case .ready: nil
        case .checking: String(localized: "분석 준비 중")
        case .offline: String(localized: "꺼져 있거나 연결되지 않음")
        case .needsReinstall: String(localized: "분석 기능 설치 필요")
        case .needsFFmpeg: String(localized: "그 Mac에 FFmpeg 필요")
        case .differentFaceModel: String(localized: "얼굴 모델이 이 Mac과 다름")
        case .failed: String(localized: "분석 프로그램 실행 실패")
        }
    }

    // MARK: 나눠 맡기기

    @MainActor private final class Run {
        var queue: WorkerAnalysisQueue
        var notes: [String] = []
        var fractions: [Double]
        init(count: Int) {
            queue = .init(count: count)
            fractions = Array(repeating: 0, count: count)
        }
    }

    /// 고른 워커들에 원본을 하나씩 나눠 줍니다. `accept`에 오지 않은 원본은 부른 쪽이 이 Mac에서 처리합니다.
    func run(_ orders: [Order], progress: @escaping @MainActor @Sendable (Double, String) -> Void,
             accept: @escaping @Sendable (Int, AnalysisWorkerResult) async -> Void) async throws {
        notes = []
        guard selection.mode != .localOnly, let kind = orders.first?.job.kind else { return }
        progress(0, String(localized: "분석 워커 연결 확인 중…"))
        await refresh()
        try Task.checkCancellation()
        let run = Run(count: orders.count)
        let chosen = workers.filter { selection.allows($0.id) }
        let usable = chosen.filter { readiness($0.id, for: kind) == .ready }
        for worker in chosen where !usable.contains(where: { $0.id == worker.id }) {
            run.notes.append(Self.describe(worker.name, readiness(worker.id, for: kind)))
        }
        defer {
            if !run.queue.pending.isEmpty { run.notes.append(String(localized: "나머지는 이 Mac에서 분석")) }
            notes = run.notes
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in usable {
                group.addTask { try await self.serve(worker, orders: orders, run: run, progress: progress, accept: accept) }
            }
            try await group.waitForAll()
        }
    }

    private func serve(_ worker: PairedWorkerNode, orders: [Order], run: Run,
                       progress: @escaping @MainActor @Sendable (Double, String) -> Void,
                       accept: @escaping @Sendable (Int, AnalysisWorkerResult) async -> Void) async throws {
        let client = AnalysisWorkerClient(worker)
        while let index = run.queue.take(for: worker.id, selection: selection) {
            let order = orders[index]
            do {
                let result = try await client.perform(order) { @MainActor fraction, message in
                    run.fractions[index] = max(run.fractions[index], fraction)
                    let total = run.fractions.reduce(0, +) / Double(run.fractions.count)
                    progress(total, "\(worker.name) · \(order.name) · \(message) \(Int(fraction * 100))%")
                }
                await accept(index, result)
                run.fractions[index] = 1
            } catch let error as AnalysisWorkerClient.JobFailure {
                // 이 원본만의 문제입니다. 다른 워커로 돌리지 않고 이 Mac에서 다시 해 봅니다.
                run.notes.append("\(worker.name) · \(order.name): \(error.message)")
            } catch {
                try Task.checkCancellation()
                run.queue.putBack(index)
                run.fractions[index] = 0
                health[worker.id] = nil
                run.notes.append(Self.describe(worker.name, .offline))
                return
            }
        }
    }

    // MARK: 분석 종류별 준비

    /// 색인에 필요한 계산을 워커에 맡기고 결과를 저장해 둡니다. 알릴 문제를 돌려줍니다.
    static func prepareScenes(sources: [VideoClipSegment], sounds: Bool, frames: Bool,
                              status: @escaping @MainActor @Sendable (String) -> Void) async throws -> [String] {
        guard shared.selection.mode != .localOnly else { return [] }
        let orders = await sceneOrders(sources, sounds: sounds, frames: frames)
        guard !orders.isEmpty else { return [] }
        try await shared.run(orders, progress: { _, message in status(message) }) { await store($1, for: orders[$0]) }
        return shared.notes
    }

    nonisolated private static func sceneOrders(_ sources: [VideoClipSegment], sounds: Bool, frames: Bool) async -> [Order] {
        var orders: [Order] = []
        for source in sources {
            let url = source.sourceURL, duration = source.sourceDuration
            guard FileManager.default.isReadableFile(atPath: url.path), duration.isFinite, duration > 0 else { continue }
            let full = VideoClipSegment(sourcePath: source.sourcePath, sourceDuration: duration)
            let range = SceneCutDetectionService.cutRange(of: full, sensitivity: .balanced, minCutGap: FootageIndexService.cutGap)
            var ready = SceneCache.has(SceneCutDetectionService.qualityKey(url)) && (!sounds || SceneCache.has(SoundEvents.key(url)))
            if ready, let range { ready = SceneCutDetectionService.cutsKey(url: url, range: range).map(SceneCache.has) ?? false }
            if ready, frames {
                let version = SceneCache.version(url)
                let cards = (try? await FootageIndexService.shots(url: url, duration: duration)) ?? []
                ready = !cards.isEmpty && cards.allSatisfy {
                    SceneCache.has(FootageIndexService.recordKey(version: version, start: $0.start, end: $0.end))
                }
            }
            if !ready {
                orders.append(.init(url: url, name: source.displayName, job: .init(
                    kind: .scenes, duration: duration, cuts: range.map { [$0] } ?? [], sounds: sounds, frames: frames)))
            }
        }
        return orders
    }

    /// 자동 컷에 쓸 화면 전환을 워커에 맡깁니다.
    static func prepareCuts(placements: [TimelineClipPlacement], sensitivity: SceneCutDetectionSensitivity, minCutGap: TimeInterval,
                            progress: @escaping @MainActor @Sendable (Double, String) -> Void) async throws {
        guard shared.selection.mode != .localOnly else { return }
        var ranges: [String: [WorkerAnalysisJob.CutRange]] = [:]
        var clips: [VideoClipSegment] = []
        for clip in placements.map(\.clip) {
            guard FileManager.default.isReadableFile(atPath: clip.sourcePath),
                  let range = SceneCutDetectionService.cutRange(of: clip, sensitivity: sensitivity, minCutGap: minCutGap),
                  let key = SceneCutDetectionService.cutsKey(url: clip.sourceURL, range: range), !SceneCache.has(key),
                  ranges[clip.sourcePath]?.contains(range) != true else { continue }
            if ranges[clip.sourcePath] == nil { clips.append(clip) }
            ranges[clip.sourcePath, default: []].append(range)
        }
        let orders = clips.map {
            Order(url: $0.sourceURL, name: $0.displayName,
                  job: .init(kind: .cuts, duration: $0.sourceDuration, cuts: ranges[$0.sourcePath] ?? []))
        }
        guard !orders.isEmpty else { return }
        try await shared.run(orders, progress: progress) { await store($1, for: orders[$0]) }
    }

    /// 받은 결과를 이 Mac이 직접 계산한 것과 같은 자리에 저장합니다. 그사이 원본이 바뀌었으면 버립니다.
    nonisolated private static func store(_ result: AnalysisWorkerResult, for order: Order) async {
        let url = order.url
        guard SceneCache.version(url) == order.version else { return }
        for (range, raw) in zip(order.job.cuts, result.cuts) {
            if let key = SceneCutDetectionService.cutsKey(url: url, range: range) { SceneCache.write(raw, key: key) }
        }
        if let quality = result.quality { SceneCache.write(quality, key: SceneCutDetectionService.qualityKey(url)) }
        if let sounds = result.sounds { SceneCache.write(sounds, key: SoundEvents.key(url)) }
        for shot in result.shots {
            SceneCache.write(shot.record, key: FootageIndexService.recordKey(version: order.version, start: shot.start, end: shot.end))
        }
    }

    private actor FaceResults {
        var samples: [Int: [FaceSample]] = [:]
        func set(_ value: [FaceSample], at index: Int) { samples[index] = value }
    }

    /// 얼굴 표본을 모읍니다. 워커가 못 한 원본은 이 Mac에서 이어서 봅니다.
    static func scanFaces(sources: [PersonRecognitionService.ScanSource], rangeStep: TimeInterval,
                          onProgress: @escaping @Sendable (Double, String) -> Void) async throws -> [FaceSample] {
        let local = PersonRecognitionService.shared
        guard shared.selection.mode != .localOnly else {
            return try await local.scanFaces(sources: sources, rangeStep: rangeStep, onProgress: onProgress)
        }
        let backend = await local.activeBackendName()
        let indices = sources.indices.filter { FileManager.default.isReadableFile(atPath: sources[$0].path) }
        let orders = indices.map { index in
            let source = sources[index], url = URL(filePath: source.path)
            return Order(url: url, name: url.lastPathComponent, job: .init(
                kind: .faces, duration: source.duration, ranges: source.ranges?.map { .init(start: $0.lowerBound, end: $0.upperBound) },
                step: rangeStep, faceBackend: backend))
        }
        let found = FaceResults()
        try await shared.run(orders, progress: { onProgress($0, $1) }) { offset, result in
            guard !result.unreadable, SceneCache.version(orders[offset].url) == orders[offset].version else { return }
            let path = sources[indices[offset]].path
            await found.set(result.faces.map { var face = $0; face.sourcePath = path; return face }, at: indices[offset])
        }
        try Task.checkCancellation()
        var samples = await found.samples
        let rest = sources.indices.filter { samples[$0] == nil }
        let share = Double(rest.count) / Double(max(1, sources.count))
        let mine = try await local.scanFaces(sources: rest.map { sources[$0] }, rangeStep: rangeStep) {
            onProgress(1 - share + share * $0, $1)
        }
        let byPath = Dictionary(grouping: mine, by: \.sourcePath)
        for index in rest { samples[index] = byPath[sources[index].path] ?? [] }
        return sources.indices.flatMap { samples[$0] ?? [] }
    }
}

/// 워커 하나와 주고받는 통신입니다.
struct AnalysisWorkerClient: Sendable {
    /// 연결은 됐지만 이 작업을 해내지 못했습니다.
    struct JobFailure: Error { let message: String }

    let id: UUID
    private let base: String
    private let token: String

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    init(_ worker: PairedWorkerNode) {
        id = worker.id
        base = worker.adminBaseURL
        token = worker.workerToken
    }

    func health() async -> WorkerAnalysisHealth? {
        guard let (data, code) = try? await send("GET", "/health", timeout: 4), code == 200 else { return nil }
        return try? JSONDecoder().decode(WorkerAnalysisHealth.self, from: data)
    }

    private func request(_ method: String, _ path: String, timeout: TimeInterval) throws -> URLRequest {
        guard let url = URL(string: base + path) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func send(_ method: String, _ path: String, body: Data? = nil, timeout: TimeInterval = 15) async throws -> (Data, Int) {
        var request = try request(method, path, timeout: timeout)
        request.httpBody = body
        let (data, response) = try await Self.session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private final class UploadProgress: NSObject, URLSessionTaskDelegate, Sendable {
        let report: @Sendable (Double) -> Void
        init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            if totalBytesExpectedToSend > 0 { report(Double(totalBytesSent) / Double(totalBytesExpectedToSend)) }
        }
    }

    private struct Check: Codable { var name: String; var size: Int64 }
    private struct Room: Codable { var have: Bool; var room: Bool }
    private struct Submit: Codable { var media: String; var job: WorkerAnalysisJob }
    private struct Submitted: Codable { var id: String }
    private struct Progress: Codable { var state: String; var progress: Double; var message: String; var error: String? }

    /// 영상 보내기(전체의 30%) → 분석(70%) → 결과 받기.
    func perform(_ order: AnalysisWorkerCenter.Order,
                 progress: @escaping @MainActor @Sendable (Double, String) -> Void) async throws -> AnalysisWorkerResult {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let name = WorkerAnalysisMedia.name(version: order.version, pathExtension: order.url.pathExtension)
        let size = Int64(try order.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let (checked, checkCode) = try await send("POST", "/v1/analysis/check", body: encoder.encode(Check(name: name, size: size)), timeout: 30)
        if checkCode == 401 { throw JobFailure(message: String(localized: "페어링이 맞지 않습니다. 다시 설치하세요.")) }
        guard checkCode == 200 else { throw URLError(.badServerResponse) }
        let room = try decoder.decode(Room.self, from: checked)
        guard room.room else { throw JobFailure(message: String(localized: "워커의 저장 공간이 부족합니다.")) }
        if !room.have {
            let sending = String(localized: "영상 보내는 중")
            await progress(0, sending)
            let delegate = UploadProgress { value in Task { @MainActor in progress(value * 0.3, sending) } }
            let upload = try request("PUT", "/v1/analysis/media/\(name)", timeout: 60)
            let (_, response) = try await Self.session.upload(for: upload, fromFile: order.url, delegate: delegate)
            let code = (response as? HTTPURLResponse)?.statusCode
            if code == 507 { throw JobFailure(message: String(localized: "워커의 저장 공간이 부족합니다.")) }
            guard code == 200 else { throw URLError(.badServerResponse) }
            guard SceneCache.version(order.url) == order.version else {
                throw JobFailure(message: String(localized: "보내는 동안 원본이 바뀌었습니다."))
            }
        }
        let (created, createCode) = try await send("POST", "/v1/analysis/jobs", body: encoder.encode(Submit(media: name, job: order.job)))
        guard createCode == 202 else { throw URLError(.badServerResponse) }
        let path = "/v1/analysis/jobs/" + (try decoder.decode(Submitted.self, from: created)).id
        // 취소하거나 실패해도 워커에 작업이 남지 않게 지웁니다.
        defer { Task.detached { _ = try? await send("DELETE", path) } }

        var misses = 0
        var started: ContinuousClock.Instant?
        let limit = Duration.seconds(1800 + order.job.duration * 3)
        while true {
            try await Task.sleep(for: .milliseconds(700))
            let reply: (Data, Int)
            do { reply = try await send("GET", path, timeout: 10) }
            catch {
                try Task.checkCancellation()
                misses += 1
                if misses >= 3 { throw error }
                continue
            }
            guard reply.1 == 200 else { throw URLError(.badServerResponse) }
            misses = 0
            let state = try decoder.decode(Progress.self, from: reply.0)
            switch state.state {
            case "done":
                let (data, code) = try await send("GET", path + "/result", timeout: 60)
                guard code == 200 else { throw URLError(.badServerResponse) }
                return try decoder.decode(AnalysisWorkerResult.self, from: data)
            case "failed":
                throw JobFailure(message: state.error ?? String(localized: "분석 프로그램 실행 실패"))
            case "queued":
                await progress(0.3, String(localized: "앞 작업을 기다리는 중"))
            default:
                if started == nil { started = .now }
                if let started, ContinuousClock.now - started > limit {
                    throw JobFailure(message: String(localized: "분석이 너무 오래 걸려 멈췄습니다."))
                }
                await progress(0.3 + state.progress * 0.7, state.message)
            }
        }
    }
}
