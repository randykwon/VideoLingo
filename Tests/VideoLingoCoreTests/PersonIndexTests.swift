import Foundation
import Testing
@testable import VideoLingoCore

private func person(_ name: String, _ seen: [(String, Double, Double)], _ embedding: [Float] = [1, 0]) -> RecognizedPerson {
    RecognizedPerson(name: name, colorHex: "#3B82F6", appearances: seen.map {
        PersonAppearanceSegment(sourcePath: $0.0, sourceDuration: 1000, startTime: $0.1, endTime: $0.2)
    }, centroidEmbedding: embedding)
}

@Test func personIndexRequestIsUnderstood() {
    for text in ["각 인물을 찾아 색인을 해줘", "각 인물을 찾아 색인을 해줘.", "인물 색인해줘", "영상에 나오는 인물별로 색인 만들어줘", "등장인물 목록 뽑아줘",
                 "인물 찾아줘", "모든 출연자를 찾아서 정리해 주세요", "누가 언제 나오는지 알려줘"] {
        #expect(PersonIndex.isRequest(text), "\(text)")
        #expect(EditAgentLocalParser.intercept(text)?.actions.map(\.kind) == [.indexPeople], "\(text)")
    }
    for text in ["움직이는 인물 추적해 줘", "인물 얼굴 모자이크 해줘", "인물 1 나오는 장면 찾아줘", "인물 1만 모아줘", "바다 장면 찾아줘", "영상 색인 만들어줘",
                 "인물 색인하고 9:16으로 바꿔줘", "인물 색인은 하지 마", "자막에 ‘인물 색인’이라고 써줘", "배경 정리해줘"] {
        #expect(!PersonIndex.isRequest(text), "\(text)")
        #expect(EditAgentLocalParser.intercept(text)?.actions.contains { $0.kind == .indexPeople } != true, "\(text)")
    }
    // 편집을 바꾸지 않으므로 '즉시 실행'이 꺼져 있어도 바로 합니다.
    #expect(!EditAgentAction(kind: .indexPeople).mutatesProject)
}

@Test func personIndexMapsAppearancesToEveryTrackOnTheTimeline() throws {
    var fast = VideoClipSegment(sourcePath: "/a", sourceDuration: 1000, sourceStart: 100, sourceEnd: 120)
    fast.playbackRate = 2
    var over = VideoOverlayClip(sourcePath: "/b", sourceDuration: 1000, sourceStart: 50, sourceEnd: 60, layerOrder: 0)
    over.timelineStart = 5
    over.laneID = UUID()
    let project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/a", sourceDuration: 1000, sourceStart: 0, sourceEnd: 10), fast], overlayClips: [over])
    let people = [person("민지", [("/a", 104, 108), ("/b", 52, 54)]), person("인물 2", [("/a", 2, 9)]), person("인물 3", [("/a", 500, 520)])]
    let found = PersonIndex.entries(people: people, in: project)
    #expect(found.map(\.name) == ["인물 2", "민지"])               // 타임라인에 없는 인물 3은 빠짐
    #expect(found[1].spans == [.init(track: 2, start: 7, end: 9), .init(track: 1, start: 12, end: 14)])
    #expect(abs(found[1].seconds - 4) < 0.001)
    #expect(PersonIndex.line(found[1]) == "민지 · 4초 · V2 0:07~0:09, 0:12~0:14")
}

/// 실제 프로젝트에서 나온 문제: 긴 원본 전체를 성기게 훑으면 짧은 컷 대부분을 한 번도 보지 않습니다.
@Test func personIndexLooksAtEveryClipOnTheTimeline() throws {
    let clips = (0..<35).map { VideoClipSegment(sourcePath: "/long", sourceDuration: 2515, sourceStart: Double($0) * 70, sourceEnd: Double($0) * 70 + 5) }
    let used = PersonIndex.usedRanges(in: VideoEditProject(clips: clips))
    let ranges = try #require(used.first?.ranges)
    #expect(used.count == 1 && ranges.count == 35)
    let times = PersonIndex.sampleTimes(ranges: ranges, step: PersonIndex.step(total: 175))
    #expect(clips.allSatisfy { c in times.filter { $0 > c.sourceStart && $0 < c.sourceEnd }.count >= 6 })
    #expect(times.allSatisfy { t in ranges.contains { $0.contains(t) } })
    // 겹친 구간은 한 번만 보고, 아주 긴 타임라인은 장수를 묶습니다.
    let twice = VideoEditProject(clips: [clips[0], clips[0]])
    #expect(PersonIndex.usedRanges(in: twice)[0].ranges == [0...5])
    #expect(PersonIndex.sampleTimes(ranges: [0...7200], step: PersonIndex.step(total: 7200)).count <= 901)
}

