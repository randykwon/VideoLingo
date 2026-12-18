import Foundation

// MARK: - 프레임레이트·SMPTE 타임코드

/// 방송 프레임레이트(유리수)입니다. 29.97은 30000/1001처럼 정확히 표현합니다.
public struct BroadcastFrameRate: Codable, Sendable, Equatable, Hashable {
    public var numerator: Int
    public var denominator: Int

    public init(_ numerator: Int, _ denominator: Int = 1) {
        self.numerator = max(1, numerator)
        self.denominator = max(1, denominator)
    }

    public static let fps2398 = BroadcastFrameRate(24000, 1001)
    public static let fps24 = BroadcastFrameRate(24)
    public static let fps25 = BroadcastFrameRate(25)
    public static let fps2997 = BroadcastFrameRate(30000, 1001)
    public static let fps30 = BroadcastFrameRate(30)
    public static let fps50 = BroadcastFrameRate(50)
    public static let fps5994 = BroadcastFrameRate(60000, 1001)

    public var fps: Double { Double(numerator) / Double(denominator) }
    /// 타임코드에 쓰는 정수 프레임 수(29.97 → 30).
    public var nominal: Int { Int((fps).rounded()) }
    /// 29.97·59.94는 드롭 프레임 타임코드를 씁니다.
    public var isDropFrame: Bool { denominator == 1001 && (nominal == 30 || nominal == 60) }
    /// ffmpeg·FCPXML 표기 (예: "30000/1001").
    public var ffmpegValue: String { denominator == 1 ? "\(numerator)" : "\(numerator)/\(denominator)" }
    /// FCPXML frameDuration (예: "1001/30000s").
    public var frameDurationString: String { denominator == 1 ? "1/\(numerator)s" : "\(denominator)/\(numerator)s" }
    public var title: String {
        switch self {
        case .fps2398: "23.976"
        case .fps2997: "29.97"
        case .fps5994: "59.94"
        default: "\(nominal)"
        }
    }

    /// 초를 가장 가까운 프레임 번호로 바꿉니다.
    public func frame(at seconds: TimeInterval) -> Int {
        Int((max(0, seconds) * Double(numerator) / Double(denominator)).rounded())
    }

    public func seconds(ofFrame frame: Int) -> TimeInterval {
        Double(frame) * Double(denominator) / Double(numerator)
    }

    /// 프레임 경계에 맞춘 시각입니다.
    public func snap(_ seconds: TimeInterval) -> TimeInterval {
        self.seconds(ofFrame: frame(at: seconds))
    }

    /// 가장 가까운 표준 방송 프레임레이트입니다.
    public static func nearestStandard(to fps: Double) -> BroadcastFrameRate {
        let all: [BroadcastFrameRate] = [.fps2398, .fps24, .fps25, .fps2997, .fps30, .fps50, .fps5994]
        return all.min { abs($0.fps - fps) < abs($1.fps - fps) } ?? .fps2997
    }
}

public enum SMPTETimecode {
    /// SMPTE 타임코드 문자열. 드롭 프레임은 "01:00:00;00"처럼 세미콜론을 씁니다.
    public static func string(frame totalFrames: Int, rate: BroadcastFrameRate) -> String {
        let nominal = rate.nominal
        var frameNumber = max(0, totalFrames)
        if rate.isDropFrame {
            let drop = nominal / 15 // 30 → 2, 60 → 4
            let perTenMinutes = nominal * 600 - drop * 9
            let perMinute = nominal * 60 - drop
            let d = frameNumber / perTenMinutes
            let m = frameNumber % perTenMinutes
            frameNumber += drop * 9 * d + (m > drop ? drop * ((m - drop) / perMinute) : 0)
        }
        let ff = frameNumber % nominal
        let totalSeconds = frameNumber / nominal
        let separator = rate.isDropFrame ? ";" : ":"
        return String(format: "%02d:%02d:%02d%@%02d", (totalSeconds / 3600) % 24, (totalSeconds / 60) % 60, totalSeconds % 60, separator, ff)
    }

