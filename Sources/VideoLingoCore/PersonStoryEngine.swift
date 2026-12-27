import Accelerate
import Foundation

// MARK: - 인물 얼굴 인식 & 스토리 편집 모델 (VideoLingoCore)

/// 영상 프레임에서 감지된 단일 얼굴 샘플입니다.
public struct FaceSample: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var sourcePath: String
    public var sourceDuration: TimeInterval
    public var timestamp: TimeInterval
    /// 좌하단 원점(Vision) 또는 정규화 좌표의 가로 중심(0.0 왼쪽 ~ 1.0 오른쪽).
    public var faceCenterX: Double
    /// 정규화 좌표의 세로 중심(0.0 하단 ~ 1.0 상단).
    public var faceCenterY: Double
    /// 얼굴 영역 크기 비중 (width * height, 0.0 ~ 1.0).
    public var faceArea: Double
    /// 좌우 고개 회전각(라디안, 0 = 정면).
    public var yawRadians: Double
    /// Apple Vision 얼굴 캡처 품질(0.0 ~ 1.0). 높을수록 정면·선명한 얼굴.
    public var captureQuality: Double
    /// L2 정규화된 얼굴 특징 임베딩 벡터 (CoreML ArcFace/MobileFaceNet 또는 눈·입 정렬 Vision).
    public var embedding: [Float]
    /// 대표 썸네일 후보용 경량 JPEG 데이터 (선택).
    public var thumbnailJPEGData: Data?

    public init(
        id: UUID = UUID(),
        sourcePath: String,
        sourceDuration: TimeInterval,
        timestamp: TimeInterval,
        faceCenterX: Double = 0.5,
        faceCenterY: Double = 0.5,
        faceArea: Double = 0.05,
        yawRadians: Double = 0,
        captureQuality: Double = 0.5,
        embedding: [Float],
        thumbnailJPEGData: Data? = nil
    ) {
        self.id = id
        self.sourcePath = sourcePath
        self.sourceDuration = max(0.1, sourceDuration.isFinite ? sourceDuration : 0.1)
        self.timestamp = max(0, timestamp.isFinite ? timestamp : 0)
        self.faceCenterX = min(1, max(0, faceCenterX.isFinite ? faceCenterX : 0.5))
        self.faceCenterY = min(1, max(0, faceCenterY.isFinite ? faceCenterY : 0.5))
        self.faceArea = min(1, max(0, faceArea.isFinite ? faceArea : 0.05))
        self.yawRadians = yawRadians.isFinite ? yawRadians : 0
        self.captureQuality = min(1, max(0, captureQuality.isFinite ? captureQuality : 0.5))
        self.embedding = PersonStoryEngine.l2Normalize(embedding)
        self.thumbnailJPEGData = thumbnailJPEGData
    }
}

/// 특정 인물이 한 영상 소스에서 연속 출연하는 구간입니다.
public struct PersonAppearanceSegment: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var sourcePath: String
    public var sourceDuration: TimeInterval
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var averageFaceFocusX: Double
    public var peakQuality: Double
    public var sampleCount: Int
    public var transcriptSnippet: String

    public init(
        id: UUID = UUID(),
        sourcePath: String,
        sourceDuration: TimeInterval,
        startTime: TimeInterval,
        endTime: TimeInterval,
        averageFaceFocusX: Double = 0.5,
        peakQuality: Double = 0.5,
        sampleCount: Int = 1,
        transcriptSnippet: String = ""
    ) {
        let safeDur = max(0.1, sourceDuration.isFinite ? sourceDuration : 0.1)
        let s = min(max(0, startTime.isFinite ? startTime : 0), max(0, safeDur - 0.1))
        let e = min(safeDur, max(s + 0.1, endTime.isFinite ? endTime : safeDur))
        self.id = id
        self.sourcePath = sourcePath
        self.sourceDuration = safeDur
        self.startTime = s
        self.endTime = e
        self.averageFaceFocusX = min(1, max(0, averageFaceFocusX.isFinite ? averageFaceFocusX : 0.5))
        self.peakQuality = min(1, max(0, peakQuality.isFinite ? peakQuality : 0.5))
        self.sampleCount = max(1, sampleCount)
        self.transcriptSnippet = transcriptSnippet
    }

    public var duration: TimeInterval { max(0.1, endTime - startTime) }
}

/// 인물 인식 방식 선택입니다.
public enum PersonRecognitionMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case face
    case voice
    case faceAndVoice

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .face: "얼굴"
        case .voice: "목소리"
        case .faceAndVoice: "얼굴+목소리"
        }
    }

    public var symbol: String {
        switch self {
        case .face: "faceid"
        case .voice: "waveform"
        case .faceAndVoice: "person.wave.2"
        }
    }
}

/// 인물이 어떤 신호로 인식되었는지 나타냅니다.
public enum PersonRecognitionKind: String, Codable, Sendable, Equatable {
    case face
    case voice
    case combined

    public var badgeLabel: String {
        switch self {
        case .face: "얼굴"
        case .voice: "목소리"
        case .combined: "얼굴+목소리"
        }
    }
}

/// 인물 캡쳐 구간의 시작·종료 경계를 결정하는 방식입니다.
public enum PersonCaptureBoundaryMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case fixedTime
    case dialogueSentence

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fixedTime: "시간 기준"
        case .dialogueSentence: "대사 끝 기준"
        }
    }
}

/// 오디오 파형(또는 화자 분리 자막)에서 추출된 단일 발화 음색 샘플입니다.
public struct VoiceSample: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var sourcePath: String
    public var sourceDuration: TimeInterval
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var averageEnergy: Double
    public var estimatedPitchHz: Double
    public var speakerTag: String?
    public var embedding: [Float]

    public init(
        id: UUID = UUID(),
        sourcePath: String,
        sourceDuration: TimeInterval,
        startTime: TimeInterval,
        endTime: TimeInterval,
        averageEnergy: Double = 0.5,
        estimatedPitchHz: Double = 0,
        speakerTag: String? = nil,
        embedding: [Float]
    ) {
        let safeDur = max(0.1, sourceDuration.isFinite ? sourceDuration : 0.1)
        let s = min(max(0, startTime.isFinite ? startTime : 0), max(0, safeDur - 0.1))
        let e = min(safeDur, max(s + 0.1, endTime.isFinite ? endTime : safeDur))
        self.id = id
        self.sourcePath = sourcePath
        self.sourceDuration = safeDur
        self.startTime = s
        self.endTime = e
        self.averageEnergy = max(0, averageEnergy.isFinite ? averageEnergy : 0.5)
        self.estimatedPitchHz = max(0, estimatedPitchHz.isFinite ? estimatedPitchHz : 0)
        self.speakerTag = speakerTag
        self.embedding = PersonStoryEngine.l2Normalize(embedding)
    }
}

/// 얼굴 또는 목소리 임베딩 클러스터링으로 구분된 인물 프로필입니다.
public struct RecognizedPerson: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var colorHex: String
    public var recognitionKind: PersonRecognitionKind
    public var thumbnailJPEGData: Data?
    public var appearances: [PersonAppearanceSegment]
    public var centroidEmbedding: [Float]
    public var faceBackend: String?
    /// 누구인지에 대한 공개 정보(찾거나 직접 입력).
    public var profile: PersonProfile?
    /// 얼굴 뱅크에서 같은 사람으로 본 항목.
    public var bankID: UUID?

    public init(
        id: UUID = UUID(),
        name: String,
        colorHex: String,
        recognitionKind: PersonRecognitionKind = .face,
        thumbnailJPEGData: Data? = nil,
        appearances: [PersonAppearanceSegment] = [],
        centroidEmbedding: [Float] = [],
        profile: PersonProfile? = nil
    ) {
        self.id = id
        self.profile = profile
        self.name = name
        self.colorHex = colorHex
        self.recognitionKind = recognitionKind
        self.thumbnailJPEGData = thumbnailJPEGData
        self.appearances = appearances.sorted {
            if $0.sourcePath != $1.sourcePath { return $0.sourcePath < $1.sourcePath }
            return $0.startTime < $1.startTime
        }
        self.centroidEmbedding = PersonStoryEngine.l2Normalize(centroidEmbedding)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, colorHex, recognitionKind, thumbnailJPEGData, appearances, centroidEmbedding, profile, faceBackend, bankID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        colorHex = try c.decode(String.self, forKey: .colorHex)
        recognitionKind = try c.decodeIfPresent(PersonRecognitionKind.self, forKey: .recognitionKind) ?? .face
        thumbnailJPEGData = try c.decodeIfPresent(Data.self, forKey: .thumbnailJPEGData)
        appearances = try c.decodeIfPresent([PersonAppearanceSegment].self, forKey: .appearances) ?? []
        faceBackend = try c.decodeIfPresent(String.self, forKey: .faceBackend)
        centroidEmbedding = try c.decodeIfPresent([Float].self, forKey: .centroidEmbedding) ?? []
        profile = try c.decodeIfPresent(PersonProfile.self, forKey: .profile)
        bankID = try c.decodeIfPresent(UUID.self, forKey: .bankID)
    }

    public var totalScreenTime: TimeInterval {
        appearances.reduce(0) { $0 + $1.duration }
    }

    public var averageFocusX: Double {
        guard !appearances.isEmpty else { return 0.5 }
        let weighted = appearances.reduce(0.0) { $0 + $1.averageFaceFocusX * $1.duration }
        let total = max(0.001, totalScreenTime)
        return min(1, max(0, weighted / total))
    }
}

/// 인물 기반 스토리 자동 편성 템플릿입니다.
public enum PersonStoryTemplate: String, Codable, Sendable, CaseIterable, Identifiable {
    case spotlight
    case dialogue
    case chronological
    case aiNarrative

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .spotlight: "주인공 하이라이트"
        case .dialogue: "인물 교차 대화"
        case .chronological: "시간순 스토리"
        case .aiNarrative: "AI 기승전결"
        }
    }

    public var shortTitle: String {
        switch self {
        case .spotlight: "하이라이트"
        case .dialogue: "교차 대화"
        case .chronological: "시간순"
        case .aiNarrative: "AI 스토리"
        }
    }

    public var symbol: String {
        switch self {
        case .spotlight: "star.circle"
        case .dialogue: "person.2.wave.2"
        case .chronological: "clock.arrow.circlepath"
        case .aiNarrative: "sparkles"
        }
    }

    public var description: String {
        switch self {
        case .spotlight: "선택한 인물이 가장 돋보이는 핵심 장면만 모아 하이라이트를 만듭니다."
        case .dialogue: "선택한 2명 이상의 인물을 번갈아 교차 편집해 대화 흐름을 살립니다."
        case .chronological: "선택한 인물의 출연 장면을 원래 시간 순서대로 깔끔하게 이어 붙입니다."
        case .aiNarrative: "인물 출연 구간과 자막 대사를 LLM이 분석해 기승전결 스토리를 편성합니다."
        }
    }
}

/// 스토리보드의 개별 장면(비트)입니다.
public struct PersonStoryBeat: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var personID: UUID?
    public var personName: String
    public var colorHex: String
    public var sourcePath: String
    public var sourceDuration: TimeInterval
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var title: String
    public var note: String
    public var transition: VideoTransitionType
    public var faceFocusX: Double

    public init(
        id: UUID = UUID(),
        personID: UUID? = nil,
        personName: String,
        colorHex: String = "#3B82F6",
        sourcePath: String,
        sourceDuration: TimeInterval,
        startTime: TimeInterval,
        endTime: TimeInterval,
        title: String,
        note: String = "",
        transition: VideoTransitionType = .none,
        faceFocusX: Double = 0.5
    ) {
        let safeDur = max(0.1, sourceDuration.isFinite ? sourceDuration : 0.1)
        let s = min(max(0, startTime.isFinite ? startTime : 0), max(0, safeDur - 0.1))
        let e = min(safeDur, max(s + 0.1, endTime.isFinite ? endTime : safeDur))
        self.id = id
        self.personID = personID
        self.personName = personName
        self.colorHex = colorHex
        self.sourcePath = sourcePath
        self.sourceDuration = safeDur
        self.startTime = s
        self.endTime = e
        self.title = title
        self.note = note
        self.transition = transition
        self.faceFocusX = min(1, max(0, faceFocusX.isFinite ? faceFocusX : 0.5))
    }

    public var duration: TimeInterval { max(0.1, endTime - startTime) }
}

/// 편집 타임라인에 적용하기 전에 검토·순서 조정할 수 있는 인물 스토리 초안입니다.
public struct PersonStoryDraft: Codable, Sendable, Equatable {
    public var title: String
    public var template: PersonStoryTemplate
    public var summary: String
    public var beats: [PersonStoryBeat]

    public init(
        title: String = "인물 스토리",
        template: PersonStoryTemplate = .spotlight,
        summary: String = "",
        beats: [PersonStoryBeat] = []
    ) {
        self.title = title
        self.template = template
        self.summary = summary
        self.beats = beats
    }

    public var totalDuration: TimeInterval {
        beats.reduce(0) { $0 + $1.duration }
    }
}

// MARK: - 순수 함수 인물 클러스터링 & 스토리 편성 엔진

public enum PersonStoryEngine {
    public static let personPaletteHexes: [String] = [
        "#3B82F6", // Blue
        "#EC4899", // Pink
        "#10B981", // Emerald
        "#F59E0B", // Amber
        "#8B5CF6", // Violet
        "#06B6D4", // Cyan
        "#EF4444", // Red
        "#84CC16"  // Lime
    ]

