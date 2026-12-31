import Foundation

/// 영상 앞부분만 받아쓰고 번역하는 일입니다. 나머지는 나중에 이어서 합니다.
public enum PartialWork {
    /// `until`초까지 받아쓰려면 필요한 구간 수입니다. 정하지 않았으면 전체이고, 적어도 한 구간은 합니다.
    public static func chunks(until: TimeInterval?, chunkDuration: TimeInterval, total: Int) -> Int {
        guard let until, until.isFinite, chunkDuration > 0 else { return total }
        // 끝을 몇 분의 일 초 넘긴 것으로 한 구간을 더 하지 않습니다.
        return min(total, max(1, Int(((max(0, until) - 0.05) / chunkDuration).rounded(.up))))
    }

    /// 처음부터 빠짐없이 받아쓴 곳의 끝입니다. 다 받아썼거나 하나도 없으면 nil입니다.
    public static func transcribedEnd(_ transcripts: some Sequence<TranscriptSegment>, chunkDuration: TimeInterval, duration: TimeInterval) -> TimeInterval? {
        guard chunkDuration > 0, duration > 0 else { return nil }
        let total = max(1, Int((duration / chunkDuration).rounded(.up)))
        guard let first = TranscriptCoverage.missingChunkIndices(transcripts: transcripts, totalChunks: total).first, first > 0 else { return nil }
        return Double(first) * chunkDuration
    }

    /// 전체에 대한 비율을 이번에 할 만큼에 대한 비율로 바꿉니다.
    public static func share(_ progress: Double, total: Int, goal: Int) -> Double {
        guard goal > 0 else { return 1 }
        return min(1, max(0, progress * Double(total) / Double(goal)))
    }
}
