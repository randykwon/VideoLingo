import Foundation

/// 원본 영상이 놓인 저장장치의 종류입니다. 읽기 캐시를 쓸지 정하는 데 씁니다.
public enum MediaStorageClass: String, Codable, Sendable, CaseIterable {
    case internalDisk
    case externalDisk
    case removable
    case network
    case unknown

    public var title: String {
        switch self {
        case .internalDisk: "내장 디스크"
        case .externalDisk: "외장 디스크"
        case .removable: "이동식 저장장치"
        case .network: "네트워크 저장소"
        case .unknown: "알 수 없음"
        }
    }

    /// 볼륨 속성으로 저장장치 종류를 고릅니다(URLResourceValues에서 읽은 값).
    public static func classify(isLocal: Bool?, isInternal: Bool?, isRemovable: Bool?, isEjectable: Bool?) -> MediaStorageClass {
        if isLocal == false { return .network }
        if isRemovable == true || isEjectable == true {
            return isInternal == true ? .externalDisk : .removable
        }
        if isInternal == true { return .internalDisk }
        if isInternal == false { return .externalDisk }
        return .unknown
    }
}

/// 언제 캐시를 쓸지 정합니다.
public enum MediaReadCacheMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 느린 저장장치(네트워크·외장·측정 속도가 기준보다 느림)에 있는 영상만 캐시합니다.
    case automatic
    /// 내장 디스크가 아닌 모든 영상을 캐시합니다.
    case allExternal
    /// 캐시를 쓰지 않습니다.
    case off

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .automatic: "자동 (느린 저장장치만)"
        case .allExternal: "내장 디스크가 아닌 영상 모두"
        case .off: "끄기"
        }
    }
}

public enum MediaReadCachePolicy {
    /// 이 속도(MB/s)보다 느리게 읽히면 느린 저장장치로 봅니다. 내장 SSD는 보통 1,000MB/s 이상입니다.
    public static let defaultSlowThresholdMBps: Double = 250
    /// 캐시 저장장치에 항상 남겨 둘 여유 공간입니다.
    public static let minimumFreeBytes: Int64 = 10 * 1024 * 1024 * 1024
    /// 캐시가 아직 준비되지 않은 느린 원본에서 미리 읽어 둘 재생 버퍼(초). AVPlayer가 메모리에 쌓습니다.
    public static let slowSourceForwardBuffer: TimeInterval = 30

    /// 이 원본을 SSD 캐시로 복사할지 정합니다.
    public static func shouldCache(
        storage: MediaStorageClass,
        measuredMBps: Double?,
        mode: MediaReadCacheMode,
        thresholdMBps: Double = defaultSlowThresholdMBps
    ) -> Bool {
        switch mode {
        case .off:
            return false
        case .allExternal:
            return storage != .internalDisk
        case .automatic:
            switch storage {
            case .internalDisk: return false
            case .network: return true
            case .externalDisk, .removable, .unknown:
                guard let speed = measuredMBps else { return storage != .unknown }
                return speed < thresholdMBps
            }
        }
    }

    /// 원본 경로·크기·수정 시각으로 캐시 키를 만듭니다. 원본이 바뀌면 키가 달라져 옛 캐시를 쓰지 않습니다.
    public static func cacheKey(path: String, size: Int64, modified: Date) -> String {
        let seed = "\(path)|\(size)|\(Int64(modified.timeIntervalSince1970 * 1000))"
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}

/// SSD 캐시에 들어 있는 원본 한 개의 기록입니다.
public struct MediaReadCacheEntry: Codable, Equatable, Sendable {
    public var key: String
    public var sourcePath: String
    public var sourceSize: Int64
    public var sourceModified: Date
    /// 캐시 폴더 안의 파일 이름.
    public var fileName: String
    public var lastUsed: Date
    public var storage: MediaStorageClass
    public var measuredMBps: Double?

    public init(key: String, sourcePath: String, sourceSize: Int64, sourceModified: Date, fileName: String,
                lastUsed: Date, storage: MediaStorageClass, measuredMBps: Double?) {
        self.key = key
        self.sourcePath = sourcePath
        self.sourceSize = sourceSize
        self.sourceModified = sourceModified
        self.fileName = fileName
        self.lastUsed = lastUsed
        self.storage = storage
        self.measuredMBps = measuredMBps
    }
}

/// 캐시 목록(디스크에 JSON으로 저장)과 용량 정리 규칙입니다.
public struct MediaReadCacheIndex: Codable, Equatable, Sendable {
    public var entries: [String: MediaReadCacheEntry] = [:]

    public init(entries: [String: MediaReadCacheEntry] = [:]) {
        self.entries = entries
    }

