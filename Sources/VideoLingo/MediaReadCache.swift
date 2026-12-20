import AVFoundation
import Foundation
import Observation
import os
import VideoLingoCore

/// 느린 저장장치(외장 HDD·NAS·네트워크·SD 카드)의 영상을 빠른 SSD 캐시로 복사해 두고, 재생할 때 그 사본을 읽습니다.
/// 복사가 끝나기 전에는 플레이어가 메모리에 더 길게 미리 읽어 두도록(전방 버퍼) 해서 끊김을 줄입니다.
///
/// - 원본은 절대 바꾸지 않습니다. 캐시는 원본 경로·크기·수정 시각이 같을 때만 씁니다.
/// - 미리보기 조립·오버레이 플레이어·MPV 재생이 `resolvedURL(for:)`로 사본을 고릅니다(같은 바이트라 결과는 같음).
@MainActor
@Observable
final class MediaReadCache {
    static let shared = MediaReadCache()

    // MARK: 설정

    private static let modeKey = "mediaCache.mode"
    private static let capacityKey = "mediaCache.capacityGB"
    private static let folderKey = "mediaCache.folder"
    private static let thresholdKey = "mediaCache.thresholdMBps"

    var mode: MediaReadCacheMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
            probes.removeAll()
            if mode == .off { cancelAll() }
        }
    }
    var capacityGB: Double {
        didSet { UserDefaults.standard.set(capacityGB, forKey: Self.capacityKey) }
    }
    var thresholdMBps: Double {
        didSet {
            UserDefaults.standard.set(thresholdMBps, forKey: Self.thresholdKey)
            probes.removeAll()
        }
    }
    /// 사용자가 고른 캐시 폴더(빠른 외장 SSD 등). nil이면 내장 디스크의 앱 캐시 폴더.
    private(set) var customFolderPath: String?

    // MARK: 상태

    private(set) var index = MediaReadCacheIndex()
    /// 원본별 저장장치 판정과 측정 속도.
    private(set) var probes: [String: Probe] = [:]
    private(set) var queue: [String] = []
    private(set) var current: Job?
    private(set) var lastMessage = ""
    /// 사용자가 복사를 멈췄으면 다시 시작할 때까지 새 복사를 하지 않습니다.
    private(set) var isPaused = false

    struct Probe: Equatable {
        var storage: MediaStorageClass
        var mbps: Double?
        var wantsCache: Bool
    }

    struct Job: Equatable {
        var path: String
        var name: String
        var copied: Int64
        var total: Int64
        var mbps: Double
        var fraction: Double { total > 0 ? Double(copied) / Double(total) : 0 }
    }

    private weak var editor: VideoEditorModel?
    private var worker: Task<Void, Never>?
    private var probing: Set<String> = []
    private var pendingSwap: Set<String> = []
    private var swapWatcher: Task<Void, Never>?

    private init() {
        let defaults = UserDefaults.standard
        mode = defaults.string(forKey: Self.modeKey).flatMap(MediaReadCacheMode.init(rawValue:)) ?? .automatic
        let cap = defaults.double(forKey: Self.capacityKey)
        capacityGB = cap > 0 ? cap : 100
        let threshold = defaults.double(forKey: Self.thresholdKey)
        thresholdMBps = threshold > 0 ? threshold : MediaReadCachePolicy.defaultSlowThresholdMBps
        customFolderPath = defaults.string(forKey: Self.folderKey)
        loadIndex()
    }

    // MARK: 폴더·목록

    var folderURL: URL {
        if let path = customFolderPath { return URL(fileURLWithPath: path, isDirectory: true) }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "VAutoLang", isDirectory: true)
            .appendingPathComponent("MediaReadCache", isDirectory: true)
    }

    private var indexURL: URL { folderURL.appendingPathComponent("index.json") }

    func setFolder(_ url: URL?) {
        cancelAll()
        customFolderPath = url?.standardizedFileURL.path
        UserDefaults.standard.set(customFolderPath, forKey: Self.folderKey)
        loadIndex()
        lastMessage = "캐시 위치: \(folderURL.path)"
    }

    private func loadIndex() {
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL),
           let loaded = try? JSONDecoder().decode(MediaReadCacheIndex.self, from: data) {
            index = loaded
        } else {
            index = MediaReadCacheIndex()
        }
        // 파일이 사라졌거나 크기가 맞지 않는 항목은 버립니다.
        for entry in index.entries.values {
            let file = folderURL.appendingPathComponent(entry.fileName)
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? -1
            if size != entry.sourceSize { index.entries[entry.key] = nil }
        }
        publishLookup()
        saveIndex()
    }

    private func saveIndex() {
        guard let data = try? JSONEncoder().encode(index) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    /// 다른 스레드(미리보기 조립)가 읽는 원본→사본 표를 갱신합니다.
    private func publishLookup() {
        var map: [String: String] = [:]
        for entry in index.entries.values {
            map[entry.sourcePath] = folderURL.appendingPathComponent(entry.fileName).path
        }
        let snapshot = map
        Self.lookup.withLock { $0 = snapshot }
    }

    var usedBytes: Int64 { index.totalBytes }
    var freeBytes: Int64? {
        (try? folderURL.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity.map(Int64.init)
    }
    var capacityBytes: Int64 { Int64(capacityGB * 1_073_741_824) }
    var sortedEntries: [MediaReadCacheEntry] { index.entries.values.sorted { $0.lastUsed > $1.lastUsed } }

    // MARK: 다른 스레드에서 쓰는 조회

    nonisolated private static let lookup = OSAllocatedUnfairLock(initialState: [String: String]())
    nonisolated private static let slowSources = OSAllocatedUnfairLock(initialState: Set<String>())

    /// 원본 대신 읽을 SSD 사본(있으면). 원본이 바뀌었으면 원본을 그대로 돌려줍니다.
    nonisolated static func resolvedURL(for url: URL) -> URL {
        let path = url.standardizedFileURL.path
        guard let cached = lookup.withLock({ $0[path] }) else { return url }
        guard FileManager.default.fileExists(atPath: cached) else { return url }
        return URL(fileURLWithPath: cached)
    }

    /// 아직 사본이 없는 느린 원본인지(메모리 전방 버퍼를 늘릴지 판단).
    nonisolated static func isSlowUncached(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        guard slowSources.withLock({ $0.contains(path) }) else { return false }
        return lookup.withLock { $0[path] } == nil
    }

    /// 느린 원본을 읽는 플레이어 항목이 메모리에 더 길게 미리 읽어 두도록 합니다.
    nonisolated static func tuneForSlowSource(_ item: AVPlayerItem?, sources: [URL]) {
        guard let item, sources.contains(where: isSlowUncached) else { return }
        item.preferredForwardBufferDuration = MediaReadCachePolicy.slowSourceForwardBuffer
    }

    // MARK: 준비

    /// 프로젝트가 쓰는 원본을 살펴 느린 것을 재생 위치 가까운 순서로 SSD에 복사합니다.
    func prepare(project: VideoEditProject, playhead: TimeInterval, editor: VideoEditorModel) {
        self.editor = editor
        guard mode != .off else { return }
        let order = MediaReadCachePriority.order(MediaReadCachePriority.uses(in: project), playhead: playhead)
        for path in order {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            touch(standardized)
            if let probe = probes[standardized] {
                if probe.wantsCache { enqueue(standardized) }
                continue
            }
            guard !probing.contains(standardized) else { continue }
            probing.insert(standardized)
            let mode = self.mode, threshold = thresholdMBps
            Task.detached(priority: .utility) {
                let (storage, mbps) = Self.probe(path: standardized)
                let wants = MediaReadCachePolicy.shouldCache(storage: storage, measuredMBps: mbps, mode: mode, thresholdMBps: threshold)
                await MainActor.run {
                    let cache = MediaReadCache.shared
                    cache.probing.remove(standardized)
                    cache.probes[standardized] = Probe(storage: storage, mbps: mbps, wantsCache: wants)
                    if wants || storage == .network || (mbps ?? .infinity) < threshold {
                        _ = Self.slowSources.withLock { $0.insert(standardized) }
                    }
                    if wants { cache.enqueue(standardized) }
                }
            }
        }
    }

    private func touch(_ path: String) {
        guard let key = index.entries.values.first(where: { $0.sourcePath == path })?.key else { return }
        index.entries[key]?.lastUsed = .now
    }

    private func enqueue(_ path: String) {
        guard !isPaused, Self.lookup.withLock({ $0[path] }) == nil,
              current?.path != path, !queue.contains(path) else { return }
        queue.append(path)
        startWorkerIfNeeded()
    }

    /// 복사를 멈추고, 다시 시작할 때까지 새로 복사하지 않습니다.
    func pause() {
        isPaused = true
        cancelAll()
        lastMessage = "복사를 멈췄습니다. ‘다시 시작’을 누르기 전까지 새로 복사하지 않습니다."
    }

    func resume() {
        isPaused = false
        lastMessage = ""
        if let editor { prepare(project: editor.project, playhead: editor.currentTime, editor: editor) }
    }

    func cancelAll() {
        queue.removeAll()
        worker?.cancel()
        worker = nil
        current = nil
    }

    /// 캐시 파일을 모두 지웁니다(원본은 그대로).
    func clearAll() {
        cancelAll()
        for entry in index.entries.values {
            try? FileManager.default.removeItem(at: folderURL.appendingPathComponent(entry.fileName))
        }
        index = MediaReadCacheIndex()
        probes.removeAll()
        publishLookup()
        saveIndex()
        lastMessage = "읽기 캐시를 비웠습니다. 원본 파일은 그대로입니다."
        editor.map { requestSwap(for: Set($0.project.clips.map(\.sourcePath))) }
    }

    func remove(_ key: String) {
        guard let entry = index.entries[key] else { return }
        try? FileManager.default.removeItem(at: folderURL.appendingPathComponent(entry.fileName))
        index.entries[key] = nil
        probes[entry.sourcePath] = nil
        publishLookup()
        saveIndex()
        requestSwap(for: [entry.sourcePath])
    }

    // MARK: 복사

    private func startWorkerIfNeeded() {
        guard worker == nil, !queue.isEmpty else { return }
        worker = Task { [weak self] in
            while let self, !Task.isCancelled, !self.queue.isEmpty {
                let path = self.queue.removeFirst()
                await self.copy(path)
            }
            self?.worker = nil
            self?.current = nil
        }
    }

    private func copy(_ path: String) async {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int64, size > 0,
              let modified = attrs[.modificationDate] as? Date else { return }
        let key = MediaReadCachePolicy.cacheKey(path: path, size: size, modified: modified)
        // 원본이 바뀐 옛 사본은 지웁니다.
        for stale in index.staleKeys(path: path, currentKey: key) {
            if let entry = index.entries[stale] { try? fm.removeItem(at: folderURL.appendingPathComponent(entry.fileName)) }
            index.entries[stale] = nil
        }
        if index.entries[key] != nil { publishLookup(); return }

        let protecting = Set(index.entries.values.filter { probes[$0.sourcePath] != nil }.map(\.key))
        // 실제로 비어 있는 공간만 셉니다(지울 수 있는 공간까지 세는 값은 쓰지 않음).
        let free = (try? folderURL.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity.map(Int64.init)
        guard let victims = index.evictionPlan(incoming: size, capacity: capacityBytes, freeBytes: free, protecting: protecting) else {
            lastMessage = "캐시 공간이 모자라 복사하지 않았습니다: \(URL(fileURLWithPath: path).lastPathComponent) · 설정에서 용량을 늘리세요."
            return
        }
        for victim in victims {
            if let entry = index.entries[victim] { try? fm.removeItem(at: folderURL.appendingPathComponent(entry.fileName)) }
            index.entries[victim] = nil
        }
        publishLookup()

        let ext = URL(fileURLWithPath: path).pathExtension
        let fileName = ext.isEmpty ? key : "\(key).\(ext)"
        let dest = folderURL.appendingPathComponent(fileName)
        let partial = folderURL.appendingPathComponent(fileName + ".part")
        let name = URL(fileURLWithPath: path).lastPathComponent
        current = Job(path: path, name: name, copied: 0, total: size, mbps: 0)
        lastMessage = "SSD 캐시로 복사 중: \(name)"

        let started = Date()
        let ok = await Self.copyFile(from: path, to: partial.path, total: size) { [weak self] copied in
            guard let self else { return false }
            let elapsed = max(0.001, Date().timeIntervalSince(started))
            self.current?.copied = copied
            self.current?.mbps = Double(copied) / 1_048_576 / elapsed
            return self.editor?.isPlaying ?? false
        }
        guard ok, !Task.isCancelled,
              (try? fm.attributesOfItem(atPath: partial.path)[.size] as? Int64) == size else {
            try? fm.removeItem(at: partial)
            if !Task.isCancelled { lastMessage = "복사하지 못했습니다: \(name)" }
            return
        }
        try? fm.removeItem(at: dest)
        do { try fm.moveItem(at: partial, to: dest) } catch {
            try? fm.removeItem(at: partial)
            return
        }
        let probe = probes[path]
        index.entries[key] = MediaReadCacheEntry(
            key: key, sourcePath: path, sourceSize: size, sourceModified: modified,
            fileName: fileName, lastUsed: .now, storage: probe?.storage ?? .unknown, measuredMBps: probe?.mbps
        )
        saveIndex()
        publishLookup()
        lastMessage = "SSD 캐시 준비됨: \(name) — 이제 이 사본으로 읽습니다."
        editor?.statusMessage = lastMessage
        requestSwap(for: [path])
    }

    /// 8MB씩 읽어 복사합니다. 원본 읽기는 페이지 캐시를 더럽히지 않고(F_NOCACHE),
    /// 재생 중에는 조각 사이에 쉬어 재생이 같은 저장장치를 읽을 틈을 줍니다.
    nonisolated private static func copyFile(
        from source: String, to dest: String, total: Int64,
        progress: @escaping @MainActor (Int64) -> Bool
    ) async -> Bool {
        let input = open(source, O_RDONLY)
        guard input >= 0 else { return false }
        defer { close(input) }
        _ = fcntl(input, F_NOCACHE, 1)
        FileManager.default.createFile(atPath: dest, contents: nil)
        let output = open(dest, O_WRONLY | O_TRUNC)
        guard output >= 0 else { return false }
        defer { close(output) }

        let chunk = 8 * 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        var copied: Int64 = 0
        var lastReport = Date.distantPast
        var playing = false
        while copied < total {
            if Task.isCancelled { return false }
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
                playing = await progress(copied)
            }
            if playing { try? await Task.sleep(for: .milliseconds(120)) } else { await Task.yield() }
        }
        _ = await progress(copied)
        return copied == total
    }

    // MARK: 저장장치 판정

    /// 볼륨 속성으로 종류를 고르고, 내장 디스크가 아니면 원본 일부(16MB)를 캐시 없이 읽어 속도를 잽니다.
    nonisolated static func probe(path: String) -> (MediaStorageClass, Double?) {
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [
            .volumeIsLocalKey, .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
        ])
        let storage = MediaStorageClass.classify(
            isLocal: values?.volumeIsLocal, isInternal: values?.volumeIsInternal,
            isRemovable: values?.volumeIsRemovable, isEjectable: values?.volumeIsEjectable
        )
        guard storage != .internalDisk else { return (storage, nil) }
        return (storage, measureReadSpeed(path: path))
    }

    nonisolated static func measureReadSpeed(path: String) -> Double? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
        let sample = 16 * 1024 * 1024
        guard size > Int64(sample) else { return nil }
        // 앞부분은 이미 읽혀 있을 수 있어 가운데쯤을 잽니다.
        let offset = (size / 3) & ~Int64(4095)
        guard lseek(fd, off_t(offset), SEEK_SET) >= 0 else { return nil }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: sample, alignment: 16)
        defer { buffer.deallocate() }
        let start = DispatchTime.now().uptimeNanoseconds
        var total = 0
        while total < sample {
            let n = read(fd, buffer + total, sample - total)
            if n <= 0 { break }
            total += n
        }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        guard total > 0, seconds > 0 else { return nil }
        return Double(total) / 1_048_576 / seconds
    }

    // MARK: 사본으로 바꿔 끼우기

    /// 사본이 준비되면 미리보기가 사본을 읽도록 다시 엮습니다. 재생 중이면 멈출 때까지 기다립니다.
    private func requestSwap(for paths: Set<String>) {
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
        // 오버레이 플레이어는 지우면 다음 동기화 때 사본으로 새로 만들어집니다.
        for overlay in project.overlayClips where uses(overlay.sourcePath) {
            overlayPlayers[overlay.id]?.pause()
            overlayPlayers[overlay.id] = nil
        }
        if project.clips.contains(where: { uses($0.sourcePath) }) {
            activeMPVLoadedPath = nil
            rebuildPreviewComposition(resumeAt: currentTime, autoPlay: false)
        } else {
            syncSecondaryPlayers(playing: isPlaying, at: currentTime, forceSeek: true)
        }
    }
}