    public static func string(seconds: TimeInterval, rate: BroadcastFrameRate, start: TimeInterval = 0) -> String {
        string(frame: rate.frame(at: seconds + start), rate: rate)
    }
}

// MARK: - 납품 규격

/// 방송 음량·영상 납품 규격입니다.
public enum BroadcastDeliverySpec: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 국내 지상파 HD (TTA 디지털 방송 음량 기준 -24 LKFS ±2, 트루피크 -2 dBTP).
    case koreanHD
    /// 유럽 EBU R128 (-23 LUFS ±1, 트루피크 -1 dBTP).
    case ebuR128
    /// 미국 ATSC A/85 (-24 LKFS ±2, 트루피크 -2 dBTP).
    case atscA85
    /// OTT·유튜브 (-16 LUFS ±1, 트루피크 -1 dBTP).
    case web

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .koreanHD: "국내 지상파 HD (-24 LKFS)"
        case .ebuR128: "EBU R128 (-23 LUFS)"
        case .atscA85: "ATSC A/85 (-24 LKFS)"
        case .web: "OTT·유튜브 (-16 LUFS)"
        }
    }

    public var integratedLoudness: Double {
        switch self {
        case .koreanHD, .atscA85: -24
        case .ebuR128: -23
        case .web: -16
        }
    }

    /// 허용 오차(±LU).
    public var loudnessTolerance: Double {
        switch self {
        case .koreanHD, .atscA85: 2
        case .ebuR128, .web: 1
        }
    }

    public var maxTruePeak: Double {
        switch self {
        case .koreanHD, .atscA85: -2
        case .ebuR128, .web: -1
        }
    }

    public var defaultFrameRate: BroadcastFrameRate { self == .ebuR128 ? .fps25 : .fps2997 }
    public var unit: String { self == .ebuR128 || self == .web ? "LUFS" : "LKFS" }
}

/// 방송 마스터 파일 형식입니다.
public enum BroadcastMasterFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Apple ProRes 422 HQ MOV, 10비트 4:2:2, PCM 24비트 48kHz.
    case proRes422HQ
    /// XDCAM HD422 MXF (MPEG-2 50Mbps 4:2:2), PCM 24비트 48kHz.
    case xdcamHD422
    /// 고비트레이트 H.264 MP4 (50Mbps, AAC 320k 48kHz) — 온라인 납품·검수용.
    case h264High

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .proRes422HQ: "ProRes 422 HQ (.mov)"
        case .xdcamHD422: "XDCAM HD422 50Mbps (.mxf)"
        case .h264High: "H.264 50Mbps (.mp4)"
        }
    }

    public var fileExtension: String {
        switch self {
        case .proRes422HQ: "mov"
        case .xdcamHD422: "mxf"
        case .h264High: "mp4"
        }
    }

    /// 합법 색 범위 상·하한(8비트는 16~235, 10비트는 64~940).
    var bitDepth: Int { self == .proRes422HQ ? 10 : 8 }
}

/// 내보내기의 방송 납품 설정입니다.
public struct BroadcastDeliveryOptions: Codable, Sendable, Equatable {
    public var isEnabled: Bool
    public var spec: BroadcastDeliverySpec
    public var format: BroadcastMasterFormat
    /// nil이면 원본 프레임레이트를 가장 가까운 표준값으로 맞춥니다.
    public var frameRate: BroadcastFrameRate?
    public var width: Int
    public var height: Int
    /// 합법 색 범위(브로드캐스트 세이프)로 제한합니다.
    public var clampLegalRange: Bool
    /// 납품 파일을 검사해 QC 보고서를 옆에 저장합니다.
    public var writeQCReport: Bool
    /// FCPXML·EDL 편집 목록을 함께 저장합니다.
    public var writeEditDecisionLists: Bool
    /// 시작 타임코드(초). 방송 관례상 01:00:00:00.
    public var startTimecode: TimeInterval