    public static func l2Normalize(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return [] }
        var sumSq: Float = 0
        for v in vector where v.isFinite {
            sumSq += v * v
        }
        guard sumSq > 1e-12 else { return vector.map { _ in 0 } }
        let inv = 1.0 / sqrt(sumSq)
        return vector.map { $0.isFinite ? $0 * inv : 0 }
    }

    /// 두 L2 정규화 임베딩 벡터 사이의 코사인 거리 (0.0 동일 ~ 2.0 정반대).
    public static func cosineDistance(_ a: [Float], _ b: [Float]) -> Float {
        guard !a.isEmpty, a.count == b.count else { return 2.0 }
        return max(0, min(2, 1 - vDSP.dot(a, b)))
    }

    /// 감지된 얼굴 샘플을 [1단계: 시공간 트랙릿 연결(Must-Link)] → [2단계: 동시 등장 제약(Cannot-Link) + 평균 연결 계층적 클러스터링(HAC)]으로
    /// 고정밀 인물 분류합니다.
    public static func clusterFaces(
        _ samples: [FaceSample],
        distanceThreshold: Float = 0.24,
        mergeGapSeconds: TimeInterval = 2.5,
        minAppearanceDuration: TimeInterval = 0.8,
        padSeconds: TimeInterval = 0.4,
        boundaryMode: PersonCaptureBoundaryMode = .fixedTime,
        transcriptsBySource: [String: [EditableSubtitleCue]] = [:]
    ) -> [RecognizedPerson] {
        let validSamples = samples.filter { !$0.embedding.isEmpty }
        guard !validSamples.isEmpty else { return [] }

        let clampedThreshold = max(0.04, min(1.2, distanceThreshold))

        // 1단계: 연속 프레임의 인접 얼굴을 트랙릿(Tracklet)으로 묶고 품질 가중 평균 임베딩을 계산합니다.
        struct FaceTracklet {
            var samples: [FaceSample]
            var embedding: [Float]
            var bestThumbnail: Data?
            var bestScore: Double
            var frameKeys: Set<String>
        }

        func frameKey(for s: FaceSample) -> String {
            "\(s.sourcePath)#\(Int((s.timestamp * 10).rounded()))"
        }

        func sampleQualityScore(_ s: FaceSample) -> Double {
            let yawPenalty = max(0.3, 1.0 - min(0.7, abs(s.yawRadians) * 0.7))
            return (s.captureQuality * 0.65 + min(1.0, s.faceArea * 6.0) * 0.35) * yawPenalty
        }

        func weightedMeanEmbedding(_ items: [FaceSample]) -> [Float] {
            guard let first = items.first, !first.embedding.isEmpty else { return [] }
            let dim = first.embedding.count
            var sum = [Float](repeating: 0, count: dim)
            for item in items where item.embedding.count == dim {
                // 방향만 쓰므로 무게의 합으로 나누지 않고 마지막에 길이를 1로 맞춥니다.
                vDSP.add(multiplication: (item.embedding, Float(max(0.1, sampleQualityScore(item)))), sum, result: &sum)
            }
            return l2Normalize(sum)
        }

        var tracklets: [FaceTracklet] = []
        let bySource = Dictionary(grouping: validSamples, by: \.sourcePath)
        let trackletDistCap = min(0.65, max(0.28, clampedThreshold * 1.45))

        for (_, srcSamples) in bySource {
            let chrono = srcSamples.sorted { $0.timestamp < $1.timestamp }
            var openTracklets: [FaceTracklet] = []

            for sample in chrono {
                let fk = frameKey(for: sample)
                var bestIdx: Int?
                var bestScoreDist: Float = .greatestFiniteMagnitude

                for idx in openTracklets.indices {
                    guard !openTracklets[idx].frameKeys.contains(fk),
                          let last = openTracklets[idx].samples.last
                    else { continue }
                    let dt = sample.timestamp - last.timestamp
                    guard dt > 0.05 && dt <= 1.8 else { continue }

                    let spatialDist = hypot(sample.faceCenterX - last.faceCenterX, sample.faceCenterY - last.faceCenterY)
                    guard spatialDist <= 0.16 else { continue }

                    let areaRatio = sample.faceArea / max(0.0005, last.faceArea)
                    guard areaRatio >= 0.45 && areaRatio <= 2.25 else { continue }

                    let embDist = cosineDistance(sample.embedding, openTracklets[idx].embedding)
                    guard embDist <= trackletDistCap else { continue }

                    let combined = embDist + Float(spatialDist) * 0.5
                    if combined < bestScoreDist {
                        bestScoreDist = combined
                        bestIdx = idx
                    }
                }

                let score = sampleQualityScore(sample)
                if let idx = bestIdx {
                    openTracklets[idx].samples.append(sample)
                    openTracklets[idx].frameKeys.insert(fk)
                    openTracklets[idx].embedding = weightedMeanEmbedding(openTracklets[idx].samples)
                    if let thumb = sample.thumbnailJPEGData,
                       openTracklets[idx].bestThumbnail == nil || score > openTracklets[idx].bestScore {
                        openTracklets[idx].bestThumbnail = thumb
                        openTracklets[idx].bestScore = score
                    }
                } else {
                    openTracklets.append(FaceTracklet(
                        samples: [sample],
                        embedding: sample.embedding,
                        bestThumbnail: sample.thumbnailJPEGData,
                        bestScore: score,
                        frameKeys: [fk]
                    ))
                }
            }
            tracklets.append(contentsOf: openTracklets)
        }

        // 2단계: 동시 등장 Cannot-Link 제약을 지키는 Average-Linkage HAC(계층적 병합 클러스터링)
        struct HACCluster {
            var trackletIndices: [Int]
            var samples: [FaceSample]
            var centroid: [Float]
            var bestThumbnail: Data?
            var bestScore: Double
        }

        let n = tracklets.count
        var clusters: [HACCluster] = tracklets.enumerated().map { idx, t in
            HACCluster(
                trackletIndices: [idx],
                samples: t.samples,
                centroid: t.embedding,
                bestThumbnail: t.bestThumbnail,
                bestScore: t.bestScore
            )
        }
        // 묶음 사이의 거리 합과 '합칠 수 없음'을 표로 들고 있다가 합칠 때 그 줄만 고칩니다.
        // 매번 모든 쌍을 다시 재면 얼굴이 천 장 가까운 긴 영상에서 끝나지 않습니다.
        var distSum = [Float](repeating: 0, count: n * n)
        var centroidFar = [Bool](repeating: false, count: n * n)
        var cannotLink = [Bool](repeating: false, count: n * n)
        let centroidCap = clampedThreshold * 1.25
        for i in 0..<n {
            for j in (i + 1)..<max(n, i + 1) {
                let d = cosineDistance(tracklets[i].embedding, tracklets[j].embedding)
                distSum[i * n + j] = d
                distSum[j * n + i] = d
                centroidFar[i * n + j] = d > centroidCap
                centroidFar[j * n + i] = d > centroidCap
            }
        }
        var trackletsByFrame: [String: [Int]] = [:]
        for (i, t) in tracklets.enumerated() { for key in t.frameKeys { trackletsByFrame[key, default: []].append(i) } }
        // Cannot-Link: 같은 프레임에 동시 등장한 두 얼굴은 절대 같은 인물로 합치지 않습니다!
        for together in trackletsByFrame.values where together.count > 1 {
            for a in together { for b in together where a != b { cannotLink[a * n + b] = true } }
        }

        var alive = [Bool](repeating: true, count: n)
        /// 줄마다 자기보다 뒤에 있는 묶음 중 평균 거리가 가장 가까운 것.
        var nearest = [(index: Int, distance: Float)](repeating: (-1, .greatestFiniteMagnitude), count: n)
        func average(_ i: Int, _ j: Int) -> Float? {
            guard !cannotLink[i * n + j], !centroidFar[i * n + j] else { return nil }
            return distSum[i * n + j] / Float(clusters[i].trackletIndices.count * clusters[j].trackletIndices.count)
        }
        func refreshNearest(_ i: Int) {
            nearest[i] = (-1, .greatestFiniteMagnitude)
            for j in (i + 1)..<max(n, i + 1) where alive[j] {
                if let d = average(i, j), d < nearest[i].distance { nearest[i] = (j, d) }
            }
        }
        for i in 0..<n { refreshNearest(i) }

        while true {
            var bestA = -1
            for i in 0..<n where alive[i] && nearest[i].index >= 0 {
                if bestA < 0 || nearest[i].distance < nearest[bestA].distance { bestA = i }
            }
            guard bestA >= 0, nearest[bestA].distance <= clampedThreshold else { break }
            let bestB = nearest[bestA].index

            // bestB를 bestA에 병합
            clusters[bestA].trackletIndices.append(contentsOf: clusters[bestB].trackletIndices)
            clusters[bestA].samples.append(contentsOf: clusters[bestB].samples)
            clusters[bestA].centroid = weightedMeanEmbedding(clusters[bestA].samples)
            if let thumbB = clusters[bestB].bestThumbnail,
               clusters[bestA].bestThumbnail == nil || clusters[bestB].bestScore > clusters[bestA].bestScore {
                clusters[bestA].bestThumbnail = thumbB
                clusters[bestA].bestScore = clusters[bestB].bestScore
            }
            alive[bestB] = false
            for k in 0..<n where alive[k] && k != bestA {
                let sum = distSum[bestA * n + k] + distSum[bestB * n + k]
                let blocked = cannotLink[bestA * n + k] || cannotLink[bestB * n + k]
                let far = cosineDistance(clusters[bestA].centroid, clusters[k].centroid) > centroidCap
                distSum[bestA * n + k] = sum
                distSum[k * n + bestA] = sum
                cannotLink[bestA * n + k] = blocked
                cannotLink[k * n + bestA] = blocked
                centroidFar[bestA * n + k] = far
                centroidFar[k * n + bestA] = far
            }
            refreshNearest(bestA)
            for i in 0..<bestB where alive[i] && i != bestA {
                if nearest[i].index == bestA || nearest[i].index == bestB {
                    refreshNearest(i)
                } else if i < bestA, let d = average(i, bestA),
                          d < nearest[i].distance || (d == nearest[i].distance && bestA < nearest[i].index) {
                    nearest[i] = (bestA, d)
                }
            }
        }
        clusters = clusters.enumerated().filter { alive[$0.offset] }.map(\.element)

        var people: [RecognizedPerson] = []
        for cluster in clusters {
            let segments = buildAppearanceSegments(
                from: cluster.samples,
                mergeGapSeconds: mergeGapSeconds,
                minDuration: minAppearanceDuration,
                padSeconds: padSeconds,
                boundaryMode: boundaryMode,
                transcriptsBySource: transcriptsBySource
            )
            guard !segments.isEmpty else { continue }
            people.append(RecognizedPerson(
                name: "",
                colorHex: "#3B82F6",
                thumbnailJPEGData: cluster.bestThumbnail,
                appearances: segments,
                centroidEmbedding: cluster.centroid
            ))
        }

        // 총 출연 시간이 긴 주연 인물부터 정렬하고 번호·색상을 부여합니다.
        people.sort {
            if abs($0.totalScreenTime - $1.totalScreenTime) > 0.05 {
                return $0.totalScreenTime > $1.totalScreenTime
            }
            return $0.appearances.count > $1.appearances.count
        }
        for i in people.indices {
            people[i].name = "인물 \(i + 1)"
            people[i].colorHex = personPaletteHexes[i % personPaletteHexes.count]
        }
        return people
    }

    /// 오디오 음색 임베딩(또는 화자 분리 태그)으로 발화 구간을 화자별 인물로 클러스터링합니다.
    public static func clusterVoices(
        _ samples: [VoiceSample],
        distanceThreshold: Float = 0.22,
        mergeGapSeconds: TimeInterval = 2.0,
        minAppearanceDuration: TimeInterval = 0.8,
        padSeconds: TimeInterval = 0.35,
        boundaryMode: PersonCaptureBoundaryMode = .fixedTime,
        transcriptsBySource: [String: [EditableSubtitleCue]] = [:]
    ) -> [RecognizedPerson] {
        guard !samples.isEmpty else { return [] }

        // 1) 이미 STT 화자 분리 태그(speakerTag)가 부여된 샘플이 대다수면 태그 기준으로 바로 묶습니다.
        let tagged = samples.filter { !($0.speakerTag?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        if tagged.count == samples.count {
            let grouped = Dictionary(grouping: tagged) { $0.speakerTag!.trimmingCharacters(in: .whitespacesAndNewlines) }
            var people: [RecognizedPerson] = []
            for (tag, group) in grouped {
                let segs = buildVoiceAppearanceSegments(
                    from: group,
                    mergeGapSeconds: mergeGapSeconds,
                    minDuration: minAppearanceDuration,
                    padSeconds: padSeconds,
                    boundaryMode: boundaryMode,
                    transcriptsBySource: transcriptsBySource
                )
                guard !segs.isEmpty else { continue }
                let centroid = averageEmbedding(group.map(\.embedding).filter { !$0.isEmpty })
                people.append(RecognizedPerson(
                    name: tag,
                    colorHex: "#3B82F6",
                    recognitionKind: .voice,
                    appearances: segs,
                    centroidEmbedding: centroid
                ))
            }
            people.sort { $0.totalScreenTime > $1.totalScreenTime }
            for i in people.indices {
                people[i].colorHex = personPaletteHexes[i % personPaletteHexes.count]
            }
            return people
        }

        // 2) 순수 음향 보이스프린트 임베딩 기반 코사인 거리 클러스터링
        let valid = samples.filter { !$0.embedding.isEmpty }
        guard !valid.isEmpty else { return [] }
        let ordered = valid.sorted { $0.averageEnergy > $1.averageEnergy }

        struct VoiceBucket {
            var samples: [VoiceSample]
            var centroid: [Float]
        }

        var buckets: [VoiceBucket] = []
        let clampedThreshold = max(0.04, min(1.0, distanceThreshold))

        for sample in ordered {
            var bestIdx: Int?
            var bestDist: Float = .greatestFiniteMagnitude
            for idx in buckets.indices {
                let d = cosineDistance(sample.embedding, buckets[idx].centroid)
                if d < bestDist {
                    bestDist = d
                    bestIdx = idx
                }
            }
            if let idx = bestIdx, bestDist <= clampedThreshold {
                let count = Float(buckets[idx].samples.count)
                var updated = buckets[idx].centroid
                if updated.count == sample.embedding.count {
                    for i in 0..<updated.count {
                        updated[i] = (updated[i] * count + sample.embedding[i]) / (count + 1)
                    }
                    buckets[idx].centroid = l2Normalize(updated)
                }
                buckets[idx].samples.append(sample)
            } else {
                buckets.append(VoiceBucket(samples: [sample], centroid: sample.embedding))
            }
        }

        var people: [RecognizedPerson] = []
        for bucket in buckets {
            let segs = buildVoiceAppearanceSegments(
                from: bucket.samples,
                mergeGapSeconds: mergeGapSeconds,
                minDuration: minAppearanceDuration,
                padSeconds: padSeconds,
                boundaryMode: boundaryMode,
                transcriptsBySource: transcriptsBySource
            )
            guard !segs.isEmpty else { continue }
            people.append(RecognizedPerson(
                name: "",
                colorHex: "#3B82F6",
                recognitionKind: .voice,
                appearances: segs,
                centroidEmbedding: bucket.centroid
            ))
        }

        people.sort { $0.totalScreenTime > $1.totalScreenTime }
        for i in people.indices {
            people[i].name = "화자 \(i + 1)"
            people[i].colorHex = personPaletteHexes[i % personPaletteHexes.count]
        }
        return people
    }

    private static func buildVoiceAppearanceSegments(
        from samples: [VoiceSample],
        mergeGapSeconds: TimeInterval,
        minDuration: TimeInterval,
        padSeconds: TimeInterval,
        boundaryMode: PersonCaptureBoundaryMode = .fixedTime,
        transcriptsBySource: [String: [EditableSubtitleCue]]
    ) -> [PersonAppearanceSegment] {
        let grouped = Dictionary(grouping: samples, by: \.sourcePath)
        var result: [PersonAppearanceSegment] = []

        for (sourcePath, sourceSamples) in grouped {
            let sorted = sourceSamples.sorted { $0.startTime < $1.startTime }
            guard let first = sorted.first else { continue }
            let sourceDuration = sorted.map(\.sourceDuration).max() ?? first.sourceDuration
            let sourceCues = transcriptsBySource[sourcePath] ?? []

            var run: [VoiceSample] = [first]
            func flush(_ items: [VoiceSample]) {
                guard let head = items.first else { return }
                let maxEnd = items.map(\.endTime).max() ?? head.endTime
                var rawStart = max(0, head.startTime - padSeconds)
                var rawEnd = min(sourceDuration, max(maxEnd + padSeconds, rawStart + minDuration))
                if boundaryMode == .dialogueSentence {
                    let snapped = snapRangeToDialogue(
                        rawStart: rawStart,
                        rawEnd: rawEnd,
                        sourceDuration: sourceDuration,
                        cues: sourceCues
                    )
                    rawStart = snapped.start
                    rawEnd = snapped.end
                }
                let peakEnergy = min(1.0, items.map(\.averageEnergy).max() ?? 0.5)
                let snippet = matchingSnippet(
                    in: sourceCues,
                    start: rawStart,
                    end: rawEnd
                )
                result.append(PersonAppearanceSegment(
                    sourcePath: sourcePath,
                    sourceDuration: sourceDuration,
                    startTime: rawStart,
                    endTime: rawEnd,
                    averageFaceFocusX: 0.5,
                    peakQuality: peakEnergy,
                    sampleCount: items.count,
                    transcriptSnippet: snippet
                ))
            }

            for sample in sorted.dropFirst() {
                let lastEnd = run.map(\.endTime).max() ?? 0
                if sample.startTime - lastEnd <= mergeGapSeconds {
                    run.append(sample)
                } else {
                    flush(run)
                    run = [sample]
                }
            }
            flush(run)
        }

        return result.sorted {
            if $0.sourcePath != $1.sourcePath { return $0.sourcePath < $1.sourcePath }
            return $0.startTime < $1.startTime
        }
    }

    /// 얼굴로 구분된 인물과 목소리로 구분된 화자를 시간 겹침 기반으로 통합(멀티모달 융합)합니다.
    /// 얼굴과 일치하는 화자는 해당 인물에 발화 구간을 합치고(`.combined`), 화면 밖 내레이터 등은 별도 목소리 인물로 유지합니다.
    public static func fuseFaceAndVoicePeople(
        facePeople: [RecognizedPerson],
        voicePeople: [RecognizedPerson],
        mergeGapSeconds: TimeInterval = 2.5
    ) -> [RecognizedPerson] {
        guard !facePeople.isEmpty else { return voicePeople }
        guard !voicePeople.isEmpty else { return facePeople }

        var result = facePeople
        var unmatchedVoices: [RecognizedPerson] = []

        for voice in voicePeople {
            var bestFaceIdx: Int?
            var bestOverlap: TimeInterval = 0

            for idx in result.indices {
                var overlapTotal: TimeInterval = 0
                for vSeg in voice.appearances {
                    for fSeg in result[idx].appearances where vSeg.sourcePath == fSeg.sourcePath {
                        let ov = min(vSeg.endTime, fSeg.endTime) - max(vSeg.startTime, fSeg.startTime)
                        if ov > 0 { overlapTotal += ov }
                    }
                }
                if overlapTotal > bestOverlap {
                    bestOverlap = overlapTotal
                    bestFaceIdx = idx
                }
            }

            let voiceDur = max(0.1, voice.totalScreenTime)
            if let idx = bestFaceIdx, (bestOverlap / voiceDur >= 0.25 || bestOverlap >= 2.0) {
                var face = result[idx]
                let combined = (face.appearances + voice.appearances).sorted {
                    if $0.sourcePath != $1.sourcePath { return $0.sourcePath < $1.sourcePath }
                    return $0.startTime < $1.startTime
                }
                var mergedSegs: [PersonAppearanceSegment] = []
                for seg in combined {
                    if let last = mergedSegs.last,
                       last.sourcePath == seg.sourcePath,
                       seg.startTime - last.endTime <= mergeGapSeconds {
                        let snippet = last.transcriptSnippet.isEmpty ? seg.transcriptSnippet : last.transcriptSnippet
                        mergedSegs[mergedSegs.count - 1] = PersonAppearanceSegment(
                            id: last.id,
                            sourcePath: last.sourcePath,
                            sourceDuration: max(last.sourceDuration, seg.sourceDuration),
                            startTime: min(last.startTime, seg.startTime),
                            endTime: max(last.endTime, seg.endTime),
                            averageFaceFocusX: last.averageFaceFocusX,
                            peakQuality: max(last.peakQuality, seg.peakQuality),
                            sampleCount: last.sampleCount + seg.sampleCount,
                            transcriptSnippet: snippet
                        )
                    } else {
                        mergedSegs.append(seg)
                    }
                }
                face.appearances = mergedSegs
                face.recognitionKind = .combined
                result[idx] = face
            } else {
                var offscreen = voice
                offscreen.recognitionKind = .voice
                unmatchedVoices.append(offscreen)
            }
        }

        for (i, var v) in unmatchedVoices.enumerated() {
            v.colorHex = personPaletteHexes[(result.count + i) % personPaletteHexes.count]
            result.append(v)
        }
        return result
    }

    // MARK: - 얼굴 ↔ 목소리 동일인 정밀 추정 & 매핑

    /// 특정 목소리 화자가 어느 얼굴 인물과 동일인인지 추정한 매핑 후보입니다.
    public struct FaceVoiceMappingCandidate: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var voicePersonID: UUID
        public var voicePersonName: String
        public var facePersonID: UUID?
        public var facePersonName: String?
        /// 이 얼굴만 단독 등장한 상태에서 해당 목소리가 겹친 시간(초) — 가장 강력한 동일인 근거.
        public var soloOverlapDuration: TimeInterval
        /// 여러 얼굴이 함께 등장한 상태에서 해당 목소리가 겹친 시간(초).
        public var sharedOverlapDuration: TimeInterval
        /// 0.0 ~ 1.0 추정 신뢰도.
        public var confidence: Double
        public var evidenceSummary: String
        public var isApproved: Bool

        public init(
            voicePersonID: UUID,
            voicePersonName: String,
            facePersonID: UUID?,
            facePersonName: String?,
            soloOverlapDuration: TimeInterval,
            sharedOverlapDuration: TimeInterval,
            confidence: Double,
            evidenceSummary: String,
            isApproved: Bool
        ) {
            self.id = voicePersonID.uuidString
            self.voicePersonID = voicePersonID
            self.voicePersonName = voicePersonName
            self.facePersonID = facePersonID
            self.facePersonName = facePersonName
            self.soloOverlapDuration = max(0, soloOverlapDuration)
            self.sharedOverlapDuration = max(0, sharedOverlapDuration)
            self.confidence = min(1, max(0, confidence.isFinite ? confidence : 0))
            self.evidenceSummary = evidenceSummary
            self.isApproved = isApproved
        }
    }

    /// 단독 등장 발화(2.5× 가중) + 동시 등장 발화(0.5× 가중) + 배타성(1:1 매칭)을 결합해
    /// 각 목소리 화자가 어느 얼굴 인물과 동일인인지 신뢰도와 함께 추정합니다.
    public static func estimateFaceVoiceMappings(
        facePeople: [RecognizedPerson],
        voicePeople: [RecognizedPerson]
    ) -> [FaceVoiceMappingCandidate] {
        guard !voicePeople.isEmpty else { return [] }
        guard !facePeople.isEmpty else {
            return voicePeople.map { v in
                FaceVoiceMappingCandidate(
                    voicePersonID: v.id,
                    voicePersonName: v.name,
                    facePersonID: nil,
                    facePersonName: nil,
                    soloOverlapDuration: 0,
                    sharedOverlapDuration: 0,
                    confidence: 0,
                    evidenceSummary: "매칭할 얼굴 인물이 없습니다.",
                    isApproved: false
                )
            }
        }

        // 모든 얼굴 출연 구간에 대해 "단독 등장" 구간과 "공동 등장" 구간을 분리 계산합니다.
        struct PairStats {
            let voice: RecognizedPerson
            let face: RecognizedPerson
            let soloOverlap: TimeInterval
            let sharedOverlap: TimeInterval
            let score: Double
        }

        var allStats: [PairStats] = []
        var scoresByVoice: [UUID: [PairStats]] = [:]

        for voice in voicePeople {
            var perVoice: [PairStats] = []
            for face in facePeople {
                var soloOv: TimeInterval = 0
                var sharedOv: TimeInterval = 0

                for vSeg in voice.appearances {
                    for fSeg in face.appearances where vSeg.sourcePath == fSeg.sourcePath {
                        let ovStart = max(vSeg.startTime, fSeg.startTime)
                        let ovEnd = min(vSeg.endTime, fSeg.endTime)
                        guard ovEnd > ovStart + 0.05 else { continue }

                        // 다른 얼굴과 겹치는 길이를 빼서 순수 단독 등장 발화 시간을 산출합니다.
                        var otherOverlap: TimeInterval = 0
                        for other in facePeople where other.id != face.id {
                            for oSeg in other.appearances where oSeg.sourcePath == vSeg.sourcePath {
                                let oStart = max(ovStart, oSeg.startTime)
                                let oEnd = min(ovEnd, oSeg.endTime)
                                if oEnd > oStart {
                                    otherOverlap += (oEnd - oStart)
                                }
                            }
                        }
                        let totalOv = ovEnd - ovStart
                        let clampedOther = min(totalOv, otherOverlap)
                        soloOv += max(0, totalOv - clampedOther)
                        sharedOv += clampedOther
                    }
                }

                let score = soloOv * 2.5 + sharedOv * 0.5
                let stat = PairStats(voice: voice, face: face, soloOverlap: soloOv, sharedOverlap: sharedOv, score: score)
                perVoice.append(stat)
                if score > 0.05 {
                    allStats.append(stat)
                }
            }
            scoresByVoice[voice.id] = perVoice.sorted { $0.score > $1.score }
        }

        // 1:1 최적 탐욕 매칭 (점수가 가장 높은 (얼굴, 목소리) 쌍부터 우선 배정)
        var assignedFaceByVoice: [UUID: PairStats] = [:]
        var usedFaces = Set<UUID>()

        for stat in allStats.sorted(by: { $0.score > $1.score }) {
            guard assignedFaceByVoice[stat.voice.id] == nil, !usedFaces.contains(stat.face.id) else { continue }
            assignedFaceByVoice[stat.voice.id] = stat
            usedFaces.insert(stat.face.id)
        }

        return voicePeople.map { voice in
            let ranked = scoresByVoice[voice.id] ?? []
            if let chosen = assignedFaceByVoice[voice.id] {
                let voiceDur = max(0.1, voice.totalScreenTime)
                let coverage = min(1.0, (chosen.soloOverlap + chosen.sharedOverlap) / voiceDur)
                let secondScore = ranked.first(where: { $0.face.id != chosen.face.id })?.score ?? 0
                let exclusivity = chosen.score / max(0.01, chosen.score + secondScore)
                let soloBonus = chosen.soloOverlap > 0.5 ? 0.15 : 0.0
                let confidence = min(0.99, max(0.05, coverage * 0.45 + exclusivity * 0.45 + soloBonus))
                let pct = Int((confidence * 100).rounded())
                let summary: String
                if chosen.soloOverlap > 0.2 {
                    summary = String(format: "단독 발화 %.1f초 · 동시 %.1f초 · 신뢰도 %d%%", chosen.soloOverlap, chosen.sharedOverlap, pct)
                } else {
                    summary = String(format: "동시 발화 %.1f초 · 신뢰도 %d%%", chosen.sharedOverlap, pct)
                }
                return FaceVoiceMappingCandidate(
                    voicePersonID: voice.id,
                    voicePersonName: voice.name,
                    facePersonID: chosen.face.id,
                    facePersonName: chosen.face.name,
                    soloOverlapDuration: chosen.soloOverlap,
                    sharedOverlapDuration: chosen.sharedOverlap,
                    confidence: confidence,
                    evidenceSummary: summary,
                    isApproved: confidence >= 0.45
                )
            } else {
                return FaceVoiceMappingCandidate(
                    voicePersonID: voice.id,
                    voicePersonName: voice.name,
                    facePersonID: nil,
                    facePersonName: nil,
                    soloOverlapDuration: 0,
                    sharedOverlapDuration: 0,
                    confidence: 0,
                    evidenceSummary: "화면 밖 화자 / 내레이터 추정",
                    isApproved: false
                )
            }
        }
    }

    /// 검토·승인된 얼굴↔목소리 매핑을 적용해 통합 인물 목록을 생성합니다.
    public static func applyFaceVoiceMappings(
        _ mappings: [FaceVoiceMappingCandidate],
        facePeople: [RecognizedPerson],
        voicePeople: [RecognizedPerson],
        mergeGapSeconds: TimeInterval = 2.5
    ) -> [RecognizedPerson] {
        guard !facePeople.isEmpty else { return voicePeople }
        guard !voicePeople.isEmpty else { return facePeople }

        var result = facePeople
        let mappingByVoice = Dictionary(uniqueKeysWithValues: mappings.map { ($0.voicePersonID, $0) })
        var unmatchedVoices: [RecognizedPerson] = []

        for voice in voicePeople {
            if let m = mappingByVoice[voice.id],
               m.isApproved,
               let faceID = m.facePersonID,
               let idx = result.firstIndex(where: { $0.id == faceID }) {
                var face = result[idx]
                let combined = (face.appearances + voice.appearances).sorted {
                    if $0.sourcePath != $1.sourcePath { return $0.sourcePath < $1.sourcePath }
                    return $0.startTime < $1.startTime
                }
                var mergedSegs: [PersonAppearanceSegment] = []
                for seg in combined {
                    if let last = mergedSegs.last,
                       last.sourcePath == seg.sourcePath,
                       seg.startTime - last.endTime <= mergeGapSeconds {
                        let snippet = last.transcriptSnippet.isEmpty ? seg.transcriptSnippet : last.transcriptSnippet
                        mergedSegs[mergedSegs.count - 1] = PersonAppearanceSegment(
                            id: last.id,
                            sourcePath: last.sourcePath,
                            sourceDuration: max(last.sourceDuration, seg.sourceDuration),
                            startTime: min(last.startTime, seg.startTime),
                            endTime: max(last.endTime, seg.endTime),
                            averageFaceFocusX: last.averageFaceFocusX,
                            peakQuality: max(last.peakQuality, seg.peakQuality),
                            sampleCount: last.sampleCount + seg.sampleCount,
                            transcriptSnippet: snippet
                        )
                    } else {
                        mergedSegs.append(seg)
                    }
                }
                face.appearances = mergedSegs
                face.recognitionKind = .combined
                result[idx] = face
            } else {
                var offscreen = voice
                offscreen.recognitionKind = .voice
                unmatchedVoices.append(offscreen)
            }
        }

        for (i, var v) in unmatchedVoices.enumerated() {
            v.colorHex = personPaletteHexes[(result.count + i) % personPaletteHexes.count]
            result.append(v)
        }
        return result
    }

    private static func buildAppearanceSegments(
        from samples: [FaceSample],
        mergeGapSeconds: TimeInterval,
        minDuration: TimeInterval,
        padSeconds: TimeInterval,
        boundaryMode: PersonCaptureBoundaryMode = .fixedTime,
        transcriptsBySource: [String: [EditableSubtitleCue]]
    ) -> [PersonAppearanceSegment] {
        let grouped = Dictionary(grouping: samples, by: \.sourcePath)
        var result: [PersonAppearanceSegment] = []

        for (sourcePath, sourceSamples) in grouped {
            let sorted = sourceSamples.sorted { $0.timestamp < $1.timestamp }
            guard let first = sorted.first else { continue }
            let sourceDuration = sorted.map(\.sourceDuration).max() ?? first.sourceDuration
            let sourceCues = transcriptsBySource[sourcePath] ?? []

            var run: [FaceSample] = [first]
            func flush(_ items: [FaceSample]) {
                guard let head = items.first, let tail = items.last else { return }
                var rawStart = max(0, head.timestamp - padSeconds)
                var rawEnd = min(sourceDuration, max(tail.timestamp + padSeconds, rawStart + minDuration))
                if boundaryMode == .dialogueSentence {
                    let snapped = snapRangeToDialogue(
                        rawStart: rawStart,
                        rawEnd: rawEnd,
                        sourceDuration: sourceDuration,
                        cues: sourceCues
                    )
                    rawStart = snapped.start
                    rawEnd = snapped.end
                }
                let avgX = items.reduce(0.0) { $0 + $1.faceCenterX } / Double(items.count)
                let peakQ = items.map(\.captureQuality).max() ?? 0.5
                let snippet = matchingSnippet(
                    in: sourceCues,
                    start: rawStart,
                    end: rawEnd
                )
                result.append(PersonAppearanceSegment(
                    sourcePath: sourcePath,
                    sourceDuration: sourceDuration,
                    startTime: rawStart,
                    endTime: rawEnd,
                    averageFaceFocusX: avgX,
                    peakQuality: peakQ,
                    sampleCount: items.count,
                    transcriptSnippet: snippet
                ))
            }

            for sample in sorted.dropFirst() {
                if let last = run.last, sample.timestamp - last.timestamp <= mergeGapSeconds {
                    run.append(sample)
                } else {
                    flush(run)
                    run = [sample]
                }
            }
            flush(run)
        }

        return result.sorted {
            if $0.sourcePath != $1.sourcePath { return $0.sourcePath < $1.sourcePath }
            return $0.startTime < $1.startTime
        }
    }

    /// 캡쳐 구간과 겹치는 자막 대사가 있으면 대사 시작~대사 끝(+여운)까지 경계를 자연스럽게 확장합니다.
    public static func snapRangeToDialogue(
        rawStart: TimeInterval,
        rawEnd: TimeInterval,
        sourceDuration: TimeInterval,
        cues: [EditableSubtitleCue],
        startMargin: TimeInterval = 0.10,
        endMargin: TimeInterval = 0.18,
        maxExpansionSeconds: TimeInterval = 12.0
    ) -> (start: TimeInterval, end: TimeInterval) {
        guard !cues.isEmpty else { return (rawStart, rawEnd) }
        let overlapping = cues.filter { $0.endTime > rawStart && $0.startTime < rawEnd }
        guard let firstCue = overlapping.min(by: { $0.startTime < $1.startTime }),
              let lastCue = overlapping.max(by: { $0.endTime < $1.endTime })
        else { return (rawStart, rawEnd) }

        let targetStart = max(0, max(rawStart - maxExpansionSeconds, min(rawStart, firstCue.startTime - startMargin)))
        let targetEnd = min(sourceDuration, min(rawEnd + maxExpansionSeconds, max(rawEnd, lastCue.endTime + endMargin)))
        return (targetStart, max(targetStart + 0.1, targetEnd))
    }

    private static func matchingSnippet(
        in cues: [EditableSubtitleCue],
        start: TimeInterval,
        end: TimeInterval
    ) -> String {
        guard !cues.isEmpty else { return "" }
        let hits = cues.filter { $0.endTime > start && $0.startTime < end }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !hits.isEmpty else { return "" }
        let joined = hits.prefix(2).joined(separator: " ")
        return joined.count > 72 ? String(joined.prefix(71)) + "…" : joined
    }

    /// 같은 인물이 두 클러스터로 나뉜 경우 하나로 병합합니다.
    public static func mergePeople(
        sourceID: UUID,
        into targetID: UUID,
        in people: [RecognizedPerson],
        mergeGapSeconds: TimeInterval = 2.5
    ) -> [RecognizedPerson] {
        guard sourceID != targetID,
              let source = people.first(where: { $0.id == sourceID }),
              let targetIndex = people.firstIndex(where: { $0.id == targetID })
        else { return people }

        var updated = people
        var target = updated[targetIndex]

        // 출연 구간 병합
        let combined = (target.appearances + source.appearances).sorted {
            if $0.sourcePath != $1.sourcePath { return $0.sourcePath < $1.sourcePath }
            return $0.startTime < $1.startTime
        }
        var merged: [PersonAppearanceSegment] = []
        for seg in combined {
            if let last = merged.last,
               last.sourcePath == seg.sourcePath,
               seg.startTime - last.endTime <= mergeGapSeconds {
                let totalCount = last.sampleCount + seg.sampleCount
                let avgX = (last.averageFaceFocusX * Double(last.sampleCount) + seg.averageFaceFocusX * Double(seg.sampleCount)) / Double(max(1, totalCount))
                let snippet = last.transcriptSnippet.isEmpty ? seg.transcriptSnippet : last.transcriptSnippet
                merged[merged.count - 1] = PersonAppearanceSegment(
                    id: last.id,
                    sourcePath: last.sourcePath,
                    sourceDuration: max(last.sourceDuration, seg.sourceDuration),
                    startTime: min(last.startTime, seg.startTime),
                    endTime: max(last.endTime, seg.endTime),
                    averageFaceFocusX: avgX,
                    peakQuality: max(last.peakQuality, seg.peakQuality),
                    sampleCount: totalCount,
                    transcriptSnippet: snippet
                )
            } else {
                merged.append(seg)
            }
        }
        target.appearances = merged

        // Centroid 가중 평균
        if !target.centroidEmbedding.isEmpty,
           target.centroidEmbedding.count == source.centroidEmbedding.count {
            let w1 = Float(max(1, target.appearances.count))
            let w2 = Float(max(1, source.appearances.count))
            let avg = zip(target.centroidEmbedding, source.centroidEmbedding).map { ($0 * w1 + $1 * w2) / (w1 + w2) }
            target.centroidEmbedding = l2Normalize(avg)
        }
        if target.thumbnailJPEGData == nil {
            target.thumbnailJPEGData = source.thumbnailJPEGData
        }
        if target.profile == nil { target.profile = source.profile }
        if target.bankID == nil { target.bankID = source.bankID }

        updated[targetIndex] = target
        updated.removeAll { $0.id == sourceID }
        return updated
    }

    /// 선택된 2명 이상의 인물을 대표 인물(출연 시간이 가장 긴 인물 또는 지정된 대상) 하나로 일괄 병합합니다.
    public static func mergeMultiplePeople(
        ids: Set<UUID>,
        into preferredTargetID: UUID? = nil,
        in people: [RecognizedPerson],
        mergeGapSeconds: TimeInterval = 2.5
    ) -> (people: [RecognizedPerson], targetID: UUID?) {
        let matched = people.filter { ids.contains($0.id) }
        guard matched.count >= 2 else { return (people, matched.first?.id) }

        let target: RecognizedPerson
        if let preferredTargetID, let explicit = matched.first(where: { $0.id == preferredTargetID }) {
            target = explicit
        } else {
            target = matched.max { $0.totalScreenTime < $1.totalScreenTime } ?? matched[0]
        }

        var result = people
        for person in matched where person.id != target.id {
            result = mergePeople(sourceID: person.id, into: target.id, in: result, mergeGapSeconds: mergeGapSeconds)
        }
        return (result, target.id)
    }

    /// 임베딩 코사인 거리가 가까운 동일인물 후보 클러스터들을 자동으로 합칩니다.
    public static func autoMergeSimilarPeople(
        _ people: [RecognizedPerson],
        maxDistance: Float = 0.34,
        mergeGapSeconds: TimeInterval = 2.5
    ) -> (people: [RecognizedPerson], mergedCount: Int) {
        guard people.count >= 2 else { return (people, 0) }
        let threshold = max(0.05, min(1.0, maxDistance))
        var current = people
        var mergedCount = 0

        while current.count >= 2 {
            var bestPair: (i: Int, j: Int, dist: Float)?
            for i in 0..<(current.count - 1) {
                let embA = current[i].centroidEmbedding
                guard !embA.isEmpty else { continue }
                for j in (i + 1)..<current.count {
                    let embB = current[j].centroidEmbedding
                    guard embA.count == embB.count else { continue }
                    let dist = cosineDistance(embA, embB)
                    if dist <= threshold, bestPair == nil || dist < bestPair!.dist {
                        bestPair = (i, j, dist)
                    }
                }
            }
            guard let pair = bestPair else { break }
            let a = current[pair.i]
            let b = current[pair.j]
            let (target, source) = a.totalScreenTime >= b.totalScreenTime ? (a, b) : (b, a)
            current = mergePeople(sourceID: source.id, into: target.id, in: current, mergeGapSeconds: mergeGapSeconds)
            mergedCount += 1
        }
        return (current, mergedCount)
    }

    // MARK: - 인물 자동 분리 (K=2 임베딩 분할) & 수동 구간 분리

    /// 한 클러스터에 서로 다른 두 인물이 섞인 경우, 가장 거리가 먼 두 얼굴 샘플을 시드로 K=2 분할합니다.
    public static func autoSplitPerson(
        personID: UUID,
        in people: [RecognizedPerson],
        allSamples: [FaceSample],
        mergeGapSeconds: TimeInterval = 2.5,
        minAppearanceDuration: TimeInterval = 0.8,
        padSeconds: TimeInterval = 0.4,
        transcriptsBySource: [String: [EditableSubtitleCue]] = [:]
    ) -> [RecognizedPerson] {
        guard let targetIdx = people.firstIndex(where: { $0.id == personID }) else { return people }
        let target = people[targetIdx]

        // 해당 인물의 출연 구간에 속하는 얼굴 샘플을 수집합니다.
        let matchedSamples = allSamples.filter { sample in
            !sample.embedding.isEmpty && target.appearances.contains { seg in
                seg.sourcePath == sample.sourcePath &&
                sample.timestamp >= seg.startTime - 0.5 &&
                sample.timestamp <= seg.endTime + 0.5
            }
        }

        let nextColor = personPaletteHexes[people.count % personPaletteHexes.count]

        if matchedSamples.count >= 2 {
            // 가장 거리가 먼 두 샘플을 2-means 초기 시드로 선택합니다.
            var seedA = matchedSamples[0]
            var seedB = matchedSamples[1]
            var maxDist: Float = -1
            let capped = Array(matchedSamples.prefix(120))
            for i in 0..<(capped.count - 1) {
                for j in (i + 1)..<capped.count {
                    let d = cosineDistance(capped[i].embedding, capped[j].embedding)
                    if d > maxDist {
                        maxDist = d
                        seedA = capped[i]
                        seedB = capped[j]
                    }
                }
            }

            var centA = seedA.embedding
            var centB = seedB.embedding
            var groupA: [FaceSample] = []
            var groupB: [FaceSample] = []

            for _ in 0..<4 {
                groupA.removeAll(keepingCapacity: true)
                groupB.removeAll(keepingCapacity: true)
                for s in matchedSamples {
                    if cosineDistance(s.embedding, centA) <= cosineDistance(s.embedding, centB) {
                        groupA.append(s)
                    } else {
                        groupB.append(s)
                    }
                }
                if groupA.isEmpty || groupB.isEmpty { break }
                centA = averageEmbedding(groupA.map(\.embedding))
                centB = averageEmbedding(groupB.map(\.embedding))
            }

            if !groupA.isEmpty && !groupB.isEmpty {
                let segA = buildAppearanceSegments(
                    from: groupA,
                    mergeGapSeconds: mergeGapSeconds,
                    minDuration: minAppearanceDuration,
                    padSeconds: padSeconds,
                    transcriptsBySource: transcriptsBySource
                )
                let segB = buildAppearanceSegments(
                    from: groupB,
                    mergeGapSeconds: mergeGapSeconds,
                    minDuration: minAppearanceDuration,
                    padSeconds: padSeconds,
                    transcriptsBySource: transcriptsBySource
                )
                if !segA.isEmpty && !segB.isEmpty {
                    let bestThumbA = groupA.max { $0.captureQuality < $1.captureQuality }?.thumbnailJPEGData ?? target.thumbnailJPEGData
                    let bestThumbB = groupB.max { $0.captureQuality < $1.captureQuality }?.thumbnailJPEGData ?? target.thumbnailJPEGData
                    let personA = RecognizedPerson(
                        id: target.id,
                        name: "\(target.name)-A",
                        colorHex: target.colorHex,
                        thumbnailJPEGData: bestThumbA,
                        appearances: segA,
                        centroidEmbedding: centA,
                        profile: target.profile
                    )
                    let personB = RecognizedPerson(
                        name: "\(target.name)-B",
                        colorHex: nextColor,
                        thumbnailJPEGData: bestThumbB,
                        appearances: segB,
                        centroidEmbedding: centB
                    )
                    var updated = people
                    updated[targetIdx] = personA
                    updated.insert(personB, at: min(updated.count, targetIdx + 1))
                    return updated
                }
            }
        }

        // 샘플이 부족하지만 출연 구간이 2개 이상이면 구간을 절반으로 수동 분리합니다.
        guard target.appearances.count >= 2 else { return people }
        let mid = target.appearances.count / 2
        let leftSegs = Array(target.appearances[..<mid])
        let rightSegs = Array(target.appearances[mid...])
        var updated = people
        updated[targetIdx] = RecognizedPerson(
            id: target.id,
            name: "\(target.name)-A",
            colorHex: target.colorHex,
            thumbnailJPEGData: target.thumbnailJPEGData,
            appearances: leftSegs,
            centroidEmbedding: target.centroidEmbedding,
            profile: target.profile
        )
        updated.insert(RecognizedPerson(
            name: "\(target.name)-B",
            colorHex: nextColor,
            thumbnailJPEGData: target.thumbnailJPEGData,
            appearances: rightSegs,
            centroidEmbedding: target.centroidEmbedding
        ), at: min(updated.count, targetIdx + 1))
        return updated
    }

    /// 특정 인물의 개별 출연 구간 1개를 별도 인물로 수동 분리합니다.
    public static func splitAppearanceIntoNewPerson(
        personID: UUID,
        segmentID: UUID,
        in people: [RecognizedPerson]
    ) -> [RecognizedPerson] {
        guard let pIdx = people.firstIndex(where: { $0.id == personID }) else { return people }
        var person = people[pIdx]
        guard person.appearances.count >= 2,
              let sIdx = person.appearances.firstIndex(where: { $0.id == segmentID })
        else { return people }

        let extracted = person.appearances.remove(at: sIdx)
        let newColor = personPaletteHexes[people.count % personPaletteHexes.count]
        let splitPerson = RecognizedPerson(
            name: "분리 인물 \(people.count + 1)",
            colorHex: newColor,
            thumbnailJPEGData: person.thumbnailJPEGData,
            appearances: [extracted],
            centroidEmbedding: person.centroidEmbedding
        )
        var updated = people
        updated[pIdx] = person
        updated.insert(splitPerson, at: min(updated.count, pIdx + 1))
        return updated
    }

    private static func averageEmbedding(_ vectors: [[Float]]) -> [Float] {
        guard let first = vectors.first, !first.isEmpty else { return [] }
        var sum = [Float](repeating: 0, count: first.count)
        var count: Float = 0
        for v in vectors where v.count == first.count {
            for i in 0..<first.count { sum[i] += v[i] }
            count += 1
        }
        guard count > 0 else { return first }
        return l2Normalize(sum.map { $0 / count })
    }

    // MARK: - 인물 간 관계도 (공동 출연 · 교차 대화 네트워크)

    public struct PersonRelationshipEdge: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var personAID: UUID
        public var personBID: UUID
        public var personAName: String
        public var personBName: String
        public var coAppearanceDuration: TimeInterval
        public var coAppearanceCount: Int
        public var dialogueTurnCount: Int
        /// 0.0 ~ 1.0 정규화된 관계 강도.
        public var strength: Double
        public var relationLabel: String

        public init(
            personAID: UUID,
            personBID: UUID,
            personAName: String,
            personBName: String,
            coAppearanceDuration: TimeInterval,
            coAppearanceCount: Int,
            dialogueTurnCount: Int,
            strength: Double,
            relationLabel: String
        ) {
            self.id = "\(personAID.uuidString)-\(personBID.uuidString)"
            self.personAID = personAID
            self.personBID = personBID
            self.personAName = personAName
            self.personBName = personBName
            self.coAppearanceDuration = max(0, coAppearanceDuration)
            self.coAppearanceCount = max(0, coAppearanceCount)
            self.dialogueTurnCount = max(0, dialogueTurnCount)
            self.strength = min(1, max(0, strength.isFinite ? strength : 0))
            self.relationLabel = relationLabel
        }
    }

    public struct PersonRelationshipGraph: Sendable, Equatable {
        public var nodes: [RecognizedPerson]
        public var edges: [PersonRelationshipEdge]

        public init(nodes: [RecognizedPerson] = [], edges: [PersonRelationshipEdge] = []) {
            self.nodes = nodes
            self.edges = edges
        }
    }

    /// 인물들의 동시 출연(겹치는 구간) 및 교차 대화(4초 이내 번갈아 등장)를 분석해 인물 관계도를 생성합니다.
    public static func buildRelationshipGraph(
        from people: [RecognizedPerson],
        turnGapSeconds: TimeInterval = 4.0
    ) -> PersonRelationshipGraph {
        guard people.count >= 2 else {
            return PersonRelationshipGraph(nodes: people, edges: [])
        }

        struct RawEdge {
            let a: RecognizedPerson
            let b: RecognizedPerson
            let coDuration: TimeInterval
            let coCount: Int
            let turns: Int
            let rawScore: Double
        }

        var rawEdges: [RawEdge] = []
        for i in 0..<(people.count - 1) {
            for j in (i + 1)..<people.count {
                let a = people[i]
                let b = people[j]
                var coDuration: TimeInterval = 0
                var coCount = 0
                var turns = 0

                for segA in a.appearances {
                    for segB in b.appearances where segA.sourcePath == segB.sourcePath {
                        let overlap = min(segA.endTime, segB.endTime) - max(segA.startTime, segB.startTime)
                        if overlap > 0.1 {
                            coDuration += overlap
                            coCount += 1
                        } else {
                            let gap = max(segA.startTime - segB.endTime, segB.startTime - segA.endTime)
                            if gap >= 0 && gap <= turnGapSeconds {
                                turns += 1
                            }
                        }
                    }
                }

                let score = coDuration * 1.2 + Double(coCount) * 2.0 + Double(turns) * 1.5
                if score > 0.01 {
                    rawEdges.append(RawEdge(a: a, b: b, coDuration: coDuration, coCount: coCount, turns: turns, rawScore: score))
                }
            }
        }

        let maxScore = rawEdges.map(\.rawScore).max() ?? 1.0
        let edges: [PersonRelationshipEdge] = rawEdges
            .sorted { $0.rawScore > $1.rawScore }
            .map { item in
                let norm = min(1.0, max(0.15, item.rawScore / max(1.0, maxScore)))
                let label: String
                if item.coCount > 0 && item.turns >= 2 {
                    label = "공동 출연 · 대화 빈번"
                } else if item.coDuration >= 5.0 || item.coCount >= 2 {
                    label = "주요 공동 출연"
                } else if item.turns >= 2 {
                    label = "교차 대화"
                } else if item.coCount > 0 {
                    label = "함께 등장"
                } else {
                    label = "연속 등장"
                }
                return PersonRelationshipEdge(
                    personAID: item.a.id,
                    personBID: item.b.id,
                    personAName: item.a.name,
                    personBName: item.b.name,
                    coAppearanceDuration: item.coDuration,
                    coAppearanceCount: item.coCount,
                    dialogueTurnCount: item.turns,
                    strength: norm,
                    relationLabel: label
                )
            }

        return PersonRelationshipGraph(nodes: people, edges: edges)
    }

    // MARK: - 영상 시간 범위 필터링 & 균등 샘플링

    /// 지정된 영상 범위(전체 / 앞부분 / 중간 / 뒤부분 / 랜덤 구간 / 시각 지정)에 해당하는 출연 구간만 필터링합니다.
    /// `customRange`에서 부분 겹침이 있을 때는 지정된 시작~종료 시각 안으로 깔끔하게 클립합니다.
    public static func filterPeople(
        _ people: [RecognizedPerson],
        by range: StorySourceTimeRangeSpec
    ) -> [RecognizedPerson] {
        switch range.mode {
        case .fullBalanced, .mixedRandom:
            return people

        case .front, .middle, .back:
            let (minFrac, maxFrac): (Double, Double) = switch range.mode {
            case .front: (0.0, 0.36)
            case .middle: (0.30, 0.70)
            case .back: (0.64, 1.0)
            default: (0.0, 1.0)
            }
            return people.map { person in
                var copy = person
                copy.appearances = person.appearances.filter { seg in
                    let dur = max(1.0, seg.sourceDuration)
                    let midFrac = ((seg.startTime + seg.endTime) * 0.5) / dur
                    return midFrac >= minFrac && midFrac <= maxFrac
                }
                return copy
            }

        case .customRange:
            let reqStart = max(0, range.customStartSeconds ?? 0)
            let reqEnd = range.customEndSeconds
            return people.map { person in
                var copy = person
                copy.appearances = person.appearances.compactMap { seg -> PersonAppearanceSegment? in
                    let upperBound = reqEnd.map { min(seg.sourceDuration, max(reqStart + 0.2, $0)) } ?? seg.sourceDuration
                    guard seg.endTime > reqStart + 0.15 && seg.startTime < upperBound - 0.15 else {
                        return nil
                    }
                    let clippedStart = max(seg.startTime, reqStart)
                    let clippedEnd = min(seg.endTime, upperBound)
                    guard clippedEnd - clippedStart >= 0.35 else { return nil }
                    if abs(clippedStart - seg.startTime) < 0.05 && abs(clippedEnd - seg.endTime) < 0.05 {
                        return seg
                    }
                    return PersonAppearanceSegment(
                        id: seg.id,
                        sourcePath: seg.sourcePath,
                        sourceDuration: seg.sourceDuration,
                        startTime: clippedStart,
                        endTime: clippedEnd,
                        averageFaceFocusX: seg.averageFaceFocusX,
                        peakQuality: seg.peakQuality,
                        sampleCount: seg.sampleCount,
                        transcriptSnippet: seg.transcriptSnippet
                    )
                }
                return copy
            }
        }
    }

    /// 랜덤 생성 시 사용할 실제 구간 범위를 결정합니다.
    /// 사용자가 명시적 구간(앞/중/뒤/시각 지정)을 지정했으면 그대로 유지하고,
    /// `mixedRandom` 또는 `fullBalanced`일 때는 앞·중·뒤·전체·랜덤 시간창을 다양하게 섞어 반환합니다.
    public static func resolveEffectiveSourceRange(
        for preferred: StorySourceTimeRangeSpec,
        people: [RecognizedPerson],
        randomizeWhenUnconstrained: Bool
    ) -> StorySourceTimeRangeSpec {
        switch preferred.mode {
        case .front, .middle, .back, .customRange:
            return preferred
        case .fullBalanced:
            guard randomizeWhenUnconstrained else { return preferred }
            // 전체 균등(40%) + 앞/중/뒤/랜덤 창(60%)으로 다양하게 믹스
            let roll = Int.random(in: 0..<10)
            if roll < 4 { return StorySourceTimeRangeSpec(mode: .fullBalanced) }
            if roll < 6 { return StorySourceTimeRangeSpec(mode: .middle) }
            if roll < 8 { return StorySourceTimeRangeSpec(mode: .back) }
            if roll == 8 { return StorySourceTimeRangeSpec(mode: .front) }
            return pickRandomCustomWindow(from: people)
        case .mixedRandom:
            let modes: [StorySourceTimeRangeMode] = [.fullBalanced, .front, .middle, .back, .customRange]
            let picked = modes.randomElement() ?? .fullBalanced
            if picked == .customRange {
                return pickRandomCustomWindow(from: people)
            }
            return StorySourceTimeRangeSpec(mode: picked)
        }
    }

    private static func pickRandomCustomWindow(from people: [RecognizedPerson]) -> StorySourceTimeRangeSpec {
        let maxDur = people.flatMap(\.appearances).map(\.sourceDuration).max() ?? 0
        guard maxDur >= 30 else { return StorySourceTimeRangeSpec(mode: .fullBalanced) }
        let windowSpan = max(20, maxDur * Double.random(in: 0.28...0.45))
        let maxStart = max(0, maxDur - windowSpan)
        let start = Double.random(in: 0...maxStart).rounded()
        let end = min(maxDur, start + windowSpan).rounded()
        return StorySourceTimeRangeSpec(mode: .customRange, customStartSeconds: start, customEndSeconds: end)
    }

    /// 주어진 배열에서 앞쪽에 편중되지 않도록 전체 인덱스를 균등 스트라이드로 샘플링합니다.
    public static func stratifiedSample<T>(_ array: [T], limit: Int) -> [T] {
        guard limit > 0, array.count > limit else { return array }
        var result: [T] = []
        result.reserveCapacity(limit)
        let step = Double(array.count - 1) / Double(max(1, limit - 1))
        var lastIdx = -1
        for i in 0..<limit {
            let idx = min(array.count - 1, Int((Double(i) * step).rounded()))
            if idx != lastIdx {
                result.append(array[idx])
                lastIdx = idx
            }
        }
        return result
    }

    // MARK: - 결정론적 스토리 자동 편성

    /// 선택된 인물과 템플릿, 영상 범위에 따라 스토리보드 초안을 즉시 생성합니다.
    public static func buildStoryDraft(
        from people: [RecognizedPerson],
        selectedPersonIDs: Set<UUID>,
        template: PersonStoryTemplate,
        targetDuration: TimeInterval = 60,
        transition: VideoTransitionType = .crossDissolve,
        sourceRange: StorySourceTimeRangeSpec = StorySourceTimeRangeSpec()
    ) -> PersonStoryDraft {
        let effectiveRange = resolveEffectiveSourceRange(for: sourceRange, people: people, randomizeWhenUnconstrained: false)
        let rangedPeople = filterPeople(people, by: effectiveRange)
        let activePeople = rangedPeople.filter { selectedPersonIDs.isEmpty || selectedPersonIDs.contains($0.id) }
        guard !activePeople.isEmpty else {
            return PersonStoryDraft(title: "인물 스토리", template: template, summary: "선택된 인물이 없습니다.", beats: [])
        }

        struct Candidate {
            let person: RecognizedPerson
            let segment: PersonAppearanceSegment
            let score: Double
        }

        var candidates: [Candidate] = []
        for person in activePeople {
            for seg in person.appearances {
                let speechBonus = seg.transcriptSnippet.isEmpty ? 0.0 : 0.35
                let durationScore = min(1.0, seg.duration / 8.0) * 0.4
                let qualityScore = seg.peakQuality * 0.25
                candidates.append(Candidate(person: person, segment: seg, score: speechBonus + durationScore + qualityScore))
            }
        }
        guard !candidates.isEmpty else {
            return PersonStoryDraft(
                title: "인물 스토리",
                template: template,
                summary: "지정한 영상 범위(\(effectiveRange.summaryLabel))에 출연 구간이 없습니다.",
                beats: []
            )
        }

        let budget = targetDuration > 0 ? targetDuration : .greatestFiniteMagnitude
        var chosen: [Candidate] = []
        var accumulated: TimeInterval = 0

        switch template {
        case .spotlight:
            // 고품질·대사 포함 핵심 장면을 우선 선별한 뒤 시간순으로 정렬합니다.
            let ranked = candidates.sorted { $0.score > $1.score }
            var picked: [Candidate] = []
            for item in ranked {
                if !picked.isEmpty && accumulated + item.segment.duration > budget * 1.15 {
                    continue
                }
                picked.append(item)
                accumulated += item.segment.duration
                if accumulated >= budget { break }
            }
            chosen = picked.sorted {
                if $0.segment.sourcePath != $1.segment.sourcePath { return $0.segment.sourcePath < $1.segment.sourcePath }
                return $0.segment.startTime < $1.segment.startTime
            }

        case .dialogue:
            // 2명 이상일 때 영상 전 구간에서 균등하게 인물이 번갈아 나오도록 교차 선택합니다.
            let chronological = candidates.sorted {
                if $0.segment.sourcePath != $1.segment.sourcePath { return $0.segment.sourcePath < $1.segment.sourcePath }
                return $0.segment.startTime < $1.segment.startTime
            }
            let sampled = (targetDuration > 0 && chronological.count > 10)
                ? stratifiedSample(chronological, limit: max(8, Int((budget / 3.5).rounded()) + 4))
                : chronological
            var lastPersonID: UUID?
            for item in sampled {
                if activePeople.count > 1, item.person.id == lastPersonID, chosen.count < sampled.count - 1 {
                    let hasOtherAhead = sampled.contains {
                        $0.person.id != lastPersonID &&
                        ($0.segment.sourcePath > item.segment.sourcePath ||
                         ($0.segment.sourcePath == item.segment.sourcePath && $0.segment.startTime > item.segment.startTime))
                    }
                    if hasOtherAhead { continue }
                }
                if !chosen.isEmpty && accumulated + item.segment.duration > budget * 1.15 { break }
                chosen.append(item)
                accumulated += item.segment.duration
                lastPersonID = item.person.id
                if accumulated >= budget { break }
            }
            if chosen.isEmpty, let first = chronological.first {
                chosen = [first]
            }

        case .chronological, .aiNarrative:
            // 앞부분에만 몰리지 않도록 영상 범위 전체를 균등 버킷으로 나눠 대표 구간을 추출합니다.
            let chronological = candidates.sorted {
                if $0.segment.sourcePath != $1.segment.sourcePath { return $0.segment.sourcePath < $1.segment.sourcePath }
                return $0.segment.startTime < $1.segment.startTime
            }
            if targetDuration > 0 && chronological.count > 6 {
                let targetSlots = max(4, min(chronological.count, Int((budget / 5.0).rounded())))
                let bucketSize = max(1, chronological.count / targetSlots)
                var cursor = 0
                while cursor < chronological.count && accumulated < budget {
                    let end = min(chronological.count, cursor + bucketSize)
                    let slice = chronological[cursor..<end]
                    if let best = slice.max(by: { $0.score < $1.score }) {
                        if !chosen.isEmpty && accumulated + best.segment.duration > budget * 1.18 {
                            cursor += bucketSize
                            continue
                        }
                        chosen.append(best)
                        accumulated += best.segment.duration
                    }
                    cursor += bucketSize
                }
            } else {
                for item in chronological {
                    if !chosen.isEmpty && accumulated + item.segment.duration > budget * 1.15 { break }
                    chosen.append(item)
                    accumulated += item.segment.duration
                    if accumulated >= budget { break }
                }
            }
        }

        // 동일 소스에서 겹치는 시간 구간은 앞선 비트를 우선하고 중복을 제거합니다.
        var deduped: [Candidate] = []
        for item in chosen {
            let overlaps = deduped.contains { existing in
                existing.segment.sourcePath == item.segment.sourcePath &&
                existing.segment.endTime > item.segment.startTime + 0.15 &&
                existing.segment.startTime < item.segment.endTime - 0.15
            }
            if !overlaps {
                deduped.append(item)
            }
        }

        let beats: [PersonStoryBeat] = deduped.enumerated().map { idx, item in
            let roleLabel: String = {
                if deduped.count >= 4 {
                    if idx == 0 { return "도입" }
                    if idx == deduped.count - 1 { return "마무리" }
                    if idx == deduped.count - 2 { return "클라이맥스" }
                    return "전개 \(idx)"
                }
                return "장면 \(idx + 1)"
            }()
            return PersonStoryBeat(
                personID: item.person.id,
                personName: item.person.name,
                colorHex: item.person.colorHex,
                sourcePath: item.segment.sourcePath,
                sourceDuration: item.segment.sourceDuration,
                startTime: item.segment.startTime,
                endTime: item.segment.endTime,
                title: "\(roleLabel) · \(item.person.name)",
                note: item.segment.transcriptSnippet,
                transition: idx == 0 ? .none : transition,
                faceFocusX: item.segment.averageFaceFocusX
            )
        }

        let names = activePeople.map(\.name).joined(separator: ", ")
        let title = "\(names) \(template.shortTitle)"
        let total = beats.reduce(0) { $0 + $1.duration }
        let summary = "\(beats.count)개 장면 · 약 \(Int(total.rounded()))초 (\(template.title))"
        return PersonStoryDraft(title: title, template: template, summary: summary, beats: beats)
    }

    // MARK: - 랜덤 AI 스토리 컨셉 · 편집 기법 · 전환 팔레트 · 레시피 생성기

    /// 랜덤 AI 스토리 생성에 사용되는 8가지 편집·구성 기법입니다.
    public enum RandomEditingTechnique: String, Codable, Sendable, CaseIterable, Identifiable {
        case coldOpenFlashback
        case threeActCrescendo
        case crossCutDialogue
        case reverseChronology
        case spotlightHero
        case contrastDuality
        case rhythmMontage
        case chapterDigest

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .coldOpenFlashback: "콜드 오픈 · 회상"
            case .threeActCrescendo: "3막 점층 가속"
            case .crossCutDialogue: "교차 티키타카"
            case .reverseChronology: "역순 리와인드"
            case .spotlightHero: "주인공 원톱 집중"
            case .contrastDuality: "대조 · 반전 컷"
            case .rhythmMontage: "리듬 몽타주"
            case .chapterDigest: "전 구간 챕터 요약"
            }
        }

        public var shortDescription: String {
            switch self {
            case .coldOpenFlashback: "후반 클라이맥스 1컷을 오프닝 훅으로 배치 후 시간순 전개"
            case .threeActCrescendo: "초반 여유 컷에서 후반 짧은 컷으로 점점 빨라지는 가속 리듬"
            case .crossCutDialogue: "인물 A↔B가 번갈아 대사·리액션을 주고받는 교차 편집"
            case .reverseChronology: "결말에서 시작점으로 거슬러 올라가는 미스터리 역순 전개"
            case .spotlightHero: "랜덤 주인공 비중 70% + 주변 인물 리액션 30% 삽입"
            case .contrastDuality: "잔잔한 구간과 고에너지·대사 하이라이트를 번갈아 대비"
            case .rhythmMontage: "긴 컷–짧은 컷–짧은 컷–긴 컷의 4박자 뮤비풍 리듬 트리밍"
            case .chapterDigest: "영상 전체를 균등 분할해 각 구간의 대표 장면을 골고루 추출"
            }
        }

        public var promptInstruction: String {
            switch self {
            case .coldOpenFlashback:
                "후반부의 가장 강렬한 1컷을 오프닝 콜드 오픈 훅으로 먼저 보여준 뒤, 처음으로 돌아가 시간순으로 사건을 전개해줘."
            case .threeActCrescendo:
                "초반에는 여유로운 컷으로 분위기를 깔고, 중반을 거쳐 후반으로 갈수록 컷 길이를 점점 짧게 가속하는 3막 크레센도로 편집해줘."
            case .crossCutDialogue:
                "등장인물들이 번갈아 등장하며 대사와 리액션이 핑퐁처럼 이어지는 교차 티키타카 구조로 배치해줘."
            case .reverseChronology:
                "가장 인상적인 후반 결과 장면부터 시작해 시간을 거꾸로 거슬러 올라가는 역순 리와인드 미스터리 구성으로 엮어줘."
            case .spotlightHero:
                "한 명의 주인공에게 전체의 약 70% 비중을 집중하고, 사이사이에 다른 인물들의 리액션 컷을 30% 배치해줘."
            case .contrastDuality:
                "차분·정적인 장면과 활기찬 대사·표정 하이라이트를 의도적으로 번갈아 대비시켜 반전 매력을 살려줘."
            case .rhythmMontage:
                "긴 컷–짧은 컷–짧은 컷–긴 컷의 4박자 리듬감으로 뮤직비디오 몽타주처럼 경쾌하게 구성해줘."
            case .chapterDigest:
                "영상의 초반·중반·후반 전 구간에서 편중 없이 고르게 대표 챕터 장면을 뽑아 한 편의 요약본으로 만들어줘."
            }
        }

        public var preferredArc: AIStoryArc {
            switch self {
            case .coldOpenFlashback: .hookFirst
            case .threeActCrescendo: .classicFourAct
            case .crossCutDialogue: .dialoguePingPong
            case .reverseChronology: .hookFirst
            case .spotlightHero: .classicFourAct
            case .contrastDuality: .classicFourAct
            case .rhythmMontage: .hookFirst
            case .chapterDigest: .chronological
            }
        }

        public var preferredPacing: AIStoryPacing {
            switch self {
            case .coldOpenFlashback: .balanced
            case .threeActCrescendo: .fast
            case .crossCutDialogue: .fast
            case .reverseChronology: .balanced
            case .spotlightHero: .relaxed
            case .contrastDuality: .balanced
            case .rhythmMontage: .fast
            case .chapterDigest: .balanced
            }
        }
    }

    /// 랜덤 스토리에 장면별로 다채롭게 믹스할 전환 효과 팔레트입니다.
    public enum RandomTransitionPalette: String, Codable, Sendable, CaseIterable, Identifiable {
        case cinematicFade
        case dynamicWipe
        case impactZoomSlide
        case geometricPop
        case retroGlitch
        case sharpHardCut
        case softDissolve

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .cinematicFade: "시네마틱 페이드"
            case .dynamicWipe: "다이내믹 와이프"
            case .impactZoomSlide: "줌 · 슬라이드 임팩트"
            case .geometricPop: "도형 · 팝 전환"
            case .retroGlitch: "레트로 · 글리치"
            case .sharpHardCut: "샤프 하드컷"
            case .softDissolve: "소프트 디졸브"
            }
        }

        public var transitions: [VideoTransitionType] {
            switch self {
            case .cinematicFade: [.crossDissolve, .fadeToBlack, .fadeGrays, .distance]
            case .dynamicWipe: [.wipeLeft, .wipeRight, .smoothLeft, .smoothRight, .wipeDiagonalTL, .wipeDiagonalBR]
            case .impactZoomSlide: [.zoomIn, .slideLeft, .slideRight, .slideUp, .hBlur, .squeezeH]
            case .geometricPop: [.circleOpen, .circleCrop, .rectCrop, .radial, .horzOpen, .vertOpen]
            case .retroGlitch: [.pixelize, .dissolve, .fadeToWhite, .squeezeV, .hBlur]
            case .sharpHardCut: [.none, .none, .none, .fadeToBlack]
            case .softDissolve: [.crossDissolve, .fadeToWhite, .distance, .smoothRight]
            }
        }

        public var primaryTransition: VideoTransitionType {
            transitions.first ?? .crossDissolve
        }

        public func transition(at beatIndex: Int, isAfterHook: Bool, seed: Int) -> VideoTransitionType {
            if beatIndex == 0 { return .none }
            if isAfterHook && beatIndex == 1 {
                switch self {
                case .cinematicFade, .sharpHardCut: return .fadeToBlack
                case .impactZoomSlide, .retroGlitch: return .fadeToWhite
                default: return primaryTransition
                }
            }
            let list = transitions
            guard !list.isEmpty else { return .none }
            let idx = abs(seed &+ beatIndex &* 7) % list.count
            return list[idx]
        }
    }

    /// 연속 랜덤 생성 시 직전 컨셉·기법·사용 구간을 회피하기 위한 최근 이력입니다.
    public struct RandomStoryHistory: Sendable, Equatable {
        public var recentConceptIDs: [String]
        public var recentTechniques: [RandomEditingTechnique]
        public var recentPalettes: [RandomTransitionPalette]
        public var recentSegmentKeys: Set<String>

        public init(
            recentConceptIDs: [String] = [],
            recentTechniques: [RandomEditingTechnique] = [],
            recentPalettes: [RandomTransitionPalette] = [],
            recentSegmentKeys: Set<String> = []
        ) {
            self.recentConceptIDs = recentConceptIDs
            self.recentTechniques = recentTechniques
            self.recentPalettes = recentPalettes
            self.recentSegmentKeys = recentSegmentKeys
        }

        public mutating func record(recipe: RandomStoryRecipe, usedBeats: [PersonStoryBeat]) {
            recentConceptIDs.append(recipe.concept.id)
            if recentConceptIDs.count > 5 { recentConceptIDs.removeFirst(recentConceptIDs.count - 5) }

            recentTechniques.append(recipe.technique)
            if recentTechniques.count > 4 { recentTechniques.removeFirst(recentTechniques.count - 4) }

            recentPalettes.append(recipe.transitionPalette)
            if recentPalettes.count > 3 { recentPalettes.removeFirst(recentPalettes.count - 3) }

            let newKeys = usedBeats.map { Self.segmentKey(sourcePath: $0.sourcePath, startTime: $0.startTime) }
            recentSegmentKeys.formUnion(newKeys)
            if recentSegmentKeys.count > 48 {
                recentSegmentKeys = Set(newKeys)
            }
        }

        public static func segmentKey(sourcePath: String, startTime: TimeInterval) -> String {
            let bucket = Int((startTime / 3.0).rounded())
            return "\(sourcePath)|\(bucket)"
        }
    }

    public struct RandomStoryConcept: Sendable, Equatable, Identifiable {
        public let id: String
        public let title: String
        public let prompt: String
        public let recommendedDuration: TimeInterval
        public let transition: VideoTransitionType
        public let prefersDialogue: Bool
        public let prefersHookOpener: Bool
        public let genre: AIStoryGenre

        public init(
            id: String,
            title: String,
            prompt: String,
            recommendedDuration: TimeInterval,
            transition: VideoTransitionType,
            prefersDialogue: Bool,
            prefersHookOpener: Bool,
            genre: AIStoryGenre = .vlog
        ) {
            self.id = id
            self.title = title
            self.prompt = prompt
            self.recommendedDuration = recommendedDuration
            self.transition = transition
            self.prefersDialogue = prefersDialogue
            self.prefersHookOpener = prefersHookOpener
            self.genre = genre
        }
    }

    public struct RandomStoryRecipe: Sendable, Equatable {
        public let concept: RandomStoryConcept
        public let selectedPersonIDs: Set<UUID>
        public let targetDuration: TimeInterval
        public let transition: VideoTransitionType
        public let prompt: String
        public let technique: RandomEditingTechnique
        public let transitionPalette: RandomTransitionPalette
        public let directingOptions: AIStoryDirectingOptions
        public let creativeSeed: Int

        public init(
            concept: RandomStoryConcept,
            selectedPersonIDs: Set<UUID>,
            targetDuration: TimeInterval,
            transition: VideoTransitionType,
            prompt: String,
            technique: RandomEditingTechnique = .coldOpenFlashback,
            transitionPalette: RandomTransitionPalette = .cinematicFade,
            directingOptions: AIStoryDirectingOptions = AIStoryDirectingOptions(),
            creativeSeed: Int = Int.random(in: 1000...999_999)
        ) {
            self.concept = concept
            self.selectedPersonIDs = selectedPersonIDs
            self.targetDuration = targetDuration
            self.transition = transition
            self.prompt = prompt
            self.technique = technique
            self.transitionPalette = transitionPalette
            self.directingOptions = directingOptions
            self.creativeSeed = creativeSeed
        }
    }

    public static let randomStoryConcepts: [RandomStoryConcept] = [
        RandomStoryConcept(
            id: "trailer",
            title: "영화 예고편 컷",
            prompt: "영화 예고편처럼 가장 강렬한 표정이나 대사를 오프닝 훅으로 배치하고, 점점 긴장감이 고조되는 리듬으로 편집해줘.",
            recommendedDuration: 35,
            transition: .fadeToBlack,
            prefersDialogue: false,
            prefersHookOpener: true,
            genre: .trailer
        ),
        RandomStoryConcept(
            id: "vlog",
            title: "감성 브이로그",
            prompt: "따뜻하고 자연스러운 브이로그처럼 인물들의 매력적인 순간을 부드러운 디졸브로 이어줘.",
            recommendedDuration: 60,
            transition: .crossDissolve,
            prefersDialogue: false,
            prefersHookOpener: false,
            genre: .vlog
        ),
        RandomStoryConcept(
            id: "variety",
            title: "예능 하이라이트",
            prompt: "빠른 템포의 예능 하이라이트처럼 리액션과 핵심 대사 위주로 경쾌하고 지루하지 않게 구성해줘.",
            recommendedDuration: 45,
            transition: .slideLeft,
            prefersDialogue: true,
            prefersHookOpener: true,
            genre: .variety
        ),
        RandomStoryConcept(
            id: "tikitaka",
            title: "티키타카 대화극",
            prompt: "등장인물들의 대사가 주거니 받거니 이어지는 티키타카 리듬으로 번갈아 교차 편집해줘.",
            recommendedDuration: 55,
            transition: .none,
            prefersDialogue: true,
            prefersHookOpener: false,
            genre: .interview
        ),
        RandomStoryConcept(
            id: "shorts",
            title: "30초 숏폼 임팩트",
            prompt: "첫 3초 안에 시선을 사로잡는 장면을 앞에 두고 30초 내로 임팩트 있게 끝나는 숏폼 스토리를 만들어줘.",
            recommendedDuration: 30,
            transition: .zoomIn,
            prefersDialogue: false,
            prefersHookOpener: true,
            genre: .shortsHook
        ),
        RandomStoryConcept(
            id: "documentary",
            title: "인물 미니 다큐",
            prompt: "선택된 주인공의 서사를 차분하게 따라가는 미니 다큐멘터리 기승전결로 구성해줘.",
            recommendedDuration: 70,
            transition: .crossDissolve,
            prefersDialogue: false,
            prefersHookOpener: false,
            genre: .documentary
        ),
        RandomStoryConcept(
            id: "twist",
            title: "반전 스토리 컷",
            prompt: "초반에는 잔잔하게 시작하다가 후반에 분위기가 전환되는 기승전결 반전 스토리로 엮어줘.",
            recommendedDuration: 50,
            transition: .fadeToBlack,
            prefersDialogue: false,
            prefersHookOpener: false,
            genre: .trailer
        ),
        RandomStoryConcept(
            id: "montage",
            title: "감각적 몽타주",
            prompt: "인물들의 다양한 순간을 리드미컬하게 이어 붙이는 뮤직비디오풍 감각적 몽타주로 만들어줘.",
            recommendedDuration: 40,
            transition: .crossDissolve,
            prefersDialogue: false,
            prefersHookOpener: true,
            genre: .vlog
        ),
        RandomStoryConcept(
            id: "mysteryRewind",
            title: "미스터리 리와인드",
            prompt: "결말의 결정적 순간을 먼저 던지고, 시간이 거꾸로 풀려가는 듯한 미스터리 편집으로 호기심을 자극해줘.",
            recommendedDuration: 45,
            transition: .fadeGrays,
            prefersDialogue: false,
            prefersHookOpener: true,
            genre: .trailer
        ),
        RandomStoryConcept(
            id: "heroSpotlight",
            title: "주인공 원톱 집중",
            prompt: "한 명의 주인공이 극을 이끌어가고 주변 인물들의 짧은 리액션이 양념처럼 들어가는 원톱 하이라이트로 만들어줘.",
            recommendedDuration: 50,
            transition: .smoothLeft,
            prefersDialogue: false,
            prefersHookOpener: true,
            genre: .documentary
        ),
        RandomStoryConcept(
            id: "beatMusicVideo",
            title: "비트 리듬 뮤비",
            prompt: "장단 리듬이 살아있는 뮤직비디오 컷처럼 표정 변화와 움직임이 돋보이는 컷을 리드미컬하게 연결해줘.",
            recommendedDuration: 35,
            transition: .hBlur,
            prefersDialogue: false,
            prefersHookOpener: true,
            genre: .shortsHook
        ),
        RandomStoryConcept(
            id: "cinemaNoir",
            title: "시네마 느와르",
            prompt: "묵직하고 여운이 남는 영화적 호흡으로, 대사와 침묵의 대비가 돋보이는 시네마 컷을 구성해줘.",
            recommendedDuration: 65,
            transition: .fadeToBlack,
            prefersDialogue: false,
            prefersHookOpener: false,
            genre: .documentary
        ),
        RandomStoryConcept(
            id: "retroPop",
            title: "레트로 팝 컷",
            prompt: "통통 튀는 레트로 팝 감성으로 도형·모자이크 전환과 발랄한 순간을 톡톡 튀게 이어줘.",
            recommendedDuration: 40,
            transition: .circleOpen,
            prefersDialogue: false,
            prefersHookOpener: true,
            genre: .variety
        ),
        RandomStoryConcept(
            id: "emotionArc",
            title: "감정선 클라이맥스",
            prompt: "잔잔한 도입에서 시작해 인물들의 감정과 에너지가 최고조에 달하는 클라이맥스로 쌓아 올려줘.",
            recommendedDuration: 55,
            transition: .distance,
            prefersDialogue: false,
            prefersHookOpener: false,
            genre: .vlog
        ),
        RandomStoryConcept(
            id: "behindScenes",
            title: "비하인드 밀착 컷",
            prompt: "카메라 뒤 자연스러운 웃음과 솔직한 대화를 밀착 취재하듯 생생하게 엮어줘.",
            recommendedDuration: 50,
            transition: .none,
            prefersDialogue: true,
            prefersHookOpener: false,
            genre: .interview
        ),
        RandomStoryConcept(
            id: "teaserCountdown",
            title: "카운트다운 티저",
            prompt: "점점 빨라지는 컷 템포로 기대감을 끌어올리다 마지막 한 컷에서 강렬하게 끝나는 티저를 만들어줘.",
            recommendedDuration: 30,
            transition: .fadeToWhite,
            prefersDialogue: false,
            prefersHookOpener: true,
            genre: .shortsHook
        )
    ]

    /// 인식된 인물 목록에서 매번 새로운 컨셉·편집 기법·전환 팔레트·영상 구간·출연진 조합의 랜덤 AI 스토리 레시피를 뽑습니다.
    public static func pickRandomStoryRecipe(
        from people: [RecognizedPerson],
        excludingConceptID: String? = nil,
        preferredTechnique: RandomEditingTechnique? = nil,
        preferredSourceRange: StorySourceTimeRangeSpec = StorySourceTimeRangeSpec(),
        history: RandomStoryHistory = RandomStoryHistory()
    ) -> RandomStoryRecipe {
        let effectiveRange = resolveEffectiveSourceRange(
            for: preferredSourceRange,
            people: people,
            randomizeWhenUnconstrained: true
        )
        let filteredPeople = filterPeople(people, by: effectiveRange)
        let activeCandidates = filteredPeople.filter { !$0.appearances.isEmpty }
        let usablePeople = activeCandidates.isEmpty ? people : activeCandidates
        let finalRange = activeCandidates.isEmpty ? StorySourceTimeRangeSpec(mode: .fullBalanced) : effectiveRange

        var excludedIDs = Set(history.recentConceptIDs)
        if let excludingConceptID { excludedIDs.insert(excludingConceptID) }

        let eligibleByCast = randomStoryConcepts.filter { !($0.prefersDialogue) || usablePeople.count >= 2 }
        let freshConcepts = eligibleByCast.filter { !excludedIDs.contains($0.id) }
        let conceptPool = !freshConcepts.isEmpty ? freshConcepts : (!eligibleByCast.isEmpty ? eligibleByCast : randomStoryConcepts)
        let concept = conceptPool.randomElement() ?? randomStoryConcepts[0]

        // 편집 기법 선택 (지정 기법 우선, 아니면 최근 사용 기법 회피 + 출연 인원 적합성 반영)
        let technique: RandomEditingTechnique
        if let preferredTechnique {
            technique = preferredTechnique
        } else {
            let validTechs = RandomEditingTechnique.allCases.filter { tech in
                if tech == .crossCutDialogue && usablePeople.count < 2 { return false }
                return true
            }
            let freshTechs = validTechs.filter { !history.recentTechniques.contains($0) }
            technique = (freshTechs.isEmpty ? validTechs : freshTechs).randomElement() ?? .coldOpenFlashback
        }

        // 전환 팔레트 선택 (최근 팔레트 회피)
        let freshPalettes = RandomTransitionPalette.allCases.filter { !history.recentPalettes.contains($0) }
        let palette = (freshPalettes.isEmpty ? RandomTransitionPalette.allCases : freshPalettes).randomElement() ?? .cinematicFade

        // 출연진 조합 선택
        let selectedIDs: Set<UUID>
        var leadID: UUID? = nil
        if usablePeople.count <= 1 {
            selectedIDs = Set(usablePeople.map(\.id))
            leadID = usablePeople.first?.id
        } else if technique == .crossCutDialogue || concept.prefersDialogue {
            let pickCount = min(usablePeople.count, Int.random(in: 2...min(3, usablePeople.count)))
            selectedIDs = Set(usablePeople.shuffled().prefix(pickCount).map(\.id))
        } else if technique == .spotlightHero {
            let shuffled = usablePeople.shuffled()
            leadID = shuffled.first?.id
            let pickCount = min(usablePeople.count, Int.random(in: 2...min(4, usablePeople.count)))
            selectedIDs = Set(shuffled.prefix(pickCount).map(\.id))
        } else {
            let pickCount = min(usablePeople.count, Int.random(in: 1...min(4, usablePeople.count)))
            selectedIDs = Set(usablePeople.shuffled().prefix(pickCount).map(\.id))
            if Bool.random() {
                leadID = selectedIDs.randomElement()
            }
        }

        let pacing: AIStoryPacing = Bool.random() ? technique.preferredPacing : (AIStoryPacing.allCases.randomElement() ?? .balanced)
        let options = AIStoryDirectingOptions(
            genre: concept.genre,
            pacing: pacing,
            arc: technique.preferredArc,
            leadPersonID: leadID,
            preferDialogueCuts: concept.prefersDialogue || technique == .crossCutDialogue,
            includeOpeningHook: concept.prefersHookOpener || technique == .coldOpenFlashback || technique == .reverseChronology,
            preferredBeatCount: 0,
            sourceRange: finalRange
        )

        let combinedPrompt = "[\(concept.title) × \(technique.title) · 구간: \(finalRange.summaryLabel)] \(concept.prompt) \(technique.promptInstruction)"
        let seed = Int.random(in: 1000...999_999)

        return RandomStoryRecipe(
            concept: concept,
            selectedPersonIDs: selectedIDs,
            targetDuration: concept.recommendedDuration,
            transition: palette.primaryTransition,
            prompt: combinedPrompt,
            technique: technique,
            transitionPalette: palette,
            directingOptions: options,
            creativeSeed: seed
        )
    }

    /// 서로 다른 기법·컨셉·팔레트·영상 구간으로 N개의 다양한 랜덤 레시피를 한 번에 생성합니다.
    public static func pickDiverseRandomRecipes(
        from people: [RecognizedPerson],
        count: Int = 3,
        preferredSourceRange: StorySourceTimeRangeSpec = StorySourceTimeRangeSpec(),
        baseHistory: RandomStoryHistory = RandomStoryHistory()
    ) -> [RandomStoryRecipe] {
        guard !people.isEmpty, count > 0 else { return [] }
        var rollingHistory = baseHistory
        var recipes: [RandomStoryRecipe] = []
        let rangeCycle: [StorySourceTimeRangeMode] = [.front, .middle, .back, .fullBalanced, .mixedRandom]
        for idx in 0..<count {
            let slotRange: StorySourceTimeRangeSpec
            if preferredSourceRange.mode == .fullBalanced || preferredSourceRange.mode == .mixedRandom {
                slotRange = StorySourceTimeRangeSpec(mode: rangeCycle[idx % rangeCycle.count])
            } else {
                slotRange = preferredSourceRange
            }
            let recipe = pickRandomStoryRecipe(
                from: people,
                preferredSourceRange: slotRange,
                history: rollingHistory
            )
            recipes.append(recipe)
            rollingHistory.record(recipe: recipe, usedBeats: [])
        }
        return recipes
    }

    /// LLM 미연결 시에도 선택된 편집 기법(8종)·전환 팔레트(7종)·영상 구간·신선도 회피를 실제로 적용해 매번 색다른 스토리보드를 생성합니다.
    public static func buildRandomLocalStoryDraft(
        recipe: RandomStoryRecipe,
        people: [RecognizedPerson],
        avoidSegmentKeys: Set<String> = []
    ) -> PersonStoryDraft {
        let rangedPeople = filterPeople(people, by: recipe.directingOptions.sourceRange)
        let activeRanged = rangedPeople.filter { recipe.selectedPersonIDs.isEmpty || recipe.selectedPersonIDs.contains($0.id) }
        let active = activeRanged.flatMap(\.appearances).isEmpty
            ? people.filter { recipe.selectedPersonIDs.isEmpty || recipe.selectedPersonIDs.contains($0.id) }
            : activeRanged
        guard !active.isEmpty else {
            return PersonStoryDraft(title: recipe.concept.title, template: .aiNarrative, summary: "선택된 인물이 없습니다.", beats: [])
        }

        typealias Candidate = (person: RecognizedPerson, segment: PersonAppearanceSegment)
        var allCandidates: [Candidate] = []
        for p in active {
            for seg in p.appearances {
                allCandidates.append((p, seg))
            }
        }
        guard !allCandidates.isEmpty else {
            return PersonStoryDraft(title: recipe.concept.title, template: .aiNarrative, summary: "출연 구간이 없습니다.", beats: [])
        }

        let budget = max(15, recipe.targetDuration)

        func noveltyBonus(_ seg: PersonAppearanceSegment) -> Double {
            let key = RandomStoryHistory.segmentKey(sourcePath: seg.sourcePath, startTime: seg.startTime)
            return avoidSegmentKeys.contains(key) ? -0.45 : 0.35
        }

        func impactScore(_ c: Candidate) -> Double {
            c.segment.peakQuality
                + (c.segment.transcriptSnippet.isEmpty ? 0 : 0.45)
                + noveltyBonus(c.segment)
                + Double.random(in: 0...0.25)
        }

        func overlapsAny(_ seg: PersonAppearanceSegment, in list: [Candidate]) -> Bool {
            list.contains { existing in
                existing.segment.sourcePath == seg.sourcePath &&
                existing.segment.endTime > seg.startTime + 0.15 &&
                existing.segment.startTime < seg.endTime - 0.15
            }
        }

        /// 구간 길이를 목표 길이에 맞게 중앙 또는 앞쪽 기준으로 트리밍합니다.
        func trimSegment(_ seg: PersonAppearanceSegment, maxDuration: TimeInterval) -> PersonAppearanceSegment {
            guard seg.duration > maxDuration, maxDuration >= 1.2 else { return seg }
            let extra = seg.duration - maxDuration
            let start = seg.startTime + extra * 0.25
            let end = min(seg.endTime, start + maxDuration)
            return PersonAppearanceSegment(
                id: seg.id,
                sourcePath: seg.sourcePath,
                sourceDuration: seg.sourceDuration,
                startTime: start,
                endTime: end,
                averageFaceFocusX: seg.averageFaceFocusX,
                peakQuality: seg.peakQuality,
                sampleCount: seg.sampleCount,
                transcriptSnippet: seg.transcriptSnippet
            )
        }

        var chosen: [Candidate] = []
        var accumulated: TimeInterval = 0

        switch recipe.technique {
        case .coldOpenFlashback:
            // 후반부(40% 이후) 최고 임팩트 1컷을 오프닝 훅으로 배치 → 나머지는 시간순 전개
            var remaining = allCandidates
            let lateIndices = remaining.indices.filter {
                let dur = max(1, remaining[$0].segment.sourceDuration)
                return remaining[$0].segment.startTime / dur >= 0.35
            }
            let hookCandidates = lateIndices.isEmpty ? Array(remaining.indices) : lateIndices
            if let hookIdx = hookCandidates.max(by: { impactScore(remaining[$0]) < impactScore(remaining[$1]) }) {
                let rawHook = remaining.remove(at: hookIdx)
                let hook: Candidate = (rawHook.person, trimSegment(rawHook.segment, maxDuration: 4.0))
                chosen.append(hook)
                accumulated += hook.segment.duration
            }
            // 나머지는 신선도+점수 상위에서 뽑아 시간순 정렬
            let scored = remaining.sorted { impactScore($0) > impactScore($1) }
            var body: [Candidate] = []
            for item in scored {
                if overlapsAny(item.segment, in: chosen) || overlapsAny(item.segment, in: body) { continue }
                if !body.isEmpty && accumulated + item.segment.duration > budget * 1.15 { continue }
                body.append(item)
                accumulated += item.segment.duration
                if accumulated >= budget { break }
            }
            body.sort { $0.segment.startTime < $1.segment.startTime }
            chosen.append(contentsOf: body)

        case .threeActCrescendo:
            // 전체를 시간순 정렬 후 초반(긴 컷) → 중반(보통) → 후반(짧은 컷)으로 점층 가속
            let sortedByTime = allCandidates.sorted { $0.segment.startTime < $1.segment.startTime }
            let targetSlots = max(4, min(12, Int((budget / 4.2).rounded())))
            let step = max(1, sortedByTime.count / targetSlots)
            var picked: [Candidate] = []
            var cursor = 0
            while cursor < sortedByTime.count && picked.count < targetSlots {
                let end = min(sortedByTime.count, cursor + step)
                let slice = Array(sortedByTime[cursor..<end])
                if let best = slice.max(by: { impactScore($0) < impactScore($1) }),
                   !overlapsAny(best.segment, in: picked) {
                    picked.append(best)
                }
                cursor += step
            }
            let count = max(1, picked.count)
            for (idx, item) in picked.enumerated() {
                let progress = Double(idx) / Double(max(1, count - 1))
                // 초반 최대 7초 → 후반 최대 2.4초로 가속
                let maxCut = 7.0 - progress * 4.6
                let trimmed = trimSegment(item.segment, maxDuration: maxCut)
                if !chosen.isEmpty && accumulated + trimmed.duration > budget * 1.18 { break }
                chosen.append((item.person, trimmed))
                accumulated += trimmed.duration
            }

        case .crossCutDialogue:
            // 대사가 있는 구간 우선 + 인물 A↔B 교차 배치
            var remaining = allCandidates.sorted {
                let a = (Double($0.segment.transcriptSnippet.isEmpty ? 0 : 1) * 1.2) + impactScore($0)
                let b = (Double($1.segment.transcriptSnippet.isEmpty ? 0 : 1) * 1.2) + impactScore($1)
                return a > b
            }
            while !remaining.isEmpty && accumulated < budget {
                let lastPersonID = chosen.last?.person.id
                let nextIdx = remaining.firstIndex(where: {
                    $0.person.id != lastPersonID && !overlapsAny($0.segment, in: chosen)
                }) ?? remaining.firstIndex(where: { !overlapsAny($0.segment, in: chosen) })
                guard let idx = nextIdx else { break }
                let item = remaining.remove(at: idx)
                let trimmed = trimSegment(item.segment, maxDuration: 5.5)
                if !chosen.isEmpty && accumulated + trimmed.duration > budget * 1.15 { continue }
                chosen.append((item.person, trimmed))
                accumulated += trimmed.duration
            }

        case .reverseChronology:
            // 후반 → 초반 역순으로 전개
            let scored = allCandidates.sorted { impactScore($0) > impactScore($1) }
            for item in scored {
                if overlapsAny(item.segment, in: chosen) { continue }
                if !chosen.isEmpty && accumulated + item.segment.duration > budget * 1.15 { continue }
                chosen.append(item)
                accumulated += item.segment.duration
                if accumulated >= budget { break }
            }
            chosen.sort { $0.segment.startTime > $1.segment.startTime }

        case .spotlightHero:
            // 주인공(leadPersonID) 70% + 주변 인물 리액션 30%
            let heroID = recipe.directingOptions.leadPersonID ?? active.first?.id
            var heroPool = allCandidates.filter { $0.person.id == heroID }.sorted { impactScore($0) > impactScore($1) }
            var supportPool = allCandidates.filter { $0.person.id != heroID }.sorted { impactScore($0) > impactScore($1) }
            var step = 0
            while (!heroPool.isEmpty || !supportPool.isEmpty) && accumulated < budget {
                let pickSupport = (step % 3 == 2) && !supportPool.isEmpty
                let candidate: Candidate?
                if pickSupport {
                    candidate = supportPool.removeFirst()
                } else if !heroPool.isEmpty {
                    candidate = heroPool.removeFirst()
                } else {
                    candidate = supportPool.removeFirst()
                }
                step += 1
                guard let item = candidate, !overlapsAny(item.segment, in: chosen) else { continue }
                let maxCut: TimeInterval = pickSupport ? 3.2 : 6.5
                let trimmed = trimSegment(item.segment, maxDuration: maxCut)
                if !chosen.isEmpty && accumulated + trimmed.duration > budget * 1.15 { continue }
                chosen.append((item.person, trimmed))
                accumulated += trimmed.duration
            }

        case .contrastDuality:
            // 대사/고에너지 컷과 잔잔한 롱테이크 컷을 교차 대비
            var highPool = allCandidates.filter { !$0.segment.transcriptSnippet.isEmpty || $0.segment.peakQuality >= 0.7 }
                .sorted { impactScore($0) > impactScore($1) }
            var calmPool = allCandidates.filter { $0.segment.transcriptSnippet.isEmpty && $0.segment.peakQuality < 0.7 }
                .sorted { impactScore($0) > impactScore($1) }
            if calmPool.isEmpty {
                let half = max(1, highPool.count / 2)
                calmPool = Array(highPool.suffix(from: half))
                highPool = Array(highPool.prefix(half))
            }
            var useCalm = true
            while (!highPool.isEmpty || !calmPool.isEmpty) && accumulated < budget {
                let item: Candidate
                if useCalm && !calmPool.isEmpty {
                    item = calmPool.removeFirst()
                } else if !highPool.isEmpty {
                    item = highPool.removeFirst()
                } else {
                    item = calmPool.removeFirst()
                }
                useCalm.toggle()
                if overlapsAny(item.segment, in: chosen) { continue }
                if !chosen.isEmpty && accumulated + item.segment.duration > budget * 1.15 { continue }
                chosen.append(item)
                accumulated += item.segment.duration
            }

        case .rhythmMontage:
            // 4박자 리듬 패턴: 장(4.5s) - 단(2.0s) - 단(2.0s) - 장(5.0s)
            let pattern: [TimeInterval] = [4.5, 2.0, 2.0, 5.0]
            let scored = allCandidates.sorted { impactScore($0) > impactScore($1) }
            for item in scored {
                if overlapsAny(item.segment, in: chosen) { continue }
                let targetMax = pattern[chosen.count % pattern.count]
                let trimmed = trimSegment(item.segment, maxDuration: targetMax)
                if !chosen.isEmpty && accumulated + trimmed.duration > budget * 1.15 { continue }
                chosen.append((item.person, trimmed))
                accumulated += trimmed.duration
                if accumulated >= budget { break }
            }

        case .chapterDigest:
            // 영상 전체 타임라인을 N등분해 각 챕터에서 대표 장면 1개씩 추출
            let maxTime = allCandidates.map(\.segment.endTime).max() ?? 60
            let minTime = allCandidates.map(\.segment.startTime).min() ?? 0
            let span = max(1, maxTime - minTime)
            let chapters = max(4, min(10, Int((budget / 5.5).rounded())))
            for chapterIdx in 0..<chapters {
                let bucketStart = minTime + (span * Double(chapterIdx) / Double(chapters))
                let bucketEnd = minTime + (span * Double(chapterIdx + 1) / Double(chapters))
                let inBucket = allCandidates.filter {
                    let mid = ($0.segment.startTime + $0.segment.endTime) * 0.5
                    return mid >= bucketStart && mid <= bucketEnd && !overlapsAny($0.segment, in: chosen)
                }
                if let best = inBucket.max(by: { impactScore($0) < impactScore($1) }) {
                    let trimmed = trimSegment(best.segment, maxDuration: max(3.5, budget / Double(chapters) * 1.15))
                    chosen.append((best.person, trimmed))
                    accumulated += trimmed.duration
                }
            }
            if chosen.isEmpty {
                chosen = Array(allCandidates.shuffled().prefix(4))
            }
        }

        let hasHookOpener = recipe.concept.prefersHookOpener || recipe.technique == .coldOpenFlashback
        let beats: [PersonStoryBeat] = chosen.enumerated().map { idx, item in
            let tag: String
            switch recipe.technique {
            case .coldOpenFlashback:
                tag = idx == 0 ? "콜드 오픈 훅" : "회상 \(idx)"
            case .reverseChronology:
                tag = idx == 0 ? "결말" : "리와인드 -\(idx)"
            case .chapterDigest:
                tag = "챕터 \(idx + 1)"
            case .rhythmMontage:
                tag = idx % 4 == 0 ? "강박 \(idx + 1)" : "비트 \(idx + 1)"
            default:
                tag = (idx == 0 && hasHookOpener) ? "훅 오프닝" : "장면 \(idx + 1)"
            }

            let beatTransition = recipe.transitionPalette.transition(
                at: idx,
                isAfterHook: hasHookOpener,
                seed: recipe.creativeSeed
            )
            return PersonStoryBeat(
                personID: item.person.id,
                personName: item.person.name,
                colorHex: item.person.colorHex,
                sourcePath: item.segment.sourcePath,
                sourceDuration: item.segment.sourceDuration,
                startTime: item.segment.startTime,
                endTime: item.segment.endTime,
                title: "\(tag) · \(item.person.name)",
                note: item.segment.transcriptSnippet.isEmpty ? "\(recipe.concept.title) · \(recipe.technique.title)" : item.segment.transcriptSnippet,
                transition: beatTransition,
                faceFocusX: item.segment.averageFaceFocusX
            )
        }

        let total = beats.reduce(0) { $0 + $1.duration }
        let rangeTag = recipe.directingOptions.sourceRange.summaryLabel
        return PersonStoryDraft(
            title: "🎲 \(recipe.concept.title) (\(recipe.technique.title))",
            template: .aiNarrative,
            summary: "\(beats.count)개 장면 · 약 \(Int(total.rounded()))초 · 구간 \(rangeTag) · \(recipe.technique.title)",
            beats: beats
        )
    }

    // MARK: - LLM 기반 인물 스토리 편성 프롬프트 & 파서

    public struct IndexedAppearance: Sendable {
        public let refID: String
        public let person: RecognizedPerson
        public let segment: PersonAppearanceSegment
    }

    /// 선택된 인물과 영상 범위에 맞춰 출연 구간을 앞부분에 편중되지 않도록 균등 샘플링해 인덱싱합니다.
    public static func indexedAppearances(
        from people: [RecognizedPerson],
        selectedPersonIDs: Set<UUID>,
        sourceRange: StorySourceTimeRangeSpec = StorySourceTimeRangeSpec(),
        maxPerPerson: Int = 24
    ) -> [IndexedAppearance] {
        let ranged = filterPeople(people, by: sourceRange)
        let activeRanged = ranged.filter { selectedPersonIDs.isEmpty || selectedPersonIDs.contains($0.id) }
        let active = activeRanged.flatMap(\.appearances).isEmpty
            ? people.filter { selectedPersonIDs.isEmpty || selectedPersonIDs.contains($0.id) }
            : activeRanged

        var list: [IndexedAppearance] = []
        for (pIdx, person) in active.enumerated() {
            let chronological = person.appearances.sorted {
                if $0.sourcePath != $1.sourcePath { return $0.sourcePath < $1.sourcePath }
                return $0.startTime < $1.startTime
            }
            let sampled = stratifiedSample(chronological, limit: maxPerPerson)
            for (sIdx, seg) in sampled.enumerated() {
                list.append(IndexedAppearance(
                    refID: "P\(pIdx + 1)-S\(sIdx + 1)",
                    person: person,
                    segment: seg
                ))
            }
        }
        return list
    }

    public static func buildAIStoryPrompt(
        people: [RecognizedPerson],
        selectedPersonIDs: Set<UUID>,
        userInstruction: String,
        targetDuration: TimeInterval,
        options: AIStoryDirectingOptions = AIStoryDirectingOptions()
    ) -> String {
        let indexed = indexedAppearances(
            from: people,
            selectedPersonIDs: selectedPersonIDs,
            sourceRange: options.sourceRange
        )
        let lines = indexed.map { item -> String in
            let snippet = item.segment.transcriptSnippet.isEmpty ? "(대사 없음)" : "\"\(item.segment.transcriptSnippet)\""
            return "[\(item.refID)] \(item.person.name) | \(StorySourceTimeRangeSpec.formatTimecode(item.segment.startTime))-\(StorySourceTimeRangeSpec.formatTimecode(item.segment.endTime)) (\(String(format: "%.1f", item.segment.duration))s) | \(snippet)"
        }.joined(separator: "\n")

        let goal = userInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "선택된 인물들의 매력이 돋보이는 기승전결 스토리를 자연스럽게 구성해줘."
            : userInstruction.trimmingCharacters(in: .whitespacesAndNewlines)

        let leadName: String = {
            guard let leadID = options.leadPersonID,
                  let found = people.first(where: { $0.id == leadID }) else { return "균등 배분" }
            return "\(found.name) (주인공 비중 55% 이상)"
        }()

        var directingLines: [String] = [
            "- 장르/무드: \(options.genre.title) (\(options.genre.promptGuidance))",
            "- 편집 템포: \(options.pacing.title) (\(options.pacing.promptGuidance))",
            "- 서사 구조: \(options.arc.title) (\(options.arc.promptGuidance))",
            "- 영상 추출 범위: \(options.sourceRange.summaryLabel) (\(options.sourceRange.mode.promptDescription))",
            "- 주인공 비중: \(leadName)",
            "- 오프닝 훅(첫 3초 강렬한 장면 선배치): \(options.includeOpeningHook ? "필수" : "자연스럽게 시작")",
            "- 대사 있는 장면 우선: \(options.preferDialogueCuts ? "대사가 살아있는 구간 우선 선정" : "표정·분위기·대사 균형")"
        ]
        if options.sourceRange.mode == .fullBalanced {
            directingLines.append("- 시간대 편중 금지: 앞부분 구간만 몰아 쓰지 말고 목록의 앞·중·뒤 시간대에서 골고루 장면을 선정하세요.")
        }
        if options.preferredBeatCount > 0 {
            directingLines.append("- 목표 장면 수: 약 \(options.preferredBeatCount)개 컷")
        }
        let mustInclude = options.mustIncludeKeywords.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mustInclude.isEmpty {
            directingLines.append("- 반드시 포함할 키워드/주제: \(mustInclude)")
        }
        let exclude = options.excludeKeywords.trimmingCharacters(in: .whitespacesAndNewlines)
        if !exclude.isEmpty {
            directingLines.append("- 제외할 키워드/장면: \(exclude)")
        }

        let targetDesc = targetDuration <= 0
            ? "전체 가용 출연 구간을 자연스럽게 활용한 길이"
            : "목표 길이 약 \(Int(max(5, targetDuration)))초"

        return """
        당신은 숙련된 영상 스토리 편집자입니다.
        아래의 인물별 출연 구간 목록만 사용하여 \(targetDesc)의 영상 스토리보드를 JSON으로 작성하세요.
        절대 목록에 없는 refID를 지어내지 마세요.

        [세부 연출 디렉팅]
        \(directingLines.joined(separator: "\n"))

        [편집 지시]
        \(goal)

        [인물 출연 구간 목록]
        \(lines)

        [출력 JSON 형식 — 마크다운 설명 없이 JSON만 출력]
        {
          "title": "스토리 제목",
          "summary": "1줄 구성 의도",
          "beats": [
            { "refID": "P1-S1", "title": "도입 · 인물 등장", "note": "선정 이유", "transition": "none" }
          ]
        }
        transition 허용값: none, crossDissolve, fadeToBlack, fadeToWhite, hBlur, wipeLeft, wipeRight, slideLeft, slideUp, circleOpen, horzOpen, zoomIn, pixelize
        """
    }

    private struct AIStoryResponsePayload: Decodable {
        struct BeatPayload: Decodable {
            let refID: String
            let title: String?
            let note: String?
            let transition: String?
        }
        let title: String?
        let summary: String?
        let beats: [BeatPayload]
    }

    public static func parseAIStoryResponse(
        _ raw: String,
        people: [RecognizedPerson],
        selectedPersonIDs: Set<UUID>,
        fallbackDraft: PersonStoryDraft,
        sourceRange: StorySourceTimeRangeSpec = StorySourceTimeRangeSpec()
    ) -> PersonStoryDraft {
        let indexed = indexedAppearances(
            from: people,
            selectedPersonIDs: selectedPersonIDs,
            sourceRange: sourceRange
        )
        let lookup = Dictionary(uniqueKeysWithValues: indexed.map { ($0.refID.uppercased(), $0) })

        guard let jsonString = extractJSONObject(from: raw),
              let data = jsonString.data(using: .utf8),
              let payload = try? JSONDecoder().decode(AIStoryResponsePayload.self, from: data)
        else {
            return fallbackDraft
        }

        var beats: [PersonStoryBeat] = []
        var usedRefs = Set<String>()
        for (idx, item) in payload.beats.enumerated() {
            let key = item.refID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !usedRefs.contains(key), let match = lookup[key] else { continue }
            usedRefs.insert(key)
            let transition = VideoTransitionType(rawValue: item.transition ?? "") ?? (idx == 0 ? .none : .crossDissolve)
            beats.append(PersonStoryBeat(
                personID: match.person.id,
                personName: match.person.name,
                colorHex: match.person.colorHex,
                sourcePath: match.segment.sourcePath,
                sourceDuration: match.segment.sourceDuration,
                startTime: match.segment.startTime,
                endTime: match.segment.endTime,
                title: (item.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? item.title!.trimmingCharacters(in: .whitespacesAndNewlines)
                    : "장면 \(idx + 1) · \(match.person.name)",
                note: item.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? match.segment.transcriptSnippet,
                transition: idx == 0 ? .none : transition,
                faceFocusX: match.segment.averageFaceFocusX
            ))
        }

        guard !beats.isEmpty else { return fallbackDraft }
        return PersonStoryDraft(
            title: payload.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? payload.title! : fallbackDraft.title,
            template: .aiNarrative,
            summary: payload.summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? payload.summary! : "\(beats.count)개 AI 스토리 장면",
            beats: beats
        )
    }

    private static func extractJSONObject(from raw: String) -> String? {
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}")
        else { return nil }
        return String(raw[start...end])
    }

    // MARK: - 스토리보드 → VideoEditProject 타임라인 적용

    /// 스토리보드 비트를 `VideoEditProject` 타임라인 클립으로 변환·적용합니다.
    /// 기존 자막 큐가 있으면 새 타임라인 구간에 맞춰 자동 매핑(리플)합니다.
    public static func applyStoryDraft(
        _ draft: PersonStoryDraft,
        to project: VideoEditProject,
        replaceTimeline: Bool = true,
        autoFrameFace: Bool = false
    ) -> VideoEditProject {
        guard !draft.beats.isEmpty else { return project }
        var updated = project

        let newClips: [VideoClipSegment] = draft.beats.enumerated().map { idx, beat in
            let transition = (replaceTimeline && idx == 0)
                ? VideoClipTransition(type: .none, duration: 0)
                : VideoClipTransition(type: beat.transition, duration: beat.transition == .none ? 0 : 0.45)
            return VideoClipSegment(
                sourcePath: beat.sourcePath,
                displayName: beat.title,
                sourceDuration: beat.sourceDuration,
                sourceStart: beat.startTime,
                sourceEnd: beat.endTime,
                transitionIn: transition
            )
        }

        if replaceTimeline {
            // 원본 단일 소스 기반 자막 큐를 새 스토리 클립 타임라인으로 재매핑
            let originalPlacements = EditTimelineEngine.clipPlacements(in: project.clips)
            updated.clips = newClips
            updated.subtitleTracks = remapSubtitles(
                tracks: project.subtitleTracks,
                oldPlacements: originalPlacements,
                newClips: newClips
            )
        } else {
            updated.clips.append(contentsOf: newClips)
        }

        if autoFrameFace {
            let total = max(0.001, draft.totalDuration)
            let weightedX = draft.beats.reduce(0.0) { $0 + $1.faceFocusX * $1.duration } / total
            updated.cropFocusX = min(1, max(0, weightedX))
        }

        updated.updatedAt = .now
        return updated
    }

    private static func remapSubtitles(
        tracks: [EditableSubtitleTrack],
        oldPlacements: [TimelineClipPlacement],
        newClips: [VideoClipSegment]
    ) -> [EditableSubtitleTrack] {
        guard !tracks.isEmpty, !oldPlacements.isEmpty else { return tracks }
        let newPlacements = EditTimelineEngine.clipPlacements(in: newClips)

        return tracks.map { track in
            var remappedCues: [EditableSubtitleCue] = []
            for placement in newPlacements {
                let clip = placement.clip
                // 같은 sourcePath를 가진 기존 배치에서 해당 소스 구간과 겹치는 자막을 찾습니다.
                for old in oldPlacements where old.clip.sourcePath == clip.sourcePath {
                    for cue in track.cues {
                        guard cue.endTime > old.timelineStart && cue.startTime < old.timelineEnd else { continue }
                        let cueSrcStart = old.clip.sourceStart + max(0, cue.startTime - old.timelineStart) * old.clip.playbackRate
                        let cueSrcEnd = old.clip.sourceStart + min(old.timelineEnd - old.timelineStart, cue.endTime - old.timelineStart) * old.clip.playbackRate
                        let overlapStart = max(clip.sourceStart, cueSrcStart)
                        let overlapEnd = min(clip.sourceEnd, cueSrcEnd)
                        guard overlapEnd - overlapStart >= 0.15 else { continue }

                        let mappedStart = placement.timelineStart + (overlapStart - clip.sourceStart) / clip.playbackRate
                        let mappedEnd = placement.timelineStart + (overlapEnd - clip.sourceStart) / clip.playbackRate
                        remappedCues.append(EditableSubtitleCue(
                            startTime: mappedStart,
                            endTime: mappedEnd,
                            text: cue.text,
                            speaker: cue.speaker
                        ))
                    }
                }
            }
            var copy = track
            copy.cues = remappedCues.sorted { $0.startTime < $1.startTime }
            return copy
        }
    }
}

