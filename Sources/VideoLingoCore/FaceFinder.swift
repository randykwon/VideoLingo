import Foundation

/// 지정한 얼굴 하나가 어느 영상의 어디에 나오는지 찾습니다. 인물 묶음을 거치지 않고 얼굴 표본과 바로 견줍니다.
public enum FaceFinder {
    /// 원본 영상에서 그 얼굴이 이어서 나오는 구간(원본 시각).
    public struct Segment: Sendable, Equatable, Hashable {
        public var start: TimeInterval
        public var end: TimeInterval
        /// 가장 닮은 순간. 이 위치로 가면 얼굴이 보입니다.
        public var best: TimeInterval
        public var distance: Float
    }

    /// 타임라인에서 그 얼굴이 보이는 구간. `track`은 1이 V1, `clip`은 그 트랙에서 1부터 센 클립 번호입니다.
    public struct Placement: Sendable, Equatable, Hashable {
        public var track: Int
        public var clip: Int
        public var start: TimeInterval
        public var end: TimeInterval
        public var best: TimeInterval
    }

    public struct Source: Sendable, Equatable {
        public var path: String
        public var name: String
        public var duration: TimeInterval
        public init(path: String, name: String, duration: TimeInterval) {
            self.path = path
            self.name = name
            self.duration = duration
        }
    }

    public struct Video: Sendable, Equatable, Identifiable {
        /// 살펴본 영상 중 몇 번째인지(1부터).
        public var index: Int
        public var source: Source
        public var segments: [Segment]
        public init(index: Int, source: Source, segments: [Segment]) {
            self.index = index
            self.source = source
            self.segments = segments
        }
        public var id: String { source.path }
        public var seconds: TimeInterval { segments.reduce(0) { $0 + $1.end - $1.start } }
    }

    /// 살펴볼 영상. 타임라인에 놓인 순서(V1, V2…), 그다음 미디어 빈 순서이고 같은 파일은 한 번만 셉니다.
    public static func sources(in project: VideoEditProject, includeMediaBin: Bool) -> [Source] {
        var seen = Set<String>()
        var out: [Source] = []
        func add(_ path: String, _ name: String, _ duration: TimeInterval) {
            if seen.insert(path).inserted { out.append(.init(path: path, name: name, duration: duration)) }
        }
        for clip in project.clips { add(clip.sourcePath, clip.displayName, clip.sourceDuration) }
        for lane in project.videoLanes {
            for clip in lane.items where !clip.isImage && clip.videoHidden != true { add(clip.sourcePath, clip.displayName, clip.sourceDuration) }
        }
        if includeMediaBin {
            for asset in project.mediaBin where !asset.isImage { add(asset.sourcePath, asset.displayName, asset.duration) }
        }
        return out
    }

    /// 한 영상의 표본에서 지정한 얼굴이 나오는 구간. `step`은 표본 사이 간격(초)입니다.
    public static func segments(samples: [FaceSample], references: [[Float]], threshold: Float,
                                step: TimeInterval, duration: TimeInterval) -> [Segment] {
        let refs = references.filter { !$0.isEmpty }.map { PersonStoryEngine.l2Normalize($0) }
        guard !refs.isEmpty else { return [] }
        // 한 화면에 같은 사람이 둘일 수 없으니 화면마다 가장 닮은 얼굴만 봅니다.
        var frames: [TimeInterval: (x: Double, y: Double, d: Float)] = [:]
        for sample in samples {
            let d = refs.map { PersonStoryEngine.cosineDistance(sample.embedding, $0) }.min() ?? 2
            if d < frames[sample.timestamp]?.d ?? .infinity { frames[sample.timestamp] = (sample.faceCenterX, sample.faceCenterY, d) }
        }
        let ordered = frames.sorted { $0.key < $1.key }
        var hit = ordered.map { $0.value.d <= threshold }
        // 고개를 돌려 조금 덜 닮은 화면은, 바로 옆 화면에서 같은 자리에 그 얼굴이 있을 때만 받아 줍니다.
        func extend(_ i: Int, from j: Int) {
            guard ordered.indices.contains(j), hit[j], !hit[i], ordered[i].value.d <= threshold * 1.2,
                  abs(ordered[i].key - ordered[j].key) <= step * 1.5,
                  hypot(ordered[i].value.x - ordered[j].value.x, ordered[i].value.y - ordered[j].value.y) <= 0.12 else { return }
            hit[i] = true
        }
        for i in ordered.indices { extend(i, from: i - 1) }
        for i in ordered.indices.reversed() { extend(i, from: i + 1) }

        let half = max(0.05, step / 2), gap = max(2.5, step * 1.4)
        var out: [Segment] = []
        var last = -Double.infinity
        for (i, frame) in ordered.enumerated() where hit[i] {
            let end = min(max(duration, frame.key), frame.key + half)
            if !out.isEmpty, frame.key - last <= gap {
                out[out.count - 1].end = end
                if frame.value.d < out[out.count - 1].distance {
                    out[out.count - 1].best = frame.key
                    out[out.count - 1].distance = frame.value.d
                }
            } else {
                out.append(.init(start: max(0, frame.key - half), end: end, best: frame.key, distance: frame.value.d))
            }
            last = frame.key
        }
        return out
    }

    /// 원본 구간을 지금 타임라인의 클립 번호와 시각으로 옮깁니다. 잘라 낸 부분은 빠집니다.
    public static func placements(of segments: [Segment], path: String, in project: VideoEditProject) -> [Placement] {
        var out: [Placement] = []
        for place in EditTimelineEngine.clipPlacements(in: project.clips) where place.clip.sourcePath == path {
            for s in segments {
                guard let r = place.clip.sceneInterval(start: s.start, end: s.end), r.upperBound - r.lowerBound >= 0.1 else { continue }
                let best = place.clip.freezeFrame == nil ? place.clip.sceneOffset(for: s.best) : r.lowerBound
                out.append(.init(track: 1, clip: place.clipIndex + 1, start: place.timelineStart + r.lowerBound,
                                 end: place.timelineStart + r.upperBound,
                                 best: place.timelineStart + min(r.upperBound, max(r.lowerBound, best))))
            }
        }
        for (lane, items) in project.videoLanes.map(\.items).enumerated() {
            for (i, clip) in items.enumerated() where clip.sourcePath == path && !clip.isImage && clip.videoHidden != true {
                for s in segments {
                    let a = max(s.start, clip.sourceStart), b = min(s.end, clip.sourceEnd)
                    guard b - a >= 0.1 else { continue }
                    let shift = clip.timelineStart - clip.sourceStart
                    out.append(.init(track: lane + 2, clip: i + 1, start: a + shift, end: b + shift, best: min(b, max(a, s.best)) + shift))
                }
            }
        }
        return out.sorted { ($0.start, $0.track) < ($1.start, $1.track) }
    }

    /// "V1 클립 1, 3 · V2 클립 2"
    public static func clipSummary(_ placements: [Placement]) -> String {
        Dictionary(grouping: placements, by: \.track).sorted { $0.key < $1.key }.map { track, items in
            "V\(track) 클립 " + Set(items.map(\.clip)).sorted().map(String.init).joined(separator: ", ")
        }.joined(separator: " · ")
    }
}
