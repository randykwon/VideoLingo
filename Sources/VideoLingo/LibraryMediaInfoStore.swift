import AVFoundation
import Foundation
import Observation
import VideoLingoCore

/// 파일 목록의 길이·해상도·코덱. 영상 헤더만 백그라운드에서 읽고, 보이는 줄부터 채운 뒤 저장해 둡니다.
@MainActor
@Observable
final class LibraryMediaInfoStore {
    static let shared = LibraryMediaInfoStore(
        cacheFile: URL.applicationSupportDirectory.appending(path: "VideoLingo/Library/media-info-v1.plist"))

    private struct Entry: Codable, Sendable {
        let size: Int64
        let modifiedAt: Date?
        let info: LibraryMediaInfo
        func matches(_ item: MediaLibraryItem) -> Bool { size == item.size && modifiedAt == item.modifiedAt }
    }

    private var entries: [String: Entry] = [:]
    /// 길이순 목록을 다시 계산할 때 봅니다. 줄이 계속 움직이지 않도록 읽기가 일단락될 때만 바뀝니다.
    private(set) var version = 0

    @ObservationIgnored private let cacheFile: URL
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var latestItems: [MediaLibraryItem] = []
    @ObservationIgnored private var pending: [String: MediaLibraryItem] = [:]
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var visible: [String] = []
    /// 읽지 못한 파일은 앱을 다시 켤 때까지 되풀이하지 않습니다. 저장하지는 않습니다.
    @ObservationIgnored private var failed: Set<String> = []
    @ObservationIgnored private var buffer: [String: Entry] = [:]
    @ObservationIgnored private var lastFlush = ContinuousClock.now
    @ObservationIgnored private var unsaved = 0
    @ObservationIgnored private var running = 0
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    private static let workers = 2

    init(cacheFile: URL) { self.cacheFile = cacheFile }

    func info(for item: MediaLibraryItem) -> LibraryMediaInfo? {
        guard let entry = entries[item.id], entry.matches(item) else { return nil }
        return entry.info
    }

    func durations(for items: [MediaLibraryItem]) -> [String: TimeInterval] {
        var result: [String: TimeInterval] = [:]
        for item in items { result[item.id] = info(for: item)?.duration }
        return result
    }

    /// 라이브러리 목록이 바뀔 때마다 부릅니다. 이미 아는 파일은 다시 읽지 않습니다.
    func update(items: [MediaLibraryItem]) {
        latestItems = items
        if loaded { enqueueMissing(); return }
        guard !items.isEmpty, saveTask == nil else { return }
        let file = cacheFile
        saveTask = Task {
            let saved = await Task.detached(priority: .userInitiated) {
                (try? PropertyListDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
            }.value
            entries = saved
            loaded = true
            saveTask = nil
            version += 1
            enqueueMissing()
        }
    }

    /// 화면에 나타난 줄을 먼저 읽습니다.
    func prioritize(_ item: MediaLibraryItem) {
        guard info(for: item) == nil else { return }
        visible.append(item.id)
        if visible.count > 200 { visible.removeFirst(100) }
    }

    private func failureKey(_ item: MediaLibraryItem) -> String {
        "\(item.id)|\(item.size)|\(item.modifiedAt?.timeIntervalSince1970 ?? 0)"
    }

    private func enqueueMissing() {
        pending.removeAll()
        order.removeAll()
        for item in latestItems.reversed() where info(for: item) == nil && buffer[item.id]?.matches(item) != true
            && !failed.contains(failureKey(item)) {
            pending[item.id] = item
            order.append(item.id)
        }
        while running < Self.workers, running < pending.count {
            running += 1
            Task { await work() }
        }
    }

    private func next() -> MediaLibraryItem? {
        while let id = visible.popLast() { if let item = pending.removeValue(forKey: id) { return item } }
        while let id = order.popLast() { if let item = pending.removeValue(forKey: id) { return item } }
        return nil
    }

    private func work() async {
        while let item = next() {
            if let info = await Self.read(item.videoURL) {
                buffer[item.id] = Entry(size: item.size, modifiedAt: item.modifiedAt, info: info)
            } else {
                failed.insert(failureKey(item))
            }
            // 파일마다 화면을 다시 그리지 않도록 모아서 반영합니다.
            if lastFlush.duration(to: .now) > .milliseconds(500) { flush() }
        }
        running -= 1
        if running == 0 {
            flush()
            save()
            version += 1
        }
    }

    private func flush() {
        lastFlush = .now
        guard !buffer.isEmpty else { return }
        unsaved += buffer.count
        entries.merge(buffer) { $1 }
        buffer.removeAll()
        if unsaved >= 100 { save() }
    }

    private func save() {
        guard unsaved > 0 else { return }
        unsaved = 0
        let snapshot = entries, file = cacheFile, previous = saveTask
        saveTask = Task.detached(priority: .utility) {
            await previous?.value
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            guard let data = try? encoder.encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    /// 원본은 읽기만 합니다. 응답하지 않는 디스크 때문에 멈추지 않도록 20초가 지나면 포기합니다.
    nonisolated private static func read(_ url: URL) async -> LibraryMediaInfo? {
        await withTaskGroup(of: LibraryMediaInfo?.self) { group in
            group.addTask(priority: .utility) { await probe(url) }
            group.addTask {
                try? await Task.sleep(for: .seconds(20))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    nonisolated private static func probe(_ url: URL) async -> LibraryMediaInfo? {
        if let ffprobe = FFmpegToolLocator.executable(named: "ffprobe") {
            guard let result = try? await BroadcastMasterService.run(ffprobe, LibraryMediaInfo.ffprobeArguments + [url.path]),
                  result.status == 0 else { return nil }
            return LibraryMediaInfo(ffprobeJSON: Data(result.stdout.utf8))
        }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds else { return nil }
        let track = try? await asset.loadTracks(withMediaType: .video).first
        let size = try? await track?.load(.naturalSize)
        let format = try? await track?.load(.formatDescriptions).first
        let codec = format.map { description in
            let code = CMFormatDescriptionGetMediaSubType(description)
            return String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
        }
        return LibraryMediaInfo(duration: duration, width: size.map { Int($0.width) }, height: size.map { Int($0.height) }, codec: codec)
    }
}
