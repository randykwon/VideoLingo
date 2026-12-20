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
        return result
    }
}
