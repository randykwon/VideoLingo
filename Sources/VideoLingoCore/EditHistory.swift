import CryptoKit
import Foundation

public enum EditHistoryKind: String, Codable, Sendable, Equatable {
    /// 기록을 시작한 시점, 또는 앱 밖에서 달라진 상태입니다.
    case checkpoint
    case edit
    case undo
    case redo
    case restore
}

/// 편집 한 번에 대한 메타 정보입니다. 전후 프로젝트 전체는 해시로 가리키는 스냅샷 파일에 있습니다.
public struct EditHistoryEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let date: Date
    public let kind: EditHistoryKind
    public let projectID: UUID
    public let title: String
    /// 무엇이 바뀌었는지 사람이 읽는 설명입니다.
    public let changes: [String]
    public let clipCount: Int
    public let cueCount: Int
    public let duration: TimeInterval
    /// 편집 직전 상태의 스냅샷 해시입니다. 시작 상태에는 없습니다.
    public let before: String?
    /// 편집 직후 상태의 스냅샷 해시입니다.
    public let after: String
}

/// 원본 영상별 편집 기록 저장소입니다. 원본 미디어는 읽지도 쓰지도 않습니다.
///
/// 같은 상태는 한 번만 저장하고(내용 해시), 스냅샷은 압축합니다. 색인은 원자적으로 교체하므로
/// 저장 도중 앱이 꺼져도 직전 기록이 남습니다.
public struct EditHistoryStore: Sendable {
    public struct Limits: Sendable {
        public var entries: Int
        public var bytes: Int
        public init(entries: Int = 1_000, bytes: Int = 200 * 1_024 * 1_024) {
            self.entries = max(2, entries)
            self.bytes = max(0, bytes)
        }
    }

    public enum Failure: LocalizedError, Equatable {
        case missingEntry
        case damagedSnapshot

        public var errorDescription: String? {
            switch self {
            case .missingEntry: "선택한 편집 기록이 이미 정리되었습니다."
            case .damagedSnapshot: "선택한 시점의 저장 파일이 없거나 손상되어 복원할 수 없습니다."
            }
        }
    }

    private struct Index: Codable {
        var version = 1
        var entries: [EditHistoryEntry] = []
        var sizes: [String: Int] = [:]
    }

    private struct Snapshot {
        let hash: String
        let data: Data
    }

    private static let lock = NSLock()
    public let directory: URL
    private let limits: Limits
    private var indexURL: URL { directory.appending(path: "index.json") }
    private var snapshots: URL { directory.appending(path: "Snapshots", directoryHint: .isDirectory) }

    public init(directory: URL, limits: Limits = Limits()) {
        self.directory = directory
        self.limits = limits
    }

    /// 오래된 것부터 정렬된 기록입니다.
    public func entries() throws -> [EditHistoryEntry] {
        try Self.lock.withLock { try loadIndex().entries }
    }

    /// 편집 전후 상태를 기록합니다. 내용이 같으면 아무것도 남기지 않습니다.
    /// `before`를 모르면(원본이 막 바뀐 경우) 새 상태를 체크포인트로 남깁니다.
    /// `earlier`는 기록이 비어 있을 때만 먼저 가져오는 이전 자동 저장본(오래된 순)입니다.
    @discardableResult
    public func record(
        before: VideoEditProject?,
        after: VideoEditProject,
        kind: EditHistoryKind = .edit,
        note: String? = nil,
        date: Date = .now,
        earlier: () -> [(date: Date, project: VideoEditProject)] = { [] }
    ) throws -> EditHistoryEntry? {
        if let before, Self.sameContent(before, after) { return nil }
        return try recordChange(before: before, after: after, kind: kind, note: note, date: date, earlier: earlier)
    }

