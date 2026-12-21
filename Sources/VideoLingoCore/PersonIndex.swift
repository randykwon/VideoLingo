import Foundation

// MARK: - 인물 색인 (누가 타임라인 어디에 나오는지)

/// 인물 스캔 결과(원본 시각)를 지금 타임라인의 시각으로 옮긴 색인입니다.
public enum PersonIndex {
    /// 타임라인에서 한 인물이 이어서 나오는 구간. `track`은 1이 V1, 2가 V2입니다.
    public struct Span: Sendable, Equatable, Hashable {
        public var track: Int
        public var start: TimeInterval
        public var end: TimeInterval
        public init(track: Int, start: TimeInterval, end: TimeInterval) {
            self.track = track
            self.start = start
            self.end = end
        }
    }

    public struct Entry: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var name: String
        public var spans: [Span]
        /// 화면에 나온 시간(같은 때 여러 트랙에 나오면 한 번만 셉니다).
        public var seconds: TimeInterval

        public init(id: UUID, name: String, spans: [Span], seconds: TimeInterval) {
            self.id = id
            self.name = name
            self.spans = spans
            self.seconds = seconds
        }
    }

    // MARK: 요청 읽기

    /// "각 인물을 찾아 색인을 해줘"처럼 인물 색인만 부탁하는 말인지. 다른 편집이 섞인 말은 false입니다.
    public static func isRequest(_ text: String) -> Bool {
        let compact = text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        // 인물에 다른 일을 해 달라는 말(추적·모자이크·모으기 등)은 색인이 아닙니다.
        let other = "추적|따라|모자이크|블러|가려|모아|잘라|자르|지워|삭제|빼|남기|남겨|강조|확대|줌|스티커|자막|효과|비율|916|색감|색보정|배경|이름표|영상만들|만들어서|바꿔|바꾸|그리고|한다음|하고|취소|초기화"
        if compact.range(of: other, options: .regularExpression) != nil { return false }
        let who = "(?:등장인물|출연자|출연진|인물|사람|얼굴|배우|멤버)"
        let index = "(?:색인|인덱스|인덱싱|목록|명단|리스트|분류|구분|정리)"
        let filler = "(?:들|별|마다|을|를|이|의|로|으로|은|는|모두|모든|전부|다|각각|찾아서|찾아|찾고|나누어|나눠|누가|언제|어디|나오는지|나오는|시간|장면|에|좀|한번)*"
        let lead = "(?:각각의|각각|각|모든|전체|이|영상|에|에서|나오는|등장하는|속|의|타임라인|v[0-9]+)*"
        let done = "(?:을|를|으로|로|좀|만들어|뽑아|보여|작성|생성)*(?:해|하|줘|주세요|줄래|주라|달라|해줘|해주세요|하자|해봐|해라)*"
        if compact.range(of: "^\(lead)\(who)\(filler)\(index)\(done)$", options: .regularExpression) != nil { return true }
        // "인물 찾아줘", "누가 나오는지 찾아줘"처럼 색인이라는 말이 없어도 뜻이 같은 말.
        return compact.range(of: "^\(lead)(?:\(who)(?:들)?(?:을|를)?(?:모두|전부|다|각각)?찾아|누가(?:언제|어디에|어디)?나오는지(?:모두|전부|다)?(?:찾아|알려))(?:줘|주세요|줄래|봐)?$", options: .regularExpression) != nil
    }

    // MARK: 살펴볼 구간

    /// 타임라인에 실제로 쓰인 원본 구간(원본별, 겹치면 합침). 보이지 않는 트랙과 이미지는 뺍니다.
    public static func usedRanges(in project: VideoEditProject) -> [(path: String, duration: TimeInterval, ranges: [ClosedRange<Double>])] {
        var order: [String] = []
        var durations: [String: TimeInterval] = [:]
        var ranges: [String: [ClosedRange<Double>]] = [:]
        func add(_ path: String, _ duration: TimeInterval, _ a: Double, _ b: Double) {
            guard a.isFinite, b.isFinite, b > a else { return }
            if durations[path] == nil { order.append(path) }
            durations[path] = max(durations[path] ?? 0, duration)
            ranges[path, default: []].append(max(0, a)...b)
        }
        for clip in project.clips {
            if let freeze = clip.freezeFrame {
                add(clip.sourcePath, clip.sourceDuration, freeze.sourceTime, freeze.sourceTime + 0.1)
            } else {
                add(clip.sourcePath, clip.sourceDuration, clip.sourceStart, clip.sourceEnd)
            }
        }
        for clip in project.overlayClips where !clip.isImage && clip.videoHidden != true {
            add(clip.sourcePath, clip.sourceDuration, clip.sourceStart, clip.sourceEnd)
        }
        return order.map { path in
            var merged: [ClosedRange<Double>] = []
            for r in (ranges[path] ?? []).sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = merged.last, r.lowerBound <= last.upperBound + 0.01 {
                    merged[merged.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
                } else {
                    merged.append(r)
                }
            }
            return (path, durations[path] ?? 0, merged)
        }
    }

    /// 살펴볼 간격(초). 보통 0.8초이고, 아주 긴 타임라인만 장수를 `maxFrames`로 묶으려고 넓힙니다.
    public static func step(total: TimeInterval, maxFrames: Int = 900) -> TimeInterval {
        max(0.8, total / Double(max(1, maxFrames)))
    }

    /// 구간마다 적어도 한 장은 봅니다. 짧은 컷도 빠지지 않습니다.
    public static func sampleTimes(ranges: [ClosedRange<Double>], step: TimeInterval) -> [TimeInterval] {
        ranges.flatMap { range -> [TimeInterval] in
            let length = range.upperBound - range.lowerBound
            let count = max(1, Int((length / max(0.1, step)).rounded(.up)))
            return (0..<count).map { range.lowerBound + length * (Double($0) + 0.5) / Double(count) }
        }
    }

    // MARK: 타임라인으로 옮기기

    /// 많이 나오는 사람부터. 타임라인에 나오지 않는 사람은 뺍니다.
    public static func entries(people: [RecognizedPerson], in project: VideoEditProject) -> [Entry] {
        var placed: [(track: Int, path: String, map: (Double, Double) -> Range<Double>?)] = []
        var cursor = 0.0
        for clip in project.clips {
            let at = cursor
            placed.append((1, clip.sourcePath, { a, b in
                clip.sceneInterval(start: a, end: b).map { (at + $0.lowerBound)..<(at + $0.upperBound) }
            }))
            cursor += clip.effectiveDuration
        }
        for (i, lane) in project.videoLanes.enumerated() {
            for clip in lane.items where !clip.isImage && clip.videoHidden != true {
                placed.append((i + 2, clip.sourcePath, { a, b in
                    let s = max(a, clip.sourceStart), e = min(b, clip.sourceEnd)
                    return s < e ? (clip.timelineStart + s - clip.sourceStart)..<(clip.timelineStart + e - clip.sourceStart) : nil
                }))
            }
        }
        return people.compactMap { person -> Entry? in
            var raw: [Span] = []
            for item in placed {
                for seen in person.appearances where seen.sourcePath == item.path {
                    guard let r = item.map(seen.startTime, seen.endTime), r.upperBound - r.lowerBound >= 0.15 else { continue }
                    raw.append(Span(track: item.track, start: r.lowerBound, end: r.upperBound))
                }
            }
            guard !raw.isEmpty else { return nil }
            let spans = merged(raw.sorted { ($0.track, $0.start) < ($1.track, $1.start) }, gap: 0.6)
                .sorted { ($0.start, $0.track) < ($1.start, $1.track) }
            let flat = merged(raw.map { Span(track: 0, start: $0.start, end: $0.end) }.sorted { $0.start < $1.start }, gap: 0)
            return Entry(id: person.id, name: person.name, spans: spans, seconds: flat.reduce(0) { $0 + $1.end - $1.start })
        }
        .sorted { $0.seconds > $1.seconds }
    }

    private static func merged(_ sorted: [Span], gap: TimeInterval) -> [Span] {
        var out: [Span] = []
        for span in sorted {
            if let last = out.last, last.track == span.track, span.start <= last.end + gap + 0.001 {
                out[out.count - 1].end = max(last.end, span.end)
            } else {
                out.append(span)
            }
        }
        return out
    }

    // MARK: 다시 색인할 때 이름 지키기

    /// "인물 3"처럼 자동으로 붙은 이름인지.
    public static func isAutomaticName(_ name: String) -> Bool {
        name.range(of: #"^(?:인물|화자)\s*[0-9]+$"#, options: .regularExpression) != nil
    }

    /// 사용자가 붙인 이름과 정보를 새 결과에서 가장 닮은 사람에게 옮깁니다. 확실하지 않으면 옮기지 않습니다.
    public static func keepingNames(from old: [RecognizedPerson], in new: [RecognizedPerson], maxDistance: Float) -> [RecognizedPerson] {
        var out = new
        var pairs: [(old: Int, new: Int, d: Float)] = []
        for (i, a) in old.enumerated() where (!isAutomaticName(a.name) || a.profile != nil) && !a.centroidEmbedding.isEmpty {
            for (j, b) in new.enumerated() {
                let d = PersonStoryEngine.cosineDistance(a.centroidEmbedding, b.centroidEmbedding)
                if d <= maxDistance { pairs.append((i, j, d)) }
            }
        }
        var usedOld = Set<Int>(), usedNew = Set<Int>()
        for p in pairs.sorted(by: { $0.d < $1.d }) where !usedOld.contains(p.old) && !usedNew.contains(p.new) {
            if !isAutomaticName(old[p.old].name) { out[p.new].name = old[p.old].name }
            out[p.new].profile = old[p.old].profile
            usedOld.insert(p.old)
            usedNew.insert(p.new)
        }
        return out
    }

    // MARK: 글

    public static func clock(_ t: TimeInterval) -> String {
        let s = Int(max(0, t))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// LLM 조회와 장면 검색에 쓰는 한 줄.
    public static func line(_ entry: Entry, limit: Int = 8) -> String {
        let times = entry.spans.prefix(limit).map { "\($0.track > 1 ? "V\($0.track) " : "")\(clock($0.start))~\(clock($0.end))" }
        let more = entry.spans.count > limit ? " 외 \(entry.spans.count - limit)곳" : ""
        return "\(entry.name) · \(Int(entry.seconds.rounded()))초 · " + times.joined(separator: ", ") + more
    }

    /// "인물 2 나오는 장면 찾아줘"처럼 색인한 이름을 부르면 그 사람만 고릅니다.
    public static func mentioned(in text: String, entries: [Entry]) -> [Entry] {
        let compact = text.lowercased().filter { !$0.isWhitespace }
        return entries.filter { entry in
            let name = entry.name.lowercased().filter { !$0.isWhitespace }
            guard name.count >= 2 else { return false }
            var from = compact.startIndex
            while let r = compact.range(of: name, range: from..<compact.endIndex) {
                // "인물1"이 "인물12"에 걸리지 않게 합니다.
                if name.last?.isNumber != true || r.upperBound == compact.endIndex || !compact[r.upperBound].isNumber { return true }
                from = r.upperBound
            }
            return false
        }
    }
}
