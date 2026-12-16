import Foundation

// MARK: - 오디오 · 장면 신호 모델

/// FFmpeg `silencedetect`로 감지한 무음 구간(원본 영상 시각 기준)입니다.
public struct DetectedSilenceRange: Codable, Sendable, Equatable, Identifiable {
    public var id: String { String(format: "%.3f-%.3f", start, end) }
    public var start: TimeInterval
    public var end: TimeInterval

    public var duration: TimeInterval { max(0, end - start) }

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = max(0, start.isFinite ? start : 0)
        self.end = max(self.start, end.isFinite ? end : self.start)
    }
}

/// FFmpeg 장면 전환 감지로 추출한 컷 포인트입니다.
public struct DetectedSceneCut: Codable, Sendable, Equatable, Identifiable {
    public var id: String { String(format: "%.3f", time) }
    public var time: TimeInterval
    public var score: Double

    public init(time: TimeInterval, score: Double = 0.4) {
        self.time = max(0, time.isFinite ? time : 0)
        self.score = min(1, max(0, score.isFinite ? score : 0.4))
    }
}

/// 비주얼 키프레임 분석(Apple Vision 분류 또는 VLM 설명)으로 색인된 시맨틱 장면 항목입니다.
public struct VisualSceneIndexEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var time: TimeInterval
    public var description: String
    public var tags: [String]

    public init(
        id: UUID = UUID(),
        time: TimeInterval,
        description: String,
        tags: [String] = []
    ) {
        self.id = id
        self.time = max(0, time.isFinite ? time : 0)
        self.description = description
        self.tags = tags
    }
}

/// 영상의 오디오 무음·장면 전환·얼굴 프레이밍·비주얼 시맨틱 색인 캐시 모델입니다.
public struct VideoEditSignalProfile: Codable, Sendable, Equatable {
    public var sourcePath: String
    public var duration: TimeInterval
    public var silences: [DetectedSilenceRange]
    public var sceneCuts: [DetectedSceneCut]
    /// Apple Vision 얼굴 추적으로 계산된 권장 가로 크롭 중심점 (0.0 왼쪽 ~ 0.5 중앙 ~ 1.0 오른쪽).
    public var detectedFaceFocusX: Double?
    /// Phase 3: 키프레임 시맨틱 장면 인덱스 (Premiere Media Intelligence 스타일).
    public var visualScenes: [VisualSceneIndexEntry]
    /// Phase 3: 오디오 에너지 피크 / 비트 타임스탬프(초).
    public var audioBeats: [TimeInterval]
    public var analyzedAt: Date

    public init(
        sourcePath: String,
        duration: TimeInterval,
        silences: [DetectedSilenceRange] = [],
        sceneCuts: [DetectedSceneCut] = [],
        detectedFaceFocusX: Double? = nil,
        visualScenes: [VisualSceneIndexEntry] = [],
        audioBeats: [TimeInterval] = [],
        analyzedAt: Date = .now
    ) {
        self.sourcePath = sourcePath
        self.duration = max(0, duration)
        self.silences = silences
        self.sceneCuts = sceneCuts
        self.detectedFaceFocusX = detectedFaceFocusX.map { min(1, max(0, $0)) }
        self.visualScenes = visualScenes
        self.audioBeats = audioBeats
        self.analyzedAt = analyzedAt
    }

    private enum CodingKeys: String, CodingKey {
        case sourcePath, duration, silences, sceneCuts, detectedFaceFocusX, visualScenes, audioBeats, analyzedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourcePath = try c.decodeIfPresent(String.self, forKey: .sourcePath) ?? ""
        duration = max(0, try c.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0)
        silences = try c.decodeIfPresent([DetectedSilenceRange].self, forKey: .silences) ?? []
        sceneCuts = try c.decodeIfPresent([DetectedSceneCut].self, forKey: .sceneCuts) ?? []
        detectedFaceFocusX = try c.decodeIfPresent(Double.self, forKey: .detectedFaceFocusX)
        visualScenes = try c.decodeIfPresent([VisualSceneIndexEntry].self, forKey: .visualScenes) ?? []
        audioBeats = try c.decodeIfPresent([TimeInterval].self, forKey: .audioBeats) ?? []
        analyzedAt = try c.decodeIfPresent(Date.self, forKey: .analyzedAt) ?? .now
    }
}

// MARK: - Phase 2: 숏폼/편집 변형 프로젝트 모델

/// 메인 타임라인을 덮어쓰지 않고 별도로 보관·전환하는 편집 변형(숏폼·요약본 등)입니다.
public struct VideoEditVariant: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var hookScore: Int?
    public var project: VideoEditProject

    public init(
        id: UUID = UUID(),
        name: String,
        createdAt: Date = .now,
        hookScore: Int? = nil,
        project: VideoEditProject
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.hookScore = hookScore
        self.project = project
    }
}

// MARK: - Phase 3: 시맨틱 장면 검색 & AI 오디오 어시스턴트

public enum AIEditVisualSearch {
    /// 자연어 키워드로 비주얼 장면 인덱스를 검색합니다. (AND/부분 일치 점수순 정렬)
    public static func search(_ query: String, in scenes: [VisualSceneIndexEntry]) -> [VisualSceneIndexEntry] {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return scenes }

        return scenes.compactMap { scene -> (VisualSceneIndexEntry, Int)? in
            let haystack = (scene.description + " " + scene.tags.joined(separator: " ")).lowercased()
            var score = 0
            for token in tokens {
                if haystack.contains(token) { score += 1 }
            }
            return score > 0 ? (scene, score) : nil
        }
        .sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return lhs.0.time < rhs.0.time
        }
        .map(\.0)
    }
}

/// DaVinci Resolve AI Audio Assistant 스타일의 자동 오디오 마스터링 권장안입니다.
public struct AudioMasteringRecommendation: Codable, Sendable, Equatable {
    public var normalizeLoudness: Bool
    public var recommendedBGMVolume: Double
    public var recommendedDuckingFactor: Double
    public var dialogueDensityRatio: Double
    public var summary: String

    public init(
        normalizeLoudness: Bool,
        recommendedBGMVolume: Double,
        recommendedDuckingFactor: Double,
        dialogueDensityRatio: Double,
        summary: String
    ) {
        self.normalizeLoudness = normalizeLoudness
        self.recommendedBGMVolume = min(1.5, max(0, recommendedBGMVolume))
        self.recommendedDuckingFactor = min(0.85, max(0.15, recommendedDuckingFactor))
        self.dialogueDensityRatio = min(1, max(0, dialogueDensityRatio))
        self.summary = summary
    }
}

public enum AIEditAudioAdvisor {
    /// 타임라인의 대사 밀도와 무음 비율을 분석해 최적의 라우드니스(-16 LUFS) 및 BGM 덕킹 파라미터를 계산합니다.
    public static func recommendMastering(
        project: VideoEditProject,
        signals: VideoEditSignalProfile?
    ) -> AudioMasteringRecommendation {
        let total = max(1.0, project.totalDuration)
        let primaryCues = (project.subtitleTracks.first(where: \.isVisible) ?? project.subtitleTracks.first)?.cues ?? []
        let speechDuration: TimeInterval = {
            if !primaryCues.isEmpty {
                return min(total, primaryCues.reduce(0) { $0 + $1.duration })
            }
            if let silences = signals?.silences, !silences.isEmpty {
                let silent = silences.reduce(0) { $0 + $1.duration }
                return max(0, total - silent)
            }
            return total * 0.65
        }()

        let density = min(1.0, max(0.0, speechDuration / total))
        // 대사가 빽빽할수록 BGM 음량과 덕킹 배율을 더 낮춰 대사 명료도를 높입니다.
        let bgmVol: Double
        let duckFactor: Double
        if density >= 0.72 {
            bgmVol = 0.22
            duckFactor = 0.28
        } else if density >= 0.45 {
            bgmVol = 0.28
            duckFactor = 0.35
        } else {
            bgmVol = 0.36
            duckFactor = 0.45
        }

        let pct = Int((density * 100).rounded())
        let summary = project.bgmTrack != nil
            ? "대사 밀도 \(pct)% 분석 → -16 LUFS 라우드니스 정규화 활성 · BGM \(Int((bgmVol * 100).rounded()))% · 덕킹 \(Int((duckFactor * 100).rounded()))% 자동 튜닝"
            : "대사 밀도 \(pct)% 분석 → 방송/유튜브 표준 -16 LUFS 대사 라우드니스 자동 정규화 활성"

        return AudioMasteringRecommendation(
            normalizeLoudness: true,
            recommendedBGMVolume: bgmVol,
            recommendedDuckingFactor: duckFactor,
            dialogueDensityRatio: density,
            summary: summary
        )
    }

