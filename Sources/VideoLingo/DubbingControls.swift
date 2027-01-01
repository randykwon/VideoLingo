import AppKit
import SwiftUI
import VideoLingoCore

/// 번역 음성을 만들 곳입니다.
enum DubbingServer: String, CaseIterable, Identifiable {
    case remote, thisMac
    static let key = "dubbingServer"
    var id: String { rawValue }

    static var chosen: DubbingServer {
        DubbingServer(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .remote
    }

    /// 고른 곳에 따라 음성을 맡길 서버입니다. 비어 있으면 이 Mac에서 만듭니다.
    @MainActor static func workers(in selection: WorkerSelection = .all, engine: SpeechEngine = .chosen) -> [SpeechWorker] {
        chosen == .thisMac ? [] : RemoteWorkerPool.shared.speechWorkers(in: selection, engine: engine)
    }

    /// 앱을 막 켜서 서버를 아직 모르면 확인을 기다립니다. 기다리지 않으면 원격을 골라도 이 Mac에서 만들게 됩니다.
    @MainActor static func prepare(engine: SpeechEngine = .chosen) async {
        if chosen == .remote, workers(engine: engine).isEmpty { await RemoteWorkerPool.shared.refreshUnavailable() }
    }

    /// 고른 엔진으로 만들 서버가 없는 까닭입니다. 다른 엔진은 쓸 수 있으면 그것도 알려 줍니다.
    @MainActor static func missing(_ engine: SpeechEngine) -> String {
        let others = SpeechEngine.allCases.filter { $0 != engine && !RemoteWorkerPool.shared.speechWorkers(engine: $0).isEmpty }
        guard let other = others.first else { return String(localized: "음성을 만들 수 있는 서버가 연결되어 있지 않습니다.") }
        return String(localized: "연결된 서버에 \(engine.title)가 없습니다. \(other.title)를 고르거나 워커 관리에서 설치하세요.")
    }
}

extension SpeechEngine {
    static let key = "speechEngine"
    static var chosen: SpeechEngine { UserDefaults.standard.string(forKey: key).flatMap(SpeechEngine.init) ?? .qwen }
}

/// 원격에서 쓸 음성 엔진을 고릅니다.
struct SpeechEnginePicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker("음성 엔진", selection: $model.speechEngine) {
            ForEach(SpeechEngine.allCases) { Text(verbatim: $0.title).tag($0) }
        }
        .help("번역 음성을 만들 모델입니다. 워커 관리에서 컴퓨터마다 설치합니다. 다음 더빙부터 적용됩니다")
    }
}