    public var totalBytes: Int64 { entries.values.reduce(0) { $0 + $1.sourceSize } }

    /// 원본 경로에 맞는 최신 항목(크기·수정 시각까지 같아야 함).
    public func entry(path: String, size: Int64, modified: Date) -> MediaReadCacheEntry? {
        entries[MediaReadCachePolicy.cacheKey(path: path, size: size, modified: modified)]
    }

    /// 원본이 바뀌어 더는 맞지 않는 같은 경로의 옛 항목들.
    public func staleKeys(path: String, currentKey: String) -> [String] {
        entries.values.filter { $0.sourcePath == path && $0.key != currentKey }.map(\.key)
    }

    /// `incoming` 바이트를 새로 넣으려면 지울 항목(오래 안 쓴 것부터). 보호 키는 지우지 않습니다.
    /// 다 지워도 모자라면 nil(복사하지 않음).
    public func evictionPlan(incoming: Int64, capacity: Int64, freeBytes: Int64? = nil,
                             minimumFree: Int64 = MediaReadCachePolicy.minimumFreeBytes,
                             protecting: Set<String> = []) -> [String]? {
        var used = totalBytes
        var free = freeBytes
        func fits() -> Bool {
            guard used + incoming <= capacity else { return false }
            if let free { return free - incoming >= minimumFree }
            return true
        }
        if fits() { return [] }
        var victims: [String] = []
        let candidates = entries.values
            .filter { !protecting.contains($0.key) }
            .sorted { $0.lastUsed < $1.lastUsed }
        for entry in candidates {
            victims.append(entry.key)
            used -= entry.sourceSize
            if let current = free { free = current + entry.sourceSize }
            if fits() { return victims }
        }
        return nil
    }
}

/// 타임라인에서 먼저 캐시할 원본 순서: 재생 위치에 걸친 것 → 가까운 것 → 나머지.
public enum MediaReadCachePriority {
    public struct Use: Equatable, Sendable {
        public var path: String
        public var start: TimeInterval
        public var end: TimeInterval
        public init(path: String, start: TimeInterval, end: TimeInterval) {
            self.path = path
            self.start = start
            self.end = end
        }
    }

    public static func order(_ uses: [Use], playhead: TimeInterval) -> [String] {
        var best: [String: TimeInterval] = [:]
        for use in uses {
            let distance: TimeInterval
            if playhead >= use.start && playhead < use.end {
                distance = 0
            } else if use.start >= playhead {
                distance = use.start - playhead
            } else {
                // 이미 지난 구간은 앞으로 올 구간보다 모두 뒤로 미룹니다(가까이 지난 것부터).
                distance = 1_000_000 + (playhead - use.end)
            }
            best[use.path] = min(best[use.path] ?? .infinity, distance)
        }
        return best.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }.map(\.key)
    }

    /// 프로젝트에서 영상·오디오 원본이 쓰이는 구간을 모읍니다(이미지는 뺌).
    public static func uses(in project: VideoEditProject) -> [Use] {
        var result: [Use] = []
        for placement in EditTimelineEngine.clipPlacements(in: project.clips) {
            result.append(Use(path: placement.clip.sourcePath, start: placement.timelineStart, end: placement.timelineEnd))
        }
        for overlay in project.overlayClips where !overlay.isImage {
            result.append(Use(path: overlay.sourcePath, start: overlay.timelineStart, end: overlay.timelineEnd))
        }
        // 멀티캠 앵글은 V1과 같이 처음부터 끝까지 동시에 재생됩니다.
        for angle in project.multicamSession?.angles ?? [] {
            result.append(Use(path: angle.sourcePath, start: 0, end: max(angle.duration, 1)))
        }
        return result
    }
}

// MARK: - 3단계 캐시 (1차 메모리 · 2차 SSD · 3차 다른 USB 디스크)

/// 캐시 계층. 숫자가 작을수록 빠르고 작습니다.
public enum MediaCacheTier: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 1차: 메모리(곧 재생할 구간을 미리 읽어 둠).
    case memory
    /// 2차: 내장 SSD(지금 쓰는 영상 몇 개).
    case ssd
    /// 3차: 원본과 다른 USB·외장 디스크(프로젝트 전체를 담는 큰 저장소).
    case usb

    public var id: String { rawValue }
    public var level: Int {
        switch self {
        case .memory: 1
        case .ssd: 2
        case .usb: 3
        }
    }
    public var title: String {
        switch self {
        case .memory: "1차 · 메모리"
        case .ssd: "2차 · SSD"
        case .usb: "3차 · USB 디스크"
        }
    }
}

