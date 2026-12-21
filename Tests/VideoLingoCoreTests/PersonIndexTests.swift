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
