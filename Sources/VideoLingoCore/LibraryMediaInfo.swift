import Foundation

/// 파일 목록에 보여주는 영상 기본정보. 크기·수정일이 달라지면 다시 읽습니다.
public struct LibraryMediaInfo: Codable, Sendable, Equatable {
    public var duration: TimeInterval?
    public var width: Int?
    public var height: Int?
    public var codec: String?

    public init(duration: TimeInterval? = nil, width: Int? = nil, height: Int? = nil, codec: String? = nil) {
        self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.width = width
        self.height = height
        self.codec = codec
    }

    public static let ffprobeArguments = [
        "-v", "error", "-show_entries",
        "format=duration:stream=codec_type,codec_name,width,height,duration:stream_disposition=attached_pic", "-of", "json"
    ]

    /// `ffprobeArguments`로 얻은 JSON을 읽습니다. 영상·길이 정보가 전혀 없으면 nil입니다.
    public init?(ffprobeJSON data: Data) {
        struct Output: Decodable {
            struct Format: Decodable { let duration: String? }
            struct Stream: Decodable {
                let codec_type: String?, codec_name: String?, width: Int?, height: Int?, duration: String?
                let disposition: [String: Int]?
            }
            let format: Format?, streams: [Stream]?
        }
        guard let output = try? JSONDecoder().decode(Output.self, from: data) else { return nil }
        // 표지 그림도 video 스트림으로 나오므로 제외합니다.
        let video = output.streams?.first { $0.codec_type == "video" && $0.disposition?["attached_pic"] != 1 }
        self.init(duration: (output.format?.duration ?? video?.duration).flatMap(Double.init),
                  width: video?.width, height: video?.height, codec: video?.codec_name)
        if duration == nil && video == nil { return nil }
    }

    /// "4:05", "1:02:03"
    public var durationText: String? {
        guard let duration else { return nil }
        let total = max(1, Int(duration.rounded()))
        let (hours, minutes, seconds) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds) : String(format: "%d:%02d", minutes, seconds)
    }

    public var resolutionText: String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return "\(width)×\(height)"
    }

    public var codecText: String? {
        guard let codec, !codec.isEmpty else { return nil }
        return switch codec.lowercased() {
        case "h264", "avc1": "H.264"
        case "hevc", "hvc1", "hev1": "HEVC"
        case "mpeg4": "MPEG-4"
        case "mpeg2video": "MPEG-2"
        default: codec.uppercased()
        }
    }

    /// 확장자로 보여주는 파일 포맷("MP4").
    public static func formatText(path: String) -> String? {
        let name = (path as NSString).pathExtension
        return name.isEmpty ? nil : name.uppercased()
    }
}

/// 파일 목록에 보여주는 STT·번역 여부. 저장된 결과가 있는지만 보며, 일부 구간만 끝난 결과도 포함합니다.
public enum LibraryResultStatus: Sendable, Equatable {
    case none, transcribed, translated

    public init(_ summary: MediaSidecarSummary) {
        self = summary.translationFileCount > 0 ? .translated : summary.hasTranscript ? .transcribed : .none
    }
}
