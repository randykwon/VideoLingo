import Foundation
import Darwin
import Hub
import MLXLMCommon
import TTSKit
import VideoLingoCore
import WhisperKit

final class ServiceDelegate: NSObject, NSXPCListenerDelegate {
    private let service = VideoLingoAIService()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: VideoLingoAIServiceProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}

final class VideoLingoAIService: NSObject, VideoLingoAIServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var pipelines: [UUID: MediaPipeline] = [:]
    private var snapshots: [UUID: JobSnapshot] = [:]
    private var modelDownloadTasks: [String: Task<Void, Never>] = [:]
    private var modelRecords: [String: ManagedModelRecord] = [:]
    private var idleCleanupTask: Task<Void, Never>?
    private let startedAt = Date.now
    private let directSTT = WhisperSTTEngine.shared
    private let directTranslator = FoundationTranslationEngine.shared

    override init() {
        super.init()
        MLXMemoryGuard.applyConservativeLimits()
    }

    func transcribeDirect(_ payload: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        Task(priority: .utility) { [directSTT] in
            do {
                let request = try WireCodec.decode(DirectSTTRequest.self, from: payload)
                let started = Date.now
                let output = try await directSTT.transcribe(
                    audioURL: request.audioURL, model: request.modelID, language: request.language,
                    modelsURL: request.modelsURL, qualityMode: .enhanced, onPartialText: { _ in }
                )
                let duration = output.cues.map(\.endTime).max() ?? 0
                let segments = output.cues.map {
                    DirectSTTSegment(start: $0.startTime, end: $0.endTime, text: $0.text,
                                     avgLogprob: output.confidence.map { log(max(0.0001, $0)) }, words: $0.words)
                }
                reply(try WireCodec.encode(DirectSTTResponse(
                    language: output.language, segments: segments, duration: duration,
                    processingSeconds: Date.now.timeIntervalSince(started)
                )), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    func translateDirect(_ payload: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        Task(priority: .utility) { [directTranslator] in
            do {
                let request = try WireCodec.decode(DirectTranslationRequest.self, from: payload)
                let started = Date.now
                let jobID = UUID()
                var results: [String] = []
                for (index, text) in request.texts.enumerated() {
                    let output = try await directTranslator.translate(
                        text, jobID: jobID, sourceLanguage: request.sourceLanguage,
                        targetLanguage: request.targetLanguage, modelID: request.modelID,
                        modelsURL: request.modelsURL,
                        previousContext: Array(request.texts.prefix(index).suffix(2)),
                        previousTranslations: Array(results.suffix(2)),
                        nextContext: Array(request.texts.dropFirst(index + 1).prefix(1)),
                        glossary: [], qualityMode: .enhanced, onPartialText: { _ in }
                    )
                    results.append(output.text)
                }
                reply(try WireCodec.encode(DirectTranslationResponse(
                    translations: results, processingSeconds: Date.now.timeIntervalSince(started)
                )), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    func ping(withReply reply: @escaping @Sendable (String) -> Void) {
        reply("VideoLingo AI Service ready")
    }

    func serviceStatus(withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let versionString: String
        switch (shortVersion, build) {
        case let (version?, build?) where !version.isEmpty && !build.isEmpty:
            versionString = "\(version) (\(build))"
        case let (version?, _) where !version.isEmpty:
            versionString = version
        default:
            versionString = "development"
        }
        let status = AIServiceStatus(
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            startedAt: startedAt,
            activeJobCount: lock.withLock { tasks.count },
            version: versionString
        )
        do { reply(try WireCodec.encode(status), nil) }
        catch { reply(nil, error.localizedDescription) }
    }

    func restart(withReply reply: @escaping @Sendable (Bool) -> Void) {
        let activeTasks = lock.withLock { Array(tasks.values) }
        activeTasks.forEach { $0.cancel() }
        reply(true)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
            exit(EXIT_SUCCESS)
        }
    }

    func modelManagerSnapshot(at modelsPath: String, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        do {
            let modelsURL = URL(filePath: modelsPath, directoryHint: .isDirectory)
            try loadModelManifests(from: modelsURL)
            let records = lock.withLock { modelRecords.values.sorted { $0.id < $1.id } }
            reply(try WireCodec.encode(ModelManagerSnapshot(models: records)), nil)
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    func startModelDownload(_ payload: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        do {
            let request = try WireCodec.decode(ModelManagementRequest.self, from: payload)
            guard lock.withLock({ tasks.isEmpty }) else {
                reply(nil, "실행 중인 STT·번역 작업이 있어 모델 다운로드를 시작할 수 없습니다.")
                return
            }
            let key = modelKey(kind: request.kind, modelID: request.modelID)
            let initial = ManagedModelRecord(kind: request.kind, modelID: request.modelID, state: .downloading)
            let started = lock.withLock { () -> Bool in
                guard modelDownloadTasks[key] == nil else { return false }
                modelRecords[key] = initial
                modelDownloadTasks[key] = Task(priority: .utility) { [weak self] in
                    await self?.downloadModel(request, key: key)
                }
                return true
            }
            let record = lock.withLock { modelRecords[key] ?? initial }
            reply(try WireCodec.encode(record), started ? nil : "이미 다운로드 중입니다.")
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    func deleteManagedModel(_ payload: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        do {
            let request = try WireCodec.decode(ModelManagementRequest.self, from: payload)
            let key = modelKey(kind: request.kind, modelID: request.modelID)
            guard lock.withLock({ tasks.isEmpty }) else {
                reply(nil, "실행 중인 STT·번역 작업이 있어 모델을 삭제할 수 없습니다.")
                return
            }
            lock.withLock { modelDownloadTasks[key]?.cancel() }
            try loadModelManifests(from: request.modelsURL)
            if let localURL = lock.withLock({ modelRecords[key]?.localURL }) {
                let root = request.modelsURL.standardizedFileURL.path
                let target = localURL.standardizedFileURL.path
                guard target.hasPrefix(root + "/") else {
                    reply(nil, "관리 폴더 밖의 모델은 삭제할 수 없습니다.")
                    return
                }
                try? FileManager.default.removeItem(at: localURL)
            }
            try? FileManager.default.removeItem(at: manifestURL(for: request, key: key))
            let deleted = ManagedModelRecord(kind: request.kind, modelID: request.modelID)
            lock.withLock {
                modelRecords[key] = deleted
                modelDownloadTasks[key] = nil
            }
            reply(try WireCodec.encode(deleted), nil)
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    func startJob(_ payload: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        do {
            let request = try WireCodec.decode(StartJobRequest.self, from: payload)
            if let active = activeSnapshot(for: request.jobID) {
                reply(try WireCodec.encode(active), nil)
                return
            }
            var initial = (request.speechLines == nil ? try? JobStore(url: request.databaseURL).snapshot(jobID: request.jobID) : nil)
                ?? JobSnapshot(id: request.jobID)
            // 전에 끝난 작업을 다시 시작할 때 '완료'를 그대로 알리면, 앱이 첫 확인에서 끝난 줄 알고 진행을 더 보지 않습니다.
            if [.completed, .failed, .cancelled].contains(initial.status) {
                initial.status = .queued
                initial.message = request.speechOnly == true ? "더빙 준비 중" : "대기 중"
                initial.error = nil
                if request.speechOnly == true { initial.progress = 0 }
            }
            setSnapshot(initial)

            let started = installTaskIfAbsent(for: request.jobID) { [weak self] in
                guard let self else { return }
                let pipeline = MediaPipeline(
                    onSnapshot: { [weak self] snapshot in self?.setSnapshot(snapshot) },
                    onLiveTranscript: { [weak self] jobID, index, total, text in
                        self?.setLiveTranscript(jobID: jobID, index: index, total: total, text: text)
                    },
                    onLiveTranslation: { [weak self] jobID, index, total, language, text in
                        self?.setLiveTranslation(jobID: jobID, index: index, total: total, language: language, text: text)
                    }
                )
                self.lock.withLock { self.pipelines[request.jobID] = pipeline }
                await pipeline.run(request)
                self.removeTask(request.jobID)
            }
            if !started, let active = activeSnapshot(for: request.jobID) {
                reply(try WireCodec.encode(active), nil)
                return
            }
            reply(try WireCodec.encode(initial), nil)
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    func startDemosaic(_ payload: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        do {
            let request = try WireCodec.decode(StartDemosaicRequest.self, from: payload)
            if let active = activeSnapshot(for: request.jobID) {
                reply(try WireCodec.encode(active), nil)
                return
            }
            let initial = JobSnapshot(id: request.jobID, status: .queued, message: "모자이크 제거 대기 중")
            setSnapshot(initial)

            let started = installTaskIfAbsent(for: request.jobID) { [weak self] in
                guard let self else { return }
                let pipeline = DemosaicPipeline(
                    onSnapshot: { [weak self] snapshot in self?.setSnapshot(snapshot) }
                )
                await pipeline.run(request)
                self.removeTask(request.jobID)
            }
            if !started, let active = activeSnapshot(for: request.jobID) {
                reply(try WireCodec.encode(active), nil)
                return
            }
            reply(try WireCodec.encode(initial), nil)
        } catch {
            reply(nil, error.localizedDescription)
        }
    }

    func snapshot(for jobID: String, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        guard let id = UUID(uuidString: jobID) else {
            reply(nil, VideoLingoError.invalidPayload.localizedDescription)
            return
        }
        lock.withLock {
            guard let snapshot = snapshots[id] else {
                reply(nil, "작업 상태가 없습니다.")
                return
            }
            do { reply(try WireCodec.encode(snapshot), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    func cancelJob(_ jobID: String, withReply reply: @escaping @Sendable (Bool) -> Void) {
        guard let id = UUID(uuidString: jobID) else { reply(false); return }
        let task = lock.withLock { tasks[id] }
        task?.cancel()
        reply(task != nil)
    }

    func finishJobHere(_ jobID: String, withReply reply: @escaping @Sendable (Bool) -> Void) {
        guard let id = UUID(uuidString: jobID) else { reply(false); return }
        reply(lock.withLock { pipelines[id] }?.finishHere() ?? false)
    }

    private func installTaskIfAbsent(for id: UUID, operation: @escaping @Sendable () async -> Void) -> Bool {
        lock.withLock {
            guard tasks[id] == nil else { return false }
            idleCleanupTask?.cancel()
            idleCleanupTask = nil
            tasks[id] = Task(priority: .utility) { await operation() }
            return true
        }
    }

    private func removeTask(_ id: UUID) {
        let shouldScheduleCleanup = lock.withLock { () -> Bool in
            tasks[id] = nil
            pipelines[id] = nil
            return tasks.isEmpty
        }
        if shouldScheduleCleanup {
            scheduleIdleMemoryCleanup()
        }
    }

    /// 모든 작업이 끝나고 일정 시간(20초) 동안 유휴 상태가 유지되면 상주 AI 모델과 MLX GPU 캐시를 해제해
    /// 백그라운드 XPC 프로세스가 수 GB~18GB RAM을 점유한 채 Jetsam OOM을 유발하는 문제를 막습니다.
    private func scheduleIdleMemoryCleanup() {
        let cleanup = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, !Task.isCancelled else { return }
            let stillIdle = self.lock.withLock { self.tasks.isEmpty }
            guard stillIdle else { return }
            await FoundationTranslationEngine.shared.releaseIdleModels()
            await WhisperSTTEngine.shared.releaseIdleModels()
            await CohereSTTEngine.shared.releaseIdleModels()
            await SpeakerTimelineEngine.shared.releaseIdleModels()
            await LocalTTSEngine.shared.releaseIdleModels()
            MLXMemoryGuard.clearCache()
        }
        lock.withLock {
            idleCleanupTask?.cancel()
            idleCleanupTask = cleanup
        }
    }

    private func setSnapshot(_ snapshot: JobSnapshot) {
        lock.withLock { snapshots[snapshot.id] = snapshot }
    }

    private func setLiveTranscript(jobID: UUID, index: Int, total: Int, text: String) {
        lock.withLock {
            guard tasks[jobID] != nil, var snapshot = snapshots[jobID] else { return }
            snapshot.status = .transcribing
            snapshot.currentChunk = index
            snapshot.totalChunks = total
            snapshot.liveTranscriptText = text
            snapshot.message = "STT \(index + 1)/\(total) 실시간 추출 중"
            snapshot.updatedAt = .now
            snapshots[jobID] = snapshot
        }
    }

    private func setLiveTranslation(jobID: UUID, index: Int, total: Int, language: String, text: String) {
        lock.withLock {
            guard tasks[jobID] != nil, var snapshot = snapshots[jobID] else { return }
            snapshot.status = .translating
            snapshot.currentChunk = index
            snapshot.totalChunks = total
            snapshot.liveTranslationText = text
            snapshot.message = "\(language.uppercased()) 번역 \(index + 1)/\(total) 실시간 생성 중"
            snapshot.updatedAt = .now
            snapshots[jobID] = snapshot
        }
    }

    private func activeSnapshot(for id: UUID) -> JobSnapshot? {
        lock.withLock {
            guard tasks[id] != nil else { return nil }
            return snapshots[id] ?? JobSnapshot(id: id, status: .queued, message: "이미 실행 중인 작업입니다.")
        }
    }

    private func downloadModel(_ request: ModelManagementRequest, key: String) async {
        do {
            try FileManager.default.createDirectory(at: request.modelsURL, withIntermediateDirectories: true)
            let localURL: URL
            switch request.kind {
            case .stt:
                localURL = try await WhisperKit.download(
                    variant: request.modelID,
                    downloadBase: request.modelsURL,
                    progressCallback: { [weak self] progress in
                        self?.updateModelProgress(key: key, progress: progress.fractionCompleted)
                    }
                )
            case .tts:
                localURL = try await TTSKit.download(
                    variant: .qwen3TTS_0_6b,
                    downloadBase: request.modelsURL,
                    progressCallback: { [weak self] progress in
                        self?.updateModelProgress(key: key, progress: progress.fractionCompleted)
                    }
                )
            case .translation:
                let hub = HubApi(downloadBase: request.modelsURL)
                localURL = try await MLXLMCommon.downloadModel(
                    hub: hub,
                    configuration: ModelConfiguration(id: request.modelID),
                    progressHandler: { [weak self] progress in
                        self?.updateModelProgress(key: key, progress: progress.fractionCompleted)
                    }
                )
            case .demosaic:
                localURL = try await downloadDemosaicModel(request, key: key)
            }
            let record = ManagedModelRecord(
                kind: request.kind,
                modelID: request.modelID,
                state: .downloaded,
                progress: 1,
                localURL: localURL,
                sizeInBytes: folderSize(localURL)
            )
            try saveModelManifest(record, request: request, key: key)
            lock.withLock {
                modelRecords[key] = record
                modelDownloadTasks[key] = nil
            }
        } catch is CancellationError {
            lock.withLock {
                modelRecords[key] = ManagedModelRecord(kind: request.kind, modelID: request.modelID)
                modelDownloadTasks[key] = nil
            }
        } catch {
            let failed = ManagedModelRecord(
                kind: request.kind,
                modelID: request.modelID,
                state: .failed,
                error: error.localizedDescription
            )
            lock.withLock {
                modelRecords[key] = failed
                modelDownloadTasks[key] = nil
            }
        }
    }

    /// demosaic Core ML 모델을 직접 URL에서 받아 Models/Demosaic/<modelID>.<ext> 로 배치합니다.
    /// .zip이면 ditto로 추출한 뒤 첫 .mlpackage/.mlmodelc를 modelID 이름으로 정규화합니다.
    private func downloadDemosaicModel(_ request: ModelManagementRequest, key: String) async throws -> URL {
        guard let source = request.sourceURL else {
            throw VideoLingoError.modelUnavailable("다운로드 URL이 지정되지 않았습니다.")
        }
        let fm = FileManager.default
        let demosaicDir = request.modelsURL.appending(path: "Demosaic", directoryHint: .isDirectory)
        try fm.createDirectory(at: demosaicDir, withIntermediateDirectories: true)
        updateModelProgress(key: key, progress: 0.05)

        let (downloaded, _) = try await URLSession.shared.download(from: source)
        updateModelProgress(key: key, progress: 0.8)

        if source.pathExtension.lowercased() == "zip" {
            let stagingDir = demosaicDir.appending(path: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stagingDir) }

            let zip = stagingDir.appending(path: "\(request.modelID).zip")
            try fm.moveItem(at: downloaded, to: zip)
            try extractZip(zip, into: stagingDir)
            try? fm.removeItem(at: zip)
            guard let extracted = firstModel(in: stagingDir) else {
                throw VideoLingoError.modelUnavailable("압축 파일에서 .mlpackage/.mlmodelc를 찾지 못했습니다.")
            }
            let dest = demosaicDir.appending(path: "\(request.modelID).\(extracted.pathExtension)")
            try? fm.removeItem(at: dest)
            // 기존에 컴파일된 캐시(.mlmodelc)가 있다면 새 패키지에 맞게 갱신되도록 정리합니다.
            if extracted.pathExtension == "mlpackage" {
                try? fm.removeItem(at: demosaicDir.appending(path: "\(request.modelID).mlmodelc"))
            }
            try fm.moveItem(at: extracted, to: dest)
            updateModelProgress(key: key, progress: 1)
            return dest
        } else {
            let ext = source.pathExtension.isEmpty ? "mlmodel" : source.pathExtension
            let dest = demosaicDir.appending(path: "\(request.modelID).\(ext)")
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: downloaded, to: dest)
            updateModelProgress(key: key, progress: 1)
            return dest
        }
    }

    private func extractZip(_ zip: URL, into directory: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zip.path, directory.path]
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw VideoLingoError.modelUnavailable("압축 해제에 실패했습니다.")
        }
    }

    private func firstModel(in directory: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in enumerator
        where ["mlpackage", "mlmodelc", "mlmodel"].contains(url.pathExtension.lowercased()) {
            return url
        }
        return nil
    }

    private func updateModelProgress(key: String, progress: Double) {
        lock.withLock {
            guard var record = modelRecords[key] else { return }
            record.state = .downloading
            record.progress = min(1, max(0, progress))
            record.updatedAt = .now
            modelRecords[key] = record
        }
    }

    private func loadModelManifests(from modelsURL: URL) throws {
        let directory = modelsURL.appending(path: "Manifests", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  var record = try? WireCodec.decode(ManagedModelRecord.self, from: data) else { continue }
            if let localURL = record.localURL, !FileManager.default.fileExists(atPath: localURL.path) {
                record.state = .notDownloaded
                record.progress = 0
                record.localURL = nil
                record.sizeInBytes = 0
            }
            let key = modelKey(kind: record.kind, modelID: record.modelID)
            lock.withLock {
                if modelDownloadTasks[key] == nil { modelRecords[key] = record }
            }
        }
    }

    private func saveModelManifest(_ record: ManagedModelRecord, request: ModelManagementRequest, key: String) throws {
        let url = manifestURL(for: request, key: key)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try WireCodec.encode(record).write(to: url, options: .atomic)
    }

    private func manifestURL(for request: ModelManagementRequest, key: String) -> URL {
        let safeName = key.replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: "/", with: "-")
        return request.modelsURL.appending(path: "Manifests", directoryHint: .isDirectory).appending(path: "\(safeName).json")
    }

    private func modelKey(kind: ManagedModelKind, modelID: String) -> String {
        "\(kind.rawValue):\(modelID)"
    }

    private func folderSize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock(); defer { unlock() }
        return try body()
    }
}
