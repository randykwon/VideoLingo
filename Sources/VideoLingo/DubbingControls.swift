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
    @MainActor static func workers(in selection: WorkerSelection = .all) -> [SpeechWorker] {
        chosen == .thisMac ? [] : RemoteWorkerPool.shared.speechWorkers(in: selection)
    }

    /// 앱을 막 켜서 서버를 아직 모르면 확인을 기다립니다. 기다리지 않으면 원격을 골라도 이 Mac에서 만들게 됩니다.
    @MainActor static func prepare() async {
        if chosen == .remote, workers().isEmpty { await RemoteWorkerPool.shared.refreshUnavailable() }
    }
}

/// 번역이 끝난 영상에 번역 음성을 입히는 버튼과 만들 곳 선택입니다.
struct DubbingControls: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        let servers = RemoteWorkerPool.shared.speechWorkers()
        let remote = model.dubbingServer == .remote, checking = RemoteWorkerPool.shared.isCheckingServers
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if model.isDubbing {
                    DubbingStopButton(fills: true)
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
                        Text("여성").tag(SpeechVoice.woman)
                        Text("남성").tag(SpeechVoice.man)
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!model.canMutateStorage || servers.isEmpty)
                    .help("실제 사람이 아닌 만들어 낸 목소리입니다")
                }
            }
            .buttonStyle(.bordered)
            Group {
                Group {
                    if !remote {
                        Text(model.managedModel(kind: .tts, modelID: "qwen3-tts-0.6b")?.state == .downloaded
                             ? "이 Mac의 기본 목소리로 만듭니다."
                             : "이 Mac의 기본 목소리로 만듭니다. 음성 모델이 없으면 처음 한 번 내려받습니다.")
                    } else if servers.isEmpty, checking {
                        Text("음성을 만들 수 있는 서버를 확인하는 중…")
                    } else if servers.isEmpty {
                        Text("음성을 만들 수 있는 서버가 연결되어 있지 않습니다.")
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
                if let video = model.dubbedVideoURL {
                    HStack(spacing: 8) {
                        Button("더빙 영상 보기", systemImage: "play.rectangle") { NSWorkspace.shared.open(video) }
                            .help("만든 더빙 영상을 기본 플레이어로 엽니다")
                        Button("Finder에서 보기", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([video]) }
                            .labelStyle(.iconOnly)
                            .help("더빙 영상 파일을 Finder에서 봅니다")
                    }
                }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .task(id: model.dubbingServer) {
            if model.dubbingServer == .remote { await RemoteWorkerPool.shared.refreshUnchecked() }
        }
    }
}

struct DubbingStopButton: View {
    @Environment(AppModel.self) private var model
    var fills = false

    var body: some View {
        Button(role: .destructive) { model.cancel() } label: {
            Label(model.isStoppingDubbing ? "중단하는 중…" : "더빙 중단", systemImage: "stop.fill")
                .frame(maxWidth: fills ? .infinity : nil)
        }
        .disabled(model.isStoppingDubbing)
        .help("지금까지 만든 음성은 남겨 두고 멈춥니다. 번역과 전에 만든 더빙 영상은 그대로입니다")
    }
}

/// 더빙하는 동안 창 아래에 나오는 진행 막대입니다. 감상·번역·편집 어느 모드에서나 보입니다.
struct DubbingStatusBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isDubbing, let snapshot = model.snapshot {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 12) {
                    Label("더빙", systemImage: "person.wave.2")
                        .font(.callout.weight(.semibold))
                        .fixedSize()
                    Text(snapshot.message)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    ProgressView(value: min(1, max(0, snapshot.progress)))
                        .frame(minWidth: 80, maxWidth: .infinity)
                        .accessibilityLabel("더빙 진행률")
                    Text(snapshot.progress, format: .percent.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    DubbingStopButton()
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .background(.bar)
        }
    }
}
