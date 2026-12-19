import AppKit
import AVFoundation
import Foundation
import Observation
import VideoLingoCore

/// 클립 뱅크 보관함. 모든 프로젝트가 함께 쓰며
/// `~/Library/Application Support/VideoLingo/AssetBank/ClipBank.json`에 저장합니다.
/// 원본 파일은 옮기지 않고 경로와 구간만 기억합니다.
@MainActor
@Observable
final class ClipBankManager {
    static let shared = ClipBankManager()

    private(set) var entries: [ClipBankEntry] = []
    private(set) var customCollections: [String] = []
    /// 클립마다 시작·가운데·끝 3장. 마우스를 올린 위치에 따라 바꿔 보여 줍니다.
    private(set) var frames: [UUID: [NSImage]] = [:]
    private(set) var missingIDs: Set<UUID> = []
    var statusMessage = ""
    /// 방금 담은 클립(목록에서 잠깐 강조).
    var recentlyAddedIDs: Set<UUID> = []

    // 구간 미리보기 플레이어(구간만 반복 재생)
    let previewPlayer = AVPlayer()
    private(set) var previewingID: UUID?
    @ObservationIgnored private nonisolated(unsafe) var boundaryObserver: Any?

    private let storageURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let root = appSupport.appending(path: "VideoLingo/AssetBank", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storageURL = root.appending(path: "ClipBank.json")
        previewPlayer.isMuted = false
        load()
    }

    var collections: [String] { ClipBankEngine.collections(in: entries, extra: customCollections) }

