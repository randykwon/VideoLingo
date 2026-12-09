import Foundation

// MARK: - 영상 포맷 변환 설정 모델

/// 출력 컨테이너(포맷) 종류입니다.
public enum VideoFormatContainer: String, Codable, Sendable, CaseIterable, Identifiable {
    case mp4
    case mov
    case mkv
    case webm
    case gif
    case m4a
    case mp3
    case wav

    public var id: String { rawValue }
    public var fileExtension: String { rawValue }

    public var title: String {
        switch self {
        case .mp4: "MP4 (범용 표준)"
        case .mov: "MOV (Apple QuickTime)"
        case .mkv: "MKV (무손실·멀티트랙)"
        case .webm: "WebM (웹 최적화)"
        case .gif: "GIF (움직이는 이미지)"
        case .m4a: "M4A (오디오 추출)"
        case .mp3: "MP3 (오디오 추출)"
        case .wav: "WAV (무손실 오디오)"
        }
    }

    public var isAudioOnly: Bool {
        switch self {
        case .m4a, .mp3, .wav: true
        default: false
        }
    }

    public var isGIF: Bool { self == .gif }

    public var supportedCodecs: [VideoFormatCodec] {
        switch self {
        case .mp4: [.streamCopy, .h264VideoToolbox, .hevcVideoToolbox]
        case .mov: [.streamCopy, .h264VideoToolbox, .hevcVideoToolbox, .proRes422]
        case .mkv: [.streamCopy, .h264VideoToolbox, .hevcVideoToolbox, .vp9]
        case .webm: [.vp9]
        case .gif: [.gifPalette]
        case .m4a, .mp3, .wav: []
        }
    }

    public var defaultCodec: VideoFormatCodec {
        switch self {
        case .mp4: .h264VideoToolbox
        case .mov: .hevcVideoToolbox
        case .mkv: .streamCopy
        case .webm: .vp9
        case .gif: .gifPalette
        case .m4a, .mp3, .wav: .streamCopy
        }
    }
}

/// 비디오 인코딩 코덱 옵션입니다.
public enum VideoFormatCodec: String, Codable, Sendable, CaseIterable, Identifiable {
    case streamCopy
    case h264VideoToolbox
    case hevcVideoToolbox
    case proRes422
    case vp9
    case gifPalette

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .streamCopy: "무손실 리먹스 (재인코딩 없음 · 초고속)"
        case .h264VideoToolbox: "H.264 (Apple VideoToolbox · 최고 호환)"
        case .hevcVideoToolbox: "HEVC / H.265 (VideoToolbox hvc1 · 고화질·절약)"
        case .proRes422: "Apple ProRes 422 (편집 마스터)"
        case .vp9: "VP9 (웹·브라우저 표준)"
        case .gifPalette: "고화질 팔레트 GIF"
        }
    }

    public var supportsVideoFilters: Bool {
        self != .streamCopy
    }
}

/// 변환 화질 프리셋입니다.
public enum VideoConversionQuality: String, Codable, Sendable, CaseIterable, Identifiable {
    case maximum
    case high
    case balanced
    case compact

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .maximum: "최고 화질 (원본급)"
        case .high: "고화질 (추천)"
        case .balanced: "균형 (웹 공유)"
        case .compact: "경량 (저용량)"
        }
    }

    /// Apple VideoToolbox VBR 품질 값 (0~100).
    public var videoToolboxQ: Int {
        switch self {
        case .maximum: 88
        case .high: 76
        case .balanced: 65
        case .compact: 54
        }
    }

    /// VP9 CRF 값 (낮을수록 고화질).
    public var vp9CRF: Int {
        switch self {
        case .maximum: 22
        case .high: 28
        case .balanced: 33
        case .compact: 38
        }
    }
}

/// 출력 해상도 옵션입니다.
public enum VideoConversionResolution: String, Codable, Sendable, CaseIterable, Identifiable {
    case original
    case p2160
    case p1080
    case p720
    case p480

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .original: "원본 해상도 유지"
        case .p2160: "4K (2160p)"
        case .p1080: "Full HD (1080p)"
        case .p720: "HD (720p)"
        case .p480: "SD (480p · GIF/경량)"
        }
    }

    public var maxHeight: Int? {
        switch self {
        case .original: nil
        case .p2160: 2160
        case .p1080: 1080
        case .p720: 720
        case .p480: 480
        }
    }
}

