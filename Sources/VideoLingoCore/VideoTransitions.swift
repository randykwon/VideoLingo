import Foundation

// MARK: - 영상 클립 전환 효과 (Video Transitions) 모델 & FFmpeg xfade 엔진

/// 클립과 클립 사이(또는 클립 진입 시) 적용하는 영상 전환 효과 종류입니다.
public enum VideoTransitionType: String, Codable, Sendable, CaseIterable, Identifiable {
    case none
    case crossDissolve
    case fadeToBlack
    case fadeToWhite
    case wipeLeft
    case wipeRight
    case slideLeft
    case slideUp
    case circleOpen
    case zoomIn

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: "없음 (컷)"
        case .crossDissolve: "크로스 디졸브"
        case .fadeToBlack: "암전 (블랙)"
        case .fadeToWhite: "화이트 플래시"
        case .wipeLeft: "왼쪽 와이프"
        case .wipeRight: "오른쪽 와이프"
        case .slideLeft: "왼쪽 밀기"
        case .slideUp: "위로 밀기"
        case .circleOpen: "원형 열기"
        case .zoomIn: "줌 인 전환"
        }
    }

    public var shortTitle: String {
        switch self {
        case .none: "컷"
        case .crossDissolve: "디졸브"
        case .fadeToBlack: "암전"
        case .fadeToWhite: "화이트"
        case .wipeLeft: "와이프←"
        case .wipeRight: "와이프→"
        case .slideLeft: "밀기←"
        case .slideUp: "밀기↑"
        case .circleOpen: "원형"
        case .zoomIn: "줌인"
        }
    }

    public var symbol: String {
        switch self {
        case .none: "scissors"
        case .crossDissolve: "circle.lefthalf.filled"
        case .fadeToBlack: "moon.fill"
        case .fadeToWhite: "sun.max.fill"
        case .wipeLeft: "arrow.left.to.line"
        case .wipeRight: "arrow.right.to.line"
        case .slideLeft: "rectangle.lefthalf.inset.filled.arrow.left"
        case .slideUp: "rectangle.tophalf.inset.filled"
        case .circleOpen: "circle.circle"
        case .zoomIn: "plus.magnifyingglass"
        }
    }

    /// FFmpeg `xfade` 필터의 공식 transition 이름입니다.
    public var ffmpegXfadeName: String? {
        switch self {
        case .none: nil
        case .crossDissolve: "fade"
        case .fadeToBlack: "fadeblack"
        case .fadeToWhite: "fadewhite"
        case .wipeLeft: "wipeleft"
        case .wipeRight: "wiperight"
        case .slideLeft: "slideleft"
        case .slideUp: "slideup"
        case .circleOpen: "circleopen"
        case .zoomIn: "zoomin"
        }
    }
}

/// 개별 클립의 진입 전환 효과 설정입니다.
public struct VideoClipTransition: Codable, Sendable, Equatable, Hashable {
    public var type: VideoTransitionType
    /// 전환 길이(초, 0.2 ~ 2.0, 기본 0.6).
    public var duration: TimeInterval

    public init(type: VideoTransitionType = .none, duration: TimeInterval = 0.6) {
        self.type = type
        self.duration = min(2.0, max(0.2, duration.isFinite ? duration : 0.6))
    }

    public var isActive: Bool {
        type != .none && duration >= 0.15
    }
}

/// 특정 타임라인 시각 `time`에서의 실시간 영상 전환 프리뷰 상태입니다.
public struct ActiveTransitionPreviewState: Sendable, Equatable {
    public let type: VideoTransitionType
    /// 0.0 (전환 시작) → 0.5 (경계 정중앙) → 1.0 (전환 완료).
    public let progress: Double
    /// 0.0 → 1.0(정중앙) → 0.0 형태의 전환 강도 곡선.
    public var intensity: Double {
        let clamped = min(1.0, max(0.0, progress))
        return clamped <= 0.5 ? (clamped * 2.0) : ((1.0 - clamped) * 2.0)
    }

    public init(type: VideoTransitionType, progress: Double) {
        self.type = type
        self.progress = min(1.0, max(0.0, progress))
    }
}

