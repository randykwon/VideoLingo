import AVFoundation
import Foundation
import Observation
import os
import VideoLingoCore

/// 느린 저장장치의 영상을 3단계 캐시로 빠르게 읽습니다.
///
/// - 1차 메모리: 재생 위치부터 곧 읽을 구간과 다음 컷의 머리를 미리 읽어 메모리(시스템 파일 캐시)에 올려 둡니다.
/// - 2차 SSD: 재생 위치에 걸치거나 곧 나올 영상 몇 개를 내장 SSD에 둡니다.
/// - 3차 USB: 원본과 다른 USB·외장 디스크에 프로젝트의 나머지 영상을 담습니다.
///
/// 재생 위치가 옮겨 가면 USB의 사본을 SSD로 올리고(원본을 다시 읽지 않음), SSD가 차면 오래 안 쓴 것을 내립니다.
/// 원본은 절대 바꾸지 않으며, 원본 경로·크기·수정 시각이 같을 때만 사본을 씁니다.
@MainActor
@Observable
final class MediaReadCache {
    static let shared = MediaReadCache()

    // MARK: 계층

    /// 디스크 계층(SSD·USB) 하나.
    @MainActor
    @Observable
    final class DiskTier {
        let tier: MediaCacheTier
        var enabled: Bool { didSet { save() } }
        var capacityGB: Double { didSet { save() } }
        private(set) var folderPath: String?
        private(set) var index = MediaReadCacheIndex()
        /// 측정한 읽기 속도(MB/s).
        fileprivate(set) var readMBps: Double?
        fileprivate(set) var measuring = false
        private(set) var volumePath: String?
        private(set) var isInternalVolume = false
        /// 목록을 디스크에서 읽었는지. 읽기 전에는 담거나 저장하지 않아 기존 목록을 덮어쓰지 않습니다.
        private(set) var isLoaded = false
        @ObservationIgnored private var loadRevision = 0

        init(tier: MediaCacheTier, defaultCapacity: Double, defaultFolder: String?) {
            self.tier = tier
            let defaults = UserDefaults.standard
            enabled = defaults.object(forKey: "mediaCache.\(tier.rawValue).enabled") as? Bool ?? true
            let cap = defaults.double(forKey: "mediaCache.\(tier.rawValue).capacityGB")
            capacityGB = cap > 0 ? cap : defaultCapacity
            folderPath = defaults.string(forKey: "mediaCache.\(tier.rawValue).folder") ?? defaultFolder
            // 외장 디스크는 느리거나 접근 허가를 기다릴 수 있어, 창을 띄운 뒤 loadInBackground로 읽습니다.
            if tier == .ssd { load() } else { isLoaded = folderPath == nil }
        }

        private func save() {
            let defaults = UserDefaults.standard
            defaults.set(enabled, forKey: "mediaCache.\(tier.rawValue).enabled")
            defaults.set(capacityGB, forKey: "mediaCache.\(tier.rawValue).capacityGB")
            defaults.set(folderPath, forKey: "mediaCache.\(tier.rawValue).folder")
        }