    // MARK: - 저장 / 불러오기

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let snapshot = try? JSONDecoder().decode(ClipBankSnapshot.self, from: data) else { return }
        entries = snapshot.entries
        customCollections = snapshot.collections
        refreshMissing()
        entries.forEach(loadFrames)
    }

    private func save() {
        let snapshot = ClipBankSnapshot(entries: entries, collections: customCollections)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }

    func refreshMissing() {
        let list = entries.map { ($0.id, $0.sourcePath) }
        Task.detached(priority: .utility) {
            let missing = Set(list.filter { !FileManager.default.fileExists(atPath: $0.1) }.map(\.0))
            await MainActor.run { ClipBankManager.shared.missingIDs = missing }
        }
    }

    // MARK: - 담기

    /// 클립들을 담습니다. 같은 원본·같은 구간은 다시 담지 않습니다.
    @discardableResult
    func add(_ incoming: [ClipBankEntry]) -> [ClipBankEntry] {
        let result = ClipBankEngine.merge(existing: entries, incoming: incoming)
        entries = result.entries
        result.added.forEach(loadFrames)
        recentlyAddedIDs = Set(result.added.map(\.id))
        save()
        switch (result.added.count, result.skipped) {
        case (0, _): statusMessage = "이미 클립 뱅크에 있는 구간입니다."
        case (let n, 0): statusMessage = n == 1 ? "'\(result.added[0].name)'을(를) 클립 뱅크에 담았습니다." : "클립 \(n)개를 클립 뱅크에 담았습니다."
        case (let n, let s): statusMessage = "클립 \(n)개를 담았습니다(이미 있던 \(s)개는 건너뜀)."
        }
        let ids = recentlyAddedIDs
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            if ClipBankManager.shared.recentlyAddedIDs == ids { ClipBankManager.shared.recentlyAddedIDs = [] }
        }
        return result.added
    }

    /// 파일을 통째로 담습니다(영상 길이·크기는 AVFoundation으로 읽음).
    func importFiles(_ urls: [URL], collection: String) {
        let videoExts = EditorAssetBankEngine.supportedVideoExtensions.subtracting(["png", "jpg", "jpeg", "webp", "heic"])
        var files: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
                files += items.filter { videoExts.contains($0.pathExtension.lowercased()) }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            } else if videoExts.contains(url.pathExtension.lowercased()) {
                files.append(url)
            }
        }
        guard !files.isEmpty else {
            statusMessage = "담을 수 있는 영상 파일이 없습니다."
            return
        }
        Task {
            var made: [ClipBankEntry] = []
            for file in files {
                let info = await Self.probe(file)
                made.append(ClipBankEntry(sourcePath: file.path(percentEncoded: false), name: file.deletingPathExtension().lastPathComponent,
                                          start: 0, end: info.duration, sourceDuration: info.duration,
                                          width: info.width, height: info.height, collection: collection))
            }
            add(made)
        }
    }

    nonisolated static func probe(_ url: URL) async -> (duration: Double, width: Int, height: Int) {
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        var size = CGSize.zero
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let natural = try? await track.load(.naturalSize),
           let transform = try? await track.load(.preferredTransform) {
            let r = CGRect(origin: .zero, size: natural).applying(transform)
            size = CGSize(width: abs(r.width), height: abs(r.height))
        }
        return (duration.isFinite ? duration : 0, Int(size.width), Int(size.height))
    }

    // MARK: - 고치기

    func update(_ id: UUID, _ change: (inout ClipBankEntry) -> Void) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        change(&entries[i])
        entries[i].rating = min(5, max(0, entries[i].rating))
        save()
    }

    func updateMany(_ ids: Set<UUID>, _ change: (inout ClipBankEntry) -> Void) {
        for i in entries.indices where ids.contains(entries[i].id) { change(&entries[i]) }
        save()
    }

    func markUsed(_ ids: [UUID]) {
        updateMany(Set(ids)) { $0.useCount += 1 }
    }

    func move(_ ids: Set<UUID>, before target: UUID?) {
        entries = ClipBankEngine.move(ids, before: target, in: entries)
        save()
    }

    func remove(_ ids: Set<UUID>) {
        if let p = previewingID, ids.contains(p) { stopPreview() }
        entries.removeAll { ids.contains($0.id) }
        ids.forEach { frames.removeValue(forKey: $0) }
        save()
    }

    /// 지운 것을 되살립니다(실행 취소용).
    func restore(_ removed: [ClipBankEntry], order: [UUID]) {
        entries = order.compactMap { id in entries.first { $0.id == id } ?? removed.first { $0.id == id } }
        removed.forEach(loadFrames)
        save()
    }

    func createCollection(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !collections.contains(trimmed) { customCollections.append(trimmed) }
        save()
        return trimmed
    }

    func renameCollection(_ old: String, to new: String) {
        let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != old else { return }
        for i in entries.indices where entries[i].collection == old { entries[i].collection = trimmed }
        customCollections = customCollections.map { $0 == old ? trimmed : $0 }
        save()
    }

    /// 모음만 지우고 클립은 '분류 안 됨'으로 남깁니다.
    func deleteCollection(_ name: String) {
        for i in entries.indices where entries[i].collection == name { entries[i].collection = "" }
        customCollections.removeAll { $0 == name }
        save()
    }

    // MARK: - 썸네일 / 미리보기

    private func loadFrames(_ entry: ClipBankEntry) {
        guard frames[entry.id] == nil, FileManager.default.fileExists(atPath: entry.sourcePath) else { return }
        let id = entry.id
        let times = [entry.start + min(0.3, entry.duration * 0.1), (entry.start + entry.end) / 2, max(entry.start, entry.end - 0.3)]
        let url = entry.sourceURL
        Task.detached(priority: .utility) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 180)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
            var images: [NSImage] = []
            for t in times {
                if let cg = try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image {
                    images.append(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                }
            }
            let result = images
            await MainActor.run { if !result.isEmpty { ClipBankManager.shared.frames[id] = result } }
        }
    }

    /// 클립 구간만 반복 재생합니다. 같은 클립을 다시 누르면 멈춥니다.
    func togglePreview(_ entry: ClipBankEntry) {
        if previewingID == entry.id {
            stopPreview()
            return
        }
        stopPreview()
        let item = AVPlayerItem(url: entry.sourceURL)
        item.forwardPlaybackEndTime = CMTime(seconds: entry.end, preferredTimescale: 600)
        previewPlayer.replaceCurrentItem(with: item)
        let start = CMTime(seconds: entry.start, preferredTimescale: 600)
        previewPlayer.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
        previewingID = entry.id
        boundaryObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { _ in
            MainActor.assumeIsolated {
                let player = ClipBankManager.shared.previewPlayer
                player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                    Task { @MainActor in player.play() }
                }
            }
        }
        previewPlayer.play()
    }

    func stopPreview() {
        previewPlayer.pause()
        previewPlayer.replaceCurrentItem(with: nil)
        if let boundaryObserver { NotificationCenter.default.removeObserver(boundaryObserver) }
        boundaryObserver = nil
        previewingID = nil
    }
}
