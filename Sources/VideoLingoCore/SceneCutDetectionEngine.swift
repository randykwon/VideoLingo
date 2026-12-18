import Foundation

// MARK: - 화면 분석 자동 컷 인식 (Scene Cut Detection) 코어 모델 & 엔진

public enum SceneCutDetectionSensitivity: String, Codable, Sendable, CaseIterable, Identifiable {
    case strict
    case balanced
    case sensitive

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .strict: "큰 전환만"
        case .balanced: "보통 (권장)"
        case .sensitive: "미세 컷 포함"
        }
    }

    /// FFmpeg `scene` 필터 임계값 (0.0 ~ 1.0, 낮을수록 더 많은 컷을 감지).
    public var ffmpegSceneThreshold: Double {
        switch self {
        case .strict: 0.42
        case .balanced: 0.28
        case .sensitive: 0.18
        }
    }

    /// 히스토그램 폴백 L1 차이 임계값.
    public var histogramThreshold: Double {
        switch self {
        case .strict: 0.46
        case .balanced: 0.32
        case .sensitive: 0.22
        }
    }
}

public struct AutoDetectedSceneCut: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let sourcePath: String
    public let sourceTime: TimeInterval
    public let timelineTime: TimeInterval
    /// 0.0 ~ 1.0 사이의 장면 변화 강도.
    public let confidence: Double
    public let reason: String
    public var isSelected: Bool

    public init(
        id: UUID = UUID(),
        sourcePath: String,
        sourceTime: TimeInterval,
        timelineTime: TimeInterval,
        confidence: Double = 0.5,
        reason: String = "장면 전환 감지",
        isSelected: Bool = true
    ) {
        self.id = id
        self.sourcePath = sourcePath
        self.sourceTime = max(0, sourceTime)
        self.timelineTime = max(0, timelineTime)
        self.confidence = min(1.0, max(0.0, confidence))
        self.reason = reason
        self.isSelected = isSelected
    }
}

public enum SceneCutDetectionEngine {

    /// FFmpeg `metadata=print:file=-` (또는 `showinfo`) 출력에서 `pts_time`과 `lavfi.scene_score`를 파싱해 컷 목록을 추출합니다.
    public static func parseFFmpegSceneMetadata(
        output: String,
        sourcePath: String,
        clipSourceStart: TimeInterval,
        clipSourceEnd: TimeInterval,
        clipTimelineStart: TimeInterval,
        playbackRate: Double = 1.0,
        minCutGap: TimeInterval = 0.8
    ) -> [AutoDetectedSceneCut] {
        let rate = max(0.25, playbackRate)
        let lines = output.components(separatedBy: .newlines)

        var rawPairs: [(pts: TimeInterval, score: Double)] = []
        var pendingPTS: TimeInterval?

        for line in lines {
            if let range = line.range(of: "pts_time:") {
                let tail = line[range.upperBound...]
                let numStr = tail.prefix { $0.isNumber || $0 == "." || $0 == "-" }
                if let pts = Double(numStr), pts.isFinite {
                    if let prev = pendingPTS {
                        rawPairs.append((prev, 0.5))
                    }
                    pendingPTS = pts
                }
            } else if let range = line.range(of: "lavfi.scene_score=") {
                let tail = line[range.upperBound...]
                let numStr = tail.prefix { $0.isNumber || $0 == "." }
                let score = Double(numStr) ?? 0.5
                if let pts = pendingPTS {
                    rawPairs.append((pts, score))
                    pendingPTS = nil
                }
            }
        }
        if let prev = pendingPTS {
            rawPairs.append((prev, 0.5))
        }

        let sorted = rawPairs.sorted { $0.pts < $1.pts }
        var cuts: [AutoDetectedSceneCut] = []
        var lastAcceptedTimeline: TimeInterval = -999

        for item in sorted {
            // FFmpeg -ss 로 슬라이스 시작 시 pts는 0부터 시작하므로 clipSourceStart를 더해 원본 시각으로 환산
            let srcTime = clipSourceStart + item.pts
            guard srcTime > clipSourceStart + 0.35, srcTime < clipSourceEnd - 0.35 else { continue }
            let tlTime = clipTimelineStart + (srcTime - clipSourceStart) / rate
            guard tlTime - lastAcceptedTimeline >= max(0.3, minCutGap) else { continue }
            lastAcceptedTimeline = tlTime

            let reason: String
            if item.score >= 0.65 {
                reason = "완전 장면 전환"
            } else if item.score >= 0.40 {
                reason = "카메라 · 앵글 컷"
            } else {
                reason = "화면 변화 감지"
            }

            cuts.append(AutoDetectedSceneCut(
                sourcePath: sourcePath,
                sourceTime: srcTime,
                timelineTime: tlTime,
                confidence: min(1.0, max(0.15, item.score)),
                reason: reason,
                isSelected: true
            ))
        }
        return cuts
    }