        var folderURL: URL? { folderPath.map { URL(fileURLWithPath: $0, isDirectory: true) } }
        private var speedKey: String { "mediaCache.\(tier.rawValue).speed" }
        /// 같은 폴더를 일주일 안에 잰 속도.
        var rememberedSpeed: Double? {
            guard let saved = UserDefaults.standard.dictionary(forKey: speedKey), let folderPath,
                  saved["folder"] as? String == URL(fileURLWithPath: folderPath, isDirectory: true).path,
                  let date = saved["date"] as? Date, (0..<7 * 86_400).contains(Date.now.timeIntervalSince(date)) else { return nil }
            return saved["mbps"] as? Double
        }
        func rememberSpeed(_ mbps: Double?, folder: String) {
            guard let mbps else { return }
            UserDefaults.standard.set(["folder": folder, "date": Date.now, "mbps": mbps] as [String: Any], forKey: speedKey)
        }
        var isReady: Bool { enabled && isLoaded && folderURL != nil }
        var capacityBytes: Int64 { Int64(capacityGB * 1_073_741_824) }
        var usedBytes: Int64 { index.totalBytes }
        var freeBytes: Int64? {
            (try? folderURL?.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
                .volumeAvailableCapacity.map(Int64.init)
        }
        var sortedEntries: [MediaReadCacheEntry] { index.entries.values.sorted { $0.lastUsed > $1.lastUsed } }

        func fileURL(_ entry: MediaReadCacheEntry) -> URL? { folderURL?.appendingPathComponent(entry.fileName) }

        func status() -> MediaCacheTierStatus {
            MediaCacheTierStatus(tier: tier, enabled: isReady, capacity: capacityBytes, used: usedBytes,
                                 free: freeBytes, readMBps: readMBps, volumeID: volumePath)
        }

        func setFolder(_ path: String?) {
            folderPath = path
            readMBps = nil
            save()
            load()
        }

        private struct Contents: Sendable {
            var index = MediaReadCacheIndex()
            var volumePath: String?
            var isInternalVolume = false
        }

        func load() { apply(folderURL.map(Self.read)) }

        /// 메인 스레드를 막지 않고 읽습니다. 그 사이 폴더가 바뀌었으면 false.
        func loadInBackground() async -> Bool {
            guard let folder = folderURL else { return false }
            let revision = loadRevision
            let contents = await Task.detached(priority: .userInitiated) { Self.read(folder) }.value
            guard revision == loadRevision else { return false }
            apply(contents)
            return true
        }

        private func apply(_ contents: Contents?) {
            loadRevision += 1
            index = contents?.index ?? MediaReadCacheIndex()
            volumePath = contents?.volumePath
            isInternalVolume = contents?.isInternalVolume ?? false
            isLoaded = true
        }

        nonisolated private static func read(_ folder: URL) -> Contents {
            var contents = Contents()
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let values = try? folder.resourceValues(forKeys: [.volumeURLKey, .volumeIsInternalKey])
            contents.volumePath = values?.volume?.standardizedFileURL.path
            contents.isInternalVolume = values?.volumeIsInternal ?? false
            if let data = try? Data(contentsOf: folder.appendingPathComponent("index.json")),
               let loaded = try? JSONDecoder().decode(MediaReadCacheIndex.self, from: data) {
                contents.index = loaded
            }
            // 파일이 사라졌거나 크기가 맞지 않는 항목은 버립니다.
            for entry in contents.index.entries.values {
                let size = (try? fm.attributesOfItem(atPath: folder.appendingPathComponent(entry.fileName).path)[.size] as? Int64) ?? -1
                if size != entry.sourceSize { contents.index.entries[entry.key] = nil }
            }
            // 끊긴 복사의 조각 파일을 치웁니다(우리가 만든 이름만).
            if let names = try? fm.contentsOfDirectory(atPath: folder.path) {
                for name in names where name.hasSuffix(".part") && (name.hasPrefix(".speedtest-") || name.count >= 21) {
                    try? fm.removeItem(at: folder.appendingPathComponent(name))
                }
            }
            write(contents.index, to: folder)
            return contents
        }

        nonisolated private static func write(_ index: MediaReadCacheIndex, to folder: URL) {
            guard let data = try? JSONEncoder().encode(index) else { return }
            try? data.write(to: folder.appendingPathComponent("index.json"), options: .atomic)
        }

        func persist() {
            guard isLoaded, let folder = folderURL else { return }
            Self.write(index, to: folder)
        }

        func insert(_ entry: MediaReadCacheEntry) {
            index.entries[entry.key] = entry
            persist()
        }

        @discardableResult
        func remove(_ key: String) -> MediaReadCacheEntry? {
            guard let entry = index.entries[key] else { return nil }
            if let url = fileURL(entry) { try? FileManager.default.removeItem(at: url) }
            index.entries[key] = nil
            persist()
            return entry
        }

        func touch(path: String) {
            for key in index.entries.values.filter({ $0.sourcePath == path }).map(\.key) {
                index.entries[key]?.lastUsed = .now
            }
        }

        func removeStale(path: String, currentKey: String) {
            for key in index.staleKeys(path: path, currentKey: currentKey) { remove(key) }
        }
    }

    // MARK: 설정

    private static let modeKey = "mediaCache.mode"
    private static let thresholdKey = "mediaCache.thresholdMBps"
    private static let memoryEnabledKey = "mediaCache.memory.enabled"
    private static let memoryBudgetKey = "mediaCache.memory.budgetMB"
    private static let hotLimitKey = "mediaCache.ssd.hotLimit"