/// 번역이 끝난 영상에 번역 음성을 입히는 버튼과 만들 곳 선택입니다.
struct DubbingControls: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @AppStorage(DubbingFolder.key) private var folder = ""
    @State private var showVoices = false
    @State private var showRedub = false
    @State private var showCards = false
    @Environment(\.undoManager) private var undoManager
    @State private var draft: SpeakerDraft?

    var body: some View {
        @Bindable var model = model
        let servers = RemoteWorkerPool.shared.speechWorkers(engine: model.speechEngine)
        let remote = model.dubbingServer == .remote, checking = RemoteWorkerPool.shared.isCheckingServers
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let item = model.dubbing {
                    DubbingStopButton(item: item, fills: true)
                } else {
                    Button { model.startDubbing() } label: {
                        Label("더빙", systemImage: "person.wave.2")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!model.canDub || (remote && servers.isEmpty))
                    .help(model.transcript.isEmpty || model.translations.isEmpty
                          ? "번역이 끝난 영상에서 쓸 수 있습니다"
                          : "저장된 번역을 읽는 음성을 입혀 새 MP4를 만듭니다. 원본 영상은 그대로 둡니다")
                }
                Picker("더빙 서버", selection: $model.dubbingServer) {
                    Text("원격").tag(DubbingServer.remote)
                    Text("로컬").tag(DubbingServer.thisMac)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!model.canMutateStorage)
                .help("원격은 음성 합성을 설치한 다른 컴퓨터에서, 로컬은 이 Mac에서 음성을 만듭니다")
                if remote {
                    Picker("목소리", selection: $model.speechVoice) {
                        Section("여성") { ForEach(SpeechVoice.women) { Text($0.title).tag($0) } }
                        Section("남성") { ForEach(SpeechVoice.men) { Text($0.title).tag($0) } }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 110)
                    .disabled(!model.canMutateStorage || servers.isEmpty)
                    .help("실제 사람이 아닌 만들어 낸 목소리입니다")
                }
            }
            .buttonStyle(.bordered)
            if remote { SpeechEnginePicker().controlSize(.small).disabled(!model.canMutateStorage) }
            Group {
                Group {
                    if !remote {
                        Text(model.managedModel(kind: .tts, modelID: "qwen3-tts-0.6b")?.state == .downloaded
                             ? "이 Mac의 기본 목소리로 만듭니다."
                             : "이 Mac의 기본 목소리로 만듭니다. 음성 모델이 없으면 처음 한 번 내려받습니다.")
                    } else if servers.isEmpty, checking {
                        Text("음성을 만들 수 있는 서버를 확인하는 중…")
                    } else if servers.isEmpty {
                        Text(verbatim: DubbingServer.missing(model.speechEngine))
                    } else {
                        Text("\(servers.map(\.name).formatted(.list(type: .and)))에서 만듭니다.")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if remote, servers.isEmpty, !checking {
                    Button("워커 관리…") { openWindow(id: "worker-deploy-center") }
                }
                if !model.speakerLabels.isEmpty {
                    Button(model.dubbingVoices.isEmpty ? "화자별 목소리: 모두 같음" : "화자별 목소리: \(model.dubbingVoices.count)명 지정", systemImage: "person.2.wave.2") {
                        showVoices = true
                    }
                    .disabled(!model.canMutateStorage)
                    .help("화자마다 다른 목소리로 더빙합니다")
                    .popover(isPresented: $showVoices, arrowEdge: .trailing) { SpeakerVoicesView() }
                }
                if !model.speakerLabels.isEmpty {
                    Button("번역에 알려 줄 화자 정보…", systemImage: "person.text.rectangle") { showCards = true }
                        .help("성별과 말투, 역할을 확인하고 고칩니다. 번역할 때 호칭과 말끝을 정하는 데 씁니다")
                        .popover(isPresented: $showCards, arrowEdge: .trailing) { SpeakerCardsView() }
                    Button("화자 맞추기 · 인물 등록…", systemImage: "person.crop.circle.badge.plus") { open(.people) }
                        .disabled(!model.canEditSpeakers)
                        .help(model.canEditSpeakers ? "받아쓰기의 화자를 얼굴과 목소리에 맞춰 확인하고, 더빙 목소리를 고르고, 인물 뱅크에 등록합니다" : "이 영상을 처리하는 중에는 화자를 고칠 수 없습니다")
                }
                Button("원본과 비교해서 목소리 고르기…", systemImage: "person.crop.square.badge.video") { open(.voices) }
                    .disabled(!model.canDub)
                    .help(model.canDub ? "화자의 얼굴을 보고 원본 목소리와 더빙 목소리를 번갈아 들으며 고릅니다" : "번역이 끝난 영상에서 쓸 수 있습니다")
                Menu {
                    Button("원본과 같은 폴더") { folder = "" }
                    Button("폴더 선택…") { DubbingFolder.choose() }
                } label: {
                    Label(folder.isEmpty ? String(localized: "저장: 원본과 같은 폴더")
                          : String(localized: "저장: \(URL(filePath: folder).lastPathComponent)"), systemImage: "folder")
                }
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: false, vertical: true)
                .help(folder.isEmpty ? String(localized: "다 만든 더빙 영상을 저장할 곳입니다. 다음 더빙부터 적용됩니다") : folder)
                if let video = model.dubbedVideoURL {
                    if !model.speakerLabels.isEmpty {
                        Button("일부 화자만 다시 더빙…", systemImage: "person.fill.checkmark") { showRedub = true }
                            .disabled(!model.canDub)
                            .help("고른 화자의 목소리만 다시 만듭니다. 나머지 화자는 만들어 둔 음성을 그대로 씁니다")
                            .popover(isPresented: $showRedub, arrowEdge: .trailing) {
                                RedubSpeakersView(speakers: model.redubSpeakers(), note: "새 더빙 영상을 따로 저장하고, 전에 만든 영상은 그대로 둡니다.",
                                                  problem: remote && servers.isEmpty ? DubbingServer.missing(model.speechEngine) : nil) { model.startRedubbing($0) }
                            }
                    }
                    HStack(spacing: 8) {
                        Button("더빙 영상 보기", systemImage: "play.rectangle") { DubbingCenter.shared.open(video) }
                            .help("만든 더빙 영상을 기본 플레이어로 엽니다")
                        Button("Finder에서 보기", systemImage: "folder") { DubbingCenter.shared.open(video, inFinder: true) }
                            .labelStyle(.iconOnly)
                            .help("더빙 영상 파일을 Finder에서 봅니다")
                        Button("다른 이름으로 저장…", systemImage: "square.and.arrow.down") { model.saveDubbedVideo(video) }
                            .labelStyle(.iconOnly)
                            .help("더빙 영상을 원하는 폴더와 이름으로 저장합니다")
                    }
                }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .sheet(item: $draft) { SpeakerMatchView(draft: $0, count: model.speakerCount) }
        .task(id: model.dubbingServer) {
            if model.dubbingServer == .remote { await RemoteWorkerPool.shared.refreshUnchecked() }
        }
    }

    private func open(_ step: SpeakerDraft.Step) {
        draft = model.speakerSource(undo: undoManager).map { SpeakerDraft($0, step: step) }
    }
}

