import SwiftUI
import VideoLingoCore

/// 편집용 모델의 글 작업(자막 번역·다시 쓰기, 장면 고르기)을 이 Mac과 분산 서버가 나눠 합니다.
///
/// 도구를 고르거나 편집을 검토하는 판단은 나누지 않습니다. 분산 서버는 JSON 형식을 강제하지 못해 엉뚱한 답이 나올 수 있습니다.
/// 응답 속도를 재서 빠른 쪽이 더 자주 맡고, 끝에 남은 묶음은 더 빨리 끝낼 쪽만 합니다.
/// 서버의 답이 틀렸거나 연결이 끊기면 그 묶음만 이 Mac이 다시 합니다.
@MainActor
@Observable
final class EditLLMPool {
    static let shared = EditLLMPool()
    private static let key = "editLLMWorkerSelection.v1"

    /// 서버가 약속한 답을 주지 않았습니다. 그 묶음은 이 Mac이 다시 합니다.
    struct BadAnswer: Error {}

    var selection = WorkerSelection.load(from: .standard, key: key) {
        didSet { selection.save(to: .standard, key: Self.key) }
    }
    /// 마지막으로 나눈 작업에서 누가 몇 묶음을 했는지입니다.
    private(set) var lastSplit: [(name: String, count: Int, seconds: Double)] = []

    /// 이 Mac의 자체 모델을 쓸 때만 나눕니다. 직접 고른 외부 모델을 다른 모델로 바꾸지 않습니다.
    @ObservationIgnored var isOwnModel: (URL) -> Bool = { url in
        ["127.0.0.1", "localhost"].contains(url.host() ?? "")
            && [ManagedRuntimeRole.editing.port, ManagedRuntimeRole.translation.port].contains(url.port ?? 0)
    }

    private init() {}

    private struct Run<Output> {
        var pending: [Int]
        var results: [Result<Output, Error>?]
        /// 서버가 실패해 이 Mac만 할 수 있는 묶음입니다.
        var localOnly: Set<Int> = []
        var excluded: Set<UUID> = []
        var answering: Set<UUID> = []
        var counts: [String: Int] = [:]
        var spent: [String: Double] = [:]
        /// 지금 하는 묶음입니다. `worker`가 nil이면 이 Mac입니다.
        var working: [Int: (worker: UUID?, started: Date)] = [:]
        /// 속도를 따로 재는 작업 종류와, 이 Mac이 쓰는 모델입니다.
        let kind: String
        let model: String
        /// 서버에 맡길 수 있는 남은 묶음 수입니다.
        var shareable: Int { pending.count { !localOnly.contains($0) } }

        @MainActor mutating func finish(_ index: Int, name: String) {
            guard let work = working[index] else { return }
            let seconds = Date.now.timeIntervalSince(work.started)
            counts[name, default: 0] += 1
            spent[name, default: 0] += seconds
            if let worker = work.worker {
                RemoteWorkerPool.shared.recordSpeed(worker, kind: kind, units: 1, seconds: seconds)
            } else {
                LLMSpeedBoard.shared.record(kind, worker: nil, model: model, units: 1, seconds: seconds)
            }
        }
        var done: Int { results.count { $0 != nil } }
    }