// MARK: - AI 스토리 상세 디렉팅 옵션

/// 숏폼/스토리 생성 시 원본 영상에서 클립을 가져올 시간 범위 모드입니다.
public enum StorySourceTimeRangeMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case fullBalanced
    case front
    case middle
    case back
    case mixedRandom
    case customRange

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fullBalanced: "전체"
        case .front: "앞부분"
        case .middle: "중간"
        case .back: "뒤부분"
        case .mixedRandom: "랜덤 구간"
        case .customRange: "시각 지정"
        }
    }

    public var promptDescription: String {
        switch self {
        case .fullBalanced: "영상 전체(초반·중반·후반)에서 편중 없이 고르게 추출"
        case .front: "영상 앞부분(0% ~ 35%) 구간 중심"
        case .middle: "영상 중간(30% ~ 70%) 구간 중심"
        case .back: "영상 뒤부분(65% ~ 100%) 구간 중심"
        case .mixedRandom: "영상의 앞·중·뒤 또는 랜덤 시간 구간을 다양하게 믹스"
        case .customRange: "사용자가 명시한 시각 구간에서만 추출"
        }
    }
}

/// 영상 범위 지정 스펙 (프리셋 구간 또는 명시적 시작~종료 시각).
public struct StorySourceTimeRangeSpec: Codable, Sendable, Equatable {
    public var mode: StorySourceTimeRangeMode
    public var customStartSeconds: TimeInterval?
    public var customEndSeconds: TimeInterval?