public enum VideoTransitionEngine {

    /// 현재 타임라인 시각 `time`이 클립 전환 효과 구간 안에 있으면 프리뷰 상태를 반환합니다.
    public static func activePreviewState(
        placements: [TimelineClipPlacement],
        at time: TimeInterval
    ) -> ActiveTransitionPreviewState? {
        for (idx, p) in placements.enumerated() {
            let tr = p.clip.transitionIn
            guard tr.isActive else { continue }
            let half = min(tr.duration * 0.5, p.clip.effectiveDuration * 0.45)
            guard half >= 0.05 else { continue }

            if idx == 0 {
                // 첫 클립 진입 페이드: [0 ... tr.duration]
                let dur = min(tr.duration, p.clip.effectiveDuration * 0.5)
                if time >= 0 && time <= dur {
                    let progress = 0.5 + 0.5 * (time / max(0.05, dur))
                    return ActiveTransitionPreviewState(type: tr.type, progress: progress)
                }
            } else {
                // 클립 경계 기준 좌우 대칭 [boundary - half ... boundary + half]
                let prevDur = placements[idx - 1].clip.effectiveDuration
                let safeHalf = min(half, prevDur * 0.45)
                let start = p.timelineStart - safeHalf
                let end = p.timelineStart + safeHalf
                if time >= start && time <= end {
                    let progress = (time - start) / max(0.05, end - start)
                    return ActiveTransitionPreviewState(type: tr.type, progress: progress)
                }
            }
        }
        return nil
    }

    /// 다중 클립 FFmpeg 병합 시 `xfade`(비디오) + `acrossfade`(오디오) `filter_complex`를 생성합니다.
    /// - Parameters:
    ///   - clipDurations: 각 클립의 실효 길이(초) 배열 (최소 2개 이상)
    ///   - transitions: 각 클립의 `transitionIn` 배열 (clipDurations와 동일 길이)
    ///   - hasAudio: 모든 클립에 오디오 스트림이 있는지 여부
    /// - Returns: filter_complex 문자열 및 최종 비디오/오디오 라벨
    public static func buildFFmpegXfadeGraph(
        clipDurations: [TimeInterval],
        transitions: [VideoClipTransition],
        hasAudio: Bool
    ) -> (filterComplex: String, videoLabel: String, audioLabel: String?)? {
        guard clipDurations.count >= 2, clipDurations.count == transitions.count else { return nil }
        guard transitions.dropFirst().contains(where: { $0.isActive }) else { return nil }

        var parts: [String] = []
        // 각 입력 클립을 안정적인 fps/포맷/타임베이스로 정규화
        for i in clipDurations.indices {
            parts.append("[\(i):v]settb=AVTB,fps=30,format=yuv420p[xv\(i)]")
            if hasAudio {
                parts.append("[\(i):a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo[xa\(i)]")
            }
        }

        var currentV = "xv0"
        var currentA = "xa0"
        var runningDuration = max(0.2, clipDurations[0])

        for i in 1..<clipDurations.count {
            let tr = transitions[i]
            let nextDur = max(0.2, clipDurations[i])
            let xfadeName = tr.type.ffmpegXfadeName ?? "fade"
            let rawDur = tr.isActive ? tr.duration : 0.04
            let safeDur = min(rawDur, min(runningDuration * 0.45, nextDur * 0.45))
            let offset = max(0.0, runningDuration - safeDur)

            let outV = "xfv\(i)"
            let durStr = String(format: "%.3f", max(0.02, safeDur))
            let offStr = String(format: "%.3f", offset)
            parts.append("[\(currentV)][xv\(i)]xfade=transition=\(xfadeName):duration=\(durStr):offset=\(offStr)[\(outV)]")
            currentV = outV

            if hasAudio {
                let outA = "xfa\(i)"
                parts.append("[\(currentA)][xa\(i)]acrossfade=d=\(durStr):c1=tri:c2=tri[\(outA)]")
                currentA = outA
            }

            runningDuration = runningDuration + nextDur - safeDur
        }

        return (parts.joined(separator: ";"), currentV, hasAudio ? currentA : nil)
    }
}