    /// 오디오 마스터링 권장안을 즉시 검토·적용 가능한 `AIEditPlan`으로 변환합니다.
    public static func buildMasteringPlan(
        project: VideoEditProject,
        signals: VideoEditSignalProfile?
    ) -> AIEditPlan {
        let rec = recommendMastering(project: project, signals: signals)
        let op = AIEditOperation(
            kind: .configureAudio(
                normalizeLoudness: rec.normalizeLoudness,
                bgmDucking: true,
                bgmVolume: rec.recommendedBGMVolume,
                duckingFactor: rec.recommendedDuckingFactor
            ),
            reason: rec.summary
        )
        return AIEditPlan(
            summary: rec.summary,
            operations: [op],
            engineLabel: "AI 오디오 어시스턴트"
        )
    }
}

// MARK: - Phase 4: 커스텀 편집 스타일 프로필 (Underlord Custom Instructions)

public struct AIEditStyleProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var instructions: String
    public var preferredAspect: VideoEditAspectPreset
    public var preferredColorPreset: String
    public var maxCharsPerLine: Int
    public var normalizeLoudness: Bool
    public var isBuiltIn: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        instructions: String,
        preferredAspect: VideoEditAspectPreset = .original,
        preferredColorPreset: String = "original",
        maxCharsPerLine: Int = 22,
        normalizeLoudness: Bool = true,
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.instructions = instructions
        self.preferredAspect = preferredAspect
        self.preferredColorPreset = preferredColorPreset
        self.maxCharsPerLine = min(40, max(10, maxCharsPerLine))
        self.normalizeLoudness = normalizeLoudness
        self.isBuiltIn = isBuiltIn
    }

    public static let builtInProfiles: [AIEditStyleProfile] = [
        AIEditStyleProfile(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111101")!,
            name: "균형 표준",
            instructions: "자연스러운 호흡을 유지하면서 불필요한 침묵과 반복만 정리합니다. 원본 맥락과 정보 정확성을 최우선으로 합니다.",
            preferredAspect: .original,
            preferredColorPreset: "original",
            maxCharsPerLine: 24,
            normalizeLoudness: true,
            isBuiltIn: true
        ),
        AIEditStyleProfile(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111102")!,
            name: "빠른 템포 쇼츠",
            instructions: "첫 3초 안에 강한 후킹 문장을 배치하고, 0.5초 이상 공백은 과감하게 제거합니다. 짧고 임팩트 있는 9:16 세로 포맷과 핵심 키워드 강조 자막을 선호합니다.",
            preferredAspect: .shortForm9x16,
            preferredColorPreset: "vivid",
            maxCharsPerLine: 15,
            normalizeLoudness: true,
            isBuiltIn: true
        ),
        AIEditStyleProfile(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111103")!,
            name: "차분한 강의·세미나 요약",
            instructions: "핵심 개념 정의, 예시, 결론 순으로 논리 흐름이 끊기지 않게 구성합니다. 문장 끝 여유를 넉넉히 두고 과도한 점프컷은 피합니다.",
            preferredAspect: .landscape16x9,
            preferredColorPreset: "original",
            maxCharsPerLine: 28,
            normalizeLoudness: true,
            isBuiltIn: true
        ),
        AIEditStyleProfile(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111104")!,
            name: "예능식 컷편집",
            instructions: "웃음·리액션·반전 구간을 살리고 지루한 설명은 1.5~2.0배속 또는 컷으로 처리합니다. 핵심 단어에 강조 자막을 적극 활용합니다.",
            preferredAspect: .original,
            preferredColorPreset: "warm",
            maxCharsPerLine: 18,
            normalizeLoudness: true,
            isBuiltIn: true
        )
    ]
}

// MARK: - FFmpeg 신호 로그 파서

public enum VideoEditSignalParser {
    /// FFmpeg `-af silencedetect=...` stderr 출력에서 무음 구간 목록을 추출합니다.
    public static func parseSilences(from stderr: String, totalDuration: TimeInterval) -> [DetectedSilenceRange] {
        var ranges: [DetectedSilenceRange] = []
        var openStart: TimeInterval?

        for rawLine in stderr.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if let value = extractNumber(after: "silence_start:", in: line) {
                openStart = max(0, value)
            } else if let endValue = extractNumber(after: "silence_end:", in: line) {
                let end = max(0, endValue)
                let start: TimeInterval
                if let open = openStart {
                    start = open
                } else if let dur = extractNumber(after: "silence_duration:", in: line) {
                    start = max(0, end - max(0, dur))
                } else {
                    continue
                }
                openStart = nil
                if end - start >= 0.05 {
                    ranges.append(DetectedSilenceRange(start: start, end: end))
                }
            }
        }

        if let trailingStart = openStart, totalDuration > trailingStart + 0.1 {
            ranges.append(DetectedSilenceRange(start: trailingStart, end: totalDuration))
        }
        return ranges.sorted { $0.start < $1.start }
    }

    /// FFmpeg `-vf "select='gt(scene,0.35)',showinfo"` 또는 `scdet` stderr 출력에서 장면 전환 시각을 추출합니다.
    public static func parseSceneCuts(from stderr: String) -> [DetectedSceneCut] {
        var cuts: [DetectedSceneCut] = []
        var lastTime: TimeInterval = -1

        for rawLine in stderr.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if let t = extractNumber(after: "lavfi.scd.time:", in: line) {
                let score = extractNumber(after: "lavfi.scd.score:", in: line) ?? 40.0
                if t > 0.2, t - lastTime >= 0.5 {
                    cuts.append(DetectedSceneCut(time: t, score: min(1.0, score / 100.0)))
                    lastTime = t
                }
            } else if line.contains("showinfo"), let t = extractNumber(after: "pts_time:", in: line) {
                if t > 0.2, t - lastTime >= 0.5 {
                    cuts.append(DetectedSceneCut(time: t, score: 0.45))
                    lastTime = t
                }
            }
        }
        return cuts
    }

    private static func extractNumber(after token: String, in line: String) -> Double? {
        guard let range = line.range(of: token) else { return nil }
        let suffix = line[range.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
        var numStr = ""
        for ch in suffix {
            if ch.isNumber || ch == "." || ch == "-" || ch == "+" {
                numStr.append(ch)
            } else {
                break
            }
        }
        guard !numStr.isEmpty, let value = Double(numStr), value.isFinite else { return nil }
        return value
    }
}

// MARK: - AI 편집 레시피 & 편집 계획 계약

