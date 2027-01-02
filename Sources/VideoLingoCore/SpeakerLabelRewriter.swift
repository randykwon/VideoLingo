import Foundation

public enum SpeakerLabelRewriter {
    public static func labels(in transcripts: [TranscriptSegment]) -> [String] {
        var found = Set<String>()
        for segment in transcripts {
            for value in labels(in: segment.text) { found.insert(value) }
            for cue in segment.cues ?? [] {
                for value in labels(in: cue.text) { found.insert(value) }
            }
        }
        return found.sorted(by: speakerLabelOrder)
    }

    /// 이미 실제 이름·역할로 바뀐 라벨까지 포함해 모든 화자 라벨을 찾습니다.
    /// 화자 분석을 다시 실행할 때는 `[화자 N]` 형태가 남아 있지 않으므로 현재 라벨을 기준으로 재분석합니다.
    public static func allSpeakerLabels(in transcripts: [TranscriptSegment]) -> [String] {
        var found = Set<String>()
        for segment in transcripts {
            for value in allLabels(in: segment.text) { found.insert(value) }
            for cue in segment.cues ?? [] {
                for value in allLabels(in: cue.text) { found.insert(value) }
            }
        }
        return found.sorted(by: speakerLabelOrder)
    }

    private static func allLabels(in text: String) -> [String] {
        // 줄 맨 앞의 대괄호 라벨만 화자로 취급합니다. 본문 중간의 대괄호는 제외합니다.
        let pattern = #"(?m)^\s*\[([^\[\]\n]{1,40})\]"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            guard let valueRange = Range(match.range(at: 1), in: text) else { return nil }
            let value = String(text[valueRange]).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
    }

    public static func rewrite(_ segment: TranscriptSegment, using mapping: [String: String]) -> TranscriptSegment {
        TranscriptSegment(
            id: segment.id,
            jobID: segment.jobID,
            chunkIndex: segment.chunkIndex,
            startTime: segment.startTime,
            endTime: segment.endTime,
            text: rewrite(segment.text, using: mapping),
            language: segment.language,
            confidence: segment.confidence,
            cues: (segment.cues ?? []).map {
                TranscriptCue(startTime: $0.startTime, endTime: $0.endTime, text: rewrite($0.text, using: mapping), words: $0.words)
            },
            qualityStatus: segment.qualityStatus,
            retryCount: segment.retryCount,
            qualityNotes: segment.qualityNotes
        )
    }

    public static func rewrite(_ translation: TranslationSegment, using mapping: [String: String]) -> TranslationSegment {
        TranslationSegment(
            id: translation.id,
            transcriptID: translation.transcriptID,
            jobID: translation.jobID,
            targetLanguage: translation.targetLanguage,
            modelID: translation.modelID,
            text: rewrite(translation.text, using: mapping),
            qualityStatus: translation.qualityStatus,
            qualityNotes: translation.qualityNotes
        )
    }

    public static func rewrite(_ text: String, using mapping: [String: String]) -> String {
        let rewritten = mapping.reduce(text) { result, entry in
            result.replacingOccurrences(
                of: "[\(entry.key)]",
                with: "[\(sanitizedSpeakerName(entry.value))]"
            )
        }
        return removingInferenceMarkers(from: rewritten)
    }

    public static func removingInferenceMarkers(from text: String) -> String {
        let patterns = [
            #"\s*[\(（\[]\s*(?:추정|inferred|estimated)\s*[\)）\]]"#,
            #"\s+추정(?=\])"#
        ]
        return patterns.reduce(text) { result, pattern in
            guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return result
            }
            let range = NSRange(result.startIndex..., in: result)
            return expression.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
    }

    public static func sanitizedSpeakerName(_ value: String) -> String {
        removingInferenceMarkers(from: value)
            .replacingOccurrences(of: "[", with: "")
            .replacingOccurrences(of: "]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 이름이라고 답했으면 대사에 정말 나오는지 봅니다. 모델은 모르는 이름을 지어내거나 지시문의 예시를 그대로 적곤 합니다.
    public static func isGrounded(_ name: String, basis: String?, in transcripts: [TranscriptSegment]) -> Bool {
        if name.contains("<") || name.contains(">") { return false }
        guard basis?.lowercased() == "explicit" else { return name != "홍길동" }
        func key(_ text: String) -> String { text.lowercased().precomposedStringWithCanonicalMapping.filter { $0.isLetter || $0.isNumber } }
        let wanted = key(name.replacing(/\s*(?:님|씨)$/, with: ""))
        // 줄 앞의 화자 표시는 대사가 아닙니다.
        return !wanted.isEmpty && transcripts.contains { key($0.text.replacing(/\[[^\]\n]*\]/, with: " ")).contains(wanted) }
    }

    private static func labels(in text: String) -> [String] {
        let pattern = #"\[(화자\s+(?:\d+|미확인))\]"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            guard let valueRange = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[valueRange])
        }
    }

    private static func speakerLabelOrder(_ lhs: String, _ rhs: String) -> Bool {
        let left = Int(lhs.split(separator: " ").last ?? "") ?? .max
        let right = Int(rhs.split(separator: " ").last ?? "") ?? .max
        return left == right ? lhs < rhs : left < right
    }
}
