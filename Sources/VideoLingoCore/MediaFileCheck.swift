import AVFoundation
import Foundation

/// 번역을 시작하기 전에 파일이 온전한지 봅니다.
/// 덜 받은 파일은 크기만 맞고 받지 못한 부분이 0으로 차 있습니다(실측).
public enum MediaFileCheck {
    public enum Result: Equatable, Sendable {
        case ready
        /// 열리기는 하지만 일부가 비어 있습니다.
        case incomplete(emptyPercent: Int)
        /// 다시 해도 같은 이유로 실패합니다.
        case unusable(String)
    }

    /// 파일이 바뀌었는지 비교하는 값입니다. 파일이 없으면 nil입니다.
    public static func signature(of url: URL) -> String? {
        guard let info = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = info[.size] as? Int64, let date = info[.modificationDate] as? Date else { return nil }
        return "\(size)-\(date.timeIntervalSince1970)"
    }

    /// 고르게 떨어진 100곳을 읽어 0으로만 찬 곳의 비율을 셉니다.
    public static func emptyPercent(of url: URL) -> Int {
        guard let file = try? FileHandle(forReadingFrom: url), let size = try? file.seekToEnd() else { return 0 }
        defer { try? file.close() }
        let block: UInt64 = 65_536
        guard size > block * 100 else { return 0 }
        return (0..<100).count { index in
            guard (try? file.seek(toOffset: (size - block) / 99 * UInt64(index))) != nil,
                  let data = try? file.read(upToCount: Int(block)), !data.isEmpty else { return false }
            return data.allSatisfy { $0 == 0 }
        }
    }

    public static func check(_ url: URL) async throws -> Result {
        // 디스크가 빠진 경우일 수 있어 판정하지 않고 뒤 단계의 오류에 맡깁니다.
        guard signature(of: url) != nil else { return .ready }
        let empty = await Task.detached { emptyPercent(of: url) }.value
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 else {
            try Task.checkCancellation()
            return .unusable(empty > 0
                ? "다운로드가 덜 된 파일입니다(약 \(empty)%가 비어 있음). 영상을 다시 받아 주세요."
                : "영상을 열 수 없습니다. 파일이 손상되었거나 지원하지 않는 형식입니다.")
        }
        if ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty, try await !AudioRescue.hasAudio(url) {
            return .unusable(empty > 0
                ? "소리를 찾을 수 없습니다. 다운로드가 덜 된 파일입니다(약 \(empty)%가 비어 있음). 영상을 다시 받아 주세요."
                : "소리가 없는 영상이라 번역할 수 없습니다.")
        }
        return empty > 0 ? .incomplete(emptyPercent: empty) : .ready
    }
}
