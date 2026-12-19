import Foundation
import Testing
@testable import VideoLingoCore

private func entry(_ path: String, _ s: Double, _ e: Double, rating: Int = 0, label: ClipBankLabel = .none,
                   collection: String = "", note: String = "", tags: [String] = [], added: TimeInterval = 0) -> ClipBankEntry {
    ClipBankEntry(sourcePath: path, start: s, end: e, sourceDuration: 60, rating: rating, label: label,
                  note: note, tags: tags, collection: collection, addedAt: Date(timeIntervalSince1970: added))
}

@Test func clipEntryClampsRangeAndNamesItself() {
    let e = ClipBankEntry(sourcePath: "/v/interview.mp4", start: -3, end: 500, sourceDuration: 30, rating: 9)
    #expect(e.start == 0 && e.end == 30)
    #expect(e.rating == 5)
    #expect(e.isWholeFile)
    #expect(e.name == "interview 0:00–0:30")
    let tiny = ClipBankEntry(sourcePath: "/v/a.mp4", start: 10, end: 9, sourceDuration: 30)
    #expect(tiny.duration >= 0.1 - 1e-9)
    let seg = entry("/v/a.mp4", 12, 15.5).segment()
    #expect(seg.sourceStart == 12 && seg.sourceEnd == 15.5)
}

@Test func mergeSkipsSameRangeButKeepsDifferentOnes() {
    let base = [entry("/v/a.mp4", 10, 15)]
    let result = ClipBankEngine.merge(existing: base, incoming: [
        entry("/v/a.mp4", 10.02, 15.01),   // 같은 구간
        entry("/v/a.mp4", 10, 18),         // 끝이 다름
        entry("/v/b.mp4", 10, 15),         // 다른 원본
    ])
    #expect(result.entries.count == 3)
    #expect(result.added.count == 2)
    #expect(result.skipped == 1)
}

@Test func filterByCollectionRatingLabelAndSearch() {
    let all = [
        entry("/v/cam1.mp4", 0, 5, rating: 5, label: .red, collection: "오프닝", note: "웃는 장면", tags: ["인터뷰"], added: 1),
        entry("/v/cam2.mp4", 3, 4, rating: 2, collection: "오프닝", added: 3),
        entry("/v/cam3.mp4", 7, 20, rating: 4, label: .green, tags: ["야외"], added: 2),
    ]
    #expect(ClipBankEngine.filter(all, ClipBankFilter(collection: "오프닝")).count == 2)
    #expect(ClipBankEngine.filter(all, ClipBankFilter(collection: "")).count == 1)
    #expect(ClipBankEngine.filter(all, ClipBankFilter(minRating: 4)).count == 2)
    #expect(ClipBankEngine.filter(all, ClipBankFilter(label: .green)).first?.sourcePath == "/v/cam3.mp4")
    #expect(ClipBankEngine.filter(all, ClipBankFilter(query: "웃는")).count == 1)
    #expect(ClipBankEngine.filter(all, ClipBankFilter(query: "#야외")).count == 1)
    #expect(ClipBankEngine.filter(all, ClipBankFilter(query: "cam 인터뷰")).count == 1)

    #expect(ClipBankEngine.filter(all, ClipBankFilter(sort: .rating)).map(\.rating) == [5, 4, 2])
    #expect(ClipBankEngine.filter(all, ClipBankFilter(sort: .recent)).map(\.sourceName) == ["cam2", "cam3", "cam1"])
    #expect(ClipBankEngine.filter(all, ClipBankFilter(sort: .duration)).first?.sourceName == "cam2")
    #expect(ClipBankEngine.filter(all, ClipBankFilter(sort: .manual)).map(\.sourceName) == ["cam1", "cam2", "cam3"])
}

@Test func manualReorderMovesSelectionBeforeTarget() {
    let a = entry("/v/a.mp4", 0, 1), b = entry("/v/b.mp4", 0, 1), c = entry("/v/c.mp4", 0, 1), d = entry("/v/d.mp4", 0, 1)
    let moved = ClipBankEngine.move([c.id, d.id], before: b.id, in: [a, b, c, d])
    #expect(moved.map(\.id) == [a.id, c.id, d.id, b.id])
    #expect(ClipBankEngine.move([a.id], before: nil, in: [a, b, c]).map(\.id) == [b.id, c.id, a.id])
}

@Test func usedDetectionAndCollectionsAndTags() {
    var project = VideoEditProject(clips: [VideoClipSegment(sourcePath: "/v/a.mp4", sourceDuration: 60, sourceStart: 10, sourceEnd: 14)])
    #expect(ClipBankEngine.isUsed(entry("/v/a.mp4", 10, 15), in: project))      // 4/5 겹침
    #expect(!ClipBankEngine.isUsed(entry("/v/a.mp4", 13, 20), in: project))     // 1/7 겹침
    project.clips = []
    #expect(!ClipBankEngine.isUsed(entry("/v/a.mp4", 10, 15), in: project))

    let list = [entry("/v/a.mp4", 0, 1, collection: "하이라이트"), entry("/v/a.mp4", 1, 2, collection: "")]
    let names = ClipBankEngine.collections(in: list, extra: ["B-Roll", "하이라이트", ""])
    #expect(names.count == 2 && Set(names) == ["B-Roll", "하이라이트"])
    #expect(ClipBankEngine.parseTags("#인터뷰, 야외  인터뷰,,웃음") == ["인터뷰", "야외", "웃음"])
    #expect(ClipBankEngine.clock(3725) == "1:02:05")
    #expect(abs(ClipBankEngine.totalDuration(list) - 2) < 1e-9)
}

@Test func snapshotRoundTrips() throws {
    let snap = ClipBankSnapshot(entries: [entry("/v/a.mp4", 1, 2, rating: 3, label: .blue, tags: ["x"])], collections: ["모음"])
    let decoded = try JSONDecoder().decode(ClipBankSnapshot.self, from: JSONEncoder().encode(snap))
    #expect(decoded == snap)
}