    var mode: MediaReadCacheMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
            probes.removeAll()
            if mode == .off { cancelCurrent() } else { resume() }
        }
    }
    var thresholdMBps: Double {
        didSet {
            UserDefaults.standard.set(thresholdMBps, forKey: Self.thresholdKey)
            probes.removeAll()
        }
    }
    var memoryEnabled: Bool {
        didSet {
            UserDefaults.standard.set(memoryEnabled, forKey: Self.memoryEnabledKey)
            if !memoryEnabled { warmed.removeAll(); warmedBytes = 0 }
        }
    }
    var memoryBudgetMB: Double {
        didSet { UserDefaults.standard.set(memoryBudgetMB, forKey: Self.memoryBudgetKey) }
    }
    /// SSD에 둘 ‘지금 쓰는 영상’ 수.
    var hotLimit: Int {
        didSet { UserDefaults.standard.set(hotLimit, forKey: Self.hotLimitKey); kick() }
    }

    let ssd: DiskTier
    let usb: DiskTier

    // MARK: 상태

    /// 원본별 판정.
    private(set) var probes: [String: Probe] = [:]
    private(set) var current: Job?
    private(set) var lastMessage = ""
    private(set) var isPaused = false
    /// 1차 메모리에 미리 읽어 둔 양(추정).
    private(set) var warmedBytes: Int64 = 0
    private(set) var lastWarmNote = ""
    /// 지금 SSD에 두려는 원본(재생 위치 기준).
    private(set) var hotPaths: Set<String> = []

    struct Probe: Equatable, Sendable {
        var storage: MediaStorageClass
        var mbps: Double?
        var wantsCache: Bool
        var size: Int64
        var modified: Date
        var key: String
        var volumePath: String?
    }

    struct Job: Equatable {
        var move: MediaCacheMove
        var name: String
        var copied: Int64
        var total: Int64
        var mbps: Double
        var fraction: Double { total > 0 ? Double(copied) / Double(total) : 0 }
        var routeText: String { "\(move.from.title) → \(move.to == .ssd ? "SSD" : "USB")" }
    }

    private weak var editor: VideoEditorModel?
    private var worker: Task<Void, Never>?
    private var planner: Task<Void, Never>?
    private var warmer: Task<Void, Never>?
    private var probing: Set<String> = []
    private var pendingSwap: Set<String> = []
    private var swapWatcher: Task<Void, Never>?
    private var abortCurrent = false
    private var warmed: [MediaMemoryWarmPolicy.Window] = []
    private var warming = false

    private init() {
        let defaults = UserDefaults.standard
        mode = defaults.string(forKey: Self.modeKey).flatMap(MediaReadCacheMode.init(rawValue:)) ?? .automatic
        let threshold = defaults.double(forKey: Self.thresholdKey)
        thresholdMBps = threshold > 0 ? threshold : MediaReadCachePolicy.defaultSlowThresholdMBps
        memoryEnabled = defaults.object(forKey: Self.memoryEnabledKey) as? Bool ?? true
        let budget = defaults.double(forKey: Self.memoryBudgetKey)
        let physicalMB = Double(ProcessInfo.processInfo.physicalMemory) / 1_048_576
        memoryBudgetMB = budget > 0 ? budget : min(2048, max(256, (physicalMB / 16).rounded()))
        let hot = defaults.integer(forKey: Self.hotLimitKey)
        hotLimit = hot > 0 ? hot : MediaTieredCachePolicy.defaultHotLimit

        // 예전(1단계) 설정에서 옮겨 옵니다: 내장 디스크가 아닌 사용자 폴더는 3차 USB로.
        if defaults.string(forKey: "mediaCache.usb.folder") == nil,
           let legacy = defaults.string(forKey: "mediaCache.folder") {
            let isInternal = (try? URL(fileURLWithPath: legacy).resourceValues(forKeys: [.volumeIsInternalKey]))?.volumeIsInternal ?? false
            defaults.set(legacy, forKey: isInternal ? "mediaCache.ssd.folder" : "mediaCache.usb.folder")
            let legacyCap = defaults.double(forKey: "mediaCache.capacityGB")
            if !isInternal, legacyCap > 0 { defaults.set(legacyCap, forKey: "mediaCache.usb.capacityGB") }
            defaults.removeObject(forKey: "mediaCache.folder")
        }
        ssd = DiskTier(tier: .ssd, defaultCapacity: 40, defaultFolder: Self.defaultSSDFolder().path)
        usb = DiskTier(tier: .usb, defaultCapacity: 200, defaultFolder: nil)
        publishLookup()
        if usb.folderURL != nil {
            Task { [weak self] in
                guard let self, await usb.loadInBackground() else { return }
                // 목록을 읽는 사이 원본을 이미 살펴봤으면 낡은 사본을 지금 버립니다.
                for (path, probe) in probes { usb.removeStale(path: path, currentKey: probe.key) }
                publishLookup()
                // 켤 때마다 재면 열고 있는 영상과 드라이브를 나눠 쓰게 되어, 최근에 잰 값이 있으면 그대로 씁니다.
                usb.readMBps = usb.rememberedSpeed
                if usb.readMBps == nil { measureTierSpeed(usb) }
                // 원본으로 먼저 연 미리보기는 USB 사본으로 바꿔 끼웁니다.
                let faster = Self.lookup.withLock { map in Set(map.filter { $0.value.ssd == nil }.keys) }
                if editor != nil { requestSwap(for: faster) }
                kick()
            }
        }
    }

    static func defaultSSDFolder() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "VAutoLang", isDirectory: true)
            .appendingPathComponent("MediaReadCache", isDirectory: true)
    }

    func tier(_ tier: MediaCacheTier) -> DiskTier? {
        switch tier {
        case .ssd: ssd
        case .usb: usb
        case .memory: nil
        }
    }

    // MARK: 다른 스레드에서 쓰는 조회

    private struct Location: Sendable {
        var ssd: String?
        var usb: String?
    }

    nonisolated private static let lookup = OSAllocatedUnfairLock(initialState: [String: Location]())
    nonisolated private static let slowSources = OSAllocatedUnfairLock(initialState: Set<String>())

    /// 원본 대신 읽을 가장 빠른 사본(SSD → USB → 원본).
    nonisolated static func resolvedURL(for url: URL) -> URL {
        let path = url.standardizedFileURL.path
        guard let location = lookup.withLock({ $0[path] }) else { return url }
        for candidate in [location.ssd, location.usb].compactMap({ $0 })
        where FileManager.default.fileExists(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        return url
    }

    /// 느린 원본인데 SSD 사본이 아직 없는지(메모리 전방 버퍼를 늘릴지 판단).
    nonisolated static func isSlowUncached(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        guard slowSources.withLock({ $0.contains(path) }) else { return false }
        return lookup.withLock { $0[path]?.ssd } == nil
    }

    nonisolated static func tuneForSlowSource(_ item: AVPlayerItem?, sources: [URL]) {
        guard let item, sources.contains(where: isSlowUncached) else { return }
        item.preferredForwardBufferDuration = MediaReadCachePolicy.slowSourceForwardBuffer
    }

    private func publishLookup() {
        var map: [String: Location] = [:]
        for entry in ssd.index.entries.values {
            map[entry.sourcePath, default: Location()].ssd = ssd.fileURL(entry)?.path
        }
        for entry in usb.index.entries.values {
            map[entry.sourcePath, default: Location()].usb = usb.fileURL(entry)?.path
        }
        let snapshot = map
        Self.lookup.withLock { $0 = snapshot }
    }

    /// 지금 이 원본을 어디서 읽는지.
    func servingTier(for path: String) -> MediaCacheOrigin {
        let location = Self.lookup.withLock { $0[path] }
        if location?.ssd != nil { return .ssd }
        if location?.usb != nil { return .usb }
        return .source
    }

    // MARK: 준비

    /// 프로젝트의 원본을 살펴 캐시 계획을 세우고, 재생 위치를 따라가는 감시를 켭니다.
    func prepare(project: VideoEditProject, playhead: TimeInterval, editor: VideoEditorModel) {
        self.editor = editor
        #if DEBUG
        PlaybackSmoothnessProbe.shared.attach(editor)
        #endif
        startPlannerIfNeeded()
        startWarmerIfNeeded()
        guard mode != .off else { return }
        for path in orderedPaths(project: project, playhead: playhead) {
            ssd.touch(path: path)
            usb.touch(path: path)
            guard probes[path] == nil, !probing.contains(path) else { continue }
            probing.insert(path)
            let mode = self.mode, threshold = thresholdMBps
            Task.detached(priority: .utility) {
                let probe = Self.probe(path: path, mode: mode, threshold: threshold)
                await MainActor.run {
                    let cache = MediaReadCache.shared
                    cache.probing.remove(path)
                    guard let probe else { return }
                    cache.probes[path] = probe
                    if probe.wantsCache || probe.storage == .network || (probe.mbps ?? .infinity) < threshold {
                        _ = Self.slowSources.withLock { $0.insert(path) }
                    }
                    cache.ssd.removeStale(path: path, currentKey: probe.key)
                    cache.usb.removeStale(path: path, currentKey: probe.key)
                    cache.publishLookup()
                    cache.kick()
                }
            }
        }
        kick()
    }

    private func orderedPaths(project: VideoEditProject, playhead: TimeInterval) -> [String] {
        MediaReadCachePriority.order(MediaReadCachePriority.uses(in: project), playhead: playhead)
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    }

    /// 지금 재생 위치 기준으로 캐시할 원본 목록(우선순위 순서).
    private func candidates() -> [MediaCacheCandidate] {
        guard let editor, mode != .off else { return [] }
        return orderedPaths(project: editor.project, playhead: editor.currentTime).compactMap { path in
            guard let probe = probes[path], probe.wantsCache else { return nil }
            return MediaCacheCandidate(
                path: path, key: probe.key, size: probe.size, sourceMBps: probe.mbps, sourceVolumeID: probe.volumePath,
                inSSD: ssd.index.entries[probe.key] != nil, inUSB: usb.index.entries[probe.key] != nil
            )
        }
    }

    private func nextMove() -> MediaCacheMove? {
        let list = candidates()
        let ssdStatus = ssd.status(), usbStatus = usb.status()
        hotPaths = MediaTieredCachePolicy.hotSet(list, ssd: ssdStatus, hotLimit: hotLimit)
        let projectKeys = Set(list.map(\.key))
        let idle = !AppModel.isAnyVideoPlaying
        let ssdTier = ssd, usbTier = usb
        return MediaTieredCachePolicy.nextMove(
            candidates: list, ssd: ssdStatus, usb: usbStatus, hotLimit: hotLimit, idle: idle,
            usbFits: { size in
                usbTier.index.evictionPlan(incoming: size, capacity: usbTier.capacityBytes, freeBytes: usbStatus.free,
                                           protecting: projectKeys) != nil
            },
            ssdFits: { size in
                ssdTier.index.evictionPlan(incoming: size, capacity: ssdTier.capacityBytes, freeBytes: ssdStatus.free,
                                           protecting: projectKeys) != nil
            }
        )
    }

    /// 할 일이 있으면 복사를 시작합니다.
    func kick() {
        guard worker == nil, !isPaused, mode != .off, editor != nil else { return }
        worker = Task { [weak self] in
            while let self, !Task.isCancelled, !self.isPaused, let move = self.nextMove() {
                let done = await self.perform(move)
                if self.abortCurrent {
                    self.abortCurrent = false
                    continue
                }
                if !done { break }
            }
            self?.worker = nil
            self?.current = nil
        }
    }

    /// 재생 위치가 옮겨 가면 SSD에 둘 영상이 바뀌므로 몇 초마다 계획을 다시 봅니다.
    private func startPlannerIfNeeded() {
        guard planner == nil else { return }
        planner = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self else { return }
                guard self.editor != nil, self.mode != .off, !self.isPaused else { continue }
                if let job = self.current, job.move.reason != .promote, !self.abortCurrent {
                    // 더 급한 SSD 올리기가 생겼으면 덜 중요한 복사를 양보시킵니다.
                    let list = self.candidates()
                    let hot = MediaTieredCachePolicy.hotSet(list, ssd: self.ssd.status(), hotLimit: self.hotLimit)
                    let urgent = list.contains { hot.contains($0.path) && !$0.inSSD }
                    if urgent && (job.move.reason == .backup || job.fraction < 0.25) {
                        self.abortCurrent = true
                        self.lastMessage = "재생 위치가 바뀌어 그 영상부터 SSD에 올립니다."
                    }
                }
                self.kick()
            }
        }
    }

    func pause() {
        isPaused = true
        cancelCurrent()
        lastMessage = "복사를 멈췄습니다. ‘다시 시작’을 누르기 전까지 새로 복사하지 않습니다."
    }

    func resume() {
        isPaused = false
        lastMessage = ""
        if let editor { prepare(project: editor.project, playhead: editor.currentTime, editor: editor) }
    }

    func cancelCurrent() {
        worker?.cancel()
        worker = nil
        current = nil
    }

    func setFolder(_ url: URL?, for tier: DiskTier) {
        cancelCurrent()
        tier.setFolder(url?.standardizedFileURL.path ?? (tier.tier == .ssd ? Self.defaultSSDFolder().path : nil))
        publishLookup()
        measureTierSpeed(tier)
        lastMessage = "\(tier.tier.title) 위치: \(tier.folderPath ?? "없음")"
        kick()
    }

    func clear(_ tier: DiskTier) {
        cancelCurrent()
        let paths = Set(tier.index.entries.values.map(\.sourcePath))
        for key in Array(tier.index.entries.keys) { tier.remove(key) }
        publishLookup()
        lastMessage = "\(tier.tier.title) 캐시를 비웠습니다. 원본 파일은 그대로입니다."
        requestSwap(for: paths)
    }

    func remove(_ key: String, from tier: DiskTier) {
        guard let entry = tier.remove(key) else { return }
        publishLookup()
        requestSwap(for: [entry.sourcePath])
    }

    // MARK: 복사

    /// 복사 한 건을 합니다. 진행할 수 없으면 false.
    private func perform(_ move: MediaCacheMove) async -> Bool {
        guard let target = tier(move.to), let folder = target.folderURL, let probe = probes[move.path] else { return false }
        let name = URL(fileURLWithPath: move.path).lastPathComponent

        // 읽어 올 곳.
        let sourceFile: String
        switch move.from {
        case .source: sourceFile = move.path
        case .ssd, .usb:
            guard let origin = tier(move.from == .ssd ? .ssd : .usb),
                  let entry = origin.index.entries[move.key], let url = origin.fileURL(entry) else { return false }
            sourceFile = url.path
        }

        // 자리 만들기. SSD에서 내리는 사본이 USB에 없으면 먼저 USB에 남깁니다.
        let list = candidates()
        let projectKeys = Set(list.map(\.key))
        let hotKeys = Set(list.filter { hotPaths.contains($0.path) }.map(\.key))
        let protecting = move.to == .ssd && move.reason == .promote ? hotKeys : projectKeys
        guard let victims = target.index.evictionPlan(incoming: probe.size, capacity: target.capacityBytes,
                                                      freeBytes: target.freeBytes, protecting: protecting) else {
            lastMessage = "\(target.tier.title)에 자리가 모자라 건너뜁니다: \(name)"
            return false
        }
        var swapped: Set<String> = []
        for victim in victims {
            guard let entry = target.index.entries[victim] else { continue }
            if target.tier == .ssd, usb.index.entries[victim] == nil, usb.isReady,
               let from = ssd.fileURL(entry), let usbFolder = usb.folderURL,
               usb.index.evictionPlan(incoming: entry.sourceSize, capacity: usb.capacityBytes,
                                      freeBytes: usb.freeBytes, protecting: projectKeys) == [] {
                let victimName = URL(fileURLWithPath: entry.sourcePath).lastPathComponent
                lastMessage = "SSD에서 내리는 사본을 USB에 남기는 중: \(victimName)"
                let backup = MediaCacheMove(path: entry.sourcePath, key: entry.key, from: .ssd, to: .usb, reason: .backup)
                if await copyTracked(from: from.path, to: usbFolder.appendingPathComponent(entry.fileName),
                                     total: entry.sourceSize,
                                     job: Job(move: backup, name: victimName, copied: 0, total: entry.sourceSize, mbps: 0)) {
                    var demoted = entry
                    demoted.lastUsed = .now
                    usb.insert(demoted)
                }
            }
            target.remove(victim)
            swapped.insert(entry.sourcePath)
        }
        publishLookup()

        let ext = URL(fileURLWithPath: move.path).pathExtension
        let fileName = ext.isEmpty ? move.key : "\(move.key).\(ext)"
        let job = Job(move: move, name: name, copied: 0, total: probe.size, mbps: 0)
        lastMessage = "\(job.routeText) 복사 중: \(name)"
        guard await copyTracked(from: sourceFile, to: folder.appendingPathComponent(fileName), total: probe.size, job: job) else {
            if !Task.isCancelled && !abortCurrent { lastMessage = "복사하지 못했습니다: \(name)" }
            requestSwap(for: swapped)
            return false
        }
        target.insert(MediaReadCacheEntry(
            key: move.key, sourcePath: move.path, sourceSize: probe.size, sourceModified: probe.modified,
            fileName: fileName, lastUsed: .now, storage: probe.storage, measuredMBps: probe.mbps
        ))
        publishLookup()
        if target.readMBps == nil { measureTierSpeed(target) }
        switch move.reason {
        case .promote: lastMessage = "SSD에 올림: \(name) — 이제 SSD 사본으로 읽습니다."
        case .fill: lastMessage = "\(target.tier.title)에 담음: \(name)"
        case .backup: lastMessage = "USB에도 남김: \(name)"
        }
        if move.reason != .backup {
            editor?.statusMessage = lastMessage
            swapped.insert(move.path)
        }
        requestSwap(for: swapped)
        return true
    }

    /// 진행률을 보여 주며 복사합니다. 실패하면 조각 파일을 지웁니다.
    private func copyTracked(from source: String, to dest: URL, total: Int64, job: Job) async -> Bool {
        let fm = FileManager.default
        let partial = dest.appendingPathExtension("part")
        current = job
        let started = Date()
        // 원본·USB를 읽는 복사는 재생 중에 쉬엄쉬엄(같은 디스크를 재생이 읽을 수 있음).
        let throttle = job.move.from != .ssd || job.move.to == .usb
        let ok = await Self.copyFile(from: source, to: partial.path, total: total) { [weak self] copied in
            guard let self else { return .abort }
            if self.abortCurrent { return .abort }
            let elapsed = max(0.001, Date().timeIntervalSince(started))
            self.current?.copied = copied
            self.current?.mbps = Double(copied) / 1_048_576 / elapsed
            return throttle && AppModel.isAnyVideoPlaying ? .throttle : .go
        }
        current = nil
        guard ok, !Task.isCancelled,
              (try? fm.attributesOfItem(atPath: partial.path)[.size] as? Int64) == total else {
            try? fm.removeItem(at: partial)
            return false
        }
        try? fm.removeItem(at: dest)
        do { try fm.moveItem(at: partial, to: dest) } catch {
            try? fm.removeItem(at: partial)
            return false
        }
        return true
    }

    enum CopyControl: Sendable { case go, throttle, abort }

    /// 8MB씩 복사합니다. 읽기는 파일 캐시를 더럽히지 않고(F_NOCACHE), 재생 중엔 조각 사이에 쉬어 재생에 길을 내줍니다.
    nonisolated private static func copyFile(
        from source: String, to dest: String, total: Int64,
        progress: @escaping @MainActor (Int64) -> CopyControl
    ) async -> Bool {
        let input = open(source, O_RDONLY)
        guard input >= 0 else { return false }
        defer { close(input) }
        _ = fcntl(input, F_NOCACHE, 1)
        FileManager.default.createFile(atPath: dest, contents: nil)
        let output = open(dest, O_WRONLY | O_TRUNC)
        guard output >= 0 else { return false }
        defer { close(output) }
        _ = fcntl(output, F_NOCACHE, 1)

        let chunk = 8 * 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        var copied: Int64 = 0
        var lastReport = Date.distantPast
        var control = CopyControl.go
        while copied < total {
            if Task.isCancelled || control == .abort { return false }
            let n = read(input, buffer, chunk)
            if n < 0 { return false }
            if n == 0 { break }
            var written = 0
            while written < n {
                let w = write(output, buffer + written, n - written)
                if w <= 0 { return false }
                written += w
            }
            copied += Int64(n)
            if Date().timeIntervalSince(lastReport) > 0.4 {
                lastReport = Date()
                control = await progress(copied)
            }
            if control == .throttle { try? await Task.sleep(for: .milliseconds(120)) } else { await Task.yield() }
        }
        _ = await progress(copied)
        return copied == total
    }

    // MARK: 1차 메모리: 미리 읽기

    private func startWarmerIfNeeded() {
        guard warmer == nil else { return }
        warmer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                self.warmTick()
            }
        }
    }

    /// 곧 읽을 구간을 골라, 실제로 읽게 될 파일(USB 사본이나 원본)에서 미리 읽어 메모리에 올립니다.
    /// SSD 사본은 이미 빠르므로 건너뜁니다.
    private func warmTick() {
        guard memoryEnabled, mode != .off, !warming, let editor else { return }
        // 감상·번역 모드에서 영상을 보는 중에는 편집할 때 쓸 구간을 읽느라 디스크를 붙잡지 않습니다.
        guard editor.isPlaying || !AppModel.isAnyVideoPlaying else { return }
        let budget = Int64(memoryBudgetMB * 1_048_576)
        let sizes = probes.mapValues(\.size)
        let segments = MediaMemoryWarmPolicy.segments(in: editor.project) { path in
            sizes[URL(fileURLWithPath: path).standardizedFileURL.path] ?? 0
        }.map { segment -> MediaMemoryWarmPolicy.Segment in
            var copy = segment
            copy.path = URL(fileURLWithPath: segment.path).standardizedFileURL.path
            return copy
        }.filter { probes[$0.path]?.wantsCache == true && servingTier(for: $0.path) != .ssd }
        guard !segments.isEmpty else { return }
        // 재생 중이면 앞 20초, 멈춰 있으면 재생을 시작할 곳 앞 8초만.
        let lookahead: TimeInterval = editor.isPlaying ? 20 : 8
        let wanted = MediaMemoryWarmPolicy.windows(segments: segments, playhead: editor.currentTime,
                                                   lookahead: lookahead, budget: budget)
        // 사본으로 바꿔 읽는 파일이면 그 경로로.
        let resolved = wanted.map { window -> MediaMemoryWarmPolicy.Window in
            var copy = window
            copy.path = Self.resolvedURL(for: URL(fileURLWithPath: window.path)).path
            return copy
        }
        let todo = MediaMemoryWarmPolicy.subtract(resolved, warmed: warmed)
        guard todo.reduce(0, { $0 + $1.length }) >= 256 * 1024 else { return }
        warming = true
        Task.detached(priority: .userInitiated) {
            let started = Date()
            let read = Self.warm(todo)
            await MainActor.run {
                let cache = MediaReadCache.shared
                cache.warming = false
                cache.warmed.append(contentsOf: todo)
                // 예산을 넘으면 오래된 기록부터 버립니다(시스템도 그만큼 비운다고 봄).
                var total = cache.warmed.reduce(Int64(0)) { $0 + $1.length }
                while total > budget, !cache.warmed.isEmpty {
                    total -= cache.warmed.removeFirst().length
                }
                cache.warmedBytes = total
                let seconds = max(0.001, Date().timeIntervalSince(started))
                cache.lastWarmNote = "방금 \(ByteCountFormatter.string(fromByteCount: read, countStyle: .file)) 미리 읽음 · \(Int(Double(read) / 1_048_576 / seconds)) MB/s"
            }
        }
    }

    /// 구간을 읽어 시스템 파일 캐시(메모리)에 올립니다. 먼저 미리 읽기 힌트를 주고 1MB씩 읽습니다.
    nonisolated private static func warm(_ windows: [MediaMemoryWarmPolicy.Window]) -> Int64 {
        let chunk = 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        var total: Int64 = 0
        for window in windows {
            let fd = open(window.path, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var advice = radvisory(ra_offset: off_t(window.offset), ra_count: Int32(clamping: window.length))
            _ = fcntl(fd, F_RDADVISE, &advice)
            var offset = window.offset
            while offset < window.end {
                let n = pread(fd, buffer, min(chunk, Int(window.end - offset)), off_t(offset))
                if n <= 0 { break }
                offset += Int64(n)
                total += Int64(n)
            }
        }
        return total
    }

    // MARK: 속도·저장장치 판정

    nonisolated static func probe(path: String, mode: MediaReadCacheMode, threshold: Double) -> Probe? {
        let url = URL(fileURLWithPath: path)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int64, size > 0,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        let values = try? url.resourceValues(forKeys: [
            .volumeIsLocalKey, .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeURLKey,
        ])
        let storage = MediaStorageClass.classify(
            isLocal: values?.volumeIsLocal, isInternal: values?.volumeIsInternal,
            isRemovable: values?.volumeIsRemovable, isEjectable: values?.volumeIsEjectable
        )
        let mbps = storage == .internalDisk ? nil : measureReadSpeed(path: path)
        let wants = MediaReadCachePolicy.shouldCache(storage: storage, measuredMBps: mbps, mode: mode, thresholdMBps: threshold)
        return Probe(storage: storage, mbps: mbps, wantsCache: wants, size: size, modified: modified,
                     key: MediaReadCachePolicy.cacheKey(path: path, size: size, modified: modified),
                     volumePath: values?.volume?.standardizedFileURL.path)
    }

    nonisolated static func measureReadSpeed(path: String, sampleBytes: Int = 16 * 1024 * 1024) -> Double? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
        guard size > Int64(sampleBytes) else { return nil }
        // 앞부분은 이미 읽혀 있을 수 있어 가운데쯤을 잽니다.
        let offset = (size / 3) & ~Int64(4095)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: sampleBytes, alignment: 16)
        defer { buffer.deallocate() }
        let start = DispatchTime.now().uptimeNanoseconds
        var total = 0
        while total < sampleBytes {
            let n = pread(fd, buffer + total, sampleBytes - total, off_t(offset) + off_t(total))
            if n <= 0 { break }
            total += n
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        guard total > 0, seconds > 0 else { return nil }
        return Double(total) / 1_048_576 / seconds
    }

    /// 캐시 디스크의 읽기 속도를 잽니다. 담긴 사본이 있으면 그것을, 없으면 64MB 시험 파일을 써서 읽습니다.
    func measureTierSpeed(_ tier: DiskTier) {
        guard let folder = tier.folderURL, !tier.measuring else { return }
        tier.measuring = true
        let existing = tier.index.entries.values.first { $0.sourceSize > 64 * 1_048_576 }.flatMap { tier.fileURL($0)?.path }
        Task.detached(priority: .utility) {
            let measured = Self.measureFolder(folder, existing: existing)
            await MainActor.run {
                tier.readMBps = measured
                tier.rememberSpeed(measured, folder: folder.path)
                tier.measuring = false
                MediaReadCache.shared.kick()
            }
        }
    }

    nonisolated private static func measureFolder(_ folder: URL, existing: String?) -> Double? {
        if let existing { return measureReadSpeed(path: existing, sampleBytes: 32 * 1024 * 1024) }
        let probe = folder.appendingPathComponent(".speedtest-\(UUID().uuidString).part")
        defer { try? FileManager.default.removeItem(at: probe) }
        let size = 64 * 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        memset(buffer, 0x5A, size)
        FileManager.default.createFile(atPath: probe.path, contents: nil)
        let fd = open(probe.path, O_WRONLY | O_TRUNC)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_NOCACHE, 1)
        _ = write(fd, buffer, size)
        _ = fsync(fd)
        close(fd)
        return measureReadSpeed(path: probe.path, sampleBytes: 32 * 1024 * 1024)
    }

    // MARK: 사본으로 바꿔 끼우기

    /// 더 빠른 사본이 생기거나 사본이 지워지면, 멈춰 있을 때 미리보기를 다시 엮습니다.
    private func requestSwap(for paths: Set<String>) {
        guard !paths.isEmpty else { return }
        pendingSwap.formUnion(paths)
        guard swapWatcher == nil else { return }
        swapWatcher = Task { [weak self] in
            while let self, !Task.isCancelled {
                guard let editor = self.editor else { break }
                if !editor.isPlaying && !editor.isBuildingPreview {
                    let paths = self.pendingSwap
                    self.pendingSwap.removeAll()
                    editor.adoptMediaReadCache(for: paths)
                    break
                }
                try? await Task.sleep(for: .seconds(1))
            }
            self?.swapWatcher = nil
        }
    }
}

