import AppKit
import AVFoundation
import Foundation
import Observation
import UniformTypeIdentifiers
import VideoLingoCore

/// 여러 편집 프로젝트에 걸쳐 영구 재사용되는 영상뱅크 · BGM 뱅크 관리자입니다.
/// JSON 카탈로그(`~/Library/Application Support/VideoLingo/EditorAssetBank.json`),
/// 영상 썸네일 캐시, BGM 즉시 미리듣기 플레이어, 기본 무저작권 BGM 팩 생성을 통합 담당합니다.
@MainActor
@Observable
final class EditorAssetBankManager {
    static let shared = EditorAssetBankManager()

    var items: [EditorBankItem] = []
    var thumbnails: [UUID: NSImage] = [:]
    /// 메인 스레드 `fileExists` 호출을 제거하기 위한 비동기 누락 파일 캐시입니다.
    private(set) var missingItemIDs: Set<UUID> = []
    var isImporting = false
    var isGeneratingStarterBGM = false
    var statusMessage = ""

    // BGM 미리듣기 플레이어 상태
    var previewingItemID: UUID?
    @ObservationIgnored private let audioPreviewPlayer = AVPlayer()
    @ObservationIgnored private nonisolated(unsafe) var previewEndObserver: NSObjectProtocol?

    private let storageURL: URL
    private let starterBGMDirectory: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let root = appSupport.appending(path: "VideoLingo/AssetBank", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.storageURL = root.appending(path: "EditorAssetBank.json")
        self.starterBGMDirectory = root.appending(path: "StarterBGM", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: starterBGMDirectory, withIntermediateDirectories: true)
        loadFromDisk()
    }

    // MARK: - 영구 저장 / 불러오기