    /// 묶음마다 `work`를 실행하고, 순서대로 결과를 돌려줍니다. 나눌 서버가 없으면 지금까지처럼 이 Mac이 하나씩 합니다.
    /// `continues`가 거짓이면 이 Mac에서 실패한 첫 오류를 바로 던집니다.
    func map<Item: Sendable, Output: Sendable>(
        _ items: [Item],
        client: ExternalLLMClient,
        continues: Bool = false,
        kind: String = #function,
        onProgress: @escaping @MainActor (_ done: Int, _ total: Int) -> Void = { _, _ in },
        work: @escaping @MainActor (_ item: Item, _ client: ExternalLLMClient, _ remote: Bool) async throws -> Output
    ) async throws -> [Result<Output, Error>] {
        let run = Box(Run<Output>(pending: Array(items.indices), results: Array(repeating: nil, count: items.count), kind: kind, model: client.configuration.model))
        let pool = RemoteWorkerPool.shared
        let shares = items.count > 1 && isOwnModel(client.configuration.endpoint)
            && pool.workers.contains { $0.isEnabled && selection.allows($0.id) }
        if shares {
            // 아직 확인하지 않은 서버만 확인합니다. 그동안 이 Mac은 먼저 시작합니다.
            for worker in pool.workers where worker.isEnabled && selection.allows(worker.id) {
                if case .available = pool.states[worker.id] { continue }
                if pool.states[worker.id] == .checking || pool.isRecovering(worker.id) { continue }
                Task { await pool.refresh(worker.id) }
            }
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.workHere(run, items: items, client: client, continues: continues, onProgress: onProgress, work: work)
            }
            if shares {
                for _ in 0..<min(8, items.count - 1) {
                    group.addTask {
                        try await self.serve(run, items: items, onProgress: onProgress, work: work)
                    }
                }
            }
            try await group.waitForAll()
        }
        lastSplit = run.value.counts.sorted { $0.key < $1.key }.map { ($0.key, $0.value, run.value.spent[$0.key, default: 0] / Double(max(1, $0.value))) }
        return run.value.results.compactMap { $0 }
    }

    /// 속도를 견줘 이 자리가 지금 한 묶음을 더 맡아도 되는지 봅니다. `worker`가 nil이면 이 Mac입니다.
    /// 아직 재지 않은 자리는 견줄 수 없어 빼고 봅니다. 그래서 처음에는 모두 바로 시작합니다.
    private func takes<Output>(_ run: Run<Output>, worker: UUID?) -> Bool {
        let pool = RemoteWorkerPool.shared
        func speed(_ id: UUID?) -> Double? {
            if let id { return pool.secondsPerUnit(id, kind: run.kind) }
            return LLMSpeedBoard.shared.seconds(run.kind, worker: nil, model: run.model)
        }
        var others = run.working.values.compactMap { work in
            speed(work.worker).map {
                LLMShare.Other(freeIn: LLMShare.remaining(each: $0, elapsed: Date.now.timeIntervalSince(work.started)), each: $0)
            }
        }
        if worker != nil, !run.working.values.contains(where: { $0.worker == nil }), let here = speed(nil) {
            others.append(.init(each: here))
        }
        for seat in pool.translationSeats(in: selection, excluding: run.excluded) where run.answering.contains(seat.id) {
            guard let each = speed(seat.id) else { continue }
            others += Array(repeating: LLMShare.Other(each: each), count: seat.free)
        }
        return LLMShare.takes(each: speed(worker), pending: run.shareable, others: others)
    }

    /// 이 Mac의 몫입니다. 서버가 실패한 묶음도 여기로 돌아옵니다.
    private func workHere<Item: Sendable, Output: Sendable>(
        _ run: Box<Run<Output>>, items: [Item], client: ExternalLLMClient, continues: Bool,
        onProgress: @MainActor (Int, Int) -> Void,
        work: @MainActor (Item, ExternalLLMClient, Bool) async throws -> Output
    ) async throws {
        while run.value.done < items.count {
            try Task.checkCancellation()
            guard let index = run.value.pending.first,
                  run.value.localOnly.contains(index) || takes(run.value, worker: nil) else {
                // 남은 묶음은 서버가 하는 중이거나, 서버가 더 빨리 끝냅니다.
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            run.value.pending.removeFirst()
            run.value.working[index] = (nil, .now)
            defer { run.value.working[index] = nil }
            do {
                run.value.results[index] = .success(try await work(items[index], client, false))
                run.value.finish(index, name: "이 Mac")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard continues else { throw error }
                run.value.results[index] = .failure(error)
            }
            onProgress(run.value.done, items.count)
        }
    }

    /// 빈 서버를 하나 빌려 묶음을 하나씩 맡깁니다. 대량 번역과 같은 자리를 나눠 쓰므로 서로 몰리지 않습니다.
    private func serve<Item: Sendable, Output: Sendable>(
        _ run: Box<Run<Output>>, items: [Item],
        onProgress: @MainActor (Int, Int) -> Void,
        work: @MainActor (Item, ExternalLLMClient, Bool) async throws -> Output
    ) async throws {
        let pool = RemoteWorkerPool.shared
        while run.value.done < items.count {
            try Task.checkCancellation()
            guard run.value.pending.contains(where: { !run.value.localOnly.contains($0) }),
                  let worker = pool.acquire(for: .translation, excluding: run.value.excluded, selection: selection, kind: run.value.kind) else {
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            defer { pool.release(worker.id, purpose: .translation) }
            // 절전에 든 컴퓨터에 보내고 오래 기다리지 않도록, 처음 쓸 때 살아 있는지 먼저 봅니다.
            if !run.value.answering.contains(worker.id) {
                guard await Self.answers(worker) else {
                    try Task.checkCancellation()
                    run.value.excluded.insert(worker.id)
                    pool.quarantine(worker.id, for: 60)
                    continue
                }
                run.value.answering.insert(worker.id)
            }
            guard let slot = run.value.pending.firstIndex(where: { !run.value.localOnly.contains($0) }),
                  takes(run.value, worker: worker.id),
                  let client = Self.client(for: worker, model: pool.states[worker.id]) else {
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            let index = run.value.pending.remove(at: slot)
            run.value.working[index] = (worker.id, .now)
            defer { run.value.working[index] = nil }
            do {
                run.value.results[index] = .success(try await work(items[index], client, true))
                run.value.finish(index, name: worker.displayName)
                onProgress(run.value.done, items.count)
            } catch {
                run.value.localOnly.insert(index)
                run.value.pending.insert(index, at: 0)
                try Task.checkCancellation()
                // 답이 틀린 것은 그 묶음만의 문제일 수 있지만, 연결·서버 오류면 이번 작업에서는 더 보내지 않습니다.
                if !(error is BadAnswer) { run.value.excluded.insert(worker.id) }
            }
        }
    }

    /// 편집 판단까지 맡길 때 고르는 범위입니다. ‘이 Mac만’은 글 작업을 나누지 않겠다는 뜻이라 여기서는 모든 서버로 봅니다.
    var editingSelection: WorkerSelection { selection.mode == .localOnly ? .all : selection }

    /// 편집 판단까지 맡길 수 있는 서버입니다. 답 형식을 강제하고 입력도 긴 Qwen 4를 먼저 씁니다.
    var editingWorkers: [(worker: RemoteWorkerConfiguration, model: String)] {
        let pool = RemoteWorkerPool.shared
        let found = pool.workers.compactMap { worker -> (worker: RemoteWorkerConfiguration, model: String)? in
            guard worker.isEnabled, editingSelection.allows(worker.id), !pool.pausedWorkerIDs.contains(worker.id),
                  case let .available(status) = pool.states[worker.id], pool.handlesTranslation(worker, status: status),
                  let model = status.capabilities.translationModels.first, !model.isEmpty, let ready = pool.authorized(worker.id) else { return nil }
            return (ready, model)
        }
        return found.filter { $0.model == STTServerModel.qwen4ID } + found.filter { $0.model != STTServerModel.qwen4ID }
    }

    static func modelTitle(_ model: String) -> String { model == STTServerModel.qwen4ID ? "Qwen 4" : model }

    /// 편집을 맡을 서버 가운데 지금 응답하는 것입니다. 꺼진 서버는 맡을 곳이 하나도 없을 때만 다시 확인합니다.
    static func editingServer() async -> ResolvedAIEditLLM? {
        let pool = RemoteWorkerPool.shared
        for again in [false, true] {
            if again { await pool.refreshUnavailable() }
            for (worker, model) in shared.editingWorkers {
                guard await answers(worker), var configuration = ExternalLLMClient.Configuration(
                    endpoint: worker.baseURL.appending(path: "v1").absoluteString, model: model, apiKey: worker.usesAuthentication ? worker.authenticationToken : nil
                ) else { continue }
                let format = await format(of: model, on: worker)
                configuration.writesSchemaInPrompt = !format.enforced
                // 번역과 겹치면 2천 토큰을 읽고 답하는 데 107초가 걸렸습니다(M 시리즈 MacBook Air, Glimmer 30B 실측).
                configuration.minimumTimeout = 300
                return ResolvedAIEditLLM(configuration: configuration, displayLabel: "\(modelTitle(model)) (\(worker.displayName))",
                                         contextSize: format.context, maxOutputTokens: format.context > 8192 ? 2048 : 1536)
            }
        }
        return nil
    }

    private static var formats: [String: (enforced: Bool, context: Int)] = [:]

    /// 서버가 답 형식을 강제하는지와, 요청 하나에 쓸 수 있는 길이입니다.
    private static func format(of model: String, on worker: RemoteWorkerConfiguration) async -> (enforced: Bool, context: Int) {
        if model == STTServerModel.qwen4ID { return (true, ResolvedAIEditLLM.remoteContext) }
        let key = worker.baseURL.absoluteString + "|" + model
        if let known = formats[key] { return known }
        struct Models: Decodable {
            struct Item: Decodable { let id: String; let backend: String?; let context_length: Int? }
            let data: [Item]
        }
        var request = URLRequest(url: worker.baseURL.appending(path: "v1/models"), timeoutInterval: 5)
        if worker.usesAuthentication, !worker.authenticationToken.isEmpty { request.setValue("Bearer \(worker.authenticationToken)", forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let item = try? JSONDecoder().decode(Models.self, from: data).data.first(where: { $0.id == model }) else {
            return (false, ResolvedAIEditLLM.sharedContext)
        }
        // Mac 서버의 GGUF 모델은 앱과 같은 llama-server가 돌려 형식을 강제하고, 요청마다 8천 토큰을 줍니다(qwen4_server.py의 GGUF_CONTEXT).
        var metal = false
        if case let .available(status) = RemoteWorkerPool.shared.states[worker.id] { metal = status.version.lowercased().hasSuffix("metal") }
        let found = item.backend == "llama_cpp"
            ? (enforced: metal, context: ResolvedAIEditLLM.sharedContext)
            : (enforced: false, context: min(item.context_length ?? ResolvedAIEditLLM.sharedContext, ResolvedAIEditLLM.remoteContext))
        formats[key] = found
        return found
    }

    /// 장면 이미지를 볼 서버입니다. 편집을 서버에 맡겼을 때 씁니다.
    static func visionServer() async -> ResolvedAIEditLLM? {
        let pool = RemoteWorkerPool.shared
        func find() -> ResolvedAIEditLLM? {
            [VisionModel.qwen, .gemma].lazy.compactMap { model in
                pool.visionServers(model).first.map { ResolvedAIEditLLM(configuration: $0.configuration, displayLabel: "\(model.title) (\($0.name))") }
            }.first
        }
        if let found = find() { return found }
        await pool.refreshUnchecked()
        return find()
    }

    private static func client(for worker: RemoteWorkerConfiguration, model state: RemoteWorkerConnectionState?) -> ExternalLLMClient? {
        guard case let .available(status) = state,
              let model = status.capabilities.translationModels.first,
              var configuration = ExternalLLMClient.Configuration(
                endpoint: worker.baseURL.appending(path: "v1").absoluteString, model: model, apiKey: worker.authenticationToken
              ) else { return nil }
        // Qwen 4 서버는 답 형식을 강제할 수 있어 지시문에 적지 않아도 됩니다.
        configuration.writesSchemaInPrompt = model != STTServerModel.qwen4ID
        return ExternalLLMClient(configuration: configuration, timeout: 120, maxAttempts: 1)
    }

    private static func answers(_ worker: RemoteWorkerConfiguration) async -> Bool {
        let request = URLRequest(url: worker.baseURL.appending(path: "health"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    @MainActor
    private final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }
}

/// 편집용 모델 설정에서 글 작업을 나눌 컴퓨터를 고릅니다.
struct EditLLMWorkerSection: View {
    @State private var pool = EditLLMPool.shared
    @State private var workers = RemoteWorkerPool.shared

    var body: some View {
        let ids = workers.workers.map(\.id)
        VStack(alignment: .leading, spacing: 8) {
            Text("다른 컴퓨터와 나누기").font(.subheadline.weight(.semibold))
            Text("자막 번역·다시 쓰기와 긴 영상의 장면 고르기를 나눠서 합니다. 응답이 빠른 컴퓨터가 더 많이 맡습니다. 어떤 편집을 할지 정하고 검토하는 일은 위에서 고른 모델이 합니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if workers.workers.isEmpty {
                Text("등록된 서버가 없습니다. 대량 번역의 ‘처리 설정’에서 서버를 추가하면 여기서도 쓸 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("나눌 컴퓨터", selection: Binding(
                    get: { pool.selection.mode },
                    set: { pool.selection.setMode($0, registered: ids) }
                )) {
                    Text("모든 서버").tag(WorkerSelection.Mode.all)
                    Text("선택한 서버만").tag(WorkerSelection.Mode.selected)
                    Text("이 Mac만").tag(WorkerSelection.Mode.localOnly)
                }
                .pickerStyle(.segmented)
                if pool.selection.mode != .localOnly {
                    ForEach(workers.workers) { worker in
                        HStack {
                            Toggle(worker.displayName, isOn: Binding(
                                get: { pool.selection.allows(worker.id) },
                                set: { pool.selection.set(worker.id, used: $0, registered: ids) }
                            ))
                            .toggleStyle(.checkbox)
                            .disabled(!worker.isEnabled)
                            Spacer()
                            Text(status(worker)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !pool.lastSplit.isEmpty {
                    Text("지난 작업: " + pool.lastSplit.map { "\($0.name) \($0.count)묶음(평균 \($0.seconds.formatted(.number.precision(.fractionLength(1))))초)" }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        .task { await workers.refreshUnavailable() }
    }

    private func status(_ worker: RemoteWorkerConfiguration) -> String {
        guard worker.isEnabled else { return "사용 중지" }
        switch workers.states[worker.id] ?? .unchecked {
        case .available(let status):
            return workers.handlesTranslation(worker, status: status) ? "연결됨" : "받아쓰기만 맡음"
        case .checking, .unchecked: return "확인 중…"
        case .unavailable: return "연결 안 됨"
        }
    }
}

/// 편집을 분산 워커에 맡길 때, 지금 어느 워커가 맡는지 알려 주고 쓸 워커를 고릅니다.
struct EditRemoteModelStatus: View {
    @Environment(\.openWindow) private var openWindow
    @State private var pool = EditLLMPool.shared
    @State private var workers = RemoteWorkerPool.shared

    var body: some View {
        let ready = pool.editingWorkers, ids = workers.workers.map(\.id)
        let vision = [VisionModel.qwen, .gemma].first { !workers.visionServers($0).isEmpty }
        VStack(alignment: .leading, spacing: 8) {
            if let first = ready.first {
                Label("\(first.worker.displayName) 워커의 \(EditLLMPool.modelTitle(first.model)) 모델로 편집합니다.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if workers.isCheckingServers {
                Label("워커를 확인하는 중…", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
            } else {
                Label("편집을 맡을 워커가 연결되어 있지 않습니다.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button("워커 관리…") { openWindow(id: "worker-deploy-center") }.controlSize(.small)
            }
            ForEach(workers.workers) { worker in
                Toggle(worker.displayName, isOn: Binding(
                    get: { pool.editingSelection.allows(worker.id) },
                    set: {
                        var next = pool.editingSelection
                        next.set(worker.id, used: $0, registered: ids)
                        pool.selection = next
                    }
                ))
                .toggleStyle(.checkbox)
                .disabled(!worker.isEnabled)
            }
            Text(vision == nil
                ? "번역에 쓰는 모델을 함께 쓰므로 대량 번역 중에는 답이 늦어질 수 있습니다. 그림을 읽는 모델이 켜진 워커가 없어 장면 이미지는 이 Mac의 모델이 봅니다."
                : "번역에 쓰는 모델을 함께 쓰므로 대량 번역 중에는 답이 늦어질 수 있습니다. 장면 이미지도 워커로 보냅니다.")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .task { await workers.refreshUnchecked() }
    }
}

/// 편집 채팅의 답을 이 Mac에서 만들지, 분산 워커에서 만들지 고르는 줄입니다.
struct EditModelPlaceBar: View {
    @Environment(\.openWindow) private var openWindow
    @State private var settings = EditingLLMSettings.shared
    @State private var pool = EditLLMPool.shared
    @State private var workers = RemoteWorkerPool.shared
    @State private var runtime = ManagedRuntimeManager.shared
    let locked: Bool

    var body: some View {
        let worker = pool.editingWorkers.first
        HStack(spacing: 8) {
            Picker("편집 모델 위치", selection: Binding(get: { settings.usesWorker }, set: { settings.usesWorker = $0 })) {
                Text("로컬").tag(false)
                Text("분산 워커").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .disabled(locked)
            .help(locked ? "작업이 끝나거나 중지된 뒤에 바꿀 수 있습니다" : "편집 채팅의 답을 이 Mac의 모델로 만들지, 연결된 분산 워커의 모델로 만들지 고릅니다. 다음 요청부터 적용됩니다")
            if !settings.usesWorker {
                Text(verbatim: localName).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(Text(verbatim: localName))
            } else if let worker {
                let name = "\(worker.worker.displayName) · \(EditLLMPool.modelTitle(worker.model))"
                Text(verbatim: name).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(Text(verbatim: name))
            } else if workers.isCheckingServers {
                Text("워커를 확인하는 중…").foregroundStyle(.secondary)
            } else {
                Label("연결된 워커 없음", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).lineLimit(1)
                    .help("편집을 맡을 워커가 연결되어 있지 않습니다.")
                Button("워커 관리…") { openWindow(id: "worker-deploy-center") }.buttonStyle(.borderless)
            }
            Spacer(minLength: 0)
        }
        .font(.caption2)
        .task(id: settings.usesWorker) {
            if settings.usesWorker { await workers.refreshUnchecked() }
        }
    }

    private var localName: String {
        switch settings.preference.mode {
        case .customEndpoint: settings.preference.customModel
        case .inheritApp: String(localized: "앱 번역 설정과 같은 모델")
        case .managedLocal, .remoteWorker: runtime.selected(.editing)?.name ?? String(localized: "모델 미설치")
        }
    }
}
