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
    /// L2 정규화된 얼굴 특징 임베딩 벡터 (CoreML ArcFace/MobileFaceNet 또는 정렬 Vision+기하 하이브리드).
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

    public init(
        id: UUID = UUID(),
        name: String,
        colorHex: String,
        recognitionKind: PersonRecognitionKind = .face,
        thumbnailJPEGData: Data? = nil,
        appearances: [PersonAppearanceSegment] = [],
        centroidEmbedding: [Float] = []
    ) {
        self.id = id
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
        case id, name, colorHex, recognitionKind, thumbnailJPEGData, appearances, centroidEmbedding
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        colorHex = try c.decode(String.self, forKey: .colorHex)
        recognitionKind = try c.decodeIfPresent(PersonRecognitionKind.self, forKey: .recognitionKind) ?? .face
        thumbnailJPEGData = try c.decodeIfPresent(Data.self, forKey: .thumbnailJPEGData)
        appearances = try c.decodeIfPresent([PersonAppearanceSegment].self, forKey: .appearances) ?? []
        centroidEmbedding = try c.decodeIfPresent([Float].self, forKey: .centroidEmbedding) ?? []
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
        var dot: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
        }
        return max(0, min(2, 1 - dot))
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
            var totalW: Float = 0
            for item in items where item.embedding.count == dim {
                let w = Float(max(0.1, sampleQualityScore(item)))
                for i in 0..<dim { sum[i] += item.embedding[i] * w }
                totalW += w
            }
            guard totalW > 0 else { return first.embedding }
            return l2Normalize(sum.map { $0 / totalW })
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
        // 트랙릿 수가 매우 많으면(예: 120개 초과) 먼저 타이트한 임계값으로 압축해 O(N^2) 속도를 유지합니다.
        struct HACCluster {
            var trackletIndices: [Int]
            var samples: [FaceSample]
            var centroid: [Float]
            var bestThumbnail: Data?
            var bestScore: Double
            var frameKeys: Set<String>
        }

        let n = tracklets.count
        var distMatrix = [[Float]](repeating: [Float](repeating: 2.0, count: n), count: n)
        for i in 0..<n {
            distMatrix[i][i] = 0
            for j in (i + 1)..<n {
                let d = cosineDistance(tracklets[i].embedding, tracklets[j].embedding)
                distMatrix[i][j] = d
                distMatrix[j][i] = d
            }
        }

        var clusters: [HACCluster] = tracklets.enumerated().map { idx, t in
            HACCluster(
                trackletIndices: [idx],
                samples: t.samples,
                centroid: t.embedding,
                bestThumbnail: t.bestThumbnail,
                bestScore: t.bestScore,
                frameKeys: t.frameKeys
            )
        }

        while clusters.count > 1 {
            var bestA = -1
            var bestB = -1
            var bestAvgDist: Float = .greatestFiniteMagnitude

            for i in 0..<(clusters.count - 1) {
                for j in (i + 1)..<clusters.count {
                    // Cannot-Link: 같은 프레임에 동시 등장한 두 얼굴은 절대 같은 인물로 합치지 않습니다!
                    if !clusters[i].frameKeys.isDisjoint(with: clusters[j].frameKeys) {
                        continue
                    }
                    // 빠른 하한 필터링: centroid 거리 자체가 임계값의 1.25배를 넘으면 스킵
                    let cDist = cosineDistance(clusters[i].centroid, clusters[j].centroid)
                    if cDist > clampedThreshold * 1.25 { continue }

                    // Average-Linkage 평균 쌍 거리 계산 (체이닝 드리프트 방지)
                    var sumDist: Float = 0
                    var pairCount = 0
                    for ti in clusters[i].trackletIndices {
                        for tj in clusters[j].trackletIndices {
                            sumDist += distMatrix[ti][tj]
                            pairCount += 1
                        }
                    }
                    guard pairCount > 0 else { continue }
                    let avgDist = sumDist / Float(pairCount)
                    if avgDist < bestAvgDist {
                        bestAvgDist = avgDist
                        bestA = i
                        bestB = j
                    }
                }
            }

            guard bestA >= 0, bestB >= 0, bestAvgDist <= clampedThreshold else { break }

            // bestB를 bestA에 병합
            let mergedSamples = clusters[bestA].samples + clusters[bestB].samples
            clusters[bestA].trackletIndices.append(contentsOf: clusters[bestB].trackletIndices)
            clusters[bestA].samples = mergedSamples
            clusters[bestA].centroid = weightedMeanEmbedding(mergedSamples)
            clusters[bestA].frameKeys.formUnion(clusters[bestB].frameKeys)
            if let thumbB = clusters[bestB].bestThumbnail,
               clusters[bestA].bestThumbnail == nil || clusters[bestB].bestScore > clusters[bestA].bestScore {
                clusters[bestA].bestThumbnail = thumbB
                clusters[bestA].bestScore = clusters[bestB].bestScore
            }
            clusters.remove(at: bestB)
        }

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
                        centroidEmbedding: centA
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
            centroidEmbedding: target.centroidEmbedding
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

    // MARK: - 결정론적 스토리 자동 편성

    /// 선택된 인물과 템플릿에 따라 스토리보드 초안을 즉시 생성합니다.
    public static func buildStoryDraft(
        from people: [RecognizedPerson],
        selectedPersonIDs: Set<UUID>,
        template: PersonStoryTemplate,
        targetDuration: TimeInterval = 60,
        transition: VideoTransitionType = .crossDissolve
    ) -> PersonStoryDraft {
        let activePeople = people.filter { selectedPersonIDs.isEmpty || selectedPersonIDs.contains($0.id) }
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
            return PersonStoryDraft(title: "인물 스토리", template: template, summary: "출연 구간이 없습니다.", beats: [])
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
            // 2명 이상일 때 시간순으로 인물이 번갈아 나오도록 교차 선택합니다.
            let chronological = candidates.sorted {
                if $0.segment.sourcePath != $1.segment.sourcePath { return $0.segment.sourcePath < $1.segment.sourcePath }
                return $0.segment.startTime < $1.segment.startTime
            }
            var lastPersonID: UUID?
            for item in chronological {
                if activePeople.count > 1, item.person.id == lastPersonID, chosen.count < chronological.count - 1 {
                    // 같은 인물이 연속될 경우 다음 다른 인물 구간이 남아 있으면 스킵하여 교차감 확보
                    let hasOtherAhead = chronological.contains {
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
            let chronological = candidates.sorted {
                if $0.segment.sourcePath != $1.segment.sourcePath { return $0.segment.sourcePath < $1.segment.sourcePath }
                return $0.segment.startTime < $1.segment.startTime
            }
            for item in chronological {
                if !chosen.isEmpty && accumulated + item.segment.duration > budget * 1.15 { break }
                chosen.append(item)
                accumulated += item.segment.duration
                if accumulated >= budget { break }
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

    // MARK: - 랜덤 AI 스토리 컨셉 & 레시피 생성기

    public struct RandomStoryConcept: Sendable, Equatable, Identifiable {
        public let id: String
        public let title: String
        public let prompt: String
        public let recommendedDuration: TimeInterval
        public let transition: VideoTransitionType
        public let prefersDialogue: Bool
        public let prefersHookOpener: Bool

        public init(
            id: String,
            title: String,
            prompt: String,
            recommendedDuration: TimeInterval,
            transition: VideoTransitionType,
            prefersDialogue: Bool,
            prefersHookOpener: Bool
        ) {
            self.id = id
            self.title = title
            self.prompt = prompt
            self.recommendedDuration = recommendedDuration
            self.transition = transition
            self.prefersDialogue = prefersDialogue
            self.prefersHookOpener = prefersHookOpener
        }
    }

    public struct RandomStoryRecipe: Sendable, Equatable {
        public let concept: RandomStoryConcept
        public let selectedPersonIDs: Set<UUID>
        public let targetDuration: TimeInterval
        public let transition: VideoTransitionType
        public let prompt: String

        public init(
            concept: RandomStoryConcept,
            selectedPersonIDs: Set<UUID>,
            targetDuration: TimeInterval,
            transition: VideoTransitionType,
            prompt: String
        ) {
            self.concept = concept
            self.selectedPersonIDs = selectedPersonIDs
            self.targetDuration = targetDuration
            self.transition = transition
            self.prompt = prompt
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
            prefersHookOpener: true
        ),
        RandomStoryConcept(
            id: "vlog",
            title: "감성 브이로그",
            prompt: "따뜻하고 자연스러운 브이로그처럼 인물들의 매력적인 순간을 부드러운 디졸브로 이어줘.",
            recommendedDuration: 60,
            transition: .crossDissolve,
            prefersDialogue: false,
            prefersHookOpener: false
        ),
        RandomStoryConcept(
            id: "variety",
            title: "예능 하이라이트",
            prompt: "빠른 템포의 예능 하이라이트처럼 리액션과 핵심 대사 위주로 경쾌하고 지루하지 않게 구성해줘.",
            recommendedDuration: 45,
            transition: .slideLeft,
            prefersDialogue: true,
            prefersHookOpener: true
        ),
        RandomStoryConcept(
            id: "tikitaka",
            title: "티키타카 대화극",
            prompt: "등장인물들의 대사가 주거니 받거니 이어지는 티키타카 리듬으로 번갈아 교차 편집해줘.",
            recommendedDuration: 55,
            transition: .none,
            prefersDialogue: true,
            prefersHookOpener: false
        ),
        RandomStoryConcept(
            id: "shorts",
            title: "30초 숏폼 임팩트",
            prompt: "첫 3초 안에 시선을 사로잡는 장면을 앞에 두고 30초 내로 임팩트 있게 끝나는 숏폼 스토리를 만들어줘.",
            recommendedDuration: 30,
            transition: .zoomIn,
            prefersDialogue: false,
            prefersHookOpener: true
        ),
        RandomStoryConcept(
            id: "documentary",
            title: "인물 미니 다큐",
            prompt: "선택된 주인공의 서사를 차분하게 따라가는 미니 다큐멘터리 기승전결로 구성해줘.",
            recommendedDuration: 70,
            transition: .crossDissolve,
            prefersDialogue: false,
            prefersHookOpener: false
        ),
        RandomStoryConcept(
            id: "twist",
            title: "반전 스토리 컷",
            prompt: "초반에는 잔잔하게 시작하다가 후반에 분위기가 전환되는 기승전결 반전 스토리로 엮어줘.",
            recommendedDuration: 50,
            transition: .fadeToBlack,
            prefersDialogue: false,
            prefersHookOpener: false
        ),
        RandomStoryConcept(
            id: "montage",
            title: "감각적 몽타주",
            prompt: "인물들의 다양한 순간을 리드미컬하게 이어 붙이는 뮤직비디오풍 감각적 몽타주로 만들어줘.",
            recommendedDuration: 40,
            transition: .crossDissolve,
            prefersDialogue: false,
            prefersHookOpener: true
        )
    ]

    /// 인식된 인물 목록에서 매번 새로운 컨셉·출연진 조합의 랜덤 AI 스토리 레시피를 뽑습니다.
    public static func pickRandomStoryRecipe(
        from people: [RecognizedPerson],
        excludingConceptID: String? = nil
    ) -> RandomStoryRecipe {
        let pool = randomStoryConcepts.filter {
            $0.id != excludingConceptID && (!($0.prefersDialogue) || people.count >= 2)
        }
        let concept = (pool.isEmpty ? randomStoryConcepts : pool).randomElement() ?? randomStoryConcepts[0]

        let selectedIDs: Set<UUID>
        if people.count <= 1 {
            selectedIDs = Set(people.map(\.id))
        } else if concept.prefersDialogue {
            let pickCount = min(people.count, Int.random(in: 2...min(3, people.count)))
            selectedIDs = Set(people.shuffled().prefix(pickCount).map(\.id))
        } else {
            let pickCount = min(people.count, Int.random(in: 1...min(3, people.count)))
            selectedIDs = Set(people.shuffled().prefix(pickCount).map(\.id))
        }

        return RandomStoryRecipe(
            concept: concept,
            selectedPersonIDs: selectedIDs,
            targetDuration: concept.recommendedDuration,
            transition: concept.transition,
            prompt: concept.prompt
        )
    }

    /// LLM 미연결 시에도 매번 다른 순서·훅·전환으로 신선한 랜덤 스토리보드를 생성합니다.
    public static func buildRandomLocalStoryDraft(
        recipe: RandomStoryRecipe,
        people: [RecognizedPerson]
    ) -> PersonStoryDraft {
        let active = people.filter { recipe.selectedPersonIDs.isEmpty || recipe.selectedPersonIDs.contains($0.id) }
        guard !active.isEmpty else {
            return PersonStoryDraft(title: recipe.concept.title, template: .aiNarrative, summary: "선택된 인물이 없습니다.", beats: [])
        }

        var pool: [(person: RecognizedPerson, segment: PersonAppearanceSegment)] = []
        for p in active {
            for seg in p.appearances {
                pool.append((p, seg))
            }
        }
        guard !pool.isEmpty else {
            return PersonStoryDraft(title: recipe.concept.title, template: .aiNarrative, summary: "출연 구간이 없습니다.", beats: [])
        }

        pool.shuffle()
        var chosen: [(person: RecognizedPerson, segment: PersonAppearanceSegment)] = []
        var accumulated: TimeInterval = 0
        let budget = max(15, recipe.targetDuration)

        // 훅 오프너 선호 컨셉이면 가장 선명/대사 있는 장면을 맨 앞에 배치
        if recipe.concept.prefersHookOpener,
           let hookIdx = pool.indices.max(by: {
               let sA = pool[$0].segment.peakQuality + (pool[$0].segment.transcriptSnippet.isEmpty ? 0 : 0.4)
               let sB = pool[$1].segment.peakQuality + (pool[$1].segment.transcriptSnippet.isEmpty ? 0 : 0.4)
               return sA < sB
           }) {
            let hook = pool.remove(at: hookIdx)
            chosen.append(hook)
            accumulated += hook.segment.duration
        }

        for item in pool {
            let overlaps = chosen.contains { existing in
                existing.segment.sourcePath == item.segment.sourcePath &&
                existing.segment.endTime > item.segment.startTime + 0.15 &&
                existing.segment.startTime < item.segment.endTime - 0.15
            }
            if overlaps { continue }
            if !chosen.isEmpty && accumulated + item.segment.duration > budget * 1.15 { continue }
            chosen.append(item)
            accumulated += item.segment.duration
            if accumulated >= budget { break }
        }

        if recipe.concept.prefersDialogue && chosen.count >= 3 {
            // 가능한 한 같은 인물이 연속되지 않도록 재배치
            var reordered: [(person: RecognizedPerson, segment: PersonAppearanceSegment)] = [chosen.removeFirst()]
            while !chosen.isEmpty {
                let lastID = reordered.last?.person.id
                if let diffIdx = chosen.firstIndex(where: { $0.person.id != lastID }) {
                    reordered.append(chosen.remove(at: diffIdx))
                } else {
                    reordered.append(chosen.removeFirst())
                }
            }
            chosen = reordered
        }

        let beats: [PersonStoryBeat] = chosen.enumerated().map { idx, item in
            let tag = idx == 0 && recipe.concept.prefersHookOpener ? "훅 오프닝" : "장면 \(idx + 1)"
            return PersonStoryBeat(
                personID: item.person.id,
                personName: item.person.name,
                colorHex: item.person.colorHex,
                sourcePath: item.segment.sourcePath,
                sourceDuration: item.segment.sourceDuration,
                startTime: item.segment.startTime,
                endTime: item.segment.endTime,
                title: "\(tag) · \(item.person.name)",
                note: item.segment.transcriptSnippet.isEmpty ? recipe.concept.title : item.segment.transcriptSnippet,
                transition: idx == 0 ? .none : recipe.transition,
                faceFocusX: item.segment.averageFaceFocusX
            )
        }

        let total = beats.reduce(0) { $0 + $1.duration }
        return PersonStoryDraft(
            title: "🎲 \(recipe.concept.title)",
            template: .aiNarrative,
            summary: "\(beats.count)개 장면 · 약 \(Int(total.rounded()))초 (\(recipe.concept.title))",
            beats: beats
        )
    }

    // MARK: - LLM 기반 인물 스토리 편성 프롬프트 & 파서

    public struct IndexedAppearance: Sendable {
        public let refID: String
        public let person: RecognizedPerson
        public let segment: PersonAppearanceSegment
    }

    public static func indexedAppearances(
        from people: [RecognizedPerson],
        selectedPersonIDs: Set<UUID>
    ) -> [IndexedAppearance] {
        let active = people.filter { selectedPersonIDs.isEmpty || selectedPersonIDs.contains($0.id) }
        var list: [IndexedAppearance] = []
        for (pIdx, person) in active.enumerated() {
            for (sIdx, seg) in person.appearances.prefix(24).enumerated() {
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
        let indexed = indexedAppearances(from: people, selectedPersonIDs: selectedPersonIDs)
        let lines = indexed.map { item -> String in
            let snippet = item.segment.transcriptSnippet.isEmpty ? "(대사 없음)" : "\"\(item.segment.transcriptSnippet)\""
            return "[\(item.refID)] \(item.person.name) | \(String(format: "%.1f", item.segment.startTime))s-\(String(format: "%.1f", item.segment.endTime))s (\(String(format: "%.1f", item.segment.duration))s) | \(snippet)"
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
            "- 주인공 비중: \(leadName)",
            "- 오프닝 훅(첫 3초 강렬한 장면 선배치): \(options.includeOpeningHook ? "필수" : "자연스럽게 시작")",
            "- 대사 있는 장면 우선: \(options.preferDialogueCuts ? "대사가 살아있는 구간 우선 선정" : "표정·분위기·대사 균형")"
        ]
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
        fallbackDraft: PersonStoryDraft
    ) -> PersonStoryDraft {
        let indexed = indexedAppearances(from: people, selectedPersonIDs: selectedPersonIDs)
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

    public init(
        genre: AIStoryGenre = .vlog,
        pacing: AIStoryPacing = .balanced,
        arc: AIStoryArc = .classicFourAct,
        leadPersonID: UUID? = nil,
        preferDialogueCuts: Bool = true,
        includeOpeningHook: Bool = true,
        preferredBeatCount: Int = 0,
        mustIncludeKeywords: String = "",
        excludeKeywords: String = ""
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
    }
}
