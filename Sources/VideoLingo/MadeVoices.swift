import CryptoKit
import Foundation
import VideoLingoCore

/// 워커가 만든 더빙 목소리의 견본을 받아 둡니다. 받은 목소리만 고를 수 있고, 미리 듣기와 높이 비교에도 이 견본을 씁니다.
@MainActor @Observable
final class MadeVoices {
    static let shared = MadeVoices()

    /// 받아 둔 목소리입니다.
    private(set) var ready: [SpeechVoice] = []
    /// 받아 둔 견본의 지문입니다. 컴퓨터마다 따로 만든 목소리는 조금 달라, 같은 견본을 가진 워커끼리만 섞어 씁니다.
    private var ids: [SpeechVoice: String] = [:]
    @ObservationIgnored private var loading = false

    private init() {
        for voice in SpeechVoice.made {
            if let file = Self.file(voice), let data = try? Data(contentsOf: file) { ids[voice] = Self.id(data) }
        }
        ready = SpeechVoice.made.filter { ids[$0] != nil }
    }

    nonisolated static func file(_ voice: SpeechVoice) -> URL? {
        (try? AppPaths())?.root.appending(path: "DubbingVoices", directoryHint: .isDirectory).appending(path: "\(voice.rawValue).wav")
    }

    /// 서버의 sample_id와 같습니다.
    nonisolated static func id(_ data: Data) -> String {
        String(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// 워커가 알려 준 목소리 가운데 받아 둔 견본과 같은 것입니다.
    func usable(_ offered: [String: String]?) -> Set<SpeechVoice> {
        Set((offered ?? [:]).compactMap { name, id in SpeechVoice(rawValue: name).flatMap { ids[$0] == id ? $0 : nil } })
    }

    /// 아직 없는 견본을 받습니다. 가진 견본을 내주는 워커가 하나도 없으면 지금 연결된 워커의 것으로 바꿉니다.
    func update(from workers: [(worker: SpeechWorker, offered: [String: String])]) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        for voice in SpeechVoice.made {
            let offers = workers.filter { $0.offered[voice.rawValue] != nil }
            guard !offers.isEmpty, !offers.contains(where: { $0.offered[voice.rawValue] == ids[voice] }) else { continue }
            for offer in offers {
                guard let (data, response) = try? await URLSession.shared.data(for: offer.worker.sampleRequest(voice)),
                      (response as? HTTPURLResponse)?.statusCode == 200, data.starts(with: Data("RIFF".utf8)),
                      Self.id(data) == offer.offered[voice.rawValue], let file = Self.file(voice) else { continue }
                do {
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: file, options: .atomic)
                } catch { continue }
                ids[voice] = Self.id(data)
                break
            }
        }
        ready = SpeechVoice.made.filter { ids[$0] != nil }
    }
}
