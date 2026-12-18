import Foundation

// MARK: - 말하는 사람별 음성 분리 (Speaker Audio Stem Separation) 코어 엔진

public enum SpeakerAudioStemMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case timelineAligned
    case speechOnlyConcat

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .timelineAligned: "타임라인 동기 (원본 길이 유지)"
        case .speechOnlyConcat: "발화 구간만 모음 (무음 제거)"
        }
    }
}

public struct SpeakerAudioStemResult: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let personID: UUID?
    public let speakerName: String
    public let colorHex: String
    public let fileURL: URL
    public let duration: TimeInterval
    public let activeSpeechDuration: TimeInterval
    public let segmentCount: Int
    public let mode: SpeakerAudioStemMode
    public let isResidual: Bool

    public init(
        id: UUID = UUID(),
        personID: UUID?,
        speakerName: String,
        colorHex: String,
        fileURL: URL,
        duration: TimeInterval,
        activeSpeechDuration: TimeInterval,
        segmentCount: Int,
        mode: SpeakerAudioStemMode,
        isResidual: Bool = false
    ) {
        self.id = id
        self.personID = personID
        self.speakerName = speakerName
        self.colorHex = colorHex
        self.fileURL = fileURL
        self.duration = duration
        self.activeSpeechDuration = activeSpeechDuration
        self.segmentCount = segmentCount
        self.mode = mode
        self.isResidual = isResidual
    }
}

public enum SpeakerAudioSeparationEngine {

    public struct TimeIntervalRange: Sendable, Equatable {
        public let start: TimeInterval
        public let end: TimeInterval

        public var duration: TimeInterval { max(0, end - start) }

        public init(start: TimeInterval, end: TimeInterval) {
            self.start = max(0, start)
            self.end = max(self.start, end)
        }
    }

    /// 겹치거나 아주 짧은 간격(`mergeGap` 이하)으로 붙어 있는 발화 구간들을 병합해 매끄러운 마스크 구간을 만듭니다.
    public static func mergeIntervals(
        _ raw: [TimeIntervalRange],
        mergeGap: TimeInterval = 0.15,
        clampTo maxDuration: TimeInterval? = nil
    ) -> [TimeIntervalRange] {
        let filtered: [TimeIntervalRange] = raw.compactMap { r in
            let s = max(0, r.start)
            let e = maxDuration.map { min($0, r.end) } ?? r.end
            guard e - s > 0.02 else { return nil }
            return TimeIntervalRange(start: s, end: e)
        }.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end < rhs.end
        }

