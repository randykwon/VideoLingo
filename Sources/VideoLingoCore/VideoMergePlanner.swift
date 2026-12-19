import Foundation

/// 크기·방향이 다른 영상을 한 화면(캔버스)에 맞추는 방법입니다.
public enum MixedSourceFit: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 화면에 다 보이게 맞추고 남는 곳은 같은 영상을 흐리게 깔아 채웁니다(모바일 영상 표준).
    case blurFill
    /// 화면에 다 보이게 맞추고 남는 곳은 검은 여백으로 둡니다.
    case fit
    /// 화면을 꽉 채우고 넘치는 가장자리는 잘라 냅니다.
    case fill

    public var id: Self { self }

    public var title: String {
        switch self {
        case .blurFill: "흐린 배경으로 채우기"
        case .fit: "검은 여백으로 맞추기"
        case .fill: "꽉 채우기(가장자리 잘림)"
        }
    }
}

/// 합칠 영상 하나의 화면 정보입니다. 크기는 회전을 적용한 뒤(보이는 그대로)의 값입니다.
public struct MergeSourceInfo: Sendable, Equatable {
    public var path: String
    public var displayName: String
    public var width: Int
    public var height: Int
    /// 원본에 기록된 회전(0·90·180·270).
    public var rotation: Int
    public var fps: Double
    public var hasAudio: Bool
    public var duration: Double
    public var creationDate: Date?

    public init(path: String, displayName: String? = nil, width: Int, height: Int, rotation: Int = 0,
                fps: Double = 30, hasAudio: Bool = true, duration: Double, creationDate: Date? = nil) {
        self.path = path
        self.displayName = displayName ?? (path as NSString).lastPathComponent
        self.width = width
        self.height = height
        self.rotation = ((rotation % 360) + 360) % 360
        self.fps = fps
        self.hasAudio = hasAudio
        self.duration = duration
        self.creationDate = creationDate
    }

    public var isPortrait: Bool { height > width }
    public var shapeTitle: String {
        if width == height { return "정사각" }
        return isPortrait ? "세로" : "가로"
    }
}

/// 합치기 전에 사용자에게 알려 줄 점검 결과입니다.
public struct MergeNote: Sendable, Equatable, Identifiable {
    public enum Level: Int, Sendable, Comparable {
        case info, warn
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }
    public var level: Level
    public var text: String
    public var id: String { text }
    public init(level: Level, text: String) {
        self.level = level
        self.text = text
    }
}

public enum MergeOrder: String, Sendable, CaseIterable, Identifiable {
    case asAdded, name, creationDate
    public var id: Self { self }
    public var title: String {
        switch self {
        case .asAdded: "추가한 순서"
        case .name: "파일 이름순"
        case .creationDate: "촬영 시각순"
        }
    }
}

/// 여러 영상을 한 편으로 이어 붙일 때 캔버스·맞춤·순서·주의점을 정합니다.
/// 미리보기와 세 가지 내보내기 경로가 모두 같은 답을 쓰도록 한곳에 모았습니다.
public enum VideoMergePlanner {
    /// 모든 영상의 보이는 크기·회전이 같으면 그대로 이어 붙여도 됩니다.
    public static func isUniform(_ sources: [MergeSourceInfo], compareFrameRate: Bool = false) -> Bool {
        guard let first = sources.first else { return true }
        return sources.dropFirst().allSatisfy {
            $0.width == first.width && $0.height == first.height && $0.rotation == first.rotation
                && (!compareFrameRate || abs($0.fps - first.fps) < 0.5)
        }
    }