/// 사본을 어디서 읽어 오는지.
public enum MediaCacheOrigin: String, Codable, Sendable {
    case source, ssd, usb

    public var title: String {
        switch self {
        case .source: "원본"
        case .ssd: "SSD"
        case .usb: "USB"
        }
    }
}

/// 디스크 계층(SSD·USB) 하나의 현재 상태.
public struct MediaCacheTierStatus: Equatable, Sendable {
    public var tier: MediaCacheTier
    public var enabled: Bool
    /// 사용자가 정한 최대 용량.
    public var capacity: Int64
    /// 이미 담은 사본 크기 합.
    public var used: Int64
    /// 그 디스크의 실제 빈 공간(모르면 nil).
    public var free: Int64?
    /// 측정한 읽기 속도(MB/s, 모르면 nil).
    public var readMBps: Double?
    /// 볼륨 식별자. 원본과 같은 디스크면 이 계층을 쓰지 않습니다.
    public var volumeID: String?
    public var minimumFree: Int64

    public init(tier: MediaCacheTier, enabled: Bool, capacity: Int64, used: Int64, free: Int64?,
                readMBps: Double?, volumeID: String?, minimumFree: Int64 = MediaReadCachePolicy.minimumFreeBytes) {
        self.tier = tier
        self.enabled = enabled
        self.capacity = capacity
        self.used = used
        self.free = free
        self.readMBps = readMBps
        self.volumeID = volumeID
        self.minimumFree = minimumFree
    }

    /// 지금 들어 있는 사본을 모두 지웠을 때 담을 수 있는 최대 크기.
    public var room: Int64 {
        let byFree = free.map { $0 + used - minimumFree } ?? capacity
        return max(0, min(capacity, byFree))
    }
}

/// 캐시를 원하는 원본 하나(우선순위 순서로 넘김).
public struct MediaCacheCandidate: Equatable, Sendable {
    public var path: String
    public var key: String
    public var size: Int64
    public var sourceMBps: Double?
    public var sourceVolumeID: String?
    public var inSSD: Bool
    public var inUSB: Bool

    public init(path: String, key: String, size: Int64, sourceMBps: Double?, sourceVolumeID: String?,
                inSSD: Bool, inUSB: Bool) {
        self.path = path
        self.key = key
        self.size = size
        self.sourceMBps = sourceMBps
        self.sourceVolumeID = sourceVolumeID
        self.inSSD = inSSD
        self.inUSB = inUSB
    }
}

/// 다음에 할 복사 한 건.
public struct MediaCacheMove: Equatable, Sendable {
    public enum Reason: String, Equatable, Sendable {
        /// 재생 위치 가까운 영상을 SSD로 올림(원본 또는 USB에서).
        case promote
        /// 나머지 영상을 원본에서 USB로 채움.
        case fill
        /// SSD에만 있는 사본을 USB에도 남김(나중에 SSD에서 내려도 다시 원본을 읽지 않게).
        case backup
    }

    public var path: String
    public var key: String
    public var from: MediaCacheOrigin
    public var to: MediaCacheTier
    public var reason: Reason

    public init(path: String, key: String, from: MediaCacheOrigin, to: MediaCacheTier, reason: Reason) {
        self.path = path
        self.key = key
        self.from = from
        self.to = to
        self.reason = reason
    }
}

/// 세 계층을 엮는 규칙입니다.
///
/// - 재생 위치에 걸치거나 곧 나올 영상(뜨거운 영상) 몇 개는 SSD에 둡니다. USB에 있으면 USB에서, 없으면 원본에서 올립니다.
/// - 나머지 영상은 원본에서 USB로 채웁니다(SSD 자리를 아끼고, 느린 원본을 한 번만 읽음).
/// - SSD에만 있는 사본은 한가할 때 USB에도 남겨, SSD에서 내릴 때 다시 원본을 읽지 않게 합니다.
/// - 원본과 같은 디스크이거나 원본보다 충분히 빠르지 않은 계층은 쓰지 않습니다.
public enum MediaTieredCachePolicy {
    /// 계층이 원본보다 이만큼은 빨라야 씁니다.
    public static let speedAdvantage: Double = 1.3
    /// SSD에 둘 뜨거운 영상 수.
    public static let defaultHotLimit = 2

    public static func tierHelps(_ tier: MediaCacheTierStatus?, for candidate: MediaCacheCandidate) -> Bool {
        guard let tier, tier.enabled else { return false }
        if let volume = tier.volumeID, volume == candidate.sourceVolumeID { return false }
        guard let tierSpeed = tier.readMBps, let sourceSpeed = candidate.sourceMBps else { return true }
        return tierSpeed >= sourceSpeed * speedAdvantage
    }