    private func recordChange(
        before: VideoEditProject?, after: VideoEditProject, kind: EditHistoryKind, note: String?, date: Date,
        earlier: () -> [(date: Date, project: VideoEditProject)]
    ) throws -> EditHistoryEntry? {
        try Self.lock.withLock {
            var index = try loadIndex()
            if index.entries.isEmpty {
                for old in earlier() {
                    try appendCheckpoint(old.project, date: old.date, note: "이전 자동 저장", to: &index)
                }
            }
            let count = index.entries.count
            let entry: EditHistoryEntry?
            try appendCheckpoint(before ?? after, date: date, note: count == 0 ? "편집 시작 상태" : "기록 사이에 달라진 상태", to: &index)
            if let before {
                let changes = [note].compactMap { $0 } + EditHistorySummary.changes(from: before, to: after)
                entry = try append(after, before: index.entries.last?.after, kind: kind, changes: changes, date: date, to: &index)
            } else {
                entry = index.entries.count > count ? index.entries.last : nil
            }
            let removed = prune(&index)
            try saveIndex(index)
            // 색인이 안전하게 저장된 뒤에만 더 이상 쓰지 않는 스냅샷을 지웁니다.
            for hash in removed { try? FileManager.default.removeItem(at: file(hash)) }
            return entry
        }
    }

    public enum Side: Sendable { case before, after }

    public func project(for entryID: UUID, side: Side = .after) throws -> VideoEditProject {
        try Self.lock.withLock {
            guard let entry = try loadIndex().entries.first(where: { $0.id == entryID }) else { throw Failure.missingEntry }
            guard let hash = side == .after ? entry.after : entry.before else { throw Failure.missingEntry }
            return try load(hash)
        }
    }

    /// 저장 시각만 다른 프로젝트는 같은 상태로 봅니다.
    public static func sameContent(_ a: VideoEditProject, _ b: VideoEditProject) -> Bool {
        var b = b
        b.updatedAt = a.updatedAt
        return a == b
    }

    // MARK: - 내부 구현 (잠금 안에서만 호출)

    private func appendCheckpoint(_ project: VideoEditProject, date: Date, note: String, to index: inout Index) throws {
        if let last = index.entries.last {
            if last.after == (try Self.snapshot(project)).hash { return }
            // 형식이 바뀌어 해시만 달라진 경우를 거릅니다.
            if let stored = try? load(last.after), Self.sameContent(stored, project) { return }
        }
        try append(project, before: nil, kind: .checkpoint, changes: [note], date: date, to: &index)
    }

