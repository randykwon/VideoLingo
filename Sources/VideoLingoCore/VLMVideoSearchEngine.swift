import Foundation

// MARK: - 오픈웨이트 VLM 설정 · 경계선 인물 검증 · 자연어 영상 검색 코어 엔진

public struct VLMConnectionSettings: Codable, Sendable, Equatable {
    public var useEditingLLM: Bool
    public var endpoint: String
    public var modelName: String
    public var apiKey: String

    public init(
        useEditingLLM: Bool = false,
        endpoint: String = "http://127.0.0.1:11434",
        modelName: String = "qwen2.5vl:7b",
        apiKey: String = ""
    ) {
        self.useEditingLLM = useEditingLLM
        self.endpoint = endpoint
        self.modelName = modelName
        self.apiKey = apiKey
    }

    public static let recommendedModels: [(name: String, label: String)] = [
        ("qwen3-vl:8b", "Qwen3-VL 8B (추천 · 영상/인물 최상)"),
        ("qwen2.5vl:7b", "Qwen2.5-VL 7B (Ollama 기본 추천)"),
        ("qwen2.5vl:3b", "Qwen2.5-VL 3B (경량 고속)"),
        ("gemma3:4b", "Gemma 3 4B Vision (멀티모달)"),
        ("minicpm-v", "MiniCPM-V (가벼운 로컬 VLM)"),
        ("llama3.2-vision", "Llama 3.2 Vision")
    ]
}

/// 얼굴 임베딩 거리가 경계선에 있어 VLM 2차 검증이 유용한 인물 쌍 후보입니다.
public struct VLMFaceVerificationCandidate: Sendable, Equatable, Identifiable {
    public var id: String { "\(personAID.uuidString)_\(personBID.uuidString)" }
    public let personAID: UUID
    public let personBID: UUID
    public let personAName: String
    public let personBName: String
    public let embeddingDistance: Double

    public init(
        personAID: UUID,
        personBID: UUID,
        personAName: String,
        personBName: String,
        embeddingDistance: Double
    ) {
        self.personAID = personAID
        self.personBID = personBID
        self.personAName = personAName
        self.personBName = personBName
        self.embeddingDistance = embeddingDistance
    }
}

/// VLM이 두 인물의 대표 썸네일을 비교해 판단한 동일인 검증 결과입니다.
public struct VLMFaceVerificationResult: Sendable, Equatable, Identifiable {
    public var id: String { candidate.id }
    public let candidate: VLMFaceVerificationCandidate
    public let isSamePerson: Bool
    public let confidence: Double
    public let reason: String
    public let visualCues: [String]
    public var isApplied: Bool

    public init(
        candidate: VLMFaceVerificationCandidate,
        isSamePerson: Bool,
        confidence: Double,
        reason: String,
        visualCues: [String] = [],
        isApplied: Bool = false
    ) {
        self.candidate = candidate
        self.isSamePerson = isSamePerson
        self.confidence = min(1, max(0, confidence.isFinite ? confidence : 0))
        self.reason = reason
        self.visualCues = visualCues
        self.isApplied = isApplied
    }
}

/// VLM 자연어 영상 검색으로 찾아낸 장면 매치 결과입니다.
public struct VLMVideoSearchMatch: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let sourcePath: String
    public let sourceDuration: TimeInterval
    public let timestamp: TimeInterval
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let score: Double
    public let description: String
    public let matchedReason: String

    public init(
        id: UUID = UUID(),
        sourcePath: String,
        sourceDuration: TimeInterval,
        timestamp: TimeInterval,
        startTime: TimeInterval,
        endTime: TimeInterval,
        score: Double,
        description: String,
        matchedReason: String = ""
    ) {
        self.id = id
        self.sourcePath = sourcePath
        self.sourceDuration = max(0.1, sourceDuration)
        self.timestamp = max(0, timestamp)
        self.startTime = max(0, startTime)
        self.endTime = max(self.startTime + 0.5, min(self.sourceDuration, endTime))
        self.score = min(1, max(0, score.isFinite ? score : 0))
        self.description = description
        self.matchedReason = matchedReason
    }
}

public enum VLMVideoSearchEngine {

    // MARK: - 1) 경계선 인물 쌍 추출 & VLM 동일인 검증