    public init(
        mode: StorySourceTimeRangeMode = .fullBalanced,
        customStartSeconds: TimeInterval? = nil,
        customEndSeconds: TimeInterval? = nil
    ) {
        self.mode = mode
        self.customStartSeconds = customStartSeconds
        self.customEndSeconds = customEndSeconds
    }

    /// `"MM:SS"`, `"HH:MM:SS"`, 또는 초 숫자 문자열을 초 단위 `TimeInterval`로 파싱합니다.
    public static func parseTimecode(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains(":") {
            guard let sec = Double(trimmed), sec >= 0, sec.isFinite else { return nil }
            return sec
        }
        let parts = trimmed.split(separator: ":").map { String($0).trimmingCharacters(in: .whitespaces) }
        if parts.count == 2,
           let m = Double(parts[0]), let s = Double(parts[1]),
           m >= 0, s >= 0, m.isFinite, s.isFinite {
            return m * 60 + s
        }
        if parts.count == 3,
           let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]),
           h >= 0, m >= 0, s >= 0, h.isFinite, m.isFinite, s.isFinite {
            return h * 3600 + m * 60 + s
        }
        return nil
    }

    public static func formatTimecode(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    public var summaryLabel: String {
        switch mode {
        case .customRange:
            let startStr = customStartSeconds.map(Self.formatTimecode) ?? "00:00"
            let endStr = customEndSeconds.map(Self.formatTimecode) ?? "끝"
            return "\(startStr) ~ \(endStr)"
        default:
            return mode.title
        }
    }
}