/// 편집 사이드바에서 원클릭으로 실행할 수 있는 자동 편집 레시피입니다.
public enum AIEditRecipe: String, Codable, Sendable, CaseIterable, Identifiable {
    case removeSilences
    case removeFillersAndRetakes
    case summaryRoughCut
    case shortFormHighlights
    case polishSubtitles
    case highlightKeywords
    case audioMastering

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .removeSilences: "무음·공백 자동 컷"
        case .removeFillersAndRetakes: "NG·군더더기 정리"
        case .summaryRoughCut: "핵심 요약 러프컷"
        case .shortFormHighlights: "숏폼(9:16) 하이라이트"
        case .polishSubtitles: "자막 가독성 다듬기"
        case .highlightKeywords: "키워드 강조 다이내믹 자막"
        case .audioMastering: "AI 오디오 마스터링 (-16 LUFS)"
        }
    }

    public var subtitle: String {
        switch self {
        case .removeSilences: "긴 침묵 구간을 발화 경계 보호 마진과 함께 자동 제거"
        case .removeFillersAndRetakes: "말더듬·반복 발화·실수(NG) 구간을 대본 기반으로 제거"
        case .summaryRoughCut: "핵심 내용만 남겨 목표 길이로 압축한 러프컷 생성"
        case .shortFormHighlights: "몰입도 높은 30~60초 쇼츠 후보 추출 + 9:16 화자 프레이밍"
        case .polishSubtitles: "어색한 자막 문구 다듬기 및 긴 자막 2줄 분할"
        case .highlightKeywords: "숏폼·릴스용 핵심 단어 자동 추출 및 컬러 볼드 강조 태그 적용"
        case .audioMastering: "대사 밀도 분석 후 -16 LUFS 정규화 및 BGM 덕킹 자동 최적화"
        }
    }

    public var symbol: String {
        switch self {
        case .removeSilences: "waveform.slash"
        case .removeFillersAndRetakes: "scissors.badge.ellipsis"
        case .summaryRoughCut: "text.redaction"
        case .shortFormHighlights: "rectangle.portrait.and.arrow.right"
        case .polishSubtitles: "captions.bubble"
        case .highlightKeywords: "highlighter"
        case .audioMastering: "slider.vertical.3"
        }
    }

    /// LLM 없이 로컬 분석만으로 결정론적 실행이 가능한지 여부입니다.
    public var requiresLLM: Bool {
        switch self {
        case .removeSilences, .audioMastering: false
        case .removeFillersAndRetakes, .summaryRoughCut, .shortFormHighlights, .polishSubtitles, .highlightKeywords: true
        }
    }
}

/// 편집 계획 내 시간 구간(현재 타임라인 시각 기준)입니다.
public struct AITimeRange: Codable, Sendable, Equatable, Hashable {
    public var start: TimeInterval
    public var end: TimeInterval

    public var duration: TimeInterval { max(0, end - start) }

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = max(0, start.isFinite ? start : 0)
        self.end = max(self.start, end.isFinite ? end : self.start)
    }
}

/// LLM 또는 로컬 분석기가 제안하는 개별 편집 연산입니다.
public struct AIEditOperation: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: Codable, Sendable, Equatable {
        case cutRange(start: TimeInterval, end: TimeInterval)
        case keepRanges([AITimeRange])
        case setSpeed(start: TimeInterval, end: TimeInterval, rate: Double)
        case refineSubtitle(cueID: UUID, originalText: String, newText: String)
        case highlightKeywords(cueID: UUID, keywords: [String])
        case splitLongSubtitles(maxCharsPerLine: Int)
        case setAspectAndCrop(preset: VideoEditAspectPreset, focusX: Double?)
        case setColorEffect(presetName: String)
        case configureBGM(ducking: Bool, volume: Double?)
        case configureAudio(normalizeLoudness: Bool, bgmDucking: Bool, bgmVolume: Double?, duckingFactor: Double?)
    }

    public var id: UUID
    public var isEnabled: Bool
    public var kind: Kind
    public var reason: String

    public init(
        id: UUID = UUID(),
        isEnabled: Bool = true,
        kind: Kind,
        reason: String
    ) {
        self.id = id
        self.isEnabled = isEnabled
        self.kind = kind
        self.reason = reason
    }

    /// 미리보기에서 클릭 시 이동할 대표 타임라인 시각입니다.
    public var previewTime: TimeInterval? {
        switch kind {
        case .cutRange(let start, _): start
        case .keepRanges(let ranges): ranges.first?.start
        case .setSpeed(let start, _, _): start
        case .refineSubtitle, .highlightKeywords, .splitLongSubtitles, .setAspectAndCrop, .setColorEffect, .configureBGM, .configureAudio: nil
        }
    }

    public var badgeTitle: String {
        switch kind {
        case .cutRange: "구간 삭제"
        case .keepRanges: "핵심 유지"
        case .setSpeed(_, _, let rate): String(format: "%.2g× 배속", rate)
        case .refineSubtitle: "자막 교정"
        case .highlightKeywords: "키워드 강조"
        case .splitLongSubtitles: "자막 분할"
        case .setAspectAndCrop(let preset, _): preset.title
        case .setColorEffect(let name): "색감 · \(name)"
        case .configureBGM: "BGM 믹싱"
        case .configureAudio(let norm, _, _, _): norm ? "오디오 -16 LUFS" : "오디오 믹싱"
        }
    }

    public var symbol: String {
        switch kind {
        case .cutRange: "scissors"
        case .keepRanges: "sparkles.rectangle.stack"
        case .setSpeed: "gauge.with.dots.needle.67percent"
        case .refineSubtitle, .splitLongSubtitles: "captions.bubble"
        case .highlightKeywords: "highlighter"
        case .setAspectAndCrop: "crop"
        case .setColorEffect: "camera.filters"
        case .configureBGM: "music.note"
        case .configureAudio: "slider.vertical.3"
        }
    }
}

/// 롱폼 영상에서 추출된 숏폼/하이라이트 후보(OpusClip 스타일)입니다.
public struct AIHighlightCandidate: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var title: String
    public var start: TimeInterval
    public var end: TimeInterval
    /// 0 ~ 100 몰입도/후킹 점수.
    public var hookScore: Int
    public var reason: String
    /// 선택적 후킹 오프닝 구간(영상 앞부분에 2~4초 티저로 선배치).
    public var hookIntroRange: AITimeRange?

    public var duration: TimeInterval { max(0, end - start) }

    public init(
        id: UUID = UUID(),
        title: String,
        start: TimeInterval,
        end: TimeInterval,
        hookScore: Int = 80,
        reason: String,
        hookIntroRange: AITimeRange? = nil
    ) {
        self.id = id
        self.title = title
        self.start = max(0, start.isFinite ? start : 0)
        self.end = max(self.start, end.isFinite ? end : self.start)
        self.hookScore = min(100, max(0, hookScore))
        self.reason = reason
        self.hookIntroRange = hookIntroRange
    }
}

/// 적용 전 Diff 미리보기 및 실행 단위가 되는 구조화된 AI 편집 계획입니다.
public struct AIEditPlan: Codable, Sendable, Equatable {
    public var summary: String
    public var operations: [AIEditOperation]
    public var highlights: [AIHighlightCandidate]
    public var engineLabel: String

    public init(
        summary: String,
        operations: [AIEditOperation] = [],
        highlights: [AIHighlightCandidate] = [],
        engineLabel: String = "AI"
    ) {
        self.summary = summary
        self.operations = operations
        self.highlights = highlights
        self.engineLabel = engineLabel
    }

    public var enabledOperationCount: Int {
        operations.filter(\.isEnabled).count
    }
}

// MARK: - 결정론적 로컬 편집 계획 빌더

public enum AIEditPlanBuilder {
    /// FFmpeg 무음 감지 결과를 현재 타임라인 좌표에 매핑해 안전한 무음 제거 계획을 생성합니다.
    public static func buildSilenceRemovalPlan(
        project: VideoEditProject,
        silences: [DetectedSilenceRange],
        minSilenceDuration: TimeInterval = 0.7,
        keepPadding: TimeInterval = 0.14
    ) -> AIEditPlan {
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        guard !placements.isEmpty else {
            return AIEditPlan(summary: "편집할 클립이 없습니다.", engineLabel: "로컬 오디오 분석")
        }

        let safePadding = max(0, keepPadding)
        let minCutLength = max(EditTimelineEngine.minimumClipDuration, 0.25)
        var ops: [AIEditOperation] = []

        for placement in placements {
            let clip = placement.clip
            for silence in silences where silence.duration >= minSilenceDuration {
                let overlapSourceStart = max(clip.sourceStart, silence.start + safePadding)
                let overlapSourceEnd = min(clip.sourceEnd, silence.end - safePadding)
                guard overlapSourceEnd > overlapSourceStart else { continue }

                let timelineStart = placement.timelineStart + (overlapSourceStart - clip.sourceStart) / clip.playbackRate
                let timelineEnd = placement.timelineStart + (overlapSourceEnd - clip.sourceStart) / clip.playbackRate
                let cutDur = timelineEnd - timelineStart
                guard cutDur >= minCutLength else { continue }

                ops.append(AIEditOperation(
                    kind: .cutRange(start: timelineStart, end: timelineEnd),
                    reason: String(format: "무음 %.1f초 제거", cutDur)
                ))
            }
        }

        let totalCut = ops.reduce(0.0) { acc, op in
            if case .cutRange(let s, let e) = op.kind { return acc + (e - s) }
            return acc
        }
        let summary = ops.isEmpty
            ? String(format: "%.1f초 이상의 제거 가능한 무음 구간이 없습니다.", minSilenceDuration)
            : String(format: "무음 구간 %d곳(총 %.1f초)을 발화 경계 보호 마진(±%.2f초)과 함께 제거합니다.", ops.count, totalCut, safePadding)

        return AIEditPlan(summary: summary, operations: ops, engineLabel: "로컬 오디오 분석")
    }