    /// 코사인 거리가 경계선(`minDistance...maxDistance`)에 있으며 같은 프레임에 동시 등장하지 않는 인물 쌍을 추출합니다.
    public static func findBorderlinePersonPairs(
        people: [RecognizedPerson],
        minDistance: Double = 0.14,
        maxDistance: Double = 0.48,
        maxPairs: Int = 10
    ) -> [VLMFaceVerificationCandidate] {
        guard people.count >= 2 else { return [] }
        var candidates: [VLMFaceVerificationCandidate] = []

        for i in 0..<(people.count - 1) {
            let a = people[i]
            guard !a.centroidEmbedding.isEmpty else { continue }
            for j in (i + 1)..<people.count {
                let b = people[j]
                guard !b.centroidEmbedding.isEmpty else { continue }
                // 같은 시각에 함께 등장하면 서로 다른 인물(cannot-link)이므로 제외
                if coOccurInSameFrame(a, b) { continue }
                let dist = cosineDistance(a.centroidEmbedding, b.centroidEmbedding)
                if dist >= minDistance && dist <= maxDistance {
                    candidates.append(VLMFaceVerificationCandidate(
                        personAID: a.id,
                        personBID: b.id,
                        personAName: a.name,
                        personBName: b.name,
                        embeddingDistance: dist
                    ))
                }
            }
        }
        return Array(candidates.sorted { $0.embeddingDistance < $1.embeddingDistance }.prefix(max(1, maxPairs)))
    }

    private static func coOccurInSameFrame(_ a: RecognizedPerson, _ b: RecognizedPerson) -> Bool {
        for segA in a.appearances {
            for segB in b.appearances where segA.sourcePath == segB.sourcePath {
                let overlap = min(segA.endTime, segB.endTime) - max(segA.startTime, segB.startTime)
                if overlap >= 0.4 {
                    return true
                }
            }
        }
        return false
    }

    private static func cosineDistance(_ a: [Float], _ b: [Float]) -> Double {
        let count = min(a.count, b.count)
        guard count > 0 else { return 1.0 }
        var dot: Double = 0
        var normA: Double = 0
        var normB: Double = 0
        for idx in 0..<count {
            let va = Double(a[idx])
            let vb = Double(b[idx])
            dot += va * vb
            normA += va * va
            normB += vb * vb
        }
        let denom = sqrt(normA) * sqrt(normB)
        guard denom > 1e-9 else { return 1.0 }
        return max(0, min(2, 1.0 - (dot / denom)))
    }

    public static func buildFaceVerificationPrompt(candidate: VLMFaceVerificationCandidate) -> String {
        """
        두 장의 인물 얼굴 이미지가 주어집니다.
        - 이미지 1: \(candidate.personAName)
        - 이미지 2: \(candidate.personBName)
        - 기존 얼굴 임베딩 코사인 거리: \(String(format: "%.3f", candidate.embeddingDistance)) (낮을수록 유사)

        얼굴 골격(눈·코·입·턱선·눈썹), 헤어스타일, 안경/액세서리, 의상, 조명·각도 차이를 종합해 두 이미지가 동일인물인지 판단하세요.
        반드시 아래 JSON 객체만 출력하세요(마크다운 설명 금지):
        {
          "same_person": true,
          "confidence": 0.88,
          "reason": "눈매와 코 형태, 헤어스타일이 일치하며 조명 차이만 존재함",
          "visual_cues": ["눈썹 형태 일치", "동일 안경"]
        }
        """
    }

    private struct VerificationPayload: Decodable {
        let same_person: Bool?
        let samePerson: Bool?
        let confidence: Double?
        let reason: String?
        let visual_cues: [String]?
        let visualCues: [String]?
    }