public enum AIStoryGenre: String, Codable, Sendable, CaseIterable, Identifiable {
    case vlog
    case trailer
    case variety
    case documentary
    case shortsHook
    case interview

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .vlog: "감성 브이로그"
        case .trailer: "영화 예고편"
        case .variety: "예능 · 하이라이트"
        case .documentary: "다큐멘터리"
        case .shortsHook: "숏폼 임팩트"
        case .interview: "인터뷰 · 대담"
        }
    }

    public var promptGuidance: String {
        switch self {
        case .vlog: "따뜻하고 자연스러운 일상 흐름과 감정선 중심"
        case .trailer: "강렬한 오프닝 훅과 점진적 긴장감 고조, 드라마틱한 컷"
        case .variety: "재미있는 리액션·티키타카·웃음 포인트 중심"
        case .documentary: "차분한 서사와 맥락이 살아있는 깊이 있는 구성"
        case .shortsHook: "첫 3초 시선 집중, 군더더기 없는 초고속 핵심 전개"
        case .interview: "핵심 발언과 인물 간 질문-답변 흐름을 깔끔하게 연결"
        }
    }
}

public enum AIStoryPacing: String, Codable, Sendable, CaseIterable, Identifiable {
    case fast
    case balanced
    case relaxed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fast: "빠른 컷"
        case .balanced: "균형 리듬"
        case .relaxed: "여유 롱테이크"
        }
    }

    public var promptGuidance: String {
        switch self {
        case .fast: "1.5~3.5초 위주의 속도감 있는 다이나믹 컷 전환"
        case .balanced: "3~6초 중심의 자연스럽고 안정적인 리듬"
        case .relaxed: "6~12초 이상의 여유롭고 몰입감 있는 롱테이크"
        }
    }
}

