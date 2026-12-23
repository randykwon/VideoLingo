import AVFoundation

/// 소리를 끈 플레이어가 소리 출력 장치를 아예 쓰지 않게 합니다.
///
/// `AVPlayer.isMuted`는 음량만 0으로 할 뿐 영상마다 소리 출력(AudioQueue)을 계속 열어 둡니다.
/// 멀티 뷰처럼 여러 개를 함께 틀면 이 출력들이 서로를 기다리다 메인 스레드까지 멈춘 적이 있습니다(2026-12-23).
/// 그래서 소리를 끈 동안에는 오디오 트랙 자체를 끄고, 다시 켜면 되살립니다.
@MainActor
final class PlayerAudioGate {
    private let player: AVPlayer
    private var tracksObservation: NSKeyValueObservation?

    var isSilent: Bool {
        didSet { if isSilent != oldValue { apply() } }
    }

    init(player: AVPlayer, isSilent: Bool) {
        self.player = player
        self.isSilent = isSilent
    }

    /// 플레이어에 새 항목을 넣은 뒤 부릅니다. 트랙은 나중에 읽히므로 나타날 때마다 맞춥니다.
    func itemChanged() {
        tracksObservation = player.currentItem?.observe(\.tracks, options: [.initial]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.apply() }
        }
    }

    private func apply() {
        for track in player.currentItem?.tracks ?? [] where track.assetTrack?.mediaType == .audio && track.isEnabled == isSilent {
            track.isEnabled = !isSilent
        }
    }
}