/// 번역 모드에서 화자마다 목소리를 고릅니다.
private struct SpeakerVoicesView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let speakers = model.speakerLabels, chosen = model.dubbingVoices
        VStack(alignment: .leading, spacing: 12) {
            Toggle("화자마다 다른 목소리", isOn: Binding(
                get: { !chosen.isEmpty || model.voiceMatching != nil },
                set: { if $0 { model.matchDubbingVoices() } else { model.stopMatchingVoices(); model.dubbingVoices = [:] } }))
            if let progress = model.voiceMatching {
                ProgressView(value: progress) { Text("원본 목소리를 듣고 목소리를 정하는 중…").font(.caption).foregroundStyle(.secondary) }
            } else if !chosen.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    ForEach(speakers, id: \.self) { speaker in
                        GridRow {
                            Text(speaker).lineLimit(1).frame(maxWidth: 140, alignment: .leading)
                            HStack(spacing: 6) {
                                VoicePicker(voice: Binding(get: { chosen[speaker] ?? model.speechVoice }, set: { if let voice = $0 { model.dubbingVoices[speaker] = voice } }))
                            }
                        }
                    }
                }
                Button("원본에 맞춰 자동으로 정하기", systemImage: "wand.and.stars") { model.matchDubbingVoices() }
                    .buttonStyle(.borderless)
                    .help("원본 목소리의 높이를 듣고 모든 화자의 목소리를 남녀에 맞게 다시 정합니다. 인물 뱅크에 등록한 사람은 등록한 목소리를 씁니다")
                if !model.mixedSpeakers.isEmpty {
                    Label("\(model.mixedSpeakers.formatted(.list(type: .and)))에는 남녀 목소리가 섞인 것 같습니다. 화자를 다시 나누면 더 정확합니다.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: 260, alignment: .leading)
                }
                Text("다음 더빙부터 적용됩니다.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(minWidth: 260, alignment: .leading)
        .onDisappear { VoicePreview.shared.stop() }
    }
}