public enum AIStoryArc: String, Codable, Sendable, CaseIterable, Identifiable {
    case classicFourAct
    case hookFirst
    case chronological
    case dialoguePingPong

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .classicFourAct: "기승전결"
        case .hookFirst: "훅 선배치"
        case .chronological: "시간순 전개"
        case .dialoguePingPong: "인물 교차"
        }
    }

    public var promptGuidance: String {
        switch self {
        case .classicFourAct: "도입-전개-클라이맥스-여운의 전통 4막 구조"
        case .hookFirst: "가장 강렬한 하이라이트를 맨 앞에 배치한 뒤 본편 전개"
        case .chronological: "원본 영상의 시간 흐름을 존중해 자연스럽게 압축"
        case .dialoguePingPong: "등장 인물들을 번갈아 교차 편집해 대화·관계성 극대화"
        }
    }
}

public struct AIStoryDirectingOptions: Codable, Sendable, Equatable {
    public var genre: AIStoryGenre
    public var pacing: AIStoryPacing
    public var arc: AIStoryArc
    /// nil이면 선택된 인물들을 균등 배분, 지정 시 해당 인물을 주인공으로 비중 강화.
    public var leadPersonID: UUID?
    public var preferDialogueCuts: Bool
    public var includeOpeningHook: Bool
    /// 0이면 목표 길이에 맞춰 자동 결정, 3~20이면 해당 컷 수 기준으로 구성.
    public var preferredBeatCount: Int
    public var mustIncludeKeywords: String
    public var excludeKeywords: String
    public var sourceRange: StorySourceTimeRangeSpec

