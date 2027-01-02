import AppKit
import Observation
import VideoLingoCore

/// 인물 위키 보관함입니다. 얼굴 뱅크와 같은 폴더에 두며 이 Mac에만 저장합니다.
/// `wiki.json`이 원본이고 `clips`(영상)·`voices`(목소리)에 파일을 둡니다. `pages`의 마크다운은 그때그때 새로 쓰는 읽기용 사본입니다.
@MainActor @Observable
final class PeopleWikiManager {
    static let shared = PeopleWikiManager()

    private(set) var wiki = PeopleWiki()
    private(set) var isLoaded = false
    private(set) var isLocked = false
    private(set) var error: String?
    /// 열어 달라고 부탁받은 일입니다. 창을 띄우는 쪽이 보고 처리합니다.
    var request: PeopleWikiCommand?
    var selection: UUID?
    /// 위키를 연 편집 화면입니다. 클립을 넣고 편집 모델을 쓸 때 씁니다.
    @ObservationIgnored weak var app: AppModel?

    @ObservationIgnored let bank: FaceBankManager
    @ObservationIgnored let folder: URL
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?
    @ObservationIgnored private var documents: Task<Void, Never>?

    init(bank: FaceBankManager = .shared) {
        self.bank = bank
        folder = bank.folder
    }

    private var file: URL { folder.appending(path: "wiki.json") }
    var pagesFolder: URL { folder.appending(path: "pages", directoryHint: .isDirectory) }
    func video(_ clip: UUID) -> URL { folder.appending(path: "clips/\(clip.uuidString).mp4") }
    func voice(_ clip: UUID) -> URL { folder.appending(path: "voices/\(clip.uuidString).m4a") }

    // MARK: 읽기와 쓰기

    private enum Loaded: Sendable { case wiki(PeopleWiki), empty, newer, unreadable(String), damaged(String) }

    func load() async {
        await bank.load()
        if isLoaded { return }
        if loading == nil {
            let file = file
            loading = Task {
                switch await Task.detached(priority: .userInitiated, operation: { Self.read(file) }).value {
                case .wiki(let wiki): self.wiki = wiki
                case .empty: break
                case .newer: isLocked = true; error = "더 새로운 버전의 앱에서 만든 인물 위키입니다. 앱을 업데이트해 주세요."
                case .unreadable(let reason): isLocked = true; error = "인물 위키를 읽지 못했습니다: \(reason)"
                case .damaged(let name): error = "인물 위키 파일이 손상되어 새로 시작합니다. 이전 파일은 \(name)로 남겨 두었습니다."
                }
                isLoaded = true
            }
        }
        await loading?.value
    }

    private nonisolated static func read(_ file: URL) -> Loaded {
        guard FileManager.default.fileExists(atPath: file.path) else { return .empty }
        let data: Data
        do { data = try Data(contentsOf: file) } catch { return .unreadable(error.localizedDescription) }
        struct Version: Decodable { let version: Int }
        if let version = try? JSONDecoder().decode(Version.self, from: data).version, version > PeopleWiki.currentVersion { return .newer }
        if let wiki = try? JSONDecoder().decode(PeopleWiki.self, from: data) { return .wiki(wiki) }
        let name = "wiki-damaged-\(Int(Date.now.timeIntervalSince1970)).json"
        do { try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appending(path: name)) } catch { return .unreadable(error.localizedDescription) }
        return .damaged(name)
    }

    /// 바꾼 위키를 순서대로 저장합니다. `dropped`의 파일은 저장이 끝난 뒤에 지웁니다.
    private func commit(_ new: PeopleWiki, dropping dropped: [UUID] = []) {
        guard isLoaded, !isLocked else { return }
        let files = dropped.flatMap { [video($0), voice($0)] }
        guard new != wiki || !files.isEmpty else { return }
        wiki = new
        let folder = folder, file = file, before = writing
        writing = Task { [weak self] in
            await before?.value
            let failure = await Task.detached(priority: .utility) { () -> String? in
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try JSONEncoder().encode(new).write(to: file, options: .atomic)
                    for url in files { try? FileManager.default.removeItem(at: url) }
                    return nil
                } catch { return error.localizedDescription }
            }.value
            if let failure { self?.error = "인물 위키를 저장하지 못했습니다: \(failure)" }
        }
        bankChanged()
    }

    /// 잇달아 바뀌면 마지막 것만 문서로 씁니다.
    func bankChanged() {
        documents?.cancel()
        documents = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await writeDocuments()
        }
    }

    func waitForWrites() async {
        await bank.waitForWrites()
        await writing?.value
        documents?.cancel()
        await writeDocuments()
    }

    private func writeDocuments() async {
        await load()
        guard !isLocked, !bank.isLocked else { return }
        let wiki = wiki, people = bank.bank, folder = pagesFolder
        await Task.detached(priority: .utility) {
            let files = wiki.documents(people)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let wanted = Set(files.keys.map { $0.precomposedStringWithCanonicalMapping })
            // 이름이 바뀌거나 지운 사람의 문서만 치웁니다. 사용자가 넣어 둔 다른 문서는 건드리지 않습니다.
            for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "md" {
                guard !wanted.contains(url.lastPathComponent.precomposedStringWithCanonicalMapping), let text = try? String(contentsOf: url, encoding: .utf8),
                      text.prefix(60).contains(/^---\nid: [0-9A-F\-]{36}\n/) else { continue }
                try? FileManager.default.removeItem(at: url)
            }
            for (name, text) in files {
                let url = folder.appending(path: name)
                if (try? String(contentsOf: url, encoding: .utf8)) != text { try? text.write(to: url, atomically: true, encoding: .utf8) }
            }
        }.value
    }

    // MARK: 바꾸기

    func edit(_ id: UUID, _ what: String, _ change: (inout PeopleWiki.Page) -> Void) {
        guard bank.bank[id] != nil else { return }
        var new = wiki
        new.edit(id, what, change)
        commit(new)
    }

    /// 클립 파일은 먼저 `video`·`voice` 자리에 만들어 둡니다.
    func add(_ clips: [PeopleWiki.Clip], from source: PeopleWiki.Source, to id: UUID) async {
        await load()
        var new = wiki
        let dropped = new.add(clips, from: source, to: id)
        commit(new, dropping: dropped)
    }

    func removeClip(_ clip: UUID, from id: UUID) {
        var new = wiki
        new.removeClip(clip, from: id)
        commit(new, dropping: [clip])
    }

    func merge(_ ids: Set<UUID>, into kept: UUID) async {
        await load()
        var new = wiki
        let dropped = new.merge(ids, into: kept)
        commit(new, dropping: dropped)
        if let selection, ids.contains(selection) { self.selection = kept }
    }

    func remove(_ ids: Set<UUID>) async {
        await load()
        var new = wiki
        let dropped = new.remove(ids)
        commit(new, dropping: dropped)
        if let selection, ids.contains(selection) { self.selection = nil }
    }

    // MARK: 편집에 쓰기

    /// 클립을 지금 편집 중인 타임라인의 재생 위치에 넣습니다.
    func insert(_ clips: [PeopleWiki.Clip], name: String, into editor: VideoEditorModel) {
        editor.placeClipBankEntries(clips.map { clip in
            let length = clip.end - clip.start
            return ClipBankEntry(sourcePath: video(clip.id).path, name: name, start: 0, end: length, sourceDuration: length)
        }, .insert)
    }
}