        var merged: [TimeIntervalRange] = []
        for item in filtered {
            if let last = merged.last, item.start <= last.end + mergeGap {
                merged[merged.count - 1] = TimeIntervalRange(start: last.start, end: max(last.end, item.end))
            } else {
                merged.append(item)
            }
        }
        return merged
    }

    /// 전체 길이(`totalDuration`)에서 주어진 발화 구간들의 여집합(배경음/기타 구간)을 계산합니다.
    public static func complementIntervals(
        excluding active: [TimeIntervalRange],
        totalDuration: TimeInterval
    ) -> [TimeIntervalRange] {
        guard totalDuration > 0.05 else { return [] }
        let sorted = mergeIntervals(active, mergeGap: 0.05, clampTo: totalDuration)
        var result: [TimeIntervalRange] = []
        var cursor: TimeInterval = 0
        for r in sorted {
            if r.start > cursor + 0.05 {
                result.append(TimeIntervalRange(start: cursor, end: r.start))
            }
            cursor = max(cursor, r.end)
        }
        if totalDuration > cursor + 0.05 {
            result.append(TimeIntervalRange(start: cursor, end: totalDuration))
        }
        return result
    }

    /// 원본 16-bit 모노 PCM 샘플에서 특정 화자의 구간만 부드러운 코사인 페이드(클릭/팝 방지)로 살리고
    /// 나머지 구간은 `backgroundAttenuation`(기본 0.0 = 완전 무음)으로 감쇠한 타임라인 동기 스템을 생성합니다.
    public static func renderGatedPCM16Mono(
        samples: [Int16],
        sampleRate: Int,
        intervals: [TimeIntervalRange],
        fadeSeconds: TimeInterval = 0.025,
        backgroundAttenuation: Float = 0.0
    ) -> [Int16] {
        guard !samples.isEmpty, sampleRate > 0 else { return [] }
        let totalCount = samples.count
        let totalDuration = Double(totalCount) / Double(sampleRate)
        let merged = mergeIntervals(intervals, mergeGap: 0.12, clampTo: totalDuration)

        let bgGain = min(0.5, max(0.0, backgroundAttenuation))
        var gainMask = [Float](repeating: bgGain, count: totalCount)
        let fadeSamples = max(1, Int(Double(sampleRate) * max(0.002, fadeSeconds)))

        for seg in merged {
            let sIdx = max(0, min(totalCount, Int(seg.start * Double(sampleRate))))
            let eIdx = max(sIdx, min(totalCount, Int(seg.end * Double(sampleRate))))
            guard eIdx > sIdx else { continue }

            let segLen = eIdx - sIdx
            let effectiveFade = min(fadeSamples, segLen / 2)

            // 본문 구간 gain = 1.0
            for i in sIdx..<eIdx {
                var g: Float = 1.0
                if effectiveFade > 0 {
                    let fromStart = i - sIdx
                    let fromEnd = (eIdx - 1) - i
                    if fromStart < effectiveFade {
                        let t = Float(fromStart) / Float(effectiveFade)
                        g = bgGain + (1.0 - bgGain) * (0.5 - 0.5 * cos(Float.pi * t))
                    } else if fromEnd < effectiveFade {
                        let t = Float(fromEnd) / Float(effectiveFade)
                        g = bgGain + (1.0 - bgGain) * (0.5 - 0.5 * cos(Float.pi * t))
                    }
                }
                if g > gainMask[i] {
                    gainMask[i] = g
                }
            }
        }

        var output = [Int16](repeating: 0, count: totalCount)
        for i in 0..<totalCount {
            let scaled = Float(samples[i]) * gainMask[i]
            output[i] = Int16(max(-32768, min(32767, Int(scaled.rounded()))))
        }
        return output
    }

    /// 특정 화자의 발화 구간만 모아 짧은 호흡 간격(`gapSeconds`)과 부드러운 페이드로 이어붙인 PCM을 생성합니다.
    public static func renderConcatenatedPCM16Mono(
        samples: [Int16],
        sampleRate: Int,
        intervals: [TimeIntervalRange],
        fadeSeconds: TimeInterval = 0.02,
        gapSeconds: TimeInterval = 0.15
    ) -> [Int16] {
        guard !samples.isEmpty, sampleRate > 0 else { return [] }
        let totalCount = samples.count
        let totalDuration = Double(totalCount) / Double(sampleRate)
        let merged = mergeIntervals(intervals, mergeGap: 0.15, clampTo: totalDuration)
        guard !merged.isEmpty else { return [] }

        let fadeSamples = max(1, Int(Double(sampleRate) * max(0.002, fadeSeconds)))
        let gapSamples = max(0, Int(Double(sampleRate) * max(0, gapSeconds)))
        let silenceGap = [Int16](repeating: 0, count: gapSamples)

        var output: [Int16] = []
        for (idx, seg) in merged.enumerated() {
            let sIdx = max(0, min(totalCount, Int(seg.start * Double(sampleRate))))
            let eIdx = max(sIdx, min(totalCount, Int(seg.end * Double(sampleRate))))
            let segLen = eIdx - sIdx
            guard segLen > 0 else { continue }

            let effectiveFade = min(fadeSamples, segLen / 2)
            for offset in 0..<segLen {
                var g: Float = 1.0
                if effectiveFade > 0 {
                    if offset < effectiveFade {
                        let t = Float(offset) / Float(effectiveFade)
                        g = 0.5 - 0.5 * cos(Float.pi * t)
                    } else if (segLen - 1 - offset) < effectiveFade {
                        let t = Float(segLen - 1 - offset) / Float(effectiveFade)
                        g = 0.5 - 0.5 * cos(Float.pi * t)
                    }
                }
                let val = Float(samples[sIdx + offset]) * g
                output.append(Int16(max(-32768, min(32767, Int(val.rounded())))))
            }
            if idx + 1 < merged.count && gapSamples > 0 {
                output.append(contentsOf: silenceGap)
            }
        }
        return output
    }

    /// 16-bit 모노 PCM 샘플 배열을 표준 WAV 바이너리로 인코딩합니다.
    public static func encodeWAV(samples: [Int16], sampleRate: UInt32) -> Data {
        let pcmByteCount = samples.count * MemoryLayout<Int16>.size
        var data = Data(capacity: 44 + pcmByteCount)
        func appendASCII(_ s: String) { data.append(Data(s.utf8)) }
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        appendASCII("RIFF")
        appendLE(UInt32(36 + pcmByteCount))
        appendASCII("WAVEfmt ")
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // Mono
        appendLE(sampleRate)
        appendLE(sampleRate * 2) // ByteRate
        appendLE(UInt16(2)) // BlockAlign
        appendLE(UInt16(16)) // BitsPerSample
        appendASCII("data")
        appendLE(UInt32(pcmByteCount))
        samples.withUnsafeBytes { raw in
            data.append(contentsOf: raw)
        }
        return data
    }

    /// 화자 이름을 파일 시스템에 안전한 파일명 접두사로 정리합니다.
    public static func sanitizeFilename(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = raw.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "speaker" : cleaned
    }
}