    /// SSD에 둘 영상: 우선순위 앞에서부터 최대 `hotLimit`개, SSD 자리에 다 같이 들어가는 것만.
    public static func hotSet(_ candidates: [MediaCacheCandidate], ssd: MediaCacheTierStatus?,
                              hotLimit: Int = defaultHotLimit) -> Set<String> {
        guard let ssd, ssd.enabled, hotLimit > 0 else { return [] }
        var remaining = ssd.room
        var hot: Set<String> = []
        for candidate in candidates where tierHelps(ssd, for: candidate) {
            guard hot.count < hotLimit else { break }
            guard candidate.size <= remaining else { continue }
            hot.insert(candidate.path)
            remaining -= candidate.size
        }
        return hot
    }

    /// 다음 복사 한 건. 할 일이 없으면 nil.
    /// - Parameters:
    ///   - usbFits: USB에 이 크기를 (프로젝트 밖의 오래된 사본을 지워서라도) 넣을 수 있는지.
    ///   - ssdFits: SSD에 이 크기를 뜨거운 영상을 지우지 않고 넣을 수 있는지.
    ///   - idle: 재생 중이 아님(백업 복사는 한가할 때만).
    public static func nextMove(
        candidates: [MediaCacheCandidate],
        ssd: MediaCacheTierStatus?,
        usb: MediaCacheTierStatus?,
        hotLimit: Int = defaultHotLimit,
        idle: Bool,
        usbFits: (Int64) -> Bool,
        ssdFits: (Int64) -> Bool
    ) -> MediaCacheMove? {
        let hot = hotSet(candidates, ssd: ssd, hotLimit: hotLimit)
        // 1) 뜨거운 영상을 SSD로.
        for candidate in candidates where hot.contains(candidate.path) && !candidate.inSSD {
            return MediaCacheMove(path: candidate.path, key: candidate.key,
                                  from: candidate.inUSB ? .usb : .source, to: .ssd, reason: .promote)
        }
        // 2) 나머지를 원본에서 USB로. USB를 못 쓰면 남는 SSD 자리에.
        for candidate in candidates where !candidate.inSSD && !candidate.inUSB {
            if tierHelps(usb, for: candidate), usbFits(candidate.size) {
                return MediaCacheMove(path: candidate.path, key: candidate.key, from: .source, to: .usb, reason: .fill)
            }
            if !tierHelps(usb, for: candidate), tierHelps(ssd, for: candidate), ssdFits(candidate.size) {
                return MediaCacheMove(path: candidate.path, key: candidate.key, from: .source, to: .ssd, reason: .fill)
            }
        }
        // 3) 한가할 때 SSD에만 있는 사본을 USB에도.
        if idle {
            for candidate in candidates where candidate.inSSD && !candidate.inUSB {
                if tierHelps(usb, for: candidate), usbFits(candidate.size) {
                    return MediaCacheMove(path: candidate.path, key: candidate.key, from: .ssd, to: .usb, reason: .backup)
                }
            }
        }
        return nil
    }
}

// MARK: - 1차 메모리: 곧 읽을 구간 미리 읽기

public enum MediaMemoryWarmPolicy {
    /// 원본(또는 사본) 파일의 한 구간.
    public struct Window: Equatable, Sendable {
        public var path: String
        public var offset: Int64
        public var length: Int64
        public init(path: String, offset: Int64, length: Int64) {
            self.path = path
            self.offset = offset
            self.length = length
        }
        public var end: Int64 { offset + length }
    }

    /// 타임라인에서 파일 하나가 쓰이는 구간.
    public struct Segment: Equatable, Sendable {
        public var path: String
        public var timelineStart: TimeInterval
        public var timelineEnd: TimeInterval
        public var sourceStart: TimeInterval
        public var rate: Double
        public var sourceDuration: TimeInterval
        public var fileSize: Int64
        public init(path: String, timelineStart: TimeInterval, timelineEnd: TimeInterval, sourceStart: TimeInterval,
                    rate: Double, sourceDuration: TimeInterval, fileSize: Int64) {
            self.path = path
            self.timelineStart = timelineStart
            self.timelineEnd = timelineEnd
            self.sourceStart = sourceStart
            self.rate = rate
            self.sourceDuration = sourceDuration
            self.fileSize = fileSize
        }
        var bytesPerSecond: Double { sourceDuration > 0 ? Double(fileSize) / sourceDuration : 0 }
        func byteOffset(sourceTime: TimeInterval) -> Int64 {
            Int64(max(0, min(Double(fileSize), sourceTime * bytesPerSecond)))
        }
    }

