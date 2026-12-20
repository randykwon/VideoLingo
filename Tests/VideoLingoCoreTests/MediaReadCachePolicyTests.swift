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

// MARK: 3단계 캐시

private func candidate(_ name: String, _ size: Int64, ssd: Bool = false, usb: Bool = false,
                       speed: Double? = 12, volume: String = "SRC") -> MediaCacheCandidate {
    MediaCacheCandidate(path: "/src/\(name)", key: name, size: size, sourceMBps: speed, sourceVolumeID: volume,
                        inSSD: ssd, inUSB: usb)
}

private func tier(_ tier: MediaCacheTier, room capacity: Int64, used: Int64 = 0, speed: Double? = 400,
                  volume: String) -> MediaCacheTierStatus {
    MediaCacheTierStatus(tier: tier, enabled: true, capacity: capacity, used: used, free: nil, readMBps: speed,
                         volumeID: volume, minimumFree: 0)
}

@Test func tieredCachePutsHotFilesOnSSDAndRestOnUSB() {
    let ssd = tier(.ssd, room: 100, volume: "SSD")
    let usb = tier(.usb, room: 1_000, speed: 40, volume: "USB")
    let files = [candidate("a", 40), candidate("b", 80), candidate("c", 30), candidate("d", 50)]
    // b(80)는 a와 같이 SSD에 안 들어가므로 건너뛰고 c가 두 번째 뜨거운 영상.
    #expect(MediaTieredCachePolicy.hotSet(files, ssd: ssd) == ["/src/a", "/src/c"])

    let first = MediaTieredCachePolicy.nextMove(candidates: files, ssd: ssd, usb: usb, idle: true,
                                                usbFits: { _ in true }, ssdFits: { _ in true })
    #expect(first == MediaCacheMove(path: "/src/a", key: "a", from: .source, to: .ssd, reason: .promote))

    // 뜨거운 영상이 SSD에 다 올라가면 나머지는 원본→USB.
    let afterHot = [candidate("a", 40, ssd: true), candidate("b", 80), candidate("c", 30, ssd: true), candidate("d", 50)]
    let fill = MediaTieredCachePolicy.nextMove(candidates: afterHot, ssd: ssd, usb: usb, idle: true,
                                               usbFits: { _ in true }, ssdFits: { _ in true })
    #expect(fill == MediaCacheMove(path: "/src/b", key: "b", from: .source, to: .usb, reason: .fill))

    // 다 채웠으면 한가할 때 SSD에만 있는 사본을 USB에 백업. 재생 중이면 하지 않음.
    let filled = [candidate("a", 40, ssd: true), candidate("b", 80, usb: true),
                  candidate("c", 30, ssd: true, usb: true), candidate("d", 50, usb: true)]
    #expect(MediaTieredCachePolicy.nextMove(candidates: filled, ssd: ssd, usb: usb, idle: true,
                                            usbFits: { _ in true }, ssdFits: { _ in true })
            == MediaCacheMove(path: "/src/a", key: "a", from: .ssd, to: .usb, reason: .backup))
    #expect(MediaTieredCachePolicy.nextMove(candidates: filled, ssd: ssd, usb: usb, idle: false,
                                            usbFits: { _ in true }, ssdFits: { _ in true }) == nil)
}

@Test func tieredCachePromotesFromUSBWhenPlayheadMoves() {
    let ssd = tier(.ssd, room: 100, volume: "SSD")
    let usb = tier(.usb, room: 1_000, speed: 40, volume: "USB")
    // 재생 위치가 바뀌어 d가 맨 앞: USB에 있으니 원본이 아니라 USB에서 올림.
    let files = [candidate("d", 50, usb: true), candidate("a", 40, ssd: true, usb: true)]
    #expect(MediaTieredCachePolicy.nextMove(candidates: files, ssd: ssd, usb: usb, idle: false,
                                            usbFits: { _ in true }, ssdFits: { _ in true })
            == MediaCacheMove(path: "/src/d", key: "d", from: .usb, to: .ssd, reason: .promote))
}