/// 출력 프레임레이트 옵션입니다.
public enum VideoConversionFrameRate: String, Codable, Sendable, CaseIterable, Identifiable {
    case original
    case fps60
    case fps30
    case fps24
    case fps12

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .original: "원본 FPS 유지"
        case .fps60: "60 fps"
        case .fps30: "30 fps"
        case .fps24: "24 fps (시네마)"
        case .fps12: "12 fps (GIF 추천)"
        }
    }

    public var numericValue: Int? {
        switch self {
        case .original: nil
        case .fps60: 60
        case .fps30: 30
        case .fps24: 24
        case .fps12: 12
        }
    }
}

/// 오디오 처리 옵션입니다.
public enum VideoConversionAudioMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case autoCopy
    case aac256
    case aac192
    case mp3_320
    case mute

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .autoCopy: "자동 / 원본 복사 우선"
        case .aac256: "AAC 256 kbps (고음질)"
        case .aac192: "AAC 192 kbps (표준)"
        case .mp3_320: "MP3 320 kbps"
        case .mute: "오디오 제거 (무음)"
        }
    }
}

/// 영상 포맷 변환 전체 옵션입니다.
public struct VideoFormatConversionOptions: Codable, Sendable, Equatable {
    public var container: VideoFormatContainer
    public var codec: VideoFormatCodec
    public var quality: VideoConversionQuality
    public var resolution: VideoConversionResolution
    public var frameRate: VideoConversionFrameRate
    public var audioMode: VideoConversionAudioMode
    /// HEVC(`hev1`) 소스를 MP4/MOV로 무손실 리먹스할 때 Apple QuickTime/AVPlayer 네이티브 태그(`hvc1`)로 자동 보정합니다.
    public var fixAppleHEVCTag: Bool

    public init(
        container: VideoFormatContainer = .mp4,
        codec: VideoFormatCodec = .h264VideoToolbox,
        quality: VideoConversionQuality = .high,
        resolution: VideoConversionResolution = .original,
        frameRate: VideoConversionFrameRate = .original,
        audioMode: VideoConversionAudioMode = .autoCopy,
        fixAppleHEVCTag: Bool = true
    ) {
        self.container = container
        self.codec = codec
        self.quality = quality
        self.resolution = resolution
        self.frameRate = frameRate
        self.audioMode = audioMode
        self.fixAppleHEVCTag = fixAppleHEVCTag
    }

    /// 컨테이너 변경 시 호환되지 않는 코덱을 자동으로 안전한 기본 코덱으로 교정합니다.
    public mutating func normalizeForContainer() {
        guard !container.isAudioOnly else { return }
        if !container.supportedCodecs.contains(codec) {
            codec = container.defaultCodec
        }
        if container == .gif {
            if resolution == .original { resolution = .p480 }
            if frameRate == .original { frameRate = .fps12 }
        }
    }
}

/// 원클릭 빠른 변환 프리셋입니다.
public enum VideoFormatQuickPreset: String, CaseIterable, Identifiable, Sendable {
    case appleLosslessRemux
    case universalMP4
    case highQualityHEVC
    case proResMOV
    case webShareWebM
    case extractM4A
    case animatedGIF

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .appleLosslessRemux: "Apple 무손실 리먹스"
        case .universalMP4: "범용 MP4 (H.264)"
        case .highQualityHEVC: "고화질 HEVC"
        case .proResMOV: "편집용 ProRes"
        case .webShareWebM: "웹 공유 WebM"
        case .extractM4A: "오디오 추출 (M4A)"
        case .animatedGIF: "고화질 GIF"
        }
    }

    public var subtitle: String {
        switch self {
        case .appleLosslessRemux: "MKV/hev1 → MP4(hvc1) 초고속 무손실"
        case .universalMP4: "어디서나 재생 · 1080p · VideoToolbox"
        case .highQualityHEVC: "원본급 화질 + 절반 용량 · Apple 호환"
        case .proResMOV: "Final Cut · Premiere 편집 마스터"
        case .webShareWebM: "VP9 + Opus 브라우저 경량 배포"
        case .extractM4A: "영상에서 AAC 256k 오디오만 추출"
        case .animatedGIF: "480p · 12fps 팔레트 최적화"
        }
    }

    public var symbol: String {
        switch self {
        case .appleLosslessRemux: "bolt.fill"
        case .universalMP4: "film"
        case .highQualityHEVC: "sparkles.tv"
        case .proResMOV: "movieclapper"
        case .webShareWebM: "globe"
        case .extractM4A: "waveform"
        case .animatedGIF: "photo.stack"
        }
    }

    public var options: VideoFormatConversionOptions {
        switch self {
        case .appleLosslessRemux:
            VideoFormatConversionOptions(container: .mp4, codec: .streamCopy, quality: .high, resolution: .original, frameRate: .original, audioMode: .autoCopy, fixAppleHEVCTag: true)
        case .universalMP4:
            VideoFormatConversionOptions(container: .mp4, codec: .h264VideoToolbox, quality: .high, resolution: .p1080, frameRate: .original, audioMode: .aac192)
        case .highQualityHEVC:
            VideoFormatConversionOptions(container: .mp4, codec: .hevcVideoToolbox, quality: .maximum, resolution: .original, frameRate: .original, audioMode: .aac256)
        case .proResMOV:
            VideoFormatConversionOptions(container: .mov, codec: .proRes422, quality: .maximum, resolution: .original, frameRate: .original, audioMode: .autoCopy)
        case .webShareWebM:
            VideoFormatConversionOptions(container: .webm, codec: .vp9, quality: .balanced, resolution: .p1080, frameRate: .original, audioMode: .autoCopy)
        case .extractM4A:
            VideoFormatConversionOptions(container: .m4a, codec: .streamCopy, quality: .high, resolution: .original, frameRate: .original, audioMode: .aac256)
        case .animatedGIF:
            VideoFormatConversionOptions(container: .gif, codec: .gifPalette, quality: .high, resolution: .p480, frameRate: .fps12, audioMode: .mute)
        }
    }
}