    public static func parseFaceVerificationResponse(
        _ raw: String,
        candidate: VLMFaceVerificationCandidate
    ) -> VLMFaceVerificationResult {
        if let jsonStr = extractJSON(from: raw),
           let data = jsonStr.data(using: .utf8),
           let payload = try? JSONDecoder().decode(VerificationPayload.self, from: data) {
            let same = payload.same_person ?? payload.samePerson ?? false
            let conf = payload.confidence ?? (same ? 0.75 : 0.7)
            let reason = payload.reason?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cues = payload.visual_cues ?? payload.visualCues ?? []
            return VLMFaceVerificationResult(
                candidate: candidate,
                isSamePerson: same,
                confidence: conf,
                reason: (reason?.isEmpty == false) ? reason! : (same ? "VLM이 동일인으로 판단했습니다." : "VLM이 서로 다른 인물로 판단했습니다."),
                visualCues: cues
            )
        }
        let lower = raw.lowercased()
        let heuristicSame = lower.contains("\"same_person\": true") || lower.contains("동일인") && !lower.contains("다른 인물")
        return VLMFaceVerificationResult(
            candidate: candidate,
            isSamePerson: heuristicSame,
            confidence: 0.55,
            reason: raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140).description
        )
    }

    // MARK: - 2) 자연어 영상 장면 · 인물 검색 (배치 프레임 질의 & 병합)

    public static func buildVideoSearchPrompt(query: String, frameTimestamps: [TimeInterval]) -> String {
        let list = frameTimestamps.enumerated().map { idx, ts in
            "- 이미지 \(idx + 1): \(StorySourceTimeRangeSpec.formatTimecode(ts)) (\(String(format: "%.1f", ts))초)"
        }.joined(separator: "\n")

        return """
        사용자가 영상에서 찾고 싶은 장면/인물 조건:
        "\(query)"

        첨부된 \(frameTimestamps.count)장의 영상 프레임을 순서대로 검사하세요:
        \(list)

        각 이미지가 사용자 조건과 얼마나 일치하는지 0.0~1.0 점수로 평가하고, 조건에 부합하는 이미지(score >= 0.45)만 matches 배열에 담아 반드시 JSON만 출력하세요:
        {
          "matches": [
            {
              "image_index": 1,
              "score": 0.92,
              "description": "빨간 재킷을 입은 인물이 정면을 보고 웃고 있음",
              "reason": "요청한 의상과 표정이 명확히 일치"
            }
          ]
        }
        일치하는 프레임이 없으면 {"matches": []} 를 반환하세요.
        """
    }

    private struct SearchBatchPayload: Decodable {
        struct Item: Decodable {
            let image_index: Int?
            let imageIndex: Int?
            let score: Double?
            let description: String?
            let reason: String?
        }
        let matches: [Item]
    }

    public static func parseVideoSearchBatchResponse(
        _ raw: String,
        frameTimestamps: [TimeInterval],
        sourcePath: String,
        sourceDuration: TimeInterval,
        clipHalfPadding: TimeInterval = 2.5,
        minScore: Double = 0.45
    ) -> [VLMVideoSearchMatch] {
        guard let jsonStr = extractJSON(from: raw),
              let data = jsonStr.data(using: .utf8),
              let payload = try? JSONDecoder().decode(SearchBatchPayload.self, from: data)
        else { return [] }

        var results: [VLMVideoSearchMatch] = []
        for item in payload.matches {
            let rawIdx = item.image_index ?? item.imageIndex ?? 0
            let zeroBased = rawIdx - 1
            guard zeroBased >= 0 && zeroBased < frameTimestamps.count else { continue }
            let score = item.score ?? 0
            guard score >= minScore else { continue }
            let ts = frameTimestamps[zeroBased]
            let start = max(0, ts - clipHalfPadding)
            let end = min(max(start + 1.0, sourceDuration), ts + clipHalfPadding)
            results.append(VLMVideoSearchMatch(
                sourcePath: sourcePath,
                sourceDuration: sourceDuration,
                timestamp: ts,
                startTime: start,
                endTime: end,
                score: score,
                description: item.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "검색 조건 일치 장면",
                matchedReason: item.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            ))
        }
        return results
    }

    /// 같은 영상에서 인접하게 매칭된 프레임들을 하나의 연속 장면 구간으로 병합합니다.
    public static func mergeAdjacentMatches(
        _ matches: [VLMVideoSearchMatch],
        gapThreshold: TimeInterval = 4.0
    ) -> [VLMVideoSearchMatch] {
        guard matches.count > 1 else { return matches }
        let sorted = matches.sorted {
            if $0.sourcePath != $1.sourcePath { return $0.sourcePath < $1.sourcePath }
            return $0.startTime < $1.startTime
        }
        var merged: [VLMVideoSearchMatch] = []
        for item in sorted {
            if let last = merged.last,
               last.sourcePath == item.sourcePath,
               item.startTime <= last.endTime + gapThreshold {
                let bestDesc = item.score > last.score ? item.description : last.description
                let bestReason = item.score > last.score ? item.matchedReason : last.matchedReason
                let bestTS = item.score > last.score ? item.timestamp : last.timestamp
                merged[merged.count - 1] = VLMVideoSearchMatch(
                    id: last.id,
                    sourcePath: last.sourcePath,
                    sourceDuration: max(last.sourceDuration, item.sourceDuration),
                    timestamp: bestTS,
                    startTime: min(last.startTime, item.startTime),
                    endTime: max(last.endTime, item.endTime),
                    score: max(last.score, item.score),
                    description: bestDesc,
                    matchedReason: bestReason
                )
            } else {
                merged.append(item)
            }
        }
        return merged.sorted { $0.score > $1.score }
    }

    private static func extractJSON(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}") else { return nil }
        return String(trimmed[start...end])
    }
}
