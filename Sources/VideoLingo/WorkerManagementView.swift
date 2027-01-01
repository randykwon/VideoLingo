import Charts
import SwiftUI
import VideoLingoCore

/// 분산 워커를 한곳에서 관리합니다. 왼쪽에서 컴퓨터를 고르면 오른쪽에 상태·모델·버전이 나옵니다.
struct WorkerManagementView: View {
    @State private var manager = WorkerManager.shared
    @State private var deploy = WorkerDeployServer.shared
    @State private var selection: String?
    @State private var showsEvents = false

    private var selected: ManagedWorker? { manager.workers.first { $0.id == selection } ?? manager.workers.first }

    var body: some View {
        Group {
            if manager.workers.isEmpty {
                ContentUnavailableView(
                    "아직 연결된 워커가 없습니다", systemImage: "server.rack",
                    description: Text("‘설치 · 배포’에서 명령을 복사해 다른 컴퓨터에서 실행하면 여기에 나타납니다."))
            } else {
                HSplitView {
                    sidebar.frame(minWidth: 220, idealWidth: 250, maxWidth: 320)
                    if let worker = selected {
                        WorkerDetailView(worker: worker).id(worker.id).frame(minWidth: 480, maxWidth: .infinity)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { manager.isWatched = true }
        .onDisappear { manager.isWatched = false }
        .task { await manager.refreshAll() }
        .sheet(isPresented: $showsEvents) { WorkerEventsSheet() }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: Binding(get: { selected?.id }, set: { selection = $0 })) {
                ForEach(manager.workers) { WorkerRow(worker: $0).tag($0.id) }
            }
            .listStyle(.sidebar)
            Divider()
            HStack(spacing: 8) {
                Button("기록", systemImage: "clock.arrow.circlepath") { showsEvents = true }
                    .help("연결이 끊기거나 모델·버전을 바꾼 기록을 봅니다")
                Spacer()
                let outdated = deploy.outdatedOnlineWorkers.count
                Button(deploy.isRollingUpdating ? "업데이트 중…" : "모두 업데이트 (\(outdated))") { deploy.rollingUpdateAllOutdatedWorkers() }
                    .disabled(outdated == 0 || deploy.isRollingUpdating || !deploy.isRunning)
                    .help("켜져 있는 컴퓨터를 한 대씩 새 버전으로 바꿉니다. 버전을 고정한 컴퓨터는 고정한 버전을 지킵니다")
            }
            .controlSize(.small)
            .padding(8)
        }
    }
}

private struct WorkerRow: View {
    let worker: ManagedWorker
    @State private var manager = WorkerManager.shared

    var body: some View {
        HStack(spacing: 8) {
            WorkerStatusIcon(worker: worker)
            VStack(alignment: .leading, spacing: 2) {
                Text(worker.name).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        switch manager.activity(worker) {
        case .working(let text): return text
        case .failed: return String(localized: "확인이 필요합니다")
        case nil: break
        }
        guard manager.isOnline(worker) != false else { return String(localized: "연결 안 됨 · \(worker.address)") }
        let jobs = manager.activeJobs(worker)
        return jobs > 0 ? String(localized: "작업 \(jobs)건 처리 중") : worker.address
    }
}

/// 색만으로 구분하지 않도록 모양도 다르게 합니다.
private struct WorkerStatusIcon: View {
    let worker: ManagedWorker
    @State private var manager = WorkerManager.shared

    var body: some View {
        let (icon, color, text): (String, Color, String) = if manager.isWorking(worker) {
            ("arrow.triangle.2.circlepath", .accentColor, String(localized: "진행 중"))
        } else if case .failed = manager.activity(worker) {
            ("exclamationmark.triangle.fill", .orange, String(localized: "확인 필요"))
        } else {
            switch manager.isOnline(worker) {
            case nil: ("circle.dotted", .secondary, String(localized: "확인 중"))
            case false?: ("xmark.circle.fill", .red, String(localized: "연결 안 됨"))
            case true? where !manager.problems(worker).isEmpty: ("exclamationmark.triangle.fill", .orange, String(localized: "주의"))
            default: ("checkmark.circle.fill", .green, String(localized: "정상"))
            }
        }
        Image(systemName: icon).foregroundStyle(color).accessibilityLabel(text).help(text)
    }
}

// MARK: - 컴퓨터 한 대

private struct WorkerDetailView: View {
    let worker: ManagedWorker
    @State private var manager = WorkerManager.shared
    @State private var deploy = WorkerDeployServer.shared
    @State private var pool = RemoteWorkerPool.shared
    @State private var asksRestart = false
    @State private var asksAgentRestart = false
    @State private var asksRemove = false
    @State private var showsLog = false

    private var node: PairedWorkerNode? { worker.node }
    private var agent: WorkerManager.Agent? { node.flatMap { manager.agents[$0.id] } }
    private var machine: WorkerMachineReport? { agent?.report }
    private var isWorking: Bool { manager.isWorking(worker) }
    private var canRestart: Bool { machine?.serverInstalled == true && !worker.servers.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding([.horizontal, .top], 16).padding(.bottom, 8)
            Form {
                notices
                if manager.isOnline(worker) == true { status }
                ForEach(worker.servers) { WorkerServerSection(worker: worker, server: $0) }
                if let node, node.platform != .windowsX64, worker.servers.isEmpty { installSection(node) }
                if let node { versionSection(node) }
            }
            .formStyle(.grouped)
        }
        .task {
            while !Task.isCancelled {
                await manager.refresh(worker, detail: true)
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .sheet(isPresented: $showsLog) { WorkerLogSheet(worker: worker) }
        .confirmationDialog("\(worker.name)의 번역 서버를 다시 시작할까요?", isPresented: $asksRestart) {
            let jobs = manager.activeJobs(worker)
            if jobs > 0 {
                Button("하던 작업이 끝나면 다시 시작") { manager.restartServer(worker, waits: true) }
                Button("지금 다시 시작", role: .destructive) { manager.restartServer(worker, waits: false) }
            } else {
                Button("다시 시작") { manager.restartServer(worker, waits: false) }
            }
        } message: {
            Text(manager.activeJobs(worker) > 0
                ? "작업 \(manager.activeJobs(worker))건을 처리하는 중입니다. 지금 다시 시작하면 그 작업은 이 Mac이나 다른 서버가 처음부터 다시 합니다."
                : "모델과 설정은 그대로입니다. 보통 1분 안에 다시 켜집니다.")
        }
        .confirmationDialog("관리 프로그램을 다시 시작할까요?", isPresented: $asksAgentRestart) {
            Button("다시 시작") { manager.restartAgent(worker) }
        } message: {
            Text("번역 서버는 계속 돕니다. 진행 중인 영상 분석은 멈추고 이 Mac이 이어서 합니다.")
        }
        .confirmationDialog("\(worker.name)을(를) 목록에서 지울까요?", isPresented: $asksRemove) {
            Button("목록에서 지우기", role: .destructive) {
                for server in worker.servers { pool.remove(server.id) }
                if let node { deploy.removePairedWorker(id: node.id) }
            }
        } message: {
            Text("그 컴퓨터에 설치된 프로그램과 모델은 지워지지 않습니다. 다시 쓰려면 설치 명령을 한 번 더 실행하세요.")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(worker.name).font(.title3.weight(.semibold)).lineLimit(1)
                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button("다시 시작", systemImage: "arrow.clockwise") { asksRestart = true }
                .disabled(!canRestart || isWorking)
                .help(canRestart ? "번역 서버를 껐다 켭니다" : restartProblem)
            Menu("더 보기", systemImage: "ellipsis.circle") {
                Button("서버 기록 보기…") { showsLog = true }.disabled(machine == nil)
                Button("관리 프로그램 다시 시작…") { asksAgentRestart = true }.disabled(machine == nil || isWorking)
                Divider()
                Button("목록에서 지우기…", role: .destructive) { asksRemove = true }.disabled(isWorking)
            }
            .labelStyle(.iconOnly)
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private var summary: String {
        var parts = [worker.address]
        if let node {
            parts.append(node.platform.displayName)
            if node.ramGB > 0 { parts.append("\(node.ramGB)GB") }
        }
        return parts.joined(separator: " · ")
    }

    private var restartProblem: String {
        if node == nil || node?.platform == .windowsX64 { return String(localized: "이 컴퓨터에는 관리 프로그램이 없어 여기서 다시 시작할 수 없습니다") }
        return switch agent {
        case .outdated: String(localized: "관리 프로그램을 먼저 업데이트하세요")
        case .ready: String(localized: "번역 서버가 설치되어 있지 않습니다")
        default: String(localized: "컴퓨터에 연결되지 않았습니다")
        }
    }

    // MARK: 알림

    @ViewBuilder private var notices: some View {
        let problems = manager.problems(worker)
        let updateError = node?.lastError.flatMap { $0.isEmpty ? nil : $0 }
        if manager.activity(worker) != nil || !problems.isEmpty || agent == .outdated || manager.isOnline(worker) == false || updateError != nil {
            Section {
                switch manager.activity(worker) {
                case .working(let text):
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(text).monospacedDigit()
                        Spacer()
                        if manager.canCancel(worker) { Button("취소") { manager.cancel(worker) }.controlSize(.small) }
                    }
                case .failed(let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).textSelection(.enabled)
                        Spacer()
                        Button("닫기") { manager.dismiss(worker) }.controlSize(.small)
                    }
                case nil: EmptyView()
                }
                if manager.isOnline(worker) == false {
                    Label("연결되지 않습니다. 그 컴퓨터가 켜져 있고 로그인되어 있는지 확인하세요.", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                }
                ForEach(problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                if agent == .outdated {
                    Label("관리 프로그램이 예전 버전이라 다시 시작과 컴퓨터 상태를 쓸 수 없습니다. 아래에서 업데이트하세요.", systemImage: "arrow.down.circle")
                }
                if let updateError { Label(updateError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
        }
    }

    // MARK: 상태

    private var status: some View {
        Section("상태") {
            if let machine {
                let samples = manager.history[worker.id]?.samples ?? []
                HStack(alignment: .top, spacing: 24) {
                    WorkerTrend(title: "CPU 부하", value: min(1, machine.cpuLoad), detail: "코어 \(machine.cores)개", samples: samples, metric: \.cpu)
                    WorkerTrend(title: "메모리", value: machine.memoryFraction,
                                detail: "\(machine.memoryUsed.formatted(.byteCount(style: .memory))) / \(machine.memoryTotal.formatted(.byteCount(style: .memory)))",
                                samples: samples, metric: \.memory)
                }
                LabeledContent("디스크 여유", value: "\(machine.diskFree.formatted(.byteCount(style: .file))) / \(machine.diskTotal.formatted(.byteCount(style: .file)))")
                LabeledContent("켜진 시간", value: Self.duration(machine.bootSeconds))
            }
            LabeledContent("처리 중인 작업", value: "\(manager.activeJobs(worker))건")
            if let fraction = manager.history[worker.id]?.uptimeFraction {
                LabeledContent("최근 1시간 연결", value: fraction.formatted(.percent.precision(.fractionLength(0))))
            }
        }
        .monospacedDigit()
    }

    static func duration(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 2))
    }

    // MARK: 설치와 버전

    private func installSection(_ node: PairedWorkerNode) -> some View {
        Section("번역 서버") {
            LabeledContent {
                Button("설치하고 켜기") { TranslationServerSetup.shared.start(node) }.disabled(isWorking || manager.isOnline(worker) != true)
            } label: {
                Text("설치되어 있지 않거나 꺼져 있습니다")
                Text("받아쓰기와 번역을 맡기려면 설치하세요. 모델까지 자동으로 받습니다.")
            }
        }
    }

    private func versionSection(_ node: PairedWorkerNode) -> some View {
        let target = deploy.release(for: node)
        let outdated = node.needsUpdate(comparedTo: target)
        let updating = [.downloading, .draining, .restarting].contains(node.updateState)
        return Section("버전") {
            LabeledContent {
                HStack(spacing: 8) {
                    if updating { ProgressView().controlSize(.small) }
                    Text(updating ? node.updateState.title : "v\(node.installedVersion) (Build \(node.installedBuild))").monospacedDigit()
                    if outdated, let target {
                        Button("v\(target.releaseVersion)(으)로 업데이트") { manager.update(worker) }
                            .disabled(updating || isWorking || !node.isOnline() || !deploy.isRunning)
                    }
                }
            } label: {
                Text("관리·분석 프로그램")
                if target == nil { Text("‘설치 · 배포’에서 앱을 먼저 배포하세요") }
                else if !deploy.isRunning { Text("배포 웹서비스를 켜야 업데이트할 수 있습니다") }
                else if !outdated { Text("받을 버전과 같습니다") }
            }
            Picker(selection: Binding(
                get: { node.pinnedRelease ?? "" },
                set: { id in manager.pin(worker, to: deploy.releases.first { $0.id == id }) }
            )) {
                Text("배포 중인 버전").tag("")
                Divider()
                ForEach(deploy.releases) { Text("v\($0.releaseVersion) (Build \($0.buildNumber))에 고정").tag($0.id) }
            } label: {
                Text("받을 버전")
                Text("문제가 있으면 예전 버전을 골라 되돌립니다. 고르면 바로 바꿉니다.")
            }
            .disabled(updating || isWorking || !node.isOnline() || !deploy.isRunning || deploy.releases.isEmpty)
            if node.platform != .windowsX64, machine?.serverInstalled == true {
                LabeledContent {
                    HStack(spacing: 8) {
                        Text(machine.map { $0.serverRevision.isEmpty ? String(localized: "확인 안 됨") : $0.serverRevision } ?? "").monospaced()
                        Button(manager.serverNeedsUpdate(worker) == true ? "새 버전 설치" : "다시 설치") { TranslationServerSetup.shared.start(node) }
                            .disabled(isWorking)
                    }
                } label: {
                    Text("번역 서버 프로그램")
                    Text("받아 둔 모델과 주소는 그대로 둡니다")
                }
            }
        }
    }
}

// MARK: - 번역 서버와 모델

private struct WorkerServerSection: View {
    let worker: ManagedWorker
    let server: RemoteWorkerConfiguration
    @State private var manager = WorkerManager.shared
    @State private var pool = RemoteWorkerPool.shared
    @State private var addsModel = false
    @State private var toRemove: STTServerModelEntry?
    @State private var showsErrors = false

    private var state: WorkerManager.ServerState { manager.servers[server.id] ?? .init() }
    private var isWorking: Bool { manager.isWorking(worker) }
    private var usesQwen4: Bool { state.report?.defaults?.llmModel == STTServerModel.qwen4ID }

    var body: some View {
        Section {
            if let report = state.report {
                LabeledContent("상태") {
                    HStack(spacing: 8) {
                        Text("받아쓰기 \(report.effectivePerformance?.sttConcurrency ?? 1)자리 · 번역 \(report.effectivePerformance?.llmConcurrency ?? 1)자리 · 켜진 지 \(WorkerDetailView.duration(report.uptimeSeconds ?? 0))")
                            .monospacedDigit()
                        if pool.pausedWorkerIDs.contains(server.id) { Text("새 작업 멈춤").foregroundStyle(.orange) }
                    }
                }
                Toggle("이 서버에 작업 맡기기", isOn: Binding(get: { server.isEnabled }, set: { on in
                    pool.setEnabled(on, for: server.id)
                    if on { Task { await pool.refresh(server.id) } }
                }))
                ForEach(state.models.filter(\.installed)) { modelRow($0, report) }
                ForEach(state.downloads.filter(\.isActive)) { job in
                    HStack(spacing: 8) {
                        ProgressView(value: job.progress ?? 0) { Text("\(job.modelId) 내려받는 중").font(.callout) }
                        Button("취소") { Task { await manager.cancelDownload(job, on: server.id, worker) } }.controlSize(.small)
                    }
                }
                if let node = worker.node, node.platform != .windowsX64 {
                    ForEach(SpeechEngine.allCases) { speechRow($0, node, report) }
                    ForEach(VisionModel.allCases) { visionRow($0, node, report) }
                    voiceprintRow(node, report)
                }
                Button("모델 추가…", systemImage: "plus") { addsModel = true }
                    .disabled(isWorking || state.models.isEmpty)
                if let count = state.errors.isEmpty ? nil : state.errors.count {
                    DisclosureGroup("최근 오류 \(count)건", isExpanded: $showsErrors) {
                        ForEach(Array(state.errors.prefix(10).enumerated()), id: \.offset) { _, error in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(error.message).textSelection(.enabled)
                                Text("\(Date(timeIntervalSince1970: error.timestamp).formatted(date: .abbreviated, time: .shortened)) · HTTP \(error.status)\(error.count > 1 ? " · \(error.count)번" : "")")
                                    .foregroundStyle(.secondary).monospacedDigit()
                            }
                            .font(.caption)
                        }
                    }
                }
            } else {
                LabeledContent {
                    Button("목록에서 지우기", role: .destructive) { pool.remove(server.id) }.disabled(isWorking)
                } label: {
                    Label("연결 안 됨", systemImage: "xmark.circle").foregroundStyle(.secondary)
                    if let problem = state.problem { Text(problem) }
                }
            }
        } header: {
            Text("번역 서버 \(server.baseURL.host() ?? ""):\(String(server.baseURL.port ?? 80))")
        }
        .sheet(isPresented: $addsModel) { WorkerAddModelSheet(worker: worker, server: server) }
        .confirmationDialog("\(toRemove?.title ?? "")을(를) 지울까요?",
                            isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), presenting: toRemove) { model in
            Button("지우기", role: .destructive) { manager.removeModel(model, from: server.id, on: worker) }
        } message: { model in
            Text("\(worker.name)에서 \(Self.size(model.sizeGb))를 비웁니다. \(model.isFromCentral ? String(localized: "이 Mac의 원본은 그대로 있습니다.") : String(localized: "다시 쓰려면 새로 내려받아야 합니다."))")
        }
    }

    private func speechRow(_ engine: SpeechEngine, _ node: PairedWorkerNode, _ report: STTServerReport) -> some View {
        let speech = report.runtime?.tts.flatMap { $0.engines.contains(engine) ? $0 : nil }, fits = TranslationServerSetup.shared.canMakeSpeech(node)
        return LabeledContent {
            if speech != nil {
                Label("설치됨", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("설치") { manager.installSpeech(engine, on: worker) }
                    .disabled(isWorking || !fits)
                    .help(fits ? "시험 음성까지 만들어 본 뒤 켭니다. 하던 일이 끝나면 서버가 잠깐 꺼졌다 켜집니다"
                               : "메모리 \(STTServerSpeech.minimumRAM)GB 이상인 Apple Silicon Mac에만 설치할 수 있습니다")
            }
        } label: {
            Text("음성 합성 (\(engine.title))")
            if let speech { Text(speech.isLoaded(engine) ? "번역 음성 · 메모리에 올라와 있음" : "번역 음성 · 쓸 때만 메모리에 올립니다") }
            else if fits { Text("번역 음성을 이 컴퓨터에서 만듭니다 · 약 \(Self.size(engine.downloadGB)) 내려받음") }
            else { Text("메모리 \(STTServerSpeech.minimumRAM)GB 이상인 Apple Silicon Mac이 필요합니다") }
        }
    }

    static func size(_ gb: Double) -> String { gb.formatted(.number.precision(.fractionLength(0...1))) + "GB" }

    private func voiceprintRow(_ node: PairedWorkerNode, _ report: STTServerReport) -> some View {
        let isInstalled = report.runtime?.voiceprint != nil, fits = TranslationServerSetup.shared.canMakeVoiceprints(node)
        return LabeledContent {
            if isInstalled {
                Label("설치됨", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("설치") { manager.installVoiceprint(on: worker) }
                    .disabled(isWorking || !fits)
                    .help(fits ? "두 사람의 목소리를 제대로 구별하는지 시험한 뒤 켭니다. 하던 일이 끝나면 서버가 잠깐 꺼졌다 켜집니다"
                               : "Apple Silicon Mac에만 설치할 수 있습니다")
            }
        } label: {
            Text("목소리 구별 (ReDimNet2)")
            if isInstalled { Text("성문으로 말한 사람 가리기 · 쓸 때만 메모리에 올립니다") }
            else if fits { Text("‘화자 맞추기’에서 이 Mac의 모델 대신 쓰거나 견줄 수 있습니다 · 약 30MB와 실행 도구를 내려받음") }
            else { Text("Apple Silicon Mac이 필요합니다") }
        }
    }

    private func visionRow(_ model: VisionModel, _ node: PairedWorkerNode, _ report: STTServerReport) -> some View {
        let vision = report.runtime?.vision, isInstalled = vision?.installed.contains(model) == true, fits = TranslationServerSetup.shared.canReadImages(node)
        return LabeledContent {
            if isInstalled {
                Label("설치됨", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button("설치") { manager.installVision(model, on: worker) }
                    .disabled(isWorking || !fits)
                    .help(fits ? "그림을 제대로 읽는지 시험한 뒤 켭니다. 하던 일이 끝나면 서버가 잠깐 꺼졌다 켜집니다"
                               : "메모리 \(STTServerVision.minimumRAM)GB 이상인 Apple Silicon Mac에만 설치할 수 있습니다")
            }
        } label: {
            Text("얼굴 비교 (\(model.title))")
            if isInstalled { Text(vision?.loadedModel == model.rawValue ? "같은 얼굴 가리기 · 메모리에 올라와 있음" : "같은 얼굴 가리기 · 쓸 때만 메모리에 올립니다") }
            else if fits { Text("‘화자 맞추기’에서 같은 사람의 얼굴인지 가립니다 · 약 \(Self.size(model.downloadGB)) 내려받음") }
            else { Text("메모리 \(STTServerVision.minimumRAM)GB 이상인 Apple Silicon Mac이 필요합니다") }
        }
    }

    private func modelRow(_ model: STTServerModelEntry, _ report: STTServerReport) -> some View {
        let isDefault = [report.defaults?.sttModel, report.defaults?.llmModel].contains(model.id)
        let loaded = report.isLoaded(model.id), problem = WorkerManagementRules.deletionProblem(model, in: report)
        return LabeledContent {
            HStack(spacing: 8) {
                if isDefault { Label("사용 중", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                else if model.id == STTServerModel.qwen4ID {
                    if let node = worker.node {
                        Button("사용") { TranslationServerSetup.shared.start(node, model: .qwen4) }
                            .disabled(isWorking).help("시험 번역을 해 본 뒤 Qwen 4로 바꿉니다")
                    }
                }
                else if model.isSTT || !usesQwen4 || worker.node != nil {
                    Button("사용") { manager.useModel(model, on: server.id, worker) }.disabled(isWorking)
                        .help(!model.isSTT && usesQwen4 ? "하던 일이 끝나면 Qwen 4를 끄고 이 모델로 바꿉니다" : "새 작업부터 이 모델을 씁니다")
                }
                Menu("모델 작업", systemImage: "ellipsis.circle") {
                    Button("메모리에서 내리기") { manager.unloadModel(model, on: server.id, worker) }.disabled(!loaded)
                    Button("지우기…", role: .destructive) { toRemove = model }.disabled(problem != nil)
                    if let problem { Text(problem) }
                }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize().disabled(isWorking)
            }
        } label: {
            Text(model.title)
            Text("\(model.isSTT ? "받아쓰기" : "번역")\(model.isFromCentral ? " · 이 Mac에서 보냄" : "") · \(Self.size(model.sizeGb))\(loaded ? " · 메모리에 올라와 있음" : "")")
        }
    }
}

struct WorkerAddModelSheet: View {
    let worker: ManagedWorker
    let server: RemoteWorkerConfiguration
    @Environment(\.dismiss) private var dismiss
    @State private var manager = WorkerManager.shared
    @State private var chosen: String?
    @State var source = Source.stt
    @State private var uses = true
    /// 이 Mac에 있는 모델입니다. 아직 찾는 중이면 nil입니다.
    @State private var central: [CentralModel]?

    enum Source { case stt, llm, central }
    private var isSTT: Bool { source == .stt }

    private var state: WorkerManager.ServerState { manager.servers[server.id] ?? .init() }
    private var models: [STTServerModelEntry] {
        source == .central ? [] : state.models.filter { !$0.installed && $0.isUsable && $0.isSTT == isSTT && $0.id != STTServerModel.qwen4ID }.sorted { $0.sizeGb < $1.sizeGb }
    }
    private var model: STTServerModelEntry? { models.first { $0.id == chosen } }
    private var toSend: CentralModel? { source == .central ? central?.first { $0.id == chosen && canSend($0) } : nil }
    private var usesQwen4: Bool { state.report?.defaults?.llmModel == STTServerModel.qwen4ID }
    /// Qwen 4를 다른 번역 모델로 바꾸는 일은 배포 센터에 연결된 컴퓨터에서만 됩니다.
    private var canUse: Bool { isSTT || !usesQwen4 || worker.node != nil }
    private func fit(_ model: CentralModel) -> CentralModelFit {
        .of(model, models: state.models, platform: worker.node?.platform, ramGB: worker.node?.ramGB ?? 0, serverIsCurrent: manager.serverIsCurrent(worker))
    }
    private func canSend(_ model: CentralModel) -> Bool { [.ready, .needsServerUpdate].contains(fit(model)) }
    private var offersQwen4: Bool {
        guard source == .llm, let node = worker.node else { return false }
        return TranslationServerSetup.shared.canRunQwen4(node) && !state.models.contains { $0.id == STTServerModel.qwen4ID && $0.installed }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(worker.name)에 모델 추가").font(.headline)
            Picker("종류", selection: $source) {
                Text("받아쓰기").tag(Source.stt); Text("번역").tag(Source.llm); Text("이 Mac의 모델").tag(Source.central)
            }
                .pickerStyle(.segmented).labelsHidden()
            List(selection: $chosen) {
                if source == .central {
                    ForEach(central ?? []) { model in centralRow(model).tag(model.id).selectionDisabled(!canSend(model)) }
                }
                if offersQwen4 {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Qwen 4 35B")
                            Text("시험 번역이 잘 되면 바로 씁니다. 메모리 20GB를 차지합니다").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("28.7GB").foregroundStyle(.secondary).monospacedDigit()
                    }
                    .tag(STTServerModel.qwen4ID)
                }
                ForEach(models) { model in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.title)
                            Text("메모리 \(WorkerServerSection.size(model.minRamGb)) 이상").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(WorkerServerSection.size(model.sizeGb)).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .tag(model.id)
                }
            }
            .frame(height: 260)
            .overlay {
                if source == .central {
                    if central == nil { ProgressView("이 Mac의 모델을 찾는 중").controlSize(.small) }
                    else if central?.isEmpty == true {
                        ContentUnavailableView("보낼 수 있는 모델이 없습니다", systemImage: "internaldrive", description: Text("설정에서 이 Mac에 번역 모델(GGUF, MLX)을 먼저 받으세요."))
                    }
                } else if models.isEmpty && !offersQwen4 { ContentUnavailableView("더 설치할 수 있는 모델이 없습니다", systemImage: "checkmark.circle") }
            }
            Toggle(source == .central ? "시험 번역이 잘 되면 이 모델을 기본으로 사용" : "다 받으면 이 모델을 기본으로 사용", isOn: $uses).disabled(!canUse || chosen == STTServerModel.qwen4ID)
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(source == .central ? "보내기" : "설치") {
                    if let toSend { manager.sendModel(toSend, to: server.id, on: worker, use: uses && canUse) }
                    else if chosen == STTServerModel.qwen4ID, let node = worker.node { TranslationServerSetup.shared.start(node, model: .qwen4) }
                    else if let model { manager.deployModel(model, to: server.id, on: worker, use: uses && canUse) }
                    dismiss()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(model == nil && toSend == nil && !(offersQwen4 && chosen == STTServerModel.qwen4ID))
            }
        }
        .padding(20)
        .frame(width: 480)
        .onChange(of: source) { chosen = nil }
        .task { central = await manager.centralModels() }
    }

    private var note: LocalizedStringKey {
        if !canUse { return "지금은 Qwen 4를 쓰고 있어 받아 두기만 합니다. 쓰려면 먼저 기본 모델로 되돌리세요." }
        guard source == .central else { return "이 컴퓨터에서 돌릴 수 있는 모델만 나옵니다. 그 컴퓨터가 인터넷에서 직접 받습니다." }
        if let toSend, fit(toSend) == .needsServerUpdate {
            return "처음 한 번은 하던 일이 끝난 뒤 그 컴퓨터의 서버를 새로 설치하고 보냅니다. 보내는 동안 이 앱을 켜 두세요."
        }
        return "인터넷에서 다시 받지 않고 이 Mac에서 바로 보냅니다. 연결이 끊기면 이어서 보냅니다. 보내는 동안 이 앱을 켜 두세요."
    }

    private func centralRow(_ model: CentralModel) -> some View {
        let status: String = switch fit(model) {
        case .ready: String(localized: "메모리 약 \(WorkerServerSection.size(model.memoryGB))")
        case .needsServerUpdate: String(localized: "메모리 약 \(WorkerServerSection.size(model.memoryGB)) · 서버를 한 번 새로 설치합니다")
        case .installed: String(localized: "이미 그 컴퓨터에 있습니다")
        case .unavailable(let reason): reason
        }
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.name).foregroundStyle(canSend(model) ? .primary : .secondary)
                Text("\(model.format == .gguf ? "GGUF" : "MLX") · \(status)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(model.bytes.formatted(.byteCount(style: .file))).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

// MARK: - 그래프와 기록

/// 최근 한 시간 추이입니다. 마우스를 올리면 그때 값을 보여 줍니다.
private struct WorkerTrend: View {
    let title: LocalizedStringKey
    let value: Double
    let detail: String
    let samples: [WorkerSample]
    let metric: KeyPath<WorkerSample, Double?>
    @State private var hovered: Date?

    private var points: [(at: Date, value: Double)] { samples.compactMap { sample in sample[keyPath: metric].map { (sample.at, $0) } } }
    private var pointed: (at: Date, value: Double)? {
        hovered.flatMap { date in points.min { abs($0.at.timeIntervalSince(date)) < abs($1.at.timeIntervalSince(date)) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text((pointed?.value ?? value).formatted(.percent.precision(.fractionLength(0)))).font(.title2.weight(.semibold))
                Text(pointed.map { $0.at.formatted(date: .omitted, time: .shortened) } ?? detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Chart {
                ForEach(points, id: \.at) { LineMark(x: .value("시각", $0.at), y: .value("비율", $0.value)).lineStyle(.init(lineWidth: 2)) }
                if let pointed {
                    RuleMark(x: .value("시각", pointed.at)).foregroundStyle(.secondary).lineStyle(.init(lineWidth: 1))
                    PointMark(x: .value("시각", pointed.at), y: .value("비율", pointed.value)).symbolSize(60)
                }
            }
            .chartYScale(domain: 0...1)
            .chartYAxis { AxisMarks(values: [0, 1]) { AxisGridLine() } }
            .chartXAxis(.hidden)
            .chartXSelection(value: $hovered)
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                        guard case .active(let point) = phase, let frame = proxy.plotFrame else { hovered = nil; return }
                        hovered = proxy.value(atX: point.x - geometry[frame].minX)
                    }
                }
            }
            .frame(height: 44)
            .accessibilityLabel(Text(title))
            .accessibilityValue(value.formatted(.percent.precision(.fractionLength(0))))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WorkerEventsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var manager = WorkerManager.shared

    private static func icon(_ kind: WorkerEvent.Kind) -> String {
        switch kind {
        case .connected: "link"
        case .disconnected: "xmark.circle"
        case .action: "gearshape"
        case .failure: "exclamationmark.triangle"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("워커 기록").font(.headline)
            Table(manager.events) {
                TableColumn("시각") { Text($0.at.formatted(date: .abbreviated, time: .shortened)).monospacedDigit() }.width(min: 130, ideal: 150)
                TableColumn("컴퓨터") { Text($0.machine) }.width(min: 110, ideal: 150)
                TableColumn("내용") { event in
                    Label(event.text, systemImage: Self.icon(event.kind)).help(event.text)
                }
            }
            .overlay { if manager.events.isEmpty { ContentUnavailableView("아직 기록이 없습니다", systemImage: "clock") } }
            HStack {
                Button("기록 지우기") { manager.clearEvents() }.disabled(manager.events.isEmpty)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 440)
    }
}

private struct WorkerLogSheet: View {
    let worker: ManagedWorker
    @Environment(\.dismiss) private var dismiss
    @State private var name = "server"
    @State private var text = ""
    @State private var problem: String?
    @State private var reload = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(worker.name) 기록").font(.headline)
                Spacer()
                Picker("기록 종류", selection: $name) {
                    Text("번역 서버").tag("server")
                    Text("Qwen 4 엔진").tag("qwen4")
                    Text("GGUF 엔진").tag("gguf")
                    Text("관리 프로그램").tag("agent")
                }
                .labelsHidden().fixedSize()
                Button("새로고침", systemImage: "arrow.clockwise") { reload += 1 }.labelStyle(.iconOnly)
            }
            ScrollView([.vertical, .horizontal]) {
                Text(problem ?? (text.isEmpty ? String(localized: "남은 기록이 없습니다") : text))
                    .font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            .defaultScrollAnchor(.bottomLeading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Text("최근 300줄까지 보여 줍니다").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 500)
        .task(id: "\(name)-\(reload)") {
            do { text = try await WorkerManager.shared.logText(name, of: worker); problem = nil } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}