// MARK: - 결정론적 FFmpeg 인자 빌더 & 진행률 파서

public enum VideoFormatCommandBuilder {
    /// 입력 파일·변환 옵션·출력 경로로부터 안전한 FFmpeg 명령 인자 배열을 생성합니다.
    public static func buildArguments(
        inputPath: String,
        outputPath: String,
        options rawOptions: VideoFormatConversionOptions,
        sourceVideoCodec: String? = nil,
        sourceAudioCodec: String? = nil
    ) -> [String] {
        var options = rawOptions
        options.normalizeForContainer()

        var args: [String] = [
            "-y",
            "-hide_banner",
            "-loglevel", "error",
            "-progress", "pipe:1",
            "-nostats",
            "-i", inputPath
        ]

        // 1) 오디오 전용 추출
        if options.container.isAudioOnly {
            args += ["-vn", "-map", "0:a:0"]
            switch options.container {
            case .m4a:
                args += ["-c:a", "aac_at", "-b:a", "256k", "-movflags", "+faststart"]
            case .mp3:
                args += ["-c:a", "libmp3lame", "-b:a", "320k"]
            case .wav:
                args += ["-c:a", "pcm_s16le", "-ar", "48000"]
            default:
                break
            }
            args.append(outputPath)
            return args
        }

        // 2) GIF 변환 (단일 패스 팔레트 최적화)
        if options.container.isGIF {
            let fps = options.frameRate.numericValue ?? 12
            let height = options.resolution.maxHeight ?? 480
            let vf = "fps=\(fps),scale=-2:'min(ih,\(height))':flags=lanczos,split[s0][s1];[s0]palettegen=stats_mode=diff[p];[s1][p]paletteuse=dither=bayer:bayer_scale=5"
            args += ["-map", "0:v:0", "-an", "-vf", vf, outputPath]
            return args
        }

        // 3) 비디오 + 오디오 변환
        args += ["-map", "0:v:0"]
        if options.audioMode != .mute {
            args += ["-map", "0:a:0?"]
        }

        let normalizedSourceVideo = (sourceVideoCodec ?? "").lowercased()
        let normalizedSourceAudio = (sourceAudioCodec ?? "").lowercased()

        if options.codec == .streamCopy {
            args += ["-c:v", "copy"]
            if options.fixAppleHEVCTag,
               (options.container == .mp4 || options.container == .mov),
               (normalizedSourceVideo == "hevc" || normalizedSourceVideo == "h265") {
                args += ["-tag:v", "hvc1"]
            }
        } else {
            var filters: [String] = []
            if let maxH = options.resolution.maxHeight {
                filters.append("scale=-2:'min(ih,\(maxH))'")
            }
            if let fps = options.frameRate.numericValue {
                filters.append("fps=\(fps)")
            }
            if !filters.isEmpty {
                args += ["-vf", filters.joined(separator: ",")]
            }

            switch options.codec {
            case .h264VideoToolbox:
                args += [
                    "-c:v", "h264_videotoolbox",
                    "-q:v", String(options.quality.videoToolboxQ),
                    "-profile:v", "high",
                    "-pix_fmt", "yuv420p"
                ]
            case .hevcVideoToolbox:
                args += [
                    "-c:v", "hevc_videotoolbox",
                    "-q:v", String(options.quality.videoToolboxQ),
                    "-tag:v", "hvc1"
                ]
            case .proRes422:
                args += [
                    "-c:v", "prores_ks",
                    "-profile:v", "2",
                    "-pix_fmt", "yuv422p10le"
                ]
            case .vp9:
                args += [
                    "-c:v", "libvpx-vp9",
                    "-crf", String(options.quality.vp9CRF),
                    "-b:v", "0",
                    "-row-mt", "1",
                    "-deadline", "good"
                ]
            case .streamCopy, .gifPalette:
                break
            }
        }

        // 오디오 코덱 선택 (컨테이너 호환성 자동 보장)
        switch options.audioMode {
        case .mute:
            args += ["-an"]
        case .autoCopy:
            if options.container == .webm {
                args += ["-c:a", "libopus", "-b:a", "160k"]
            } else if options.container == .mp4 || options.container == .mov {
                let mp4SafeAudio = ["aac", "mp3", "alac", "ac3", "eac3"]
                if !normalizedSourceAudio.isEmpty && !mp4SafeAudio.contains(normalizedSourceAudio) {
                    args += ["-c:a", "aac_at", "-b:a", "256k"]
                } else {
                    args += ["-c:a", "copy"]
                }
            } else {
                args += ["-c:a", "copy"]
            }
        case .aac256:
            args += options.container == .webm ? ["-c:a", "libopus", "-b:a", "192k"] : ["-c:a", "aac_at", "-b:a", "256k"]
        case .aac192:
            args += options.container == .webm ? ["-c:a", "libopus", "-b:a", "128k"] : ["-c:a", "aac_at", "-b:a", "192k"]
        case .mp3_320:
            args += options.container == .webm ? ["-c:a", "libopus", "-b:a", "192k"] : ["-c:a", "libmp3lame", "-b:a", "320k"]
        }

        if options.container == .mp4 || options.container == .mov {
            args += ["-movflags", "+faststart"]
        }

        args.append(outputPath)
        return args
    }