    /// 파일 머리·꼬리(색인 정보가 있는 곳)로 미리 읽을 크기.
    public static let indexBytes: Int64 = 2 * 1024 * 1024

    /// 재생 위치부터 `lookahead`초 안에 읽을 구간을 급한 순서로 고릅니다(합계는 `budget` 이하).
    /// - 지금 재생 중인 구간: 재생 위치부터 lookahead만큼.
    /// - 곧 시작할 구간(컷 지점): 첫 `headSeconds`초와 파일 색인. 컷에서 다른 파일로 넘어갈 때 멈칫하지 않게.
    public static func windows(segments: [Segment], playhead: TimeInterval, lookahead: TimeInterval = 20,
                               headSeconds: TimeInterval = 6, budget: Int64) -> [Window] {
        var ranked: [(urgency: TimeInterval, window: Window)] = []
        let horizon = playhead + lookahead
        for segment in segments where segment.fileSize > 0 && segment.timelineEnd > playhead && segment.timelineStart < horizon {
            let rate = segment.rate > 0 ? segment.rate : 1
            if segment.timelineStart <= playhead {
                let from = segment.sourceStart + (playhead - segment.timelineStart) * rate
                let to = segment.sourceStart + (min(segment.timelineEnd, horizon) - segment.timelineStart) * rate
                let a = segment.byteOffset(sourceTime: from), b = segment.byteOffset(sourceTime: to)
                if b > a { ranked.append((0, Window(path: segment.path, offset: a, length: b - a))) }
            } else {
                let urgency = segment.timelineStart - playhead
                ranked.append((urgency, Window(path: segment.path, offset: 0, length: min(indexBytes, segment.fileSize))))
                if segment.fileSize > indexBytes {
                    let tail = segment.fileSize - indexBytes
                    ranked.append((urgency, Window(path: segment.path, offset: tail, length: indexBytes)))
                }
                let span = min(headSeconds, segment.timelineEnd - segment.timelineStart) * rate
                let a = segment.byteOffset(sourceTime: segment.sourceStart)
                let b = segment.byteOffset(sourceTime: segment.sourceStart + span)
                if b > a { ranked.append((urgency, Window(path: segment.path, offset: a, length: b - a))) }
            }
        }
        ranked.sort { $0.urgency < $1.urgency }
        var result: [Window] = []
        var spent: Int64 = 0
        for item in ranked {
            let left = budget - spent
            guard left > 0 else { break }
            var window = item.window
            window.length = min(window.length, left)
            result.append(window)
            spent += window.length
        }
        return result
    }

    /// 이미 읽어 둔 구간을 빼고 새로 읽을 부분만 남깁니다(같은 파일 안에서만 비교).
    public static func subtract(_ windows: [Window], warmed: [Window]) -> [Window] {
        var result: [Window] = []
        for window in windows {
            var pieces = [window]
            for done in warmed where done.path == window.path {
                pieces = pieces.flatMap { piece -> [Window] in
                    guard done.offset < piece.end, done.end > piece.offset else { return [piece] }
                    var parts: [Window] = []
                    if done.offset > piece.offset {
                        parts.append(Window(path: piece.path, offset: piece.offset, length: done.offset - piece.offset))
                    }
                    if done.end < piece.end {
                        parts.append(Window(path: piece.path, offset: done.end, length: piece.end - done.end))
                    }
                    return parts
                }
            }
            result.append(contentsOf: pieces.filter { $0.length > 0 })
        }
        return result
    }

    /// 프로젝트에서 미리 읽기 구간 재료를 모읍니다. `fileSize`로 파일 크기를 알려 주세요(모르면 0).
    public static func segments(in project: VideoEditProject, fileSize: (String) -> Int64) -> [Segment] {
        var result: [Segment] = []
        for placement in EditTimelineEngine.clipPlacements(in: project.clips) {
            let clip = placement.clip
            result.append(Segment(path: clip.sourcePath, timelineStart: placement.timelineStart,
                                  timelineEnd: placement.timelineEnd, sourceStart: clip.sourceStart,
                                  rate: clip.playbackRate, sourceDuration: clip.sourceDuration,
                                  fileSize: fileSize(clip.sourcePath)))
        }
        for overlay in project.overlayClips where !overlay.isImage {
            result.append(Segment(path: overlay.sourcePath, timelineStart: overlay.timelineStart,
                                  timelineEnd: overlay.timelineEnd, sourceStart: overlay.sourceStart,
                                  rate: 1, sourceDuration: overlay.sourceDuration,
                                  fileSize: fileSize(overlay.sourcePath)))
        }
        return result
    }
}