    /// 정규화된 프레임 히스토그램 시퀀스 간 L1 거리로 장면 전환 컷을 탐지합니다 (FFmpeg 미설치 시 폴백).
    public static func detectCutsFromHistograms(
        timestamps: [TimeInterval],
        histograms: [[Float]],
        sourcePath: String,
        clipSourceStart: TimeInterval,
        clipTimelineStart: TimeInterval,
        playbackRate: Double = 1.0,
        threshold: Double = 0.32,
        minCutGap: TimeInterval = 0.8
    ) -> [AutoDetectedSceneCut] {
        guard timestamps.count == histograms.count, timestamps.count >= 2 else { return [] }
        let rate = max(0.25, playbackRate)
        var cuts: [AutoDetectedSceneCut] = []
        var lastTL: TimeInterval = -999

        for i in 1..<histograms.count {
            let prev = histograms[i - 1]
            let curr = histograms[i]
            guard prev.count == curr.count, !prev.isEmpty else { continue }
            var l1: Float = 0
            for k in 0..<prev.count {
                l1 += abs(curr[k] - prev[k])
            }
            // 정규화 히스토그램(합=1)의 L1 거리는 0~2 범위이므로 /2로 0~1 정규화
            let diff = Double(l1) * 0.5
            guard diff >= threshold else { continue }

            let srcTime = timestamps[i]
            let tlTime = clipTimelineStart + max(0, srcTime - clipSourceStart) / rate
            guard tlTime - lastTL >= max(0.3, minCutGap) else { continue }
            lastTL = tlTime

            let reason = diff >= 0.55 ? "완전 장면 전환" : "화면 변화 감지"
            cuts.append(AutoDetectedSceneCut(
                sourcePath: sourcePath,
                sourceTime: srcTime,
                timelineTime: tlTime,
                confidence: min(1.0, diff),
                reason: reason,
                isSelected: true
            ))
        }
        return cuts
    }

    /// 선택된 자동 컷 시각들로 V1 타임라인 클립을 일괄 분할합니다 (옵션으로 새 경계에 전환 효과 자동 적용).
    public static func applyCuts(
        _ cuts: [AutoDetectedSceneCut],
        to project: VideoEditProject,
        autoTransition: VideoTransitionType = .none,
        transitionDuration: TimeInterval = 0.5
    ) -> (project: VideoEditProject, splitCount: Int) {
        let selected = cuts.filter { $0.isSelected && $0.timelineTime.isFinite && $0.sourceTime.isFinite }
            .sorted { $0.timelineTime < $1.timelineTime }
        guard !selected.isEmpty else { return (project, 0) }
        var pieces = [VideoClipSegment]()
        var cursor = 0
        for placement in EditTimelineEngine.clipPlacements(in: project.clips) {
            var remaining = placement.clip
            let minimum = EditTimelineEngine.minimumClipDuration * max(1, remaining.playbackRate)
            while cursor < selected.count, selected[cursor].timelineTime < placement.timelineEnd {
                let cut = selected[cursor]
                cursor += 1
                let expected = placement.clip.sourceStart + (cut.timelineTime - placement.timelineStart) * remaining.playbackRate
                guard cut.sourcePath == remaining.sourcePath, abs(expected - cut.sourceTime) < 0.000001,
                      cut.sourceTime - remaining.sourceStart >= minimum - 0.000001,
                      remaining.sourceEnd - cut.sourceTime >= minimum - 0.000001 else { continue }
                let (left, right) = EditTimelineEngine.pieces(of: remaining, at: cut.sourceTime)
                pieces.append(left)
                remaining = right
                if autoTransition != .none {
                    remaining.transitionIn = VideoClipTransition(type: autoTransition, duration: transitionDuration)
                }
                remaining.autoCutTransition = remaining.transitionIn
            }
            pieces.append(remaining)
        }
        let splitCount = pieces.count - project.clips.count
        guard splitCount > 0 else { return (project, 0) }
        var updated = project
        updated.clips = pieces
        updated.updatedAt = .now
        return (updated, splitCount)
    }
}