    /// 입력 파일과 옵션으로 기본 출력 파일 URL(중복 방지)을 제안합니다.
    public static func suggestedOutputURL(for inputURL: URL, options: VideoFormatConversionOptions) -> URL {
        let dir = inputURL.deletingLastPathComponent()
        let stem = inputURL.deletingPathExtension().lastPathComponent
        let ext = options.container.fileExtension
        let suffix = options.codec == .streamCopy && !options.container.isAudioOnly ? "-remux" : "-converted"
        let baseName = inputURL.pathExtension.lowercased() == ext ? "\(stem)\(suffix)" : stem
        return dir.appending(path: "\(baseName).\(ext)")
    }
}

/// FFmpeg `-progress pipe:1` 스트림에서 진행률과 변환 속도를 추출합니다.
public struct VideoFormatProgressSnapshot: Sendable, Equatable {
    public var fraction: Double
    public var encodedSeconds: TimeInterval
    public var speedMultiplier: Double?
    public var isFinished: Bool

    public init(fraction: Double, encodedSeconds: TimeInterval, speedMultiplier: Double?, isFinished: Bool) {
        self.fraction = min(1, max(0, fraction))
        self.encodedSeconds = max(0, encodedSeconds)
        self.speedMultiplier = speedMultiplier
        self.isFinished = isFinished
    }
}

public enum VideoFormatProgressParser {
    /// FFmpeg `-progress pipe:1` 키-값 라인들에서 최신 진행 상태를 파싱합니다.
    public static func parse(lines: String, totalDuration: TimeInterval) -> VideoFormatProgressSnapshot? {
        var encodedSec: TimeInterval?
        var speed: Double?
        var finished = false

        for raw in lines.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst("out_time_us=".count)), us >= 0 {
                encodedSec = us / 1_000_000.0
            } else if line.hasPrefix("out_time_ms="), let us = Double(line.dropFirst("out_time_ms=".count)), us >= 0 {
                // FFmpeg out_time_ms는 실제로 마이크로초 단위로 출력됩니다.
                encodedSec = us / 1_000_000.0
            } else if line.hasPrefix("speed=") {
                let rawSpeed = line.dropFirst("speed=".count)
                    .trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: "x", with: "")
                if let v = Double(rawSpeed), v.isFinite, v > 0 {
                    speed = v
                }
            } else if line == "progress=end" {
                finished = true
            }
        }

        guard finished || encodedSec != nil else { return nil }
        let sec = encodedSec ?? (finished ? totalDuration : 0)
        let fraction: Double = {
            if finished { return 1.0 }
            guard totalDuration > 0.1 else { return 0 }
            return min(0.99, max(0, sec / totalDuration))
        }()
        return VideoFormatProgressSnapshot(
            fraction: fraction,
            encodedSeconds: sec,
            speedMultiplier: speed,
            isFinished: finished
        )
    }
}