@Test func tieredCacheSkipsTiersThatDoNotHelp() {
    let ssd = tier(.ssd, room: 10, volume: "SSD")
    // USB가 원본과 같은 디스크 → 쓰지 않음.
    let sameDisk = tier(.usb, room: 1_000, speed: 40, volume: "SRC")
    let files = [candidate("a", 50)]
    #expect(!MediaTieredCachePolicy.tierHelps(sameDisk, for: files[0]))
    #expect(MediaTieredCachePolicy.nextMove(candidates: files, ssd: ssd, usb: sameDisk, idle: true,
                                            usbFits: { _ in true }, ssdFits: { _ in false }) == nil)
    // USB가 원본보다 별로 빠르지 않으면 쓰지 않음(12 → 14MB/s).
    let slowUSB = tier(.usb, room: 1_000, speed: 14, volume: "USB")
    #expect(!MediaTieredCachePolicy.tierHelps(slowUSB, for: files[0]))
    // USB를 못 쓰면 SSD 남는 자리에 채움.
    let roomy = tier(.ssd, room: 1_000, volume: "SSD")
    let many = [candidate("a", 50), candidate("b", 50), candidate("c", 50)]
    let next = MediaTieredCachePolicy.nextMove(
        candidates: many.map { var c = $0; c.inSSD = $0.key != "c"; return c },
        ssd: roomy, usb: slowUSB, idle: true, usbFits: { _ in true }, ssdFits: { _ in true })
    #expect(next == MediaCacheMove(path: "/src/c", key: "c", from: .source, to: .ssd, reason: .fill))
    // SSD 자리 계산은 실제 빈 공간과 최소 여유를 따릅니다.
    let tight = MediaCacheTierStatus(tier: .ssd, enabled: true, capacity: 100, used: 20, free: 30, readMBps: nil,
                                     volumeID: "SSD", minimumFree: 25)
    #expect(tight.room == 25)
}

@Test func memoryWarmCoversPlayheadAndUpcomingCuts() {
    typealias S = MediaMemoryWarmPolicy.Segment
    let mb: Int64 = 1_048_576
    // 100초짜리 100MB 파일 → 초당 1MB.
    let a = S(path: "/a", timelineStart: 0, timelineEnd: 10, sourceStart: 50, rate: 1, sourceDuration: 100, fileSize: 100 * mb)
    let b = S(path: "/b", timelineStart: 10, timelineEnd: 30, sourceStart: 20, rate: 1, sourceDuration: 100, fileSize: 100 * mb)
    let far = S(path: "/c", timelineStart: 200, timelineEnd: 210, sourceStart: 0, rate: 1, sourceDuration: 100, fileSize: 100 * mb)
    let windows = MediaMemoryWarmPolicy.windows(segments: [b, far, a], playhead: 4, lookahead: 20, headSeconds: 6, budget: 1_000 * mb)
    // 지금 구간(a: 원본 54초~60초)이 맨 앞.
    #expect(windows.first == .init(path: "/a", offset: 54 * mb, length: 6 * mb))
    // 컷 다음 b: 색인(머리·꼬리)과 첫 6초.
    #expect(windows.contains(.init(path: "/b", offset: 20 * mb, length: 6 * mb)))
    #expect(windows.contains(.init(path: "/b", offset: 0, length: 2 * mb)))
    #expect(!windows.contains { $0.path == "/c" })
    // 예산을 넘지 않음.
    let tight = MediaMemoryWarmPolicy.windows(segments: [a, b], playhead: 4, budget: 7 * mb)
    #expect(tight.reduce(0) { $0 + $1.length } == 7 * mb)
    // 이미 읽은 부분은 빼고.
    let left = MediaMemoryWarmPolicy.subtract([.init(path: "/a", offset: 0, length: 10)],
                                              warmed: [.init(path: "/a", offset: 3, length: 4)])
    #expect(left == [.init(path: "/a", offset: 0, length: 3), .init(path: "/a", offset: 7, length: 3)])
}
