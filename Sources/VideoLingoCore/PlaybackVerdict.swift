import Foundation

/// 영상 파일이 실제로 재생되는지 살펴본 결과입니다.
public enum PlaybackVerdict: Codable, Sendable, Equatable {
    public enum Defect: String, Codable, Sendable, CaseIterable {
        /// 0바이트 파일.
        case empty
        /// 영상 정보를 읽을 수 없음(받다 만 파일, 영상이 아닌 파일).
        case unreadable
        /// 정보는 있지만 화면이 한 장도 나오지 않음.
        case noPicture
        /// 앞은 나오지만 뒷부분이 없음.
        case partial

        /// 앞부분이라도 볼 수 있는 영상은 따로 묶습니다.
        public var stillPlaysSome: Bool { self == .partial }
    }

    case plays
    case broken(Defect)
}

public enum PlaybackProbe {
    /// `ffmpeg -copyts -f framemd5`가 알려 준 첫 화면의 시각(초). 화면이 없으면 nil입니다.
    public static func firstFrameTime(framemd5 text: String) -> Double? {
        var base = 1.0
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#tb 0:") {
                let parts = line.dropFirst(6).trimmingCharacters(in: .whitespaces).split(separator: "/").compactMap { Double($0) }
                if parts.count == 2, parts[1] > 0 { base = parts[0] / parts[1] }
            } else if !line.hasPrefix("#") {
                let fields = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard fields.count >= 6, let pts = Double(fields[2]) else { continue }
                return pts * base
            }
        }
        return nil
    }

    /// 뒷부분을 열어 봤을 때 그 근처 화면이 나왔는지. 잘린 파일은 아무것도 안 나오거나 훨씬 앞 화면이 나옵니다.
    public static func reaches(_ target: Double, frame: Double?) -> Bool {
        guard let frame else { return false }
        return frame >= target - max(30, target * 0.1)
    }
}