    /// 합본 화면 크기(짝수). 비율 프리셋이 있으면 그 비율로, 없으면 첫 영상 모양을 따릅니다.
    /// 짧은 변은 영상들 가운데 가장 큰 짧은 변(최대 2160)을 씁니다. 작은 영상이 기준이 되어 화질이 떨어지지 않게 합니다.
    public static func canvas(for sources: [MergeSourceInfo], aspect: VideoEditAspectPreset) -> (width: Int, height: Int) {
        guard let first = sources.first else { return (1920, 1080) }
        let shortEdge = min(2160, sources.map { min($0.width, $0.height) }.max() ?? 1080)
        let ratio: Double
        if let target = aspect.targetAspectRatio {
            ratio = target
        } else {
            ratio = Double(first.width) / Double(max(1, first.height))
        }
        let w: Double, h: Double
        if ratio >= 1 {
            h = Double(shortEdge); w = h * ratio
        } else {
            w = Double(shortEdge); h = w / ratio
        }
        return (even(w), even(h))
    }

    /// 출력 비율을 고르지 않았을 때 추천할 비율: 길이 기준으로 더 많은 모양을 따릅니다.
    public static func recommendedAspect(for sources: [MergeSourceInfo]) -> VideoEditAspectPreset {
        guard !isUniform(sources) else { return .original }
        let portrait = sources.filter(\.isPortrait).reduce(0) { $0 + $1.duration }
        let landscape = sources.filter { !$0.isPortrait }.reduce(0) { $0 + $1.duration }
        return portrait > landscape ? .shortForm9x16 : .landscape16x9
    }

    /// 원본(보이는 크기)을 캔버스 안 어디에 그릴지 — 좌상단 기준 (x, y, w, h).
    public static func placement(sourceWidth: Double, sourceHeight: Double, canvasWidth: Double, canvasHeight: Double,
                                 fit: MixedSourceFit) -> (x: Double, y: Double, width: Double, height: Double) {
        let sw = max(1, sourceWidth), sh = max(1, sourceHeight)
        let sx = canvasWidth / sw, sy = canvasHeight / sh
        let scale = fit == .fill ? max(sx, sy) : min(sx, sy)
        let w = sw * scale, h = sh * scale
        return ((canvasWidth - w) / 2, (canvasHeight - h) / 2, w, h)
    }

    public static func ordered(_ sources: [MergeSourceInfo], by order: MergeOrder) -> [MergeSourceInfo] {
        switch order {
        case .asAdded:
            return sources
        case .name:
            return sources.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case .creationDate:
            // 날짜가 없는 파일은 뒤로 보내고, 같은 날짜끼리는 이름순.
            return sources.enumerated().sorted { a, b in
                switch (a.element.creationDate, b.element.creationDate) {
                case let (x?, y?) where x != y: return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.element.displayName.localizedStandardCompare(b.element.displayName) == .orderedAscending
                }
            }.map(\.element)
        }
    }

