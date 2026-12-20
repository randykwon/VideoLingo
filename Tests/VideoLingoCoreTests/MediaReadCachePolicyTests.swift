import Foundation
import Testing
@testable import VideoLingoCore

@Test func mediaReadCacheClassifiesStorageAndDecides() {
    #expect(MediaStorageClass.classify(isLocal: false, isInternal: nil, isRemovable: nil, isEjectable: nil) == .network)
    #expect(MediaStorageClass.classify(isLocal: true, isInternal: true, isRemovable: false, isEjectable: false) == .internalDisk)
    #expect(MediaStorageClass.classify(isLocal: true, isInternal: false, isRemovable: false, isEjectable: true) == .removable)
    #expect(MediaStorageClass.classify(isLocal: true, isInternal: false, isRemovable: false, isEjectable: false) == .externalDisk)

    // 자동: 내장은 안 함, 네트워크는 늘, 외장은 측정 속도로.
    #expect(!MediaReadCachePolicy.shouldCache(storage: .internalDisk, measuredMBps: 20, mode: .automatic))
    #expect(MediaReadCachePolicy.shouldCache(storage: .network, measuredMBps: 900, mode: .automatic))
    #expect(MediaReadCachePolicy.shouldCache(storage: .externalDisk, measuredMBps: 120, mode: .automatic))
    #expect(!MediaReadCachePolicy.shouldCache(storage: .externalDisk, measuredMBps: 800, mode: .automatic))
    #expect(MediaReadCachePolicy.shouldCache(storage: .externalDisk, measuredMBps: 800, mode: .allExternal))
    #expect(!MediaReadCachePolicy.shouldCache(storage: .network, measuredMBps: 5, mode: .off))
}

@Test func mediaReadCacheKeyChangesWhenSourceChanges() {
    let date = Date(timeIntervalSince1970: 1_000)
    let a = MediaReadCachePolicy.cacheKey(path: "/Volumes/NAS/a.mp4", size: 100, modified: date)
    #expect(a == MediaReadCachePolicy.cacheKey(path: "/Volumes/NAS/a.mp4", size: 100, modified: date))
    #expect(a != MediaReadCachePolicy.cacheKey(path: "/Volumes/NAS/a.mp4", size: 101, modified: date))
    #expect(a != MediaReadCachePolicy.cacheKey(path: "/Volumes/NAS/a.mp4", size: 100, modified: date.addingTimeInterval(1)))
}

@Test func mediaReadCacheEvictsLeastRecentlyUsedAndProtects() {
    func entry(_ key: String, _ size: Int64, _ used: TimeInterval) -> MediaReadCacheEntry {
        MediaReadCacheEntry(key: key, sourcePath: "/x/\(key)", sourceSize: size, sourceModified: .distantPast,
                            fileName: key, lastUsed: Date(timeIntervalSince1970: used), storage: .network, measuredMBps: nil)
    }
    let index = MediaReadCacheIndex(entries: ["old": entry("old", 40, 1), "mid": entry("mid", 40, 2), "new": entry("new", 40, 3)])
    #expect(index.evictionPlan(incoming: 10, capacity: 200) == [])
    #expect(index.evictionPlan(incoming: 50, capacity: 150) == ["old"])
    #expect(index.evictionPlan(incoming: 50, capacity: 150, protecting: ["old"]) == ["mid"])
    #expect(index.evictionPlan(incoming: 500, capacity: 150) == nil)
    // 여유 공간 기준도 지킵니다.
    #expect(index.evictionPlan(incoming: 30, capacity: 1_000, freeBytes: 60, minimumFree: 50) == ["old"])
}

@Test func mediaReadCachePrioritizesPlayheadThenUpcoming() {
    typealias U = MediaReadCachePriority.Use
    let uses = [U(path: "/a", start: 0, end: 10), U(path: "/b", start: 10, end: 20),
                U(path: "/c", start: 30, end: 40), U(path: "/d", start: 0, end: 5)]
    #expect(MediaReadCachePriority.order(uses, playhead: 12) == ["/b", "/c", "/a", "/d"])
}