    @discardableResult
    private func append(
        _ project: VideoEditProject, before: String?, kind: EditHistoryKind,
        changes: [String], date: Date, to index: inout Index
    ) throws -> EditHistoryEntry {
        let snapshot = try Self.snapshot(project)
        let url = file(snapshot.hash)
        if index.sizes[snapshot.hash] == nil || !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)
            let packed = try (snapshot.data as NSData).compressed(using: .lzfse) as Data
            try packed.write(to: url, options: .atomic)
            index.sizes[snapshot.hash] = packed.count
        }
        let entry = EditHistoryEntry(
            id: UUID(), date: date, kind: kind, projectID: project.id, title: project.title, changes: changes,
            clipCount: project.clips.count, cueCount: project.totalCueCount, duration: project.totalDuration,
            before: before, after: snapshot.hash
        )
        index.entries.append(entry)
        return entry
    }

    /// 맨 처음 상태와 가장 최근 기록은 남기고 오래된 것부터 정리합니다.
    private func prune(_ index: inout Index) -> [String] {
        func references(_ entry: EditHistoryEntry) -> [String] { [entry.after] + [entry.before].compactMap { $0 } }
        var counts: [String: Int] = [:]
        for hash in index.entries.flatMap(references) { counts[hash, default: 0] += 1 }
        var bytes = index.sizes.values.reduce(0, +)
        var removed: [String] = []
        var drop = 0
        while index.entries.count - drop > 2, index.entries.count - drop > limits.entries || bytes > limits.bytes {
            for hash in references(index.entries[1 + drop]) {
                counts[hash, default: 0] -= 1
                if counts[hash] == 0 {
                    bytes -= index.sizes.removeValue(forKey: hash) ?? 0
                    removed.append(hash)
                }
            }
            drop += 1
        }
        if drop > 0 { index.entries.removeSubrange(1..<(1 + drop)) }
        return removed
    }

    private func file(_ hash: String) -> URL { snapshots.appending(path: "\(hash).lzfse") }

    private func load(_ hash: String) throws -> VideoEditProject {
        guard let packed = try? Data(contentsOf: file(hash)),
              let data = try? (packed as NSData).decompressed(using: .lzfse) as Data,
              Self.digest(data) == hash,
              let project = try? JSONDecoder().decode(VideoEditProject.self, from: data)
        else { throw Failure.damagedSnapshot }
        return project
    }

    private func loadIndex() throws -> Index {
        let fm = FileManager.default
        guard fm.fileExists(atPath: indexURL.path) else { return Index() }
        let data = try Data(contentsOf: indexURL)
        do { return try JSONDecoder().decode(Index.self, from: data) } catch {
            // 읽을 수 없는 색인은 덮어쓰지 않고 옆으로 옮겨 둡니다.
            let aside = directory.appending(path: "index-damaged-\(UUID().uuidString.prefix(8)).json")
            try fm.moveItem(at: indexURL, to: aside)
            return Index()
        }
    }

    private func saveIndex(_ index: Index) throws {
        try JSONEncoder().encode(index).write(to: indexURL, options: .atomic)
    }

    private static func snapshot(_ project: VideoEditProject) throws -> Snapshot {
        var project = project
        project.updatedAt = Date(timeIntervalSinceReferenceDate: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(project)
        return Snapshot(hash: digest(data), data: data)
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 두 프로젝트 상태를 비교해 짧은 한국어 설명을 만듭니다.
public enum EditHistorySummary {
    public static func changes(from old: VideoEditProject, to new: VideoEditProject) -> [String] {
        var out: [String] = []
        clips(old.clips, new.clips, &out)
        overlays(old, new, &out)
        audio(old, new, &out)
        subtitles(old.subtitleTracks, new.subtitleTracks, &out)

        func note(_ changed: Bool, _ text: String) { if changed { out.append(text) } }
        note(old.multicamSession != new.multicamSession, "멀티캠 변경")
        note(old.colorEffect != new.colorEffect, "색감 변경")
        note(old.privacyBlur != new.privacyBlur, "프라이버시 블러 변경")
        note(old.graphicLayers != new.graphicLayers, "그래픽 변경")
        note(old.trackedAttachments != new.trackedAttachments, "추적 자막·스티커 변경")
        note(old.dynamicReframe != new.dynamicReframe, "인물 추적 화면 변경")
        note(old.aspectPreset != new.aspectPreset || old.cropFocusX != new.cropFocusX
            || old.mixedSourceFit != new.mixedSourceFit, "화면 비율·맞춤 변경")
        note(old.resolutionPreset != new.resolutionPreset, "해상도 변경")
        note(old.exportOptions != new.exportOptions, "내보내기 설정 변경")
        note(old.mediaBin != new.mediaBin, "미디어 보관함 변경")
        note(old.sourceMarks != new.sourceMarks, "원본 표시 구간 변경")
        note(old.footageIndex != new.footageIndex, "장면 분석 갱신")
        note(old.title != new.title, "프로젝트 이름 변경")
        note(old.useProxiesForPreview != new.useProxiesForPreview, "미리보기 설정 변경")
        return out.isEmpty ? ["프로젝트 변경"] : out
    }

    private static func clips(_ old: [VideoClipSegment], _ new: [VideoClipSegment], _ out: inout [String]) {
        guard old != new else { return }
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let after = Set(new.map(\.id))
        let added = new.filter { before[$0.id] == nil }.count
        let removed = old.filter { !after.contains($0.id) }.count
        let length = { (clips: [VideoClipSegment]) in clips.reduce(0) { $0 + $1.effectiveDuration } }
        if new.count > old.count, !old.isEmpty, abs(length(old) - length(new)) < 0.01 {
            out.append("클립 분할 (\(old.count)개 → \(new.count)개)")
            return
        }
        if added > 0, removed > 0 { out.append("클립 교체 (\(old.count)개 → \(new.count)개)") }
        else if added > 0 { out.append("클립 \(added)개 추가") }
        else if removed > 0 { out.append("클립 \(removed)개 삭제") }
        else if old.map(\.id) != new.map(\.id) { out.append("클립 순서 변경") }

        let pairs = new.compactMap { clip in before[clip.id].map { ($0, clip) } }.filter { $0.0 != $0.1 }
        func note(_ text: String, _ changed: (VideoClipSegment, VideoClipSegment) -> Bool) {
            let count = pairs.filter { changed($0.0, $0.1) }.count
            if count > 0 { out.append(count == 1 ? text : "\(text) (클립 \(count)개)") }
        }
        note("클립 길이 조절") { $0.sourceStart != $1.sourceStart || $0.sourceEnd != $1.sourceEnd }
        note("클립 속도 변경") { $0.playbackRate != $1.playbackRate || $0.speedCurve != $1.speedCurve }
        note("클립 음량·페이드 변경") {
            $0.volume != $1.volume || $0.isMuted != $1.isMuted
                || $0.fadeInDuration != $1.fadeInDuration || $0.fadeOutDuration != $1.fadeOutDuration
                || $0.fadeInFloor != $1.fadeInFloor || $0.fadeOutFloor != $1.fadeOutFloor
        }
        note("화면 전환 변경") { $0.transitionIn != $1.transitionIn }
        note("클립 효과·속성 변경") { a, b in
            var same = a
            same.sourceStart = b.sourceStart; same.sourceEnd = b.sourceEnd
            same.playbackRate = b.playbackRate; same.speedCurve = b.speedCurve
            same.volume = b.volume; same.isMuted = b.isMuted
            same.fadeInDuration = b.fadeInDuration; same.fadeOutDuration = b.fadeOutDuration
            same.fadeInFloor = b.fadeInFloor; same.fadeOutFloor = b.fadeOutFloor
            same.transitionIn = b.transitionIn
            return same != b
        }
    }

    private static func overlays(_ old: VideoEditProject, _ new: VideoEditProject, _ out: inout [String]) {
        guard old.overlayClips != new.overlayClips else { return }
        let a = old.videoLanes, b = new.videoLanes
        var ids = b.map(\.id)
        ids += a.map(\.id).filter { !ids.contains($0) }
        let start = out.count
        for id in ids {
            let was = a.first { $0.id == id }?.items ?? []
            let now = b.first { $0.id == id }?.items ?? []
            guard was != now else { continue }
            let number = (b.firstIndex { $0.id == id } ?? a.firstIndex { $0.id == id } ?? 0) + 2
            out.append("V\(number) " + countChange(was.count, now.count, "오버레이"))
        }
        if out.count == start { out.append("영상 트랙 순서 변경") }
    }

    private static func audio(_ old: VideoEditProject, _ new: VideoEditProject, _ out: inout [String]) {
        if old.audioTracks != new.audioTracks {
            out.append(countChange(old.audioTracks.count, new.audioTracks.count, "오디오 클립"))
        }
        if old.bgmTrack != new.bgmTrack {
            out.append(old.bgmTrack == nil ? "배경음악 추가" : new.bgmTrack == nil ? "배경음악 삭제" : "배경음악 변경")
        }
        if old.dubbingTrack != new.dubbingTrack {
            out.append(old.dubbingTrack == nil ? "더빙 추가" : new.dubbingTrack == nil ? "더빙 삭제" : "더빙 변경")
        }
        if old.dubbing != new.dubbing { out.append("더빙 설정 변경") }
    }

    private static func subtitles(_ old: [EditableSubtitleTrack], _ new: [EditableSubtitleTrack], _ out: inout [String]) {
        guard old != new else { return }
        if old.count != new.count { out.append(countChange(old.count, new.count, "자막 트랙")); return }
        let a = old.flatMap(\.cues), b = new.flatMap(\.cues)
        guard a != b else { out.append("자막 트랙 설정 변경"); return }
        if a.count != b.count { out.append(countChange(a.count, b.count, "자막")); return }
        let before = Dictionary(a.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        let changed = b.filter { before[$0.id] != $0 }
        if changed.count == 1, let cue = changed.first, before[cue.id]?.text != cue.text {
            out.append("자막 수정: “\(cue.text.replacingOccurrences(of: "\n", with: " ").prefix(24))”")
        } else {
            out.append(changed.isEmpty ? "자막 순서 변경" : "자막 \(changed.count)개 수정")
        }
    }

    private static func countChange(_ old: Int, _ new: Int, _ noun: String) -> String {
        new > old ? "\(noun) \(new - old)개 추가" : new < old ? "\(noun) \(old - new)개 삭제" : "\(noun) 변경"
    }
}
