import Foundation

/// 멀티 보기에서 여러 영상의 장면을 골라 한 편을 만들 때 쓰는 계산(화면 배치·동기 위치·이미 쓴 구간).
public enum MultiViewPicking {
    /// 이 원본에서 타임라인(V1·V2)에 이미 쓴 구간들(겹치면 합침). 타일 스크러버에 표시해 같은 장면을 두 번 고르지 않게 합니다.
    public static func usedRanges(source path: String, in project: VideoEditProject) -> [ClosedRange<Double>] {
        var ranges: [ClosedRange<Double>] = []
        for clip in project.clips where clip.sourcePath == path && clip.sourceEnd > clip.sourceStart {
            ranges.append(clip.sourceStart...clip.sourceEnd)
        }
        for layer in project.overlayClips where layer.sourcePath == path && !layer.isImage && layer.sourceEnd > layer.sourceStart {
            ranges.append(layer.sourceStart...layer.sourceEnd)
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Double>] = []
        for range in ranges {
            if let last = merged.last, range.lowerBound <= last.upperBound + 0.05 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// 동기 재생: 플레이헤드 아래 클립의 '원본 시각'을 기준으로 각 영상이 같은 순간을 보이도록 위치를 정합니다.
    /// offsets는 멀티캠 오디오 동기화 결과(양수 = 그 카메라가 늦게 녹화 시작, 원본 시각 = 기준 시각 - offset).
    /// 플레이헤드가 클립 밖이면 타임라인 시각을 그대로 씁니다.
    public static func syncedSourceTimes(at timelineTime: Double, clips: [VideoClipSegment], sources: [String],
                                         offsets: [String: Double] = [:]) -> [String: Double] {
        var master = timelineTime
        if let hit = EditTimelineEngine.clipPlacements(in: clips).first(where: {
            timelineTime >= $0.timelineStart - 1e-6 && timelineTime < $0.timelineEnd - 1e-6
        }) {
            let clip = hit.clip
            let source = clip.sourceStart + (timelineTime - hit.timelineStart) * max(0.1, clip.playbackRate)
            master = source + (offsets[clip.sourcePath] ?? 0)
        }
        var result: [String: Double] = [:]
        for path in sources { result[path] = max(0, master - (offsets[path] ?? 0)) }
        return result
    }

    /// 주어진 공간에 타일 n개가 스크롤 없이 가장 크게 들어가는 열 수.
    /// chrome = 타일 아래 조작 줄 높이, minTileWidth보다 좁아지면 그 열 수는 쓰지 않습니다.
    public static func gridColumns(count: Int, width: Double, height: Double, tileAspect: Double = 16.0 / 9.0,
                                   chrome: Double = 56, spacing: Double = 8, minTileWidth: Double = 200) -> Int {
        guard count > 1, width > 0, height > 0 else { return 1 }
        var best = 1
        var bestWidth = 0.0
        for columns in 1...count {
            let rows = Int((Double(count) / Double(columns)).rounded(.up))
            let byWidth = (width - Double(columns - 1) * spacing) / Double(columns)
            let byHeight = ((height - Double(rows - 1) * spacing) / Double(rows) - chrome) * tileAspect
            let tile = min(byWidth, byHeight)
            if columns > 1 && byWidth < minTileWidth { break }
            if tile > bestWidth + 0.5 {
                best = columns
                bestWidth = tile
            }
        }
        return best
    }

    /// 타임라인이 '방금 연 원본 하나를 통째로' 담고 있는지(고른 장면만 남기기 안내용).
    public static func untouchedOriginalClipIDs(in project: VideoEditProject) -> [UUID] {
        project.clips.filter {
            $0.sourceStart < 0.05 && abs($0.sourceEnd - $0.sourceDuration) < 0.05 && abs($0.playbackRate - 1) < 0.001
                && $0.sourceDuration > 8
        }.map(\.id)
    }
}