extension VideoEditorModel {
    /// 읽기 캐시가 바뀐 원본을 쓰는 미리보기를 지금 위치에서 다시 엮습니다.
    func adoptMediaReadCache(for paths: Set<String>) {
        let standardized = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        func uses(_ path: String) -> Bool { standardized.contains(URL(fileURLWithPath: path).standardizedFileURL.path) }
        for overlay in project.overlayClips where uses(overlay.sourcePath) {
            overlayPlayers[overlay.id]?.pause()
            overlayPlayers[overlay.id] = nil
        }
        // 멀티캠 앵글 플레이어도 비우면 다음 동기화 때 사본으로 다시 만들어집니다.
        let anglesChanged = project.multicamSession?.angles.contains { uses($0.sourcePath) } ?? false
        if anglesChanged {
            for player in multicamPlayers { player.pause() }
            multicamPlayers = []
        }
        if project.clips.contains(where: { uses($0.sourcePath) }) {
            activeMPVLoadedPath = nil
            rebuildPreviewComposition(resumeAt: currentTime, autoPlay: false)
        } else if anglesChanged || project.overlayClips.contains(where: { uses($0.sourcePath) }) {
            syncSecondaryPlayers(playing: isPlaying, at: currentTime, forceSeek: true)
        }
    }
}