    /// 선택한 하이라이트 후보를 타임라인에 적용하는 숏폼/하이라이트 계획을 생성합니다.
    public static func buildHighlightPlan(
        candidate: AIHighlightCandidate,
        aspectPreset: VideoEditAspectPreset = .shortForm9x16,
        faceFocusX: Double? = nil,
        includeHookIntro: Bool = false
    ) -> AIEditPlan {
        var ranges: [AITimeRange] = []
        if includeHookIntro, let hook = candidate.hookIntroRange, hook.duration >= 0.8 {
            ranges.append(hook)
        }
        ranges.append(AITimeRange(start: candidate.start, end: candidate.end))

        var ops: [AIEditOperation] = [
            AIEditOperation(
                kind: .keepRanges(ranges),
                reason: "하이라이트 '\(candidate.title)' 구간 추출"
            )
        ]
        if aspectPreset != .original {
            let focusNote = faceFocusX.map { String(format: "화자 얼굴 중심 %.0f%% 자동 프레이밍", $0 * 100) } ?? "중앙 크롭"
            ops.append(AIEditOperation(
                kind: .setAspectAndCrop(preset: aspectPreset, focusX: faceFocusX),
                reason: "\(aspectPreset.title) 전환 (\(focusNote))"
            ))
        }
        ops.append(AIEditOperation(
            kind: .splitLongSubtitles(maxCharsPerLine: aspectPreset == .shortForm9x16 ? 16 : 24),
            reason: "숏폼 화면에 맞춘 자막 줄바꿈 최적화"
        ))

        return AIEditPlan(
            summary: "하이라이트 '\(candidate.title)' (\(Int(candidate.duration.rounded()))초 · 점수 \(candidate.hookScore)) 적용",
            operations: ops,
            highlights: [candidate],
            engineLabel: "AI 하이라이트"
        )
    }
}

// MARK: - LLM 프롬프트 빌더 & JSON 파서

public enum AIEditPromptBuilder {
    /// 프로젝트 대본·무음·장면 전환·비주얼 인덱스·스타일 프로필을 직렬화해 LLM 편집 프롬프트를 생성합니다.
    public static func buildPrompt(
        project: VideoEditProject,
        signals: VideoEditSignalProfile?,
        recipe: AIEditRecipe?,
        userInstruction: String,
        targetDurationSeconds: TimeInterval? = nil,
        styleProfile: AIEditStyleProfile? = nil,
        maxTranscriptChars: Int = 12_000
    ) -> (system: String, user: String) {
        let totalDur = project.totalDuration
        let primaryTrack = project.subtitleTracks.first(where: \.isVisible) ?? project.subtitleTracks.first
        let cues = primaryTrack?.cues ?? []

        let system = """
        You are VAutoLang AI Video Editor (like Descript Underlord, Premiere Media Intelligence & OpusClip).
        Analyze the video timeline transcript, visual scene index, and audio metadata, then output ONLY a valid JSON object matching this exact schema (no markdown fences, no commentary outside JSON):
        {
          "summary": "Korean 1-2 sentence summary of the edit plan",
          "operations": [
            { "type": "cutRange", "start": 12.5, "end": 18.0, "reason": "Korean reason" },
            { "type": "keepRanges", "ranges": [{"start": 10.0, "end": 55.0}], "reason": "Korean reason" },
            { "type": "setSpeed", "start": 60.0, "end": 90.0, "rate": 1.5, "reason": "Korean reason" },
            { "type": "refineSubtitle", "cueIndex": 1, "newText": "Improved Korean text", "reason": "Korean reason" },
            { "type": "highlightKeywords", "cueIndex": 1, "keywords": ["핵심어"], "reason": "Korean reason" },
            { "type": "splitLongSubtitles", "maxCharsPerLine": 22, "reason": "Korean reason" },
            { "type": "setAspectAndCrop", "preset": "shortForm9x16", "reason": "Korean reason" },
            { "type": "setColorEffect", "preset": "cinema", "reason": "Korean reason" },
            { "type": "configureAudio", "normalizeLoudness": true, "ducking": true, "volume": 0.26, "duckingFactor": 0.32, "reason": "Korean reason" }
          ],
          "highlights": [
            {
              "title": "Catchy Korean short-form title",
              "start": 120.0,
              "end": 168.0,
              "hookScore": 92,
              "reason": "Why this clip has high retention",
              "hookIntro": { "start": 145.0, "end": 148.5 }
            }
          ]
        }
        STRICT RULES:
        - All timestamps MUST be in seconds within [0, \(String(format: "%.2f", totalDur))].
        - NEVER use both cutRange and keepRanges in the same plan; choose keepRanges for summaries/highlights and cutRange for deleting specific bad/silent/filler parts.
        - Respect speech boundaries from the transcript timestamps so sentences are never cut mid-word.
        - Allowed aspect presets: "original", "landscape16x9", "shortForm9x16", "square1x1".
        - Allowed color presets: "original", "vivid", "warm", "cinema", "monochrome".
        - Allowed speed rate: 0.25 to 3.0.
        - All reasons, summaries, and highlight titles MUST be written in natural Korean.
        """

        var lines: [String] = []
        lines.append("=== VIDEO METADATA ===")
        lines.append("Title: \(project.title)")
        lines.append(String(format: "Timeline Duration: %.2f sec (%@)", totalDur, formatTimestamp(totalDur)))
        lines.append("Clips: \(project.clips.count), Current Aspect: \(project.aspectPreset.rawValue), Has BGM: \(project.bgmTrack != nil)")

        if let styleProfile {
            lines.append("\n=== EDITING STYLE PROFILE: \(styleProfile.name) ===")
            lines.append("Style Guidelines: \(styleProfile.instructions)")
            lines.append("Preferred Aspect: \(styleProfile.preferredAspect.rawValue), Color: \(styleProfile.preferredColorPreset), MaxLineChars: \(styleProfile.maxCharsPerLine), NormalizeLoudness: \(styleProfile.normalizeLoudness)")
        }

        if let signals {
            let significantSilences = signals.silences.filter { $0.duration >= 0.7 }.prefix(40)
            if !significantSilences.isEmpty {
                let silenceStr = significantSilences.map {
                    String(format: "%.1f-%.1f(%.1fs)", $0.start, $0.end, $0.duration)
                }.joined(separator: ", ")
                lines.append("Silences(>=0.7s): \(silenceStr)")
            }
            if !signals.sceneCuts.isEmpty {
                let cutStr = signals.sceneCuts.prefix(40).map { String(format: "%.1f", $0.time) }.joined(separator: ", ")
                lines.append("SceneCuts(sec): \(cutStr)")
            }
            if let faceX = signals.detectedFaceFocusX {
                lines.append(String(format: "DetectedFaceFocusX: %.2f", faceX))
            }
            if !signals.visualScenes.isEmpty {
                lines.append("\n=== VISUAL SCENE INDEX ===")
                for scene in signals.visualScenes.prefix(40) {
                    let tags = scene.tags.isEmpty ? "" : " [\(scene.tags.prefix(5).joined(separator: ", "))]"
                    lines.append(String(format: "[@%.1fs] %@%@", scene.time, scene.description, tags))
                }
            }
        }

        lines.append("\n=== TRANSCRIPT (1-based cueIndex, timeline seconds) ===")
        if cues.isEmpty {
            lines.append("(No subtitle transcript available. Rely on duration, silences, visual scenes, and scene cuts.)")
        } else {
            let formattedCues = buildCompactTranscript(cues: cues, maxChars: maxTranscriptChars)
            lines.append(formattedCues)
        }

        lines.append("\n=== EDIT TASK ===")
        if let recipe {
            switch recipe {
            case .removeSilences:
                lines.append("Task: Remove long silences using cutRange.")
            case .removeFillersAndRetakes:
                lines.append("Task: Identify stutters, repeated false starts (retakes/NG), filler-only segments, or off-topic dead air from the transcript and propose cutRange operations.")
            case .summaryRoughCut:
                let target = targetDurationSeconds ?? max(30, min(180, totalDur * 0.3))
                lines.append(String(format: "Task: Create a coherent summary rough cut keeping the most valuable content totaling around %.0f seconds using keepRanges. Preserve narrative flow.", target))
            case .shortFormHighlights:
                lines.append("Task: Extract 3 to 5 viral short-form highlight candidates (each 25 to 60 seconds long) into the `highlights` array with catchy Korean titles, hookScore (0-100), and optional 2-4s hookIntro. Also put the #1 best highlight into `operations` with keepRanges + setAspectAndCrop(shortForm9x16).")
            case .polishSubtitles:
                lines.append("Task: Fix obvious STT typos/awkward phrasing via `refineSubtitle` (referencing 1-based cueIndex) for cues that actually need improvement, and add `splitLongSubtitles` if lines are overly long. Do NOT cut video clips.")
            case .highlightKeywords:
                lines.append("Task: For important subtitle cues, select 1 to 2 punchy keywords (exact substrings from the cue text) via `highlightKeywords` (using 1-based cueIndex) to create CapCut/OpusClip-style dynamic highlighted captions. Do NOT cut video clips.")
            case .audioMastering:
                lines.append("Task: Propose `configureAudio` with normalizeLoudness=true and balanced BGM ducking.")
            }
        }

        let trimmedInstruction = userInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedInstruction.isEmpty {
            lines.append("User Instruction: \(trimmedInstruction)")
        }

        return (system: system, user: lines.joined(separator: "\n"))
    }

