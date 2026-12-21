import Foundation
import Testing
@testable import VideoLingoCore

private func withStore(_ limits: EditHistoryStore.Limits = .init(), _ body: (EditHistoryStore) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "edit-history-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(EditHistoryStore(directory: dir, limits: limits))
}

private func sample() -> VideoEditProject {
    VideoEditProject(
        title: "샘플",
        clips: [VideoClipSegment(sourcePath: "/v/a.mp4", sourceDuration: 60)],
        subtitleTracks: [EditableSubtitleTrack(name: "한국어", language: "ko", cues: [
            EditableSubtitleCue(startTime: 1, endTime: 2, text: "안녕"),
        ])]
    )
}

@Test func historySurvivesReopeningAndRestoresFullState() throws {
    try withStore { store in
        let start = sample()
        var cut = start
        cut.clips[0].sourceEnd = 20
        var full = cut
        full.overlayClips = [VideoOverlayClip(sourcePath: "/v/b.mp4", sourceDuration: 5, timelineStart: 2)]
        full.bgmTrack = AudioBGMTrack(sourcePath: "/v/m.mp3", sourceDuration: 30)
        full.subtitleTracks[0].cues[0].text = "반가워"
        full.colorEffect.isEnabled.toggle()
        try store.record(before: start, after: cut)
        try store.record(before: cut, after: full)

        let reopened = EditHistoryStore(directory: store.directory)
        let entries = try reopened.entries()
        #expect(entries.map(\.kind) == [.checkpoint, .edit, .edit])
        #expect(entries[1].before == entries[0].after && entries[2].before == entries[1].after)
        for (entry, expected) in zip(entries, [start, cut, full]) {
            #expect(EditHistoryStore.sameContent(try reopened.project(for: entry.id), expected))
        }
        #expect(EditHistoryStore.sameContent(try reopened.project(for: entries[2].id, side: .before), cut))
        #expect(throws: EditHistoryStore.Failure.missingEntry) { try reopened.project(for: entries[0].id, side: .before) }
    }
}

@Test func historyIgnoresTimestampOnlySavesAndSharesSnapshots() throws {
    try withStore { store in
        let start = sample()
        var touched = start
        touched.updatedAt = .distantFuture
        #expect(try store.record(before: start, after: touched) == nil)
        #expect(try store.entries().isEmpty)

        var cut = start
        cut.clips[0].sourceEnd = 20
        try store.record(before: start, after: cut)
        try store.record(before: cut, after: start, kind: .undo)
        let entries = try store.entries()
        #expect(entries.count == 3 && entries[2].after == entries[0].after)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directory.appending(path: "Snapshots").path)
        #expect(files.count == 2)
    }
}

@Test func historyChecksInStatesItDidNotSee() throws {
    try withStore { store in
        let start = sample()
        var a = start, b = start, c = start
        a.clips[0].sourceEnd = 50
        b.clips[0].sourceEnd = 40
        c.clips[0].sourceEnd = 30
        let old = Date(timeIntervalSince1970: 1_000)
        try store.record(before: start, after: a, earlier: { [(old, c), (old, start)] })
        try store.record(before: b, after: c, earlier: { Issue.record("한 번만 가져와야 합니다"); return [] })
        #expect(try store.entries().map(\.kind) == [.checkpoint, .checkpoint, .edit, .checkpoint, .edit])
        #expect(try store.entries()[0].date == old)
        // 직전 상태를 모르면 새 상태만 체크포인트로 남깁니다.
        #expect(try store.record(before: nil, after: c) == nil)
        #expect(try store.record(before: nil, after: a)?.kind == .checkpoint)
    }
}

@Test func historyPrunesOldestButKeepsOriginAndLatest() throws {
    func fill(_ store: EditHistoryStore) throws -> [VideoEditProject] {
        var states = [sample()]
        for end in 1...10 {
            var next = states[states.count - 1]
            next.clips[0].sourceEnd = Double(end) + 5
            try store.record(before: states[states.count - 1], after: next)
            states.append(next)
        }
        return states
    }
    func check(_ store: EditHistoryStore, _ states: [VideoEditProject], count: Int) throws {
        let entries = try store.entries()
        #expect(entries.count == count)
        #expect(EditHistoryStore.sameContent(try store.project(for: entries[0].id), states[0]))
        #expect(EditHistoryStore.sameContent(try store.project(for: entries[count - 1].id), states[10]))
        for entry in entries where entry.before != nil { _ = try store.project(for: entry.id, side: .before) }
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directory.appending(path: "Snapshots").path)
        #expect(files.count == Set(entries.flatMap { [$0.after] + [$0.before].compactMap { $0 } }).count)
    }
    try withStore(.init(entries: 4)) { try check($0, try fill($0), count: 4) }
    try withStore(.init(bytes: 1)) { try check($0, try fill($0), count: 2) }
}

@Test func historyKeepsDamagedFilesAside() throws {
    try withStore { store in
        let start = sample()
        var cut = start
        cut.clips[0].sourceEnd = 20
        let entry = try #require(try store.record(before: start, after: cut))
        try Data("x".utf8).write(to: store.directory.appending(path: "Snapshots/\(entry.after).lzfse"))
        #expect(throws: EditHistoryStore.Failure.damagedSnapshot) { try store.project(for: entry.id) }
        try Data("x".utf8).write(to: store.directory.appending(path: "index.json"))
        #expect(try store.entries().isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        #expect(names.contains { $0.hasPrefix("index-damaged-") })
    }
}

@Test func historySummaryNamesWhatChanged() {
    let start = sample()
    var split = start
    split.clips[0].sourceEnd = 20
    split.clips.append(VideoClipSegment(sourcePath: "/v/a.mp4", sourceDuration: 60, sourceStart: 20, sourceEnd: 60))
    #expect(EditHistorySummary.changes(from: start, to: split) == ["클립 분할 (1개 → 2개)"])
    var mixed = split
    mixed.clips.removeLast()
    mixed.clips[0].volume = 0.3
    mixed.overlayClips = [VideoOverlayClip(sourcePath: "/v/b.mp4", sourceDuration: 5, timelineStart: 0)]
    mixed.subtitleTracks[0].cues[0].text = "반가워"
    #expect(EditHistorySummary.changes(from: split, to: mixed)
        == ["클립 1개 삭제", "클립 음량·페이드 변경", "V2 오버레이 1개 추가", "자막 수정: “반가워”"])
    #expect(EditHistorySummary.changes(from: mixed, to: split).contains("V2 오버레이 1개 삭제"))
}