#if DEBUG
/// 개발용: 재생 중 타임라인이 제때 흐르는지 50ms마다 재서, 멈추면 요약을 남깁니다.
/// 결과는 ~/Library/Caches/<번들>/playback-probe.log 에 한 줄씩 쌓입니다.
@MainActor
final class PlaybackSmoothnessProbe {
    static let shared = PlaybackSmoothnessProbe()
    private weak var editor: VideoEditorModel?
    private var task: Task<Void, Never>?
    private var wasPlaying = false
    private var startWall = Date()
    private var startTime: TimeInterval = 0
    private var lastWall = Date()
    private var lastTime: TimeInterval = 0
    private var stuckSince: Date?
    private var stalls: [(at: TimeInterval, seconds: Double)] = []
    private var samples = 0
    private var mainLate: [Double] = []
    private func playheadNow(_ e: VideoEditorModel) -> TimeInterval {
        if e.isUsingMPVEngine { return e.currentTime }
        let t = e.player.currentTime().seconds
        return t.isFinite ? t : e.currentTime
    }
    private var startItemStats: [ObjectIdentifier: (dropped: Int, stalls: Int)] = [:]

    func attach(_ editor: VideoEditorModel) {
        self.editor = editor
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func players(_ e: VideoEditorModel) -> [AVPlayer] {
        [e.player] + Array(e.overlayPlayers.values) + e.multicamPlayers
    }

    private static func stats(_ p: AVPlayer) -> (dropped: Int, stalls: Int) {
        guard let events = p.currentItem?.accessLog()?.events else { return (0, 0) }
        return (events.reduce(0) { $0 + max(0, $1.numberOfDroppedVideoFrames) },
                events.reduce(0) { $0 + max(0, $1.numberOfStalls) })
    }

    private func tick() {
        guard let e = editor else { return }
        let now = Date()
        if e.isPlaying && !wasPlaying {
            wasPlaying = true
            startWall = now; lastWall = now
            startTime = playheadNow(e); lastTime = startTime
            stuckSince = nil; stalls = []; samples = 0; mainLate = []
            startItemStats = Dictionary(uniqueKeysWithValues: players(e).map { (ObjectIdentifier($0), Self.stats($0)) })
            return
        }
        if !e.isPlaying && wasPlaying {
            wasPlaying = false
            finish(e, now: now)
            return
        }
        guard e.isPlaying else { return }
        samples += 1
        let current = playheadNow(e)
        let advanced = current - lastTime
        let wall = now.timeIntervalSince(lastWall)
        mainLate.append(max(0, wall - 0.05))
        if advanced < wall * 0.3 {
            if stuckSince == nil { stuckSince = lastWall }
        } else {
            if let s = stuckSince {
                let length = now.timeIntervalSince(s)
                if length >= 0.3 { stalls.append((current, length)) }
                stuckSince = nil
            }
            lastTime = current
        }
        lastWall = now
    }

    private func finish(_ e: VideoEditorModel, now: Date) {
        let wall = now.timeIntervalSince(startWall)
        guard wall > 1 else { return }
        let moved = playheadNow(e) - startTime
        let late = mainLate.sorted()
        let p95 = late.isEmpty ? 0 : late[min(late.count - 1, Int(Double(late.count) * 0.95))]
        let hitches = late.filter { $0 > 0.1 }.count
        var dropped = 0, avStalls = 0
        for p in players(e) {
            let s = Self.stats(p), b = startItemStats[ObjectIdentifier(p)] ?? (0, 0)
            dropped += max(0, s.dropped - b.dropped); avStalls += max(0, s.stalls - b.stalls)
        }
        let stallTotal = stalls.reduce(0) { $0 + $1.seconds }
        let sources = players(e).compactMap { ($0.currentItem?.asset as? AVURLAsset)?.url.path }
        let tiers = Set(sources).map { path -> String in
            let where_ = path.contains("/MediaReadCache/") ? "SSD" : (path.contains("/cache/") ? "USB" : "원본")
            return "\((path as NSString).lastPathComponent)=\(where_)"
        }.sorted().joined(separator: ",")
        let line = String(format: "%@ 재생 %.1fs(벽시계) 진행 %.1fs(타임라인) 시작 %.1f 멈춤 %d회 합 %.2fs 최장 %.2fs 메인지연 p95 %.0fms 최대 %.0fms 100ms넘김 %d회 AV드롭프레임 %d AV스톨 %d mpv=%@ 플레이어 %d개 [%@] 멈춤위치 %@\n",
                          ISO8601DateFormatter().string(from: now), wall, moved, startTime, stalls.count, stallTotal,
                          stalls.map(\.seconds).max() ?? 0, p95 * 1000, (late.last ?? 0) * 1000, hitches, dropped, avStalls, e.isUsingMPVEngine ? "켬" : "끔",
                          players(e).count, tiers,
                          stalls.prefix(8).map { String(format: "%.1f(%.2f)", $0.at, $0.seconds) }.joined(separator: " "))
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "VideoLingo")
            .appendingPathComponent("playback-probe.log")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}
#endif