    /// 대본·장면·미디어 행을 고르게 줄이되 시간, 원래 자막 번호와 편집 지시는 유지합니다.
    public static func reducedPrompt(_ prompt: String) -> String? {
        var lines = prompt.components(separatedBy: "\n")
        let end = lines.firstIndex(of: "=== EDIT TASK ===") ?? lines.endIndex
        let rows = lines.indices.prefix(end).filter { lines[$0].hasPrefix("[") }
        guard rows.count > 1 else { return nil }
        let omitted = Set(rows.enumerated().compactMap { offset, index in
            offset % 2 == 1 && (index != rows.last || rows.count == 2) ? index : nil
        })
        lines = lines.enumerated().compactMap { omitted.contains($0.offset) ? nil : $0.element }
        return lines.joined(separator: "\n")
    }

    private static func buildCompactTranscript(cues: [EditableSubtitleCue], maxChars: Int) -> String {
        var result: [String] = []
        var totalChars = 0

        // 긴 영상은 전체 길이를 고르게 샘플링하되, 가능한 많은 문장을 포함합니다.
        let estimatedTotal = cues.reduce(0) { $0 + $1.text.count + 24 }
        let strideStep = estimatedTotal > maxChars ? max(1, Int(ceil(Double(estimatedTotal) / Double(maxChars)))) : 1

        for (idx, cue) in cues.enumerated() where idx % strideStep == 0 {
            let speakerPrefix = cue.speaker.map { "[\($0)] " } ?? ""
            let cleaned = cue.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let line = String(format: "[%d %.1f-%.1f] %@%@", idx + 1, cue.startTime, cue.endTime, speakerPrefix, cleaned)
            if totalChars + line.count > maxChars { break }
            result.append(line)
            totalChars += line.count + 1
        }
        if strideStep > 1 {
            result.insert("(Note: Long video compressed at 1/\(strideStep) sampling rate; \(cues.count) total cues)", at: 0)
        }
        return result.joined(separator: "\n")
    }

    private static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

public enum AIEditPlanParser {
    private struct RawPlan: Decodable {
        let summary: String?
        let operations: [RawOperation]?
        let highlights: [RawHighlight]?
    }

    private struct RawRange: Decodable {
        let start: Double?
        let end: Double?
    }

    private struct RawOperation: Decodable {
        let type: String?
        let start: Double?
        let end: Double?
        let ranges: [RawRange]?
        let rate: Double?
        let cueIndex: Int?
        let newText: String?
        let keywords: [String]?
        let maxCharsPerLine: Int?
        let preset: String?
        let focusX: Double?
        let normalizeLoudness: Bool?
        let ducking: Bool?
        let volume: Double?
        let duckingFactor: Double?
        let reason: String?
    }

    private struct RawHighlight: Decodable {
        let title: String?
        let start: Double?
        let end: Double?
        let hookScore: Int?
        let reason: String?
        let hookIntro: RawRange?
    }

