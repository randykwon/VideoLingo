import CryptoKit
import SwiftUI
import VideoLingoCore

/// Cohere 음성 인식 모델을 받고 지웁니다. 가중치는 해시까지 맞아야 설치된 것으로 칩니다.
@MainActor @Observable
final class CohereSTTInstaller {
    static let shared = CohereSTTInstaller()
    enum State: Equatable { case missing, downloading(Double), checking, installed, failed(String) }
    private(set) var state: State = .missing
    private var task: Task<Void, Never>?
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private var lookAgain = false
    /// 마지막으로 확인한 결과입니다. 아직 확인하지 않았으면 nil입니다. 화면은 이 값만 봅니다.
    /// 모델이 외장 드라이브에 있으면 파일을 묻는 것만으로 몇 초씩 걸려, 그리는 중에 물으면 앱 전체가 멈춥니다.
    private(set) var isInstalled: Bool?
    /// 확인한 판만 받습니다. 저장소가 나중에 바뀌어도 다른 파일을 받지 않습니다.
    private static let revision = "0ef2ae7242ca9a8e4acb9fe9ffaf57afe0de3019"
    private static let weightsSHA256 = "eb0b5e02ea513e6bb7f20fa0c08df49cf7efdf11bcb0765d5e06059e7020f228"

    var folder: URL? { (try? AppPaths().models).map(CohereSTTModel.folder(models:)) }
    var isBusy: Bool { task != nil }

    private init() {
        // 드라이브를 꽂거나 빼면 다시 확인합니다.
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in CohereSTTInstaller.shared.refresh() }
            }
        }
        refresh()
    }

    /// 파일은 뒤에서 확인하고 결과만 화면에 알립니다.
    func refresh() {
        guard looking == nil else { lookAgain = true; return }
        looking = Task {
            let folder = folder
            let found = await Task.detached(priority: .utility) { folder.map(CohereSTTModel.isInstalled(at:)) == true }.value
            looking = nil
            if lookAgain { lookAgain = false; refresh(); return }
            if isInstalled != found { isInstalled = found }
            guard task == nil else { return }
            let new: State = if found { .installed } else if case .failed = state { state } else { .missing }
            if state != new { state = new }
        }
    }

    func cancel() { task?.cancel() }

    func download() {
        guard task == nil, let folder else { return }
        state = .downloading(0)
        task = Task {
            do {
                try await fetch(to: folder)
                isInstalled = true
                state = .installed
            } catch {
                state = Task.isCancelled || error is CancellationError ? .missing : .failed(error.localizedDescription)
            }
            task = nil
            refresh()
        }
    }

    private func fetch(to folder: URL) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let free = try folder.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? .max
        guard Int64(free) > CohereSTTModel.weightsBytes + 500_000_000 else {
            throw VideoLingoError.modelUnavailable("모델 폴더에 빈 공간이 모자랍니다. 약 3.1GB가 필요합니다.")
        }
        for name in CohereSTTModel.files {
            try Task.checkCancellation()
            let target = folder.appending(path: name), weights = name == CohereSTTModel.weightsFile
            if weights ? CohereSTTModel.weightsAreComplete(at: folder) : FileManager.default.fileExists(atPath: target.path) { continue }
            let url = URL(string: "https://huggingface.co/\(CohereSTTModel.repository)/resolve/\(Self.revision)/\(name)")!
            let progress = weights ? DownloadProgress { [weak self] value in
                Task { @MainActor in if self?.task != nil, case .downloading = self?.state { self?.state = .downloading(value) } }
            } : nil
            let (file, response) = try await URLSession.shared.download(from: url, delegate: progress)
            defer { try? FileManager.default.removeItem(at: file) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw VideoLingoError.modelUnavailable("모델 파일(\(name))을 받지 못했습니다. 인터넷 연결을 확인하고 다시 시도해 주세요.")
            }
            if weights {
                state = .checking
                guard try await Self.sha256(file) == Self.weightsSHA256 else {
                    throw VideoLingoError.modelUnavailable("받은 모델이 원본과 다릅니다. 다시 받아 주세요.")
                }
            }
            try? FileManager.default.removeItem(at: target)
            // 다른 드라이브로 옮기는 동안 끊겨도 덜 옮긴 파일이 남지 않게 임시 이름으로 옮긴 뒤 바꿉니다.
            let part = folder.appending(path: name + ".part")
            try? FileManager.default.removeItem(at: part)
            try await Task.detached { try FileManager.default.moveItem(at: file, to: part) }.value
            try FileManager.default.moveItem(at: part, to: target)
        }
    }

    @concurrent private static func sha256(_ file: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 8 << 20), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private final class DownloadProgress: NSObject, URLSessionTaskDelegate, Sendable {
    private let report: @Sendable (Double) -> Void
    private let observation = LockedObservation()
    init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let report = report
        observation.set(task.progress.observe(\.fractionCompleted) { progress, _ in report(progress.fractionCompleted) })
    }
}

private final class LockedObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var value: NSKeyValueObservation?
    func set(_ new: NSKeyValueObservation) { lock.withLock { value = new } }
}

/// 설정과 모델 관리에서 함께 쓰는 Cohere 모델 상태입니다.
struct CohereSTTStatusView: View {
    private let installer = CohereSTTInstaller.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(CohereSTTModel.displayName)
                    Text("약 2.6GB · Apache 2.0 · 낱말 시각 지원").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                switch installer.state {
                case .installed:
                    Label("설치됨", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .downloading(let value):
                    ProgressView(value: value).frame(width: 120)
                    Text("\(Int(value * 100))%").monospacedDigit().foregroundStyle(.secondary)
                    Button("취소") { installer.cancel() }
                case .checking:
                    ProgressView().controlSize(.small)
                    Text("파일 확인 중").foregroundStyle(.secondary)
                case .missing, .failed:
                    Button("받기", systemImage: "arrow.down.circle") { installer.download() }
                        .help("Hugging Face에서 모델을 받아 모델 폴더에 둡니다.")
                }
            }
            if case .failed(let message) = installer.state {
                Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            Text("이 Mac 안에서 받아쓰고, 화자는 SpeakerKit으로 구분합니다. 한국어·영어·일본어·중국어·독일어·프랑스어·스페인어·이탈리아어·포르투갈어·네덜란드어·폴란드어·그리스어·베트남어·아랍어를 지원합니다. 모델이 느린 외장 드라이브에 있으면 작업을 시작할 때 모델을 여는 데 1~2분 걸릴 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task { installer.refresh() }
    }
}