@Test func personIndexKeepsNamesAndFindsThemByName() {
    let old = [person("민지", [("/a", 0, 5)], [1, 0]), person("인물 2", [("/a", 5, 9)], [0, 1])]
    let new = [person("인물 1", [("/a", 0, 5)], [0, 1]), person("인물 2", [("/a", 5, 9)], [0.99, 0.05])]
    #expect(PersonIndex.keepingNames(from: old, in: new, maxDistance: 0.24).map(\.name) == ["인물 1", "민지"])
    #expect(PersonIndex.keepingNames(from: old, in: [new[0]], maxDistance: 0.24).map(\.name) == ["인물 1"])
    let entries = ["인물 1", "인물 12", "민지"].map { PersonIndex.Entry(id: UUID(), name: $0, spans: [], seconds: 1) }
    #expect(PersonIndex.mentioned(in: "인물12 나오는 장면 찾아줘", entries: entries).map(\.name) == ["인물 12"])
    #expect(PersonIndex.mentioned(in: "인물 1 어디 나와?", entries: entries).map(\.name) == ["인물 1"])
    #expect(PersonIndex.mentioned(in: "바다 장면 찾아줘", entries: entries).isEmpty)
}

private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state ^ (state >> 29) }
}

private func faces(_ count: Int, people: Int, noise: Float, seed: UInt64) -> [FaceSample] {
    var g = Seeded(state: seed)
    func vector() -> [Float] { (0..<768).map { _ in Float.random(in: -1...1, using: &g) } }
    let centers = (0..<people).map { _ in vector() }
    return (0..<count).map { i in
        let c = centers[Int.random(in: 0..<people, using: &g)], v = vector()
        // 두 장씩 같은 화면에 나오게 해 '합칠 수 없음'도 함께 봅니다.
        return FaceSample(sourcePath: "/a", sourceDuration: 99_999, timestamp: Double(i / 2) * 10, faceCenterX: i % 2 == 0 ? 0.2 : 0.8,
                          embedding: zip(c, v).map { $0 + $1 * noise })
    }
}

/// 느리지만 뻔한 방법(매번 모든 쌍을 다시 잼)과 묶음이 같아야 합니다.
@Test func fastFaceClusteringMatchesThePlainMethod() {
    for (seed, noise) in [(1, 0.5), (2, 0.75), (3, 0.9), (4, 1.1)] as [(UInt64, Float)] {
        let samples = faces(60, people: 6, noise: noise, seed: seed)
        let cap: Float = 0.45
        var groups = samples.indices.map { [$0] }
        while true {
            var best: (d: Float, a: Int, b: Int)?
            for a in groups.indices { for b in groups.indices where b > a {
                if groups[a].contains(where: { x in groups[b].contains { samples[$0].timestamp == samples[x].timestamp } }) { continue }
                func center(_ g: [Int]) -> [Float] { PersonStoryEngine.l2Normalize(g.reduce([Float](repeating: 0, count: 768)) { sum, i in zip(sum, samples[i].embedding).map(+) }) }
                if PersonStoryEngine.cosineDistance(center(groups[a]), center(groups[b])) > cap * 1.25 { continue }
                let d = groups[a].flatMap { x in groups[b].map { PersonStoryEngine.cosineDistance(samples[x].embedding, samples[$0].embedding) } }.reduce(0, +) / Float(groups[a].count * groups[b].count)
                if d < best?.d ?? .infinity { best = (d, a, b) }
            } }
            guard let best, best.d <= cap else { break }
            groups[best.a] += groups.remove(at: best.b)
        }
        let fast = PersonStoryEngine.clusterFaces(samples, distanceThreshold: cap, mergeGapSeconds: 0.1, padSeconds: 0)
        let expected = Set(groups.map { Set($0.map { samples[$0].timestamp }) })
        #expect(Set(fast.map { Set($0.appearances.map(\.startTime)) }) == expected, "\(seed)")
        #expect(fast.count == groups.count)
    }
}

/// 긴 영상(얼굴 900장)에서 끝나지 않던 문제.
@Test func clusteringManyFacesFinishesQuickly() {
    let samples = faces(900, people: 40, noise: 0.9, seed: 9)
    let start = ContinuousClock.now
    let people = PersonStoryEngine.clusterFaces(samples, distanceThreshold: 0.45)
    let took = ContinuousClock.now - start
    print("얼굴 900장 묶기", took, people.count)
    #expect(took < .seconds(15))
}