    /// LLM 원문 응답에서 `<think>`·코드펜스를 제거하고 유효한 `AIEditPlan`으로 파싱·정규화합니다.
    public static func parse(
        rawOutput: String,
        project: VideoEditProject,
        detectedFaceFocusX: Double? = nil,
        engineLabel: String = "LLM"
    ) throws -> AIEditPlan {
        let jsonString = extractJSONObject(from: rawOutput)
        guard let data = jsonString.data(using: .utf8) else {
            throw VideoLingoError.modelUnavailable("AI 편집 응답에서 JSON을 추출하지 못했습니다.")
        }

        let raw: RawPlan
        do {
            raw = try JSONDecoder().decode(RawPlan.self, from: data)
        } catch {
            // 트레일링 콤마 등 사소한 JSON 오류 1차 자동 복구
            let repaired = repairTrailingCommas(jsonString)
            guard let repairedData = repaired.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(RawPlan.self, from: repairedData) else {
                throw VideoLingoError.modelUnavailable("AI 편집 JSON 형식을 해석하지 못했습니다: \(error.localizedDescription)")
            }
            raw = decoded
        }

        let maxDur = max(0.2, project.totalDuration)
        let primaryTrack = project.subtitleTracks.first(where: \.isVisible) ?? project.subtitleTracks.first
        let cues = primaryTrack?.cues ?? []

        var operations: [AIEditOperation] = []
        for rawOp in raw.operations ?? [] {
            guard let rawType = rawOp.type?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            let reason = (rawOp.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            switch rawType {
            case "cutRange", "cut", "deleteRange":
                guard let s = rawOp.start, let e = rawOp.end else { continue }
                let clampedStart = min(maxDur, max(0, s))
                let clampedEnd = min(maxDur, max(clampedStart, e))
                guard clampedEnd - clampedStart >= EditTimelineEngine.minimumClipDuration else { continue }
                operations.append(AIEditOperation(
                    kind: .cutRange(start: clampedStart, end: clampedEnd),
                    reason: reason.isEmpty ? "불필요 구간 제거" : reason
                ))

            case "keepRanges", "keep":
                let parsedRanges = (rawOp.ranges ?? []).compactMap { r -> AITimeRange? in
                    guard let s = r.start, let e = r.end else { return nil }
                    let cs = min(maxDur, max(0, s))
                    let ce = min(maxDur, max(cs, e))
                    guard ce - cs >= EditTimelineEngine.minimumClipDuration else { return nil }
                    return AITimeRange(start: cs, end: ce)
                }
                guard !parsedRanges.isEmpty else { continue }
                operations.append(AIEditOperation(
                    kind: .keepRanges(parsedRanges),
                    reason: reason.isEmpty ? "핵심 구간 유지" : reason
                ))

            case "setSpeed", "speed":
                guard let s = rawOp.start, let e = rawOp.end, let rate = rawOp.rate else { continue }
                let cs = min(maxDur, max(0, s))
                let ce = min(maxDur, max(cs, e))
                let safeRate = min(3.0, max(0.25, rate))
                guard ce - cs >= EditTimelineEngine.minimumClipDuration, abs(safeRate - 1.0) > 0.05 else { continue }
                operations.append(AIEditOperation(
                    kind: .setSpeed(start: cs, end: ce, rate: safeRate),
                    reason: reason.isEmpty ? String(format: "%.2g× 배속 적용", safeRate) : reason
                ))

            case "refineSubtitle", "editSubtitle":
                guard let oneBased = rawOp.cueIndex, oneBased >= 1, oneBased <= cues.count,
                      let newText = rawOp.newText?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !newText.isEmpty else { continue }
                let cue = cues[oneBased - 1]
                guard cue.text.trimmingCharacters(in: .whitespacesAndNewlines) != newText else { continue }
                operations.append(AIEditOperation(
                    kind: .refineSubtitle(cueID: cue.id, originalText: cue.text, newText: newText),
                    reason: reason.isEmpty ? "자막 문구 다듬기 (#\(oneBased))" : reason
                ))

            case "highlightKeywords", "highlightSubtitle":
                guard let oneBased = rawOp.cueIndex, oneBased >= 1, oneBased <= cues.count else { continue }
                let cue = cues[oneBased - 1]
                let kws = (rawOp.keywords ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.count >= 2 && cue.text.localizedCaseInsensitiveContains($0) }
                guard !kws.isEmpty else { continue }
                operations.append(AIEditOperation(
                    kind: .highlightKeywords(cueID: cue.id, keywords: kws),
                    reason: reason.isEmpty ? "핵심어 강조: \(kws.joined(separator: ", "))" : reason
                ))

            case "splitLongSubtitles":
                let limit = min(40, max(10, rawOp.maxCharsPerLine ?? 22))
                operations.append(AIEditOperation(
                    kind: .splitLongSubtitles(maxCharsPerLine: limit),
                    reason: reason.isEmpty ? "긴 자막 \(limit)자 기준 자동 분할" : reason
                ))

            case "setAspectAndCrop", "setAspect":
                let preset = parseAspectPreset(rawOp.preset)
                let focus = rawOp.focusX ?? (preset == .shortForm9x16 ? detectedFaceFocusX : nil)
                operations.append(AIEditOperation(
                    kind: .setAspectAndCrop(preset: preset, focusX: focus),
                    reason: reason.isEmpty ? "\(preset.title) 화면 비율 적용" : reason
                ))

            case "setColorEffect", "setColor":
                let presetName = normalizeColorPresetName(rawOp.preset)
                operations.append(AIEditOperation(
                    kind: .setColorEffect(presetName: presetName),
                    reason: reason.isEmpty ? "\(presetName) 색감 필터 적용" : reason
                ))

            case "configureBGM", "setBGM":
                let duck = rawOp.ducking ?? true
                let vol = rawOp.volume.map { min(1.5, max(0, $0)) }
                operations.append(AIEditOperation(
                    kind: .configureBGM(ducking: duck, volume: vol),
                    reason: reason.isEmpty ? "BGM 오디오 밸런스 조정" : reason
                ))

            case "configureAudio", "audioMastering":
                let norm = rawOp.normalizeLoudness ?? true
                let duck = rawOp.ducking ?? true
                let vol = rawOp.volume.map { min(1.5, max(0, $0)) }
                let factor = rawOp.duckingFactor.map { min(0.85, max(0.15, $0)) }
                operations.append(AIEditOperation(
                    kind: .configureAudio(normalizeLoudness: norm, bgmDucking: duck, bgmVolume: vol, duckingFactor: factor),
                    reason: reason.isEmpty ? "오디오 마스터링(-16 LUFS) 및 BGM 밸런스 최적화" : reason
                ))

            default:
                continue
            }
        }

        var highlights: [AIHighlightCandidate] = []
        for rawH in raw.highlights ?? [] {
            guard let s = rawH.start, let e = rawH.end else { continue }
            let cs = min(maxDur, max(0, s))
            let ce = min(maxDur, max(cs, e))
            guard ce - cs >= 3.0 else { continue }
            let hookIntro: AITimeRange? = {
                guard let h = rawH.hookIntro, let hs = h.start, let he = h.end else { return nil }
                let hcs = min(maxDur, max(0, hs))
                let hce = min(maxDur, max(hcs, he))
                return (hce - hcs >= 0.8 && hce - hcs <= 8.0) ? AITimeRange(start: hcs, end: hce) : nil
            }()
            highlights.append(AIHighlightCandidate(
                title: (rawH.title ?? "하이라이트 클립").trimmingCharacters(in: .whitespacesAndNewlines),
                start: cs,
                end: ce,
                hookScore: rawH.hookScore ?? 82,
                reason: (rawH.reason ?? "핵심 하이라이트 구간").trimmingCharacters(in: .whitespacesAndNewlines),
                hookIntroRange: hookIntro
            ))
        }
        highlights.sort { $0.hookScore > $1.hookScore }

        let summary = (raw.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return AIEditPlan(
            summary: summary.isEmpty ? "AI 편집 계획이 생성되었습니다 (\(operations.count)개 작업)." : summary,
            operations: operations,
            highlights: highlights,
            engineLabel: engineLabel
        )
    }

    static func extractJSONObject(from raw: String) -> String {
        var cleaned = raw
        // <think>...</think> 사고 과정 제거
        while let start = cleaned.range(of: "<think>"),
              let end = cleaned.range(of: "</think>", range: start.upperBound..<cleaned.endIndex) {
            cleaned.removeSubrange(start.lowerBound..<end.upperBound)
        }
        // 마크다운 코드펜스 제거
        if let fenceStart = cleaned.range(of: "```json") {
            cleaned = String(cleaned[fenceStart.upperBound...])
            if let fenceEnd = cleaned.range(of: "```") {
                cleaned = String(cleaned[..<fenceEnd.lowerBound])
            }
        } else if let fenceStart = cleaned.range(of: "```") {
            cleaned = String(cleaned[fenceStart.upperBound...])
            if let fenceEnd = cleaned.range(of: "```") {
                cleaned = String(cleaned[..<fenceEnd.lowerBound])
            }
        }
        // 최외곽 { ... } 추출
        guard let firstBrace = cleaned.firstIndex(of: "{"),
              let lastBrace = cleaned.lastIndex(of: "}") ,
              firstBrace <= lastBrace else {
            return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(cleaned[firstBrace...lastBrace])
    }

    private static func repairTrailingCommas(_ json: String) -> String {
        json
            .replacingOccurrences(of: #",\s*\}"#, with: "}", options: .regularExpression)
            .replacingOccurrences(of: #",\s*\]"#, with: "]", options: .regularExpression)
    }

    private static func parseAspectPreset(_ raw: String?) -> VideoEditAspectPreset {
        let lower = (raw ?? "").lowercased()
        if lower.contains("9x16") || lower.contains("9:16") || lower.contains("short") || lower.contains("vertical") {
            return .shortForm9x16
        }
        if lower.contains("1x1") || lower.contains("1:1") || lower.contains("square") {
            return .square1x1
        }
        if lower.contains("16x9") || lower.contains("16:9") || lower.contains("landscape") {
            return .landscape16x9
        }
        return .original
    }

    private static func normalizeColorPresetName(_ raw: String?) -> String {
        let lower = (raw ?? "").lowercased()
        if lower.contains("vivid") || lower.contains("선명") { return "vivid" }
        if lower.contains("warm") || lower.contains("따뜻") { return "warm" }
        if lower.contains("cinema") || lower.contains("시네마") || lower.contains("film") { return "cinema" }
        if lower.contains("mono") || lower.contains("흑백") || lower.contains("bw") { return "monochrome" }
        return "original"
    }
}

// MARK: - 결정론적 AI 편집 계획 실행기

public enum AIEditPlanExecutor {
    /// 적용 전 예상 결과 길이(초)를 정확히 시뮬레이션합니다.
    public static func estimateResultDuration(for plan: AIEditPlan, on project: VideoEditProject) -> TimeInterval {
        apply(plan, to: project, rippleSubtitles: false).project.totalDuration
    }

    /// 활성화된(`isEnabled == true`) 편집 연산들을 비파괴적으로 적용해 새 `VideoEditProject`를 반환합니다.
    public static func apply(
        _ plan: AIEditPlan,
        to project: VideoEditProject,
        rippleSubtitles: Bool = true
    ) -> (project: VideoEditProject, appliedCount: Int) {
        let enabledOps = plan.operations.filter(\.isEnabled)
        guard !enabledOps.isEmpty else { return (project, 0) }

        var updated = project
        var appliedCount = 0

        // 1) 자막 텍스트 교정 & 핵심 키워드 강조 (타임라인 컷 전, 기존 cueID 기준)
        for op in enabledOps {
            switch op.kind {
            case .refineSubtitle(let cueID, _, let newText):
                for trackIndex in updated.subtitleTracks.indices {
                    if let cueIndex = updated.subtitleTracks[trackIndex].cues.firstIndex(where: { $0.id == cueID }) {
                        updated.subtitleTracks[trackIndex].cues[cueIndex].text = newText
                        appliedCount += 1
                        break
                    }
                }
            case .highlightKeywords(let cueID, let keywords):
                for trackIndex in updated.subtitleTracks.indices {
                    if let cueIndex = updated.subtitleTracks[trackIndex].cues.firstIndex(where: { $0.id == cueID }) {
                        updated.subtitleTracks[trackIndex].cues[cueIndex].highlightedKeywords = keywords
                        appliedCount += 1
                        break
                    }
                }
            default:
                break
            }
        }

        // 2) 긴 자막 자동 분할
        for op in enabledOps {
            if case .splitLongSubtitles(let maxChars) = op.kind {
                let splitResult = splitLongCues(in: updated, maxCharsPerLine: maxChars)
                if splitResult.changed {
                    updated = splitResult.project
                    appliedCount += 1
                }
            }
        }

        // 3) 핵심 구간 유지(keepRanges) 우선 적용 — 존재하면 cutRange 대신 keepRanges로 타임라인 재구성
        let keepOps = enabledOps.compactMap { op -> [AITimeRange]? in
            if case .keepRanges(let ranges) = op.kind { return ranges }
            return nil
        }
        if let ranges = keepOps.first, !ranges.isEmpty {
            let kept = rebuildProjectKeeping(ranges: ranges, from: updated, rippleSubtitles: rippleSubtitles)
            if !kept.clips.isEmpty {
                updated = kept
                appliedCount += 1
            }
        } else {
            // 4) 개별 삭제 구간(cutRange): 겹치는 구간을 병합하고 뒤에서 앞으로 역순 적용
            let rawCuts = enabledOps.compactMap { op -> AITimeRange? in
                if case .cutRange(let start, let end) = op.kind {
                    return AITimeRange(start: start, end: end)
                }
                return nil
            }
            let mergedCuts = mergeOverlappingRanges(rawCuts)
            if !mergedCuts.isEmpty {
                for cut in mergedCuts.reversed() {
                    let before = updated
                    updated = removeTimelineRange(from: updated, start: cut.start, end: cut.end, rippleSubtitles: rippleSubtitles)
                    if updated.clips != before.clips {
                        appliedCount += 1
                    }
                }
            }
        }

        // 5) 구간 배속 적용 (뒤에서 앞으로 분할 후 속도 변경)
        let speedOps = enabledOps.compactMap { op -> (TimeInterval, TimeInterval, Double)? in
            if case .setSpeed(let start, let end, let rate) = op.kind { return (start, end, rate) }
            return nil
        }.sorted { $0.0 > $1.0 }
        for (start, end, rate) in speedOps {
            let next = applySpeedRange(in: updated, start: start, end: end, rate: rate, rippleSubtitles: rippleSubtitles)
            if next != updated {
                updated = next
                appliedCount += 1
            }
        }

        // 6) 화면 비율 & 얼굴 중심 크롭
        for op in enabledOps {
            if case .setAspectAndCrop(let preset, let focusX) = op.kind {
                updated.aspectPreset = preset
                if let focusX {
                    updated.cropFocusX = min(1, max(0, focusX))
                }
                appliedCount += 1
            }
        }

        // 7) 색감 필터 프리셋
        for op in enabledOps {
            if case .setColorEffect(let presetName) = op.kind {
                switch presetName.lowercased() {
                case "vivid": updated.colorEffect = .vivid
                case "warm": updated.colorEffect = .warm
                case "cinema": updated.colorEffect = .cinema
                case "monochrome": updated.colorEffect = .monochrome
                default: updated.colorEffect = VideoEditColorEffect()
                }
                appliedCount += 1
            }
        }

        // 8) BGM 오디오 믹싱/덕킹 & -16 LUFS 라우드니스 정규화
        for op in enabledOps {
            switch op.kind {
            case .configureBGM(let ducking, let volume):
                if var bgm = updated.bgmTrack {
                    bgm.duckDuringSubtitles = ducking
                    if let volume { bgm.volume = min(1.5, max(0, volume)) }
                    updated.bgmTrack = bgm
                    appliedCount += 1
                }
            case .configureAudio(let normalizeLoudness, let bgmDucking, let bgmVolume, let duckingFactor):
                updated.exportOptions.normalizeLoudness = normalizeLoudness
                if var bgm = updated.bgmTrack {
                    bgm.duckDuringSubtitles = bgmDucking
                    if let bgmVolume { bgm.volume = min(1.5, max(0, bgmVolume)) }
                    if let duckingFactor { bgm.duckingFactor = min(0.85, max(0.15, duckingFactor)) }
                    updated.bgmTrack = bgm
                }
                appliedCount += 1
            default:
                break
            }
        }

        if appliedCount > 0 {
            updated.updatedAt = .now
        }
        return (updated, appliedCount)
    }

    // MARK: - 내부 타임라인 조작 헬퍼

    static func mergeOverlappingRanges(_ ranges: [AITimeRange], gapTolerance: TimeInterval = 0.08) -> [AITimeRange] {
        let sorted = ranges.filter { $0.duration >= EditTimelineEngine.minimumClipDuration }.sorted { $0.start < $1.start }
        var merged: [AITimeRange] = []
        for r in sorted {
            if var last = merged.last, r.start <= last.end + gapTolerance {
                last.end = max(last.end, r.end)
                merged[merged.count - 1] = last
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    /// 현재 타임라인에서 `[start, end]` 구간을 잘라내고(분할 후 삭제) 남은 클립과 자막을 이어 붙입니다.
    private static func removeTimelineRange(
        from project: VideoEditProject,
        start: TimeInterval,
        end: TimeInterval,
        rippleSubtitles: Bool
    ) -> VideoEditProject {
        let total = project.totalDuration
        let cutStart = min(total, max(0, start))
        let cutEnd = min(total, max(cutStart, end))
        guard cutEnd - cutStart >= EditTimelineEngine.minimumClipDuration else { return project }
        // 전체 영상을 다 지우는 실수는 방지합니다.
        guard cutEnd - cutStart < total - EditTimelineEngine.minimumClipDuration else { return project }

        var keepRanges: [AITimeRange] = []
        if cutStart >= EditTimelineEngine.minimumClipDuration {
            keepRanges.append(AITimeRange(start: 0, end: cutStart))
        }
        if total - cutEnd >= EditTimelineEngine.minimumClipDuration {
            keepRanges.append(AITimeRange(start: cutEnd, end: total))
        }
        guard !keepRanges.isEmpty else { return project }
        return rebuildProjectKeeping(ranges: keepRanges, from: project, rippleSubtitles: rippleSubtitles)
    }

    /// 지정된 타임라인 구간들(`ranges`)을 순서대로 추출해 새 클립 배열과 리매핑된 자막 트랙을 구성합니다.
    /// (Hook Intro를 맨 앞에 두는 비순차적 순서도 지원합니다.)
    private static func rebuildProjectKeeping(
        ranges: [AITimeRange],
        from project: VideoEditProject,
        rippleSubtitles: Bool
    ) -> VideoEditProject {
        let placements = EditTimelineEngine.clipPlacements(in: project.clips)
        guard !placements.isEmpty else { return project }

        var newClips: [VideoClipSegment] = []
        var segmentMappings: [(oldStart: TimeInterval, oldEnd: TimeInterval, newStart: TimeInterval)] = []
        var newCursor: TimeInterval = 0

        for range in ranges {
            guard range.duration >= EditTimelineEngine.minimumClipDuration else { continue }
            var rangeEmittedDuration: TimeInterval = 0
            for placement in placements {
                let overlapStart = max(range.start, placement.timelineStart)
                let overlapEnd = min(range.end, placement.timelineEnd)
                let overlapDur = overlapEnd - overlapStart
                guard overlapDur >= EditTimelineEngine.minimumClipDuration else { continue }

                let clip = placement.clip
                let newSourceStart = clip.sourceStart + (overlapStart - placement.timelineStart) * clip.playbackRate
                let newSourceEnd = min(clip.sourceEnd, clip.sourceStart + (overlapEnd - placement.timelineStart) * clip.playbackRate)
                guard newSourceEnd - newSourceStart >= EditTimelineEngine.minimumClipDuration else { continue }

                var sliced = VideoClipSegment(
                    sourcePath: clip.sourcePath,
                    displayName: clip.displayName,
                    sourceDuration: clip.sourceDuration,
                    sourceStart: newSourceStart,
                    sourceEnd: newSourceEnd,
                    playbackRate: clip.playbackRate,
                    volume: clip.volume,
                    isMuted: clip.isMuted,
                    fadeInDuration: 0,
                    fadeOutDuration: 0
                )
                sliced.detachedAudioID = clip.detachedAudioID
                // 경계 보존
                if abs(newSourceStart - clip.sourceStart) < 0.01 { sliced.fadeInDuration = clip.fadeInDuration }
                if abs(newSourceEnd - clip.sourceEnd) < 0.01 { sliced.fadeOutDuration = clip.fadeOutDuration }

                newClips.append(sliced)
                segmentMappings.append((overlapStart, overlapEnd, newCursor + rangeEmittedDuration))
                rangeEmittedDuration += sliced.effectiveDuration
            }
            newCursor += rangeEmittedDuration
        }

        guard !newClips.isEmpty else { return project }

        var updated = project
        updated.clips = newClips

        if rippleSubtitles {
            updated.subtitleTracks = project.subtitleTracks.map { track in
                var remappedTrack = track
                var remappedCues: [EditableSubtitleCue] = []
                for mapping in segmentMappings {
                    for cue in track.cues {
                        let oStart = max(cue.startTime, mapping.oldStart)
                        let oEnd = min(cue.endTime, mapping.oldEnd)
                        guard oEnd - oStart >= EditTimelineEngine.minimumCueDuration else { continue }
                        let newStart = mapping.newStart + (oStart - mapping.oldStart)
                        let newEnd = mapping.newStart + (oEnd - mapping.oldStart)
                        remappedCues.append(EditableSubtitleCue(
                            startTime: newStart,
                            endTime: newEnd,
                            text: cue.text,
                            speaker: cue.speaker,
                            highlightedKeywords: cue.highlightedKeywords
                        ))
                    }
                }
                remappedTrack.cues = remappedCues.sorted { $0.startTime < $1.startTime }
                return remappedTrack
            }
        }
        return updated
    }

    private static func applySpeedRange(
        in project: VideoEditProject,
        start: TimeInterval,
        end: TimeInterval,
        rate: Double,
        rippleSubtitles: Bool
    ) -> VideoEditProject {
        let clampedRate = min(3.0, max(0.25, rate))
        var updated = project
        if end < updated.totalDuration - EditTimelineEngine.minimumClipDuration {
            updated = EditTimelineEngine.splitClip(in: updated, at: end).project
        }
        if start > EditTimelineEngine.minimumClipDuration {
            updated = EditTimelineEngine.splitClip(in: updated, at: start).project
        }

        let placements = EditTimelineEngine.clipPlacements(in: updated.clips)
        var changed = false
        for placement in placements {
            let mid = (placement.timelineStart + placement.timelineEnd) / 2
            if mid >= start - 0.02 && mid <= end + 0.02 {
                let oldDur = updated.clips[placement.clipIndex].effectiveDuration
                updated.clips[placement.clipIndex].playbackRate = clampedRate
                let newDur = updated.clips[placement.clipIndex].effectiveDuration
                let delta = newDur - oldDur
                changed = true
                if rippleSubtitles, abs(delta) > 0.005 {
                    let ratio = newDur / max(0.01, oldDur)
                    updated.subtitleTracks = updated.subtitleTracks.map { track in
                        var mod = track
                        mod.cues = track.cues.map { cue in
                            var c = cue
                            if c.startTime >= placement.timelineEnd {
                                c.startTime = max(0, c.startTime + delta)
                                c.endTime = max(c.startTime + EditTimelineEngine.minimumCueDuration, c.endTime + delta)
                            } else if c.endTime > placement.timelineStart && c.startTime < placement.timelineEnd {
                                let localStart = max(0, c.startTime - placement.timelineStart) * ratio
                                let localEnd = min(oldDur, c.endTime - placement.timelineStart) * ratio
                                c.startTime = placement.timelineStart + localStart
                                c.endTime = max(c.startTime + EditTimelineEngine.minimumCueDuration, placement.timelineStart + localEnd)
                            }
                            return c
                        }
                        return mod
                    }
                }
            }
        }
        return changed ? updated : project
    }

    private static func splitLongCues(
        in project: VideoEditProject,
        maxCharsPerLine: Int
    ) -> (project: VideoEditProject, changed: Bool) {
        let limit = max(10, maxCharsPerLine)
        var updated = project
        var changed = false

        for trackIdx in updated.subtitleTracks.indices {
            var nextCues: [EditableSubtitleCue] = []
            for cue in updated.subtitleTracks[trackIdx].cues {
                let text = cue.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.count > limit * 2, cue.duration >= EditTimelineEngine.minimumCueDuration * 2 else {
                    if text.count > limit, !cue.text.contains("\n") {
                        // 단일 자막 내 2줄 줄바꿈으로 가독성 향상
                        var wrapped = cue
                        wrapped.text = wrapIntoTwoLines(text)
                        if wrapped.text != cue.text { changed = true }
                        nextCues.append(wrapped)
                    } else {
                        nextCues.append(cue)
                    }
                    continue
                }
                // 매우 긴 자막은 시간 비례로 2개 자막으로 분할
                let parts = splitTextBalanced(text)
                if parts.count == 2 {
                    let ratio = Double(parts[0].count) / Double(max(1, parts[0].count + parts[1].count))
                    let splitTime = cue.startTime + cue.duration * min(0.8, max(0.2, ratio))
                    nextCues.append(EditableSubtitleCue(startTime: cue.startTime, endTime: splitTime, text: parts[0], speaker: cue.speaker))
                    nextCues.append(EditableSubtitleCue(startTime: splitTime, endTime: cue.endTime, text: parts[1], speaker: cue.speaker))
                    changed = true
                } else {
                    nextCues.append(cue)
                }
            }
            updated.subtitleTracks[trackIdx].cues = nextCues
        }
        return (updated, changed)
    }

    private static func wrapIntoTwoLines(_ text: String) -> String {
        let parts = splitTextBalanced(text)
        return parts.joined(separator: "\n")
    }

    private static func splitTextBalanced(_ text: String) -> [String] {
        let words = text.split(separator: " ").map(String.init)
        guard words.count >= 2 else { return [text] }
        let target = text.count / 2
        var bestIdx = 1
        var bestDiff = Int.max
        var running = 0
        for i in 0..<(words.count - 1) {
            running += words[i].count + (i > 0 ? 1 : 0)
            let diff = abs(running - target)
            if diff < bestDiff {
                bestDiff = diff
                bestIdx = i + 1
            }
        }
        let left = words[0..<bestIdx].joined(separator: " ")
        let right = words[bestIdx...].joined(separator: " ")
        return [left, right]
    }
}