    public init(
        genre: AIStoryGenre = .vlog,
        pacing: AIStoryPacing = .balanced,
        arc: AIStoryArc = .classicFourAct,
        leadPersonID: UUID? = nil,
        preferDialogueCuts: Bool = true,
        includeOpeningHook: Bool = true,
        preferredBeatCount: Int = 0,
        mustIncludeKeywords: String = "",
        excludeKeywords: String = "",
        sourceRange: StorySourceTimeRangeSpec = StorySourceTimeRangeSpec()
    ) {
        self.genre = genre
        self.pacing = pacing
        self.arc = arc
        self.leadPersonID = leadPersonID
        self.preferDialogueCuts = preferDialogueCuts
        self.includeOpeningHook = includeOpeningHook
        self.preferredBeatCount = max(0, min(30, preferredBeatCount))
        self.mustIncludeKeywords = mustIncludeKeywords
        self.excludeKeywords = excludeKeywords
        self.sourceRange = sourceRange
    }

    private enum CodingKeys: String, CodingKey {
        case genre, pacing, arc, leadPersonID, preferDialogueCuts, includeOpeningHook
        case preferredBeatCount, mustIncludeKeywords, excludeKeywords, sourceRange
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        genre = try c.decodeIfPresent(AIStoryGenre.self, forKey: .genre) ?? .vlog
        pacing = try c.decodeIfPresent(AIStoryPacing.self, forKey: .pacing) ?? .balanced
        arc = try c.decodeIfPresent(AIStoryArc.self, forKey: .arc) ?? .classicFourAct
        leadPersonID = try c.decodeIfPresent(UUID.self, forKey: .leadPersonID)
        preferDialogueCuts = try c.decodeIfPresent(Bool.self, forKey: .preferDialogueCuts) ?? true
        includeOpeningHook = try c.decodeIfPresent(Bool.self, forKey: .includeOpeningHook) ?? true
        preferredBeatCount = max(0, min(30, try c.decodeIfPresent(Int.self, forKey: .preferredBeatCount) ?? 0))
        mustIncludeKeywords = try c.decodeIfPresent(String.self, forKey: .mustIncludeKeywords) ?? ""
        excludeKeywords = try c.decodeIfPresent(String.self, forKey: .excludeKeywords) ?? ""
        sourceRange = try c.decodeIfPresent(StorySourceTimeRangeSpec.self, forKey: .sourceRange) ?? StorySourceTimeRangeSpec()
    }
}