    /// 합치기 전 점검: 사용자가 결과를 보고 놀라지 않도록 미리 무엇을 어떻게 처리하는지 알려 줍니다.
    public static func review(_ sources: [MergeSourceInfo], aspect: VideoEditAspectPreset, fit: MixedSourceFit) -> [MergeNote] {
        guard sources.count >= 2 else {
            return sources.isEmpty ? [] : [MergeNote(level: .info, text: "합칠 영상을 하나 더 추가하세요.")]
        }
        var notes: [MergeNote] = []
        let canvas = canvas(for: sources, aspect: aspect)
        let canvasPortrait = canvas.height > canvas.width
        let shapeName = canvas.width == canvas.height ? "정사각" : (canvasPortrait ? "세로" : "가로")
        if !isUniform(sources) {
            let odd = sources.filter { s in
                let p = placement(sourceWidth: Double(s.width), sourceHeight: Double(s.height),
                                  canvasWidth: Double(canvas.width), canvasHeight: Double(canvas.height), fit: .fit)
                return abs(p.width - Double(canvas.width)) > 2 || abs(p.height - Double(canvas.height)) > 2
            }
            if !odd.isEmpty {
                let how: String = switch fit {
                case .blurFill: "남는 곳은 흐린 배경으로 채웁니다"
                case .fit: "남는 곳은 검은 여백이 생깁니다"
                case .fill: "가장자리가 잘립니다"
                }
                notes.append(MergeNote(level: .info,
                    text: "모양이 다른 영상 \(odd.count)개(\(names(odd)))는 \(shapeName) \(canvas.width)×\(canvas.height) 화면에 맞추고 \(how)."))
            }
            let small = sources.filter { min($0.width, $0.height) * 3 < min(canvas.width, canvas.height) * 2 }
            if !small.isEmpty {
                notes.append(MergeNote(level: .warn,
                    text: "해상도가 낮은 영상 \(small.count)개(\(names(small)))는 확대되어 흐려 보일 수 있습니다."))
            }
        }
        let rotated = sources.filter { $0.rotation != 0 }
        if !rotated.isEmpty {
            notes.append(MergeNote(level: .info, text: "휴대폰 회전 정보가 있는 영상 \(rotated.count)개는 보이는 방향대로 바로 세워 붙입니다."))
        }
        let rates = Set(sources.map { Int($0.fps.rounded()) })
        if rates.count > 1 {
            let target = Int((sources.first?.fps ?? 30).rounded())
            notes.append(MergeNote(level: .info,
                text: "프레임레이트가 섞여 있습니다(\(rates.sorted().map(String.init).joined(separator: "·"))fps). \(target)fps로 맞춰 내보냅니다."))
        }
        let silent = sources.filter { !$0.hasAudio }
        if !silent.isEmpty {
            notes.append(MergeNote(level: .warn, text: "소리가 없는 영상 \(silent.count)개(\(names(silent)))는 그 구간이 무음이 됩니다. 배경음악을 깔면 자연스럽습니다."))
        }
        let short = sources.filter { $0.duration < 1 }
        if !short.isEmpty {
            notes.append(MergeNote(level: .warn, text: "1초 미만 영상 \(short.count)개(\(names(short)))는 깜빡이듯 지나갑니다."))
        }
        let duplicates = Dictionary(grouping: sources, by: \.path).filter { $0.value.count > 1 }
        if !duplicates.isEmpty {
            notes.append(MergeNote(level: .warn, text: "같은 파일이 두 번 이상 들어 있습니다: \(duplicates.keys.map { ($0 as NSString).lastPathComponent }.sorted().joined(separator: ", "))"))
        }
        return notes.sorted { $0.level > $1.level }
    }

    private static func names(_ list: [MergeSourceInfo]) -> String {
        let shown = list.prefix(2).map(\.displayName)
        return list.count > 2 ? shown.joined(separator: ", ") + " 외" : shown.joined(separator: ", ")
    }

    private static func even(_ v: Double) -> Int { max(2, Int(v.rounded()) & ~1) }

    /// FFmpeg에서 한 클립을 캔버스에 맞추는 필터(회전은 FFmpeg 자동 회전이 먼저 적용).
    public static func ffmpegNormalizeFilter(width: Int, height: Int, fps: Double, fit: MixedSourceFit, label: String = "nm") -> String {
        let fpsText = String(format: "%.3f", max(10, min(120, fps)))
        let tail = "setsar=1,fps=\(fpsText),format=yuv420p"
        switch fit {
        case .fit:
            return "scale=\(width):\(height):force_original_aspect_ratio=decrease,pad=\(width):\(height):(ow-iw)/2:(oh-ih)/2:color=black,\(tail)"
        case .fill:
            return "scale=\(width):\(height):force_original_aspect_ratio=increase,crop=\(width):\(height),\(tail)"
        case .blurFill:
            let blur = max(8, min(width, height) / 40)
            return "split[\(label)a][\(label)b];"
                + "[\(label)a]scale=\(width):\(height):force_original_aspect_ratio=increase,crop=\(width):\(height),boxblur=\(blur):2,eq=brightness=-0.08[\(label)bg];"
                + "[\(label)b]scale=\(width):\(height):force_original_aspect_ratio=decrease[\(label)fg];"
                + "[\(label)bg][\(label)fg]overlay=(W-w)/2:(H-h)/2,\(tail)"
        }
    }
}