    public init(
        isEnabled: Bool = false,
        spec: BroadcastDeliverySpec = .koreanHD,
        format: BroadcastMasterFormat = .proRes422HQ,
        frameRate: BroadcastFrameRate? = nil,
        width: Int = 1920,
        height: Int = 1080,
        clampLegalRange: Bool = true,
        writeQCReport: Bool = true,
        writeEditDecisionLists: Bool = true,
        startTimecode: TimeInterval = 3600
    ) {
        self.isEnabled = isEnabled
        self.spec = spec
        self.format = format
        self.frameRate = frameRate
        self.width = width
        self.height = height
        self.clampLegalRange = clampLegalRange
        self.writeQCReport = writeQCReport
        self.writeEditDecisionLists = writeEditDecisionLists
        self.startTimecode = startTimecode
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, spec, format, frameRate, width, height, clampLegalRange, writeQCReport, writeEditDecisionLists, startTimecode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BroadcastDeliveryOptions()
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? d.isEnabled
        spec = try c.decodeIfPresent(BroadcastDeliverySpec.self, forKey: .spec) ?? d.spec
        format = try c.decodeIfPresent(BroadcastMasterFormat.self, forKey: .format) ?? d.format
        frameRate = try c.decodeIfPresent(BroadcastFrameRate.self, forKey: .frameRate)
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? d.width
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? d.height
        clampLegalRange = try c.decodeIfPresent(Bool.self, forKey: .clampLegalRange) ?? d.clampLegalRange
        writeQCReport = try c.decodeIfPresent(Bool.self, forKey: .writeQCReport) ?? d.writeQCReport
        writeEditDecisionLists = try c.decodeIfPresent(Bool.self, forKey: .writeEditDecisionLists) ?? d.writeEditDecisionLists
        startTimecode = try c.decodeIfPresent(TimeInterval.self, forKey: .startTimecode) ?? d.startTimecode
    }

    public func resolvedFrameRate(sourceFPS: Double) -> BroadcastFrameRate {
        frameRate ?? (sourceFPS > 1 ? BroadcastFrameRate.nearestStandard(to: sourceFPS) : spec.defaultFrameRate)
    }
}

// MARK: - 2패스 음량 정규화

/// ffmpeg loudnorm 1차 측정 결과입니다.
public struct LoudnormMeasurement: Sendable, Equatable {
    public var integrated: Double
    public var truePeak: Double
    public var range: Double
    public var threshold: Double
    public var targetOffset: Double

    public init(integrated: Double, truePeak: Double, range: Double, threshold: Double, targetOffset: Double) {
        self.integrated = integrated
        self.truePeak = truePeak
        self.range = range
        self.threshold = threshold
        self.targetOffset = targetOffset
    }

    /// loudnorm print_format=json 출력(stderr 전체)에서 측정값을 읽습니다.
    public static func parse(_ log: String) -> LoudnormMeasurement? {
        guard let open = log.range(of: "{", options: .backwards),
              let close = log.range(of: "}", options: .backwards, range: open.lowerBound..<log.endIndex),
              let data = String(log[open.lowerBound...close.lowerBound]).data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func value(_ key: String) -> Double? {
            if let s = json[key] as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
            return json[key] as? Double
        }
        guard let i = value("input_i"), let tp = value("input_tp"), let lra = value("input_lra"),
              let thresh = value("input_thresh"), i.isFinite, i > -70 else { return nil }
        return LoudnormMeasurement(integrated: i, truePeak: tp, range: lra, threshold: thresh, targetOffset: value("target_offset") ?? 0)
    }
}

public enum BroadcastMasterCommand {
    static func f(_ v: Double) -> String { String(format: "%.2f", v) }