/// 번역할 때 알려 줄 화자 정보를 보고 고칩니다. 정하지 않은 것은 알아낸 값을 쓰고, 모르면 알려 주지 않습니다.
struct SpeakerCardsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var heard: [String: SpeakerCard] = [:]
    @State private var isLoading = true
    @State private var confirms = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("번역에 알려 줄 화자 정보").font(.headline)
                Text("자동은 원본 목소리와 말끝으로 알아낸 것입니다. 틀리면 직접 고르세요. 모르는 것은 번역에 쓰지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.speakerLabels.count > 8 { ScrollView { table }.frame(height: 300) } else { table }
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(problem ?? String(localized: "다음 번역부터 적용됩니다."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("번역 다시 하기…") { confirms = true }
                    .disabled(problem != nil || model.translations.isEmpty)
                    .help("받아쓰기는 그대로 두고 이 정보로 번역만 처음부터 다시 합니다")
            }
        }
        .padding(16)
        .frame(width: 480, alignment: .leading)
        .task(id: model.transcript.count) {
            heard = await model.heardCards()
            isLoading = false
        }
        .confirmationDialog("이 영상을 처음부터 다시 번역할까요?", isPresented: $confirms, titleVisibility: .visible) {
            Button("다시 번역", role: .destructive) { model.retranslate(); dismiss() }
            Button("취소", role: .cancel) {}
        } message: {
            Text("\(model.targetLanguages.map { $0.uppercased() }.formatted(.list(type: .and))) 번역을 새로 만들어 바꿉니다. 직접 고친 번역도 바뀌며 되돌릴 수 없습니다. 받아쓰기와 화자는 그대로입니다.")
        }
    }

    private var problem: String? {
        if !model.supportsLLMTranslationControls { return String(localized: "지금 고른 번역 엔진은 화자 정보를 쓰지 않습니다. LLM 번역 모델을 고르면 적용됩니다.") }
        return model.canEditSpeakers ? nil : String(localized: "이 영상의 작업이 끝나면 다시 번역할 수 있습니다.")
    }

    private var table: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                Text("화자"); Text("성별"); Text("말투"); Text("역할이나 관계")
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(model.speakerLabels, id: \.self) { speaker in
                GridRow {
                    Text(verbatim: speaker).lineLimit(1).frame(maxWidth: 110, alignment: .leading)
                    Picker("\(speaker) 성별", selection: value(speaker, \.gender)) {
                        Text(automatic(heard[speaker]?.gender?.title)).tag(SpeakerCard.Gender?.none)
                        Divider()
                        ForEach(SpeakerCard.Gender.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    .frame(width: 104, alignment: .leading)
                    Picker("\(speaker) 말투", selection: value(speaker, \.level)) {
                        Text(automatic(heard[speaker]?.level?.title)).tag(SpeakerCard.Level?.none)
                        Divider()
                        ForEach(SpeakerCard.Level.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    .frame(width: 112, alignment: .leading)
                    TextField("\(speaker) 역할이나 관계", text: Binding(
                        get: { model.speakerCards[speaker]?.note ?? "" },
                        set: { value(speaker, \.note).wrappedValue = $0.isEmpty ? nil : String($0.prefix(SpeakerCard.maximumNote)) }),
                        prompt: Text("예: 팀장"))
                        .textFieldStyle(.roundedBorder)
                }
                .labelsHidden()
            }
        }
    }

    private func automatic(_ found: String?) -> String {
        if let found { return String(localized: "자동: \(found)") }
        return isLoading ? String(localized: "자동") : String(localized: "자동: 모름")
    }

    private func value<Value>(_ speaker: String, _ path: WritableKeyPath<SpeakerCard, Value?>) -> Binding<Value?> {
        Binding(get: { model.speakerCards[speaker]?[keyPath: path] }, set: { model.speakerCards[speaker, default: .init()][keyPath: path] = $0 })
    }
}

extension SpeakerCard.Gender {
    var title: String { self == .female ? String(localized: "여성") : String(localized: "남성") }
}

extension SpeakerCard.Level {
    var title: String { self == .polite ? String(localized: "존댓말") : String(localized: "반말") }
}