    func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let snapshot = try? JSONDecoder().decode(EditorAssetBankSnapshot.self, from: data) else {
            return
        }
        items = snapshot.items
        refreshMissingFilesAsync()
        for item in items where item.kind == .video && thumbnails[item.id] == nil {
            loadThumbnail(for: item)
        }
    }

    func refreshMissingFilesAsync() {
        let entries = items.map { ($0.id, $0.sourcePath) }
        Task.detached(priority: .utility) {
            var missing = Set<UUID>()
            let fm = FileManager.default
            for (id, path) in entries {
                if !fm.fileExists(atPath: path) {
                    missing.insert(id)
                }
            }
            let snapshotMissing = missing
            await MainActor.run { [weak self] in
                self?.missingItemIDs = snapshotMissing
            }
        }
    }

    func saveToDisk() {
        refreshMissingFilesAsync()
        let snapshot = EditorAssetBankSnapshot(items: items, updatedAt: .now)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    // MARK: - 파일 / 폴더 일괄 가져오기

    func importWithPanel(kind: EditorBankKind) {
        let panel = NSOpenPanel()
        panel.title = kind == .video ? "영상뱅크에 영상·이미지·폴더 추가" : "BGM 뱅크에 음악·효과음·폴더 추가"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        if kind == .video {
            panel.allowedContentTypes = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .image, .png, .jpeg]
        } else {
            panel.allowedContentTypes = [.audio, .mp3, .mpeg4Audio, .wav, .aiff]
        }
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        importURLs(panel.urls, preferredKind: kind)
    }

    /// 파일 및 폴더를 재귀 스캔해 확장자에 따라 영상뱅크 또는 BGM 뱅크에 등록합니다.
    func importURLs(_ rawURLs: [URL], preferredKind: EditorBankKind? = nil) {
        var matched: [(url: URL, kind: EditorBankKind)] = []
        let fm = FileManager.default

        func classifyAndCollect(_ url: URL) {
            let ext = url.pathExtension.lowercased()
            if EditorAssetBankEngine.supportedAudioExtensions.contains(ext) {
                if preferredKind == nil || preferredKind == .bgm {
                    matched.append((url.standardizedFileURL, .bgm))
                }
            } else if EditorAssetBankEngine.supportedVideoExtensions.contains(ext) {
                if preferredKind == nil || preferredKind == .video {
                    matched.append((url.standardizedFileURL, .video))
                }
            }
        }

        for raw in rawURLs {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: raw.path, isDirectory: &isDir), isDir.boolValue {
                if let entries = try? fm.contentsOfDirectory(at: raw, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for entry in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                        classifyAndCollect(entry)
                    }
                }
            } else {
                classifyAndCollect(raw)
            }
        }

        guard !matched.isEmpty else {
            statusMessage = "가져올 수 있는 미디어 파일이 없습니다."
            return
        }

        isImporting = true
        statusMessage = "소재 \(matched.count)개 등록 중…"

        Task { [weak self] in
            var created: [EditorBankItem] = []
            for entry in matched {
                if entry.kind == .video {
                    let asset = await MediaBinIndexerService.inspectAsset(url: entry.url)
                    let cat = EditorAssetBankEngine.inferCategory(
                        for: asset.displayName,
                        kind: .video,
                        isImage: asset.isImage
                    )
                    created.append(EditorBankItem(
                        kind: .video,
                        sourcePath: asset.sourcePath,
                        displayName: entry.url.deletingPathExtension().lastPathComponent,
                        categoryRaw: cat,
                        duration: asset.duration,
                        width: asset.width,
                        height: asset.height,
                        codecName: asset.codecName,
                        isImage: asset.isImage
                    ))
                } else {
                    let avAsset = AVURLAsset(url: entry.url)
                    var dur: TimeInterval = 10.0
                    if let loaded = try? await avAsset.load(.duration), loaded.seconds.isFinite, loaded.seconds > 0.1 {
                        dur = loaded.seconds
                    }
                    let name = entry.url.deletingPathExtension().lastPathComponent
                    let cat = EditorAssetBankEngine.inferCategory(for: name, kind: .bgm)
                    created.append(EditorBankItem(
                        kind: .bgm,
                        sourcePath: entry.url.path(percentEncoded: false),
                        displayName: name,
                        categoryRaw: cat,
                        duration: dur,
                        codecName: entry.url.pathExtension.uppercased()
                    ))
                }
            }

            guard let self else { return }
            let beforeCount = self.items.count
            self.items = EditorAssetBankEngine.merge(existing: self.items, incoming: created)
            let addedCount = self.items.count - beforeCount
            self.saveToDisk()
            self.isImporting = false
            self.statusMessage = addedCount > 0
                ? "소재 \(addedCount)개를 뱅크에 저장했습니다."
                : "이미 등록된 소재입니다."

            for item in created where item.kind == .video {
                self.loadThumbnail(for: item)
            }
        }
    }

    /// 현재 타임라인의 BGM을 BGM 뱅크에 즐겨찾기 보관합니다.
    func registerBGMTrack(_ bgm: AudioBGMTrack) {
        let item = EditorBankItem(
            kind: .bgm,
            sourcePath: bgm.sourcePath,
            displayName: URL(fileURLWithPath: bgm.sourcePath).deletingPathExtension().lastPathComponent,
            categoryRaw: EditorAssetBankEngine.inferCategory(for: bgm.displayName, kind: .bgm),
            isFavorite: true,
            duration: bgm.sourceDuration
        )
        items = EditorAssetBankEngine.merge(existing: items, incoming: [item])
        saveToDisk()
        statusMessage = "'\(item.displayName)'을(를) BGM 뱅크에 보관했습니다."
    }

    /// 현재 미디어 빈 에셋을 영상뱅크에 영구 보관합니다.
    func registerVideoAsset(_ asset: MediaBinAsset) {
        let item = EditorBankItem(
            kind: .video,
            sourcePath: asset.sourcePath,
            displayName: asset.sourceURL.deletingPathExtension().lastPathComponent,
            categoryRaw: EditorAssetBankEngine.inferCategory(for: asset.displayName, kind: .video, isImage: asset.isImage),
            tags: asset.visualTags,
            duration: asset.duration,
            width: asset.width,
            height: asset.height,
            codecName: asset.codecName,
            isImage: asset.isImage
        )
        items = EditorAssetBankEngine.merge(existing: items, incoming: [item])
        saveToDisk()
        loadThumbnail(for: item)
        statusMessage = "'\(item.displayName)'을(를) 영상뱅크에 보관했습니다."
    }

    // MARK: - 항목 편집 / 즐겨찾기 / 사용 횟수 기록

    func toggleFavorite(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isFavorite.toggle()
        saveToDisk()
    }

    func updateCategory(id: UUID, categoryRaw: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].categoryRaw = categoryRaw
        saveToDisk()
    }

    func markUsed(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].useCount += 1
        saveToDisk()
    }

    func removeItem(id: UUID) {
        if previewingItemID == id {
            stopPreview()
        }
        items.removeAll { $0.id == id }
        thumbnails.removeValue(forKey: id)
        saveToDisk()
    }

    // MARK: - BGM 즉시 미리듣기 플레이어

    func togglePreview(for item: EditorBankItem) {
        guard item.kind == .bgm else { return }
        if previewingItemID == item.id {
            stopPreview()
            return
        }
        guard FileManager.default.fileExists(atPath: item.sourcePath) else {
            statusMessage = "오디오 파일을 찾을 수 없습니다: \(item.displayName)"
            return
        }
        stopPreview()
        let playerItem = AVPlayerItem(url: item.sourceURL)
        previewEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopPreview()
            }
        }
        audioPreviewPlayer.replaceCurrentItem(with: playerItem)
        audioPreviewPlayer.volume = 0.7
        audioPreviewPlayer.play()
        previewingItemID = item.id
    }

    func stopPreview() {
        audioPreviewPlayer.pause()
        audioPreviewPlayer.replaceCurrentItem(with: nil)
        if let obs = previewEndObserver {
            NotificationCenter.default.removeObserver(obs)
            previewEndObserver = nil
        }
        previewingItemID = nil
    }

    // MARK: - 기본 무저작권 스타터 BGM 팩 로컬 생성 (FFmpeg 합성)

    /// 외부 인터넷이나 저작권 걱정 없이 바로 테스트·사용할 수 있는 4종의 루프형 기본 BGM(.m4a)을 로컬 합성합니다.
    func generateStarterBGMPack() {
        guard !isGeneratingStarterBGM else { return }
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            statusMessage = "기본 BGM 팩 생성에 FFmpeg가 필요합니다 (`brew install ffmpeg`)."
            return
        }

        isGeneratingStarterBGM = true
        statusMessage = "기본 무저작권 BGM 4종 생성 중…"
        let dir = starterBGMDirectory

        struct StarterTrackSpec: Sendable {
            let filename: String
            let title: String
            let category: BGMBankCategory
            let duration: Double
            let filterExpr: String
        }

        let specs: [StarterTrackSpec] = [
            StarterTrackSpec(
                filename: "starter-lofi-chill.m4a",
                title: "Warm Lo-Fi Pad",
                category: .chill,
                duration: 20,
                filterExpr: "aevalsrc=0.18*sin(2*PI*220*t)+0.14*sin(2*PI*261.63*t)+0.12*sin(2*PI*329.63*t)+0.10*sin(2*PI*392*t)*(0.7+0.3*sin(2*PI*0.25*t)):s=44100:d=20,lowpass=f=1100,afade=t=in:st=0:d=1.5,afade=t=out:st=18.5:d=1.5"
            ),
            StarterTrackSpec(
                filename: "starter-vlog-breeze.m4a",
                title: "Sunny Vlog Breeze",
                category: .vlog,
                duration: 20,
                filterExpr: "aevalsrc=(0.16*sin(2*PI*261.63*t)+0.14*sin(2*PI*329.63*t)+0.12*sin(2*PI*392*t)+0.10*sin(2*PI*523.25*t))*(0.65+0.35*sin(2*PI*1.5*t)):s=44100:d=20,lowpass=f=1800,afade=t=in:st=0:d=1.2,afade=t=out:st=18.8:d=1.2"
            ),
            StarterTrackSpec(
                filename: "starter-cinematic-horizon.m4a",
                title: "Cinematic Horizon",
                category: .cinematic,
                duration: 24,
                filterExpr: "aevalsrc=(0.22*sin(2*PI*110*t)+0.16*sin(2*PI*164.81*t)+0.12*sin(2*PI*220*t)+0.08*sin(2*PI*329.63*t))*(0.75+0.25*sin(2*PI*0.12*t)):s=44100:d=24,lowpass=f=900,afade=t=in:st=0:d=2.0,afade=t=out:st=22.0:d=2.0"
            ),
            StarterTrackSpec(
                filename: "starter-tech-pulse.m4a",
                title: "Clean Tech Pulse",
                category: .tech,
                duration: 18,
                filterExpr: "aevalsrc=(0.16*sin(2*PI*196*t)+0.12*sin(2*PI*293.66*t)+0.10*sin(2*PI*392*t))*(0.6+0.4*sin(2*PI*2.0*t)):s=44100:d=18,lowpass=f=1500,afade=t=in:st=0:d=1.0,afade=t=out:st=17.0:d=1.0"
            )
        ]

        Task { [weak self] in
            var built: [EditorBankItem] = []
            for spec in specs {
                let outURL = dir.appending(path: spec.filename)
                if !FileManager.default.fileExists(atPath: outURL.path) {
                    let ok = await Self.runFFmpegSynth(executable: ffmpeg, filter: spec.filterExpr, outputURL: outURL)
                    guard ok else { continue }
                }
                built.append(EditorBankItem(
                    kind: .bgm,
                    sourcePath: outURL.path(percentEncoded: false),
                    displayName: spec.title,
                    categoryRaw: spec.category.rawValue,
                    tags: ["기본팩", "루프", "무저작권"],
                    duration: spec.duration,
                    codecName: "AAC"
                ))
            }
            guard let self else { return }
            self.items = EditorAssetBankEngine.merge(existing: self.items, incoming: built)
            self.saveToDisk()
            self.isGeneratingStarterBGM = false
            self.statusMessage = built.isEmpty
                ? "기본 BGM 생성에 실패했습니다."
                : "기본 무저작권 BGM \(built.count)곡이 BGM 뱅크에 준비되었습니다."
        }
    }

    private static func runFFmpegSynth(executable: URL, filter: String, outputURL: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = executable
            proc.arguments = [
                "-y", "-hide_banner", "-v", "error",
                "-f", "lavfi",
                "-i", filter,
                "-ac", "2",
                "-c:a", "aac_at",
                "-b:a", "192k",
                outputURL.path(percentEncoded: false)
            ]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.terminationHandler = { p in
                continuation.resume(returning: p.terminationStatus == 0)
            }
            do {
                try proc.run()
            } catch {
                continuation.resume(returning: false)
            }
        }
    }

    private func loadThumbnail(for item: EditorBankItem) {
        guard item.kind == .video, FileManager.default.fileExists(atPath: item.sourcePath) else { return }
        let pseudoAsset = MediaBinAsset(
            id: item.id,
            sourcePath: item.sourcePath,
            duration: item.duration,
            width: item.width,
            height: item.height,
            isImage: item.isImage
        )
        Task { [weak self] in
            let img = await MediaBinIndexerService.generateThumbnail(for: pseudoAsset)
            guard let self, let img else { return }
            self.thumbnails[item.id] = img
        }
    }
}