    /// 1차 측정 필터입니다.
    public static func measureFilter(spec: BroadcastDeliverySpec) -> String {
        "loudnorm=I=\(f(spec.integratedLoudness)):TP=\(f(spec.maxTruePeak)):LRA=20:print_format=json"
    }

    /// 2차 정규화 필터. 측정값이 있으면 선형(음색 그대로) 보정, 없으면 1패스 동적 보정입니다.
    public static func normalizeFilter(spec: BroadcastDeliverySpec, measured: LoudnormMeasurement?) -> String {
        var filter = "loudnorm=I=\(f(spec.integratedLoudness)):TP=\(f(spec.maxTruePeak)):LRA=20"
        if let m = measured {
            filter += ":measured_I=\(f(m.integrated)):measured_TP=\(f(m.truePeak)):measured_LRA=\(f(m.range))"
                + ":measured_thresh=\(f(m.threshold)):offset=\(f(m.targetOffset)):linear=true"
        }
        return filter + ",aresample=48000"
    }

    /// 영상 필터: 프레임레이트 맞춤 → 규격 크기(레터박스) → 4:2:2 → 합법 색 범위.
    public static func videoFilter(options: BroadcastDeliveryOptions, rate: BroadcastFrameRate) -> String {
        let w = options.width, h = options.height
        var chain = [
            "fps=\(rate.ffmpegValue)",
            "scale=\(w):\(h):force_original_aspect_ratio=decrease:out_color_matrix=bt709:out_range=tv",
            "pad=\(w):\(h):(ow-iw)/2:(oh-ih)/2:black",
            "setsar=1",
            options.format.bitDepth == 10 ? "format=yuv422p10le" : "format=yuv422p",
        ]
        if options.clampLegalRange {
            let scale = options.format.bitDepth == 10 ? 4 : 1
            chain.append("limiter=min=\(16 * scale):max=\(235 * scale):planes=1")
            chain.append("limiter=min=\(16 * scale):max=\(240 * scale):planes=6")
        }
        if options.format == .h264High { chain.append("format=yuv420p") }
        return chain.joined(separator: ",")
    }

    /// 마스터 인코딩 ffmpeg 인수입니다.
    public static func arguments(
        input: String,
        output: String,
        options: BroadcastDeliveryOptions,
        rate: BroadcastFrameRate,
        measured: LoudnormMeasurement?,
        hasAudio: Bool
    ) -> [String] {
        var args = ["-y", "-v", "error", "-i", input, "-map", "0:v:0"]
        if hasAudio { args += ["-map", "0:a:0"] }
        args += ["-vf", videoFilter(options: options, rate: rate)]
        switch options.format {
        case .proRes422HQ:
            args += ["-c:v", "prores_ks", "-profile:v", "3", "-vendor", "apl0"]
        case .xdcamHD422:
            args += [
                "-c:v", "mpeg2video", "-b:v", "50M", "-minrate", "50M", "-maxrate", "50M", "-bufsize", "17825792",
                "-g", "15", "-bf", "2", "-dc", "10", "-intra_vlc", "1", "-non_linear_quant", "1",
                "-qmin", "1", "-qmax", "12", "-rc_init_occupancy", "17825792",
            ]
        case .h264High:
            args += ["-c:v", "h264_videotoolbox", "-b:v", "50M", "-maxrate", "60M", "-profile:v", "high"]
        }
        args += ["-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709", "-color_range", "tv"]
        args += ["-timecode", SMPTETimecode.string(seconds: 0, rate: rate, start: options.startTimecode)]
        if hasAudio {
            args += ["-af", normalizeFilter(spec: options.spec, measured: measured), "-ar", "48000"]
            args += options.format == .h264High ? ["-c:a", "aac", "-b:a", "320k"] : ["-c:a", "pcm_s24le"]
        }
        switch options.format {
        case .xdcamHD422: args += ["-f", "mxf"]
        case .h264High: args += ["-movflags", "+faststart"]
        case .proRes422HQ: break
        }
        return args + [output]
    }
}
