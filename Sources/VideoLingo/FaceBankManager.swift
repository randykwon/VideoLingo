import AppKit
import Observation
import UniformTypeIdentifiers
import VideoLingoCore

/// 인물 뱅크 보관함. 모든 프로젝트가 함께 쓰며 이 Mac의
/// `~/Library/Application Support/VideoLingo/FaceBank`에만 저장합니다(`bank.json`과 얼굴마다 사진 한 장).
@MainActor
@Observable
final class FaceBankManager {
    static let shared = FaceBankManager()
    private static let autoSaveKey = "VideoLingo.faceBank.autoSave"

    private(set) var bank = FaceBank()
    private(set) var isLoaded = false
    private(set) var isImporting = false
    private(set) var status = ""
    private(set) var error: String?
    /// 스캔할 때마다 새 얼굴을 저장합니다. 얼굴 전용 모델이 없으면 같은 사람을 못 알아봐 저장하지 않습니다.
    var autoSaves: Bool { didSet { UserDefaults.standard.set(autoSaves, forKey: Self.autoSaveKey) } }

    @ObservationIgnored let folder: URL
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?
    /// 더 새로운 앱이 만든 뱅크이거나 읽을 수 없는 상태면 덮어쓰지 않습니다.
    private(set) var isLocked = false
    @ObservationIgnored private var unconvertible: Set<UUID> = []
    @ObservationIgnored private let images = NSCache<NSUUID, NSImage>()

    init(folder: URL = .applicationSupportDirectory.appending(path: "VideoLingo/FaceBank", directoryHint: .isDirectory)) {
        self.folder = folder
        autoSaves = UserDefaults.standard.object(forKey: Self.autoSaveKey) as? Bool ?? true
    }

    private var file: URL { folder.appending(path: "bank.json") }
    private nonisolated static func photo(_ id: UUID, in folder: URL) -> URL { folder.appending(path: "\(id.uuidString).jpg") }

    // MARK: - 읽기와 쓰기

    private enum Loaded: Sendable { case bank(FaceBank), empty, newer, unreadable(String), damaged(String) }

    /// 처음 쓸 때 한 번만 읽습니다.
    func load() async {
        if isLoaded { return }
        if loading == nil {
            let file = file
            loading = Task {
                let result = await Task.detached(priority: .userInitiated) { Self.read(file) }.value
                switch result {
                case .bank(let bank): self.bank = bank
                case .empty: break
                case .newer:
                    isLocked = true
                    error = "더 새로운 버전의 앱에서 만든 인물 뱅크입니다. 앱을 업데이트해 주세요."
                case .unreadable(let reason):
                    isLocked = true
                    error = "인물 뱅크를 읽지 못했습니다: \(reason)"
                case .damaged(let name):
                    error = "인물 뱅크 파일이 손상되어 새로 시작합니다. 이전 파일은 \(name)로 남겨 두었습니다."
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
        if let version = try? JSONDecoder().decode(Version.self, from: data).version, version > FaceBank.currentVersion { return .newer }
        if let bank = try? JSONDecoder().decode(FaceBank.self, from: data) { return .bank(bank) }
        let name = "bank-damaged-\(Int(Date.now.timeIntervalSince1970)).json"
        do { try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appending(path: name)) }
        catch { return .unreadable(error.localizedDescription) }
        return .damaged(name)
    }

    /// 바뀐 뱅크를 보여 주고 순서대로 저장합니다. 빠진 얼굴의 사진은 함께 지웁니다.
    private func commit(_ new: FaceBank, photos: [UUID: Data] = [:]) {
        guard !isLocked, new != bank else { return }
        let ids = { (b: FaceBank) in Set(b.people.flatMap(\.faces).map(\.id)) }
        let dropped = ids(bank).subtracting(ids(new))
        bank = new
        if self === Self.shared { PeopleWikiManager.shared.bankChanged() }
        for id in dropped { images.removeObject(forKey: id as NSUUID) }
        let folder = folder, file = file, before = writing
        writing = Task { [weak self] in
            await before?.value
            let failure = await Task.detached(priority: .utility) { () -> String? in
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    for (id, data) in photos { try data.write(to: Self.photo(id, in: folder), options: .atomic) }
                    try JSONEncoder().encode(new).write(to: file, options: .atomic)
                    for id in dropped { try? FileManager.default.removeItem(at: Self.photo(id, in: folder)) }
                    return nil
                } catch { return error.localizedDescription }
            }.value
            if let failure { self?.error = "인물 뱅크를 저장하지 못했습니다: \(failure)" }
        }
    }

    func waitForWrites() async { await writing?.value }

    func image(_ face: FaceBank.Face?) -> NSImage? {
        guard let face else { return nil }
        if let image = images.object(forKey: face.id as NSUUID) { return image }
        guard let image = NSImage(contentsOf: Self.photo(face.id, in: folder)) else { return nil }
        images.setObject(image, forKey: face.id as NSUUID)
        return image
    }

    /// 뱅크를 읽고, 얼굴 모델이 바뀌었으면 저장한 사진으로 특징값을 다시 만듭니다.
    private func prepare() async -> String {
        await load()
        let service = PersonRecognitionService.shared, backend = await service.activeBackendName()
        guard backend.hasPrefix("CoreML"), !isLocked else { return backend }
        let old = bank.people.flatMap(\.faces).filter { $0.backend != backend && !unconvertible.contains($0.id) }
        guard !old.isEmpty else { return backend }
        var vectors: [UUID: [Float]] = [:]
        for face in old {
            guard let data = try? Data(contentsOf: Self.photo(face.id, in: folder)),
                  let found = try? await service.references(.clipboard(data)),
                  let main = found.min(by: { Self.offCenter($0) < Self.offCenter($1) }), main.backend == backend
            else { unconvertible.insert(face.id); continue }
            vectors[face.id] = main.sample.embedding
        }
        var new = bank
        for p in new.people.indices {
            for f in new.people[p].faces.indices {
                if let vector = vectors[new.people[p].faces[f].id] {
                    new.people[p].faces[f].embedding = PersonStoryEngine.l2Normalize(vector)
                    new.people[p].faces[f].backend = backend
                }
            }
        }
        commit(new)
        return backend
    }

    private nonisolated static func offCenter(_ r: PersonRecognitionService.Reference) -> Double {
        hypot(r.sample.faceCenterX - 0.5, r.sample.faceCenterY - 0.5)
    }

    // MARK: - 스캔한 인물

    /// 뱅크에 있는 사람이면 이름과 정보를 붙입니다. 사용자가 붙인 이름은 바꾸지 않습니다.
    func identify(_ people: [RecognizedPerson]) async -> [RecognizedPerson] {
        let backend = await prepare()
        var out = people
        for i in out.indices where out[i].recognitionKind != .voice && out[i].faceBackend == backend && !out[i].centroidEmbedding.isEmpty {
            guard case .person(let id, _) = bank.match([out[i].centroidEmbedding], backend: backend), let known = bank[id] else { continue }
            let mine = FaceBank.cleanName(out[i].name)
            guard mine.isEmpty || known.name.isEmpty || mine == known.name else { continue }
            if mine.isEmpty, known.isNamed { out[i].name = known.name }
            if out[i].profile == nil { out[i].profile = known.profile }
            out[i].bankID = id
        }
        return out
    }

    /// 스캔이 끝나면 부릅니다. 잠깐 스친 얼굴과 누구인지 애매한 얼굴은 저장하지 않습니다.
    func autoSave(_ people: [RecognizedPerson], samples: [FaceSample]) async -> [RecognizedPerson] {
        guard autoSaves, FaceModelManager.shared.hasInstalledCoreMLModel else { return people }
        let links = await store(people, samples: samples, asked: false)
        return people.map { var p = $0; p.bankID = links[p.id] ?? p.bankID; return p }
    }

    /// 사용자가 고른 인물을 저장하고, 인물마다 뱅크의 누구인지 돌려줍니다.
    func save(_ people: [RecognizedPerson], samples: [FaceSample]) async -> [UUID: UUID] {
        await store(people, samples: samples, asked: true)
    }

    private func store(_ people: [RecognizedPerson], samples: [FaceSample], asked: Bool) async -> [UUID: UUID] {
        let backend = await prepare()
        guard !isLocked else { return [:] }
        var faces: [(person: RecognizedPerson, refs: [PersonRecognitionService.Reference])] = []
        for person in people where person.recognitionKind != .voice {
            let refs = await PersonRecognitionService.shared.lookupReferences(person, samples: samples)
                .filter { $0.backend == backend && $0.sample.thumbnailJPEGData != nil }
            if refs.count >= (asked ? 1 : 2) { faces.append((person, refs)) }
        }
        // 여기부터는 기다리지 않으므로 그사이 바뀐 뱅크를 덮어쓰지 않습니다.
        var new = bank, photos: [UUID: Data] = [:], links: [UUID: UUID] = [:], added = 0, updated = 0
        for (person, refs) in faces {
            let vectors = refs.map(\.sample.embedding), id: UUID
            switch new.destination(for: vectors, backend: backend, name: person.name, asked: asked) {
            case .existing(let found): id = found; updated += 1
            case .new: id = UUID(); added += 1
            case .skip: continue
            }
            photos.merge(Self.add(refs, to: id, name: person.name, profile: person.profile,
                                  videos: Self.videos(person), in: &new)) { $1 }
            links[person.id] = id
        }
        commit(new, photos: photos)
        let skipped = people.count { $0.recognitionKind != .voice } - links.count
        status = links.isEmpty && !asked ? "" : "새 얼굴 \(added)명 저장 · 아는 얼굴 \(updated)명"
            + (skipped > 0 ? " · 흐리거나 애매한 \(skipped)명은 뺌" : "")
        return links
    }

    /// 사용자가 이름을 확인한 얼굴들을 저장합니다. 이름이 같거나 닮은 사람이 있으면 그 사람에게 더하고, 다른 이름이 붙은 사람과는 섞지 않습니다.
    func remember(_ refs: [PersonRecognitionService.Reference], name: String, video: String) async {
        await register([Registration(name: name, references: refs, videos: [video])])
    }

    /// 화자와 맞춰 확인한 한 사람입니다.
    struct Registration {
        var name: String
        var references: [PersonRecognitionService.Reference] = []
        var tone: VoiceTone?
        var dubbing: SpeechVoice?
        /// 성문 모델마다의 성문입니다.
        var prints: [String: [Float]] = [:]
        var videos: [String] = []
        /// 뱅크의 누구인지 이미 정했으면 이름이나 얼굴로 다시 찾지 않습니다.
        var person: UUID?
        var profile: PersonProfile?
    }

    /// 이름을 확인한 사람들의 얼굴과 목소리를 등록합니다. 얼굴이 없으면 이름으로 찾아 목소리만 더합니다.
    /// 등록한 사람 수를 돌려줍니다.
    @discardableResult
    func register(_ entries: [Registration]) async -> Int { Set(await enroll(entries).compactMap(\.self)).count }

    /// `register`와 같고, 누구에게 저장했는지 순서대로 돌려줍니다. 저장하지 않은 사람은 nil입니다.
    func enroll(_ entries: [Registration]) async -> [UUID?] {
        let backend = await prepare()
        guard !isLocked else { return entries.map { _ in nil } }
        var new = bank, photos: [UUID: Data] = [:], saved = [UUID?](repeating: nil, count: entries.count)
        for (number, entry) in entries.enumerated() {
            let name = FaceBank.cleanName(entry.name)
            let refs = entry.references.filter { $0.backend == backend && $0.sample.thumbnailJPEGData != nil }
            guard !name.isEmpty, !refs.isEmpty || entry.tone?.isMixed == false || entry.dubbing != nil || !entry.prints.isEmpty else { continue }
            let id: UUID
            if let person = entry.person, new[person] != nil { id = person }
            else if refs.isEmpty {
                // 같은 이름이 둘 이상이면 누구의 목소리인지 알 수 없습니다.
                if let known = new.person(named: name) { id = known.id }
                else if new.people.contains(where: { $0.name == name }) { continue }
                else { id = UUID() }
            } else if case .existing(let found) = new.destination(for: refs.map(\.sample.embedding), backend: backend, name: name, asked: true) { id = found }
            else { id = UUID() }
            photos.merge(Self.add(refs, to: id, name: name, profile: entry.profile, videos: entry.videos, in: &new)) { $1 }
            new.setVoice(tone: entry.tone, dubbing: entry.dubbing, prints: entry.prints, for: id)
            saved[number] = id
        }
        commit(new, photos: photos)
        let count = Set(saved.compactMap(\.self)).count
        if count > 0 { status = "\(count)명의 얼굴과 목소리를 등록했습니다." }
        return saved
    }

    /// 이 얼굴들이 뱅크의 누구인지 찾습니다. 닮은 사람이 둘 이상이면 고르지 않습니다.
    func person(like refs: [PersonRecognitionService.Reference]) async -> FaceBank.Person? {
        let backend = await prepare(), same = refs.filter { $0.backend == backend }
        guard !same.isEmpty, let id = bank.match(same.map(\.sample.embedding), backend: backend).id else { return nil }
        return bank[id]
    }

    private static func videos(_ person: RecognizedPerson) -> [String] {
        var seen = Set<String>()
        return person.appearances.map(\.sourcePath).filter { seen.insert($0).inserted }
    }

    private static func add(_ refs: [PersonRecognitionService.Reference], to id: UUID, name: String = "", profile: PersonProfile? = nil,
                            videos: [String] = [], in bank: inout FaceBank) -> [UUID: Data] {
        // 같은 표본을 여러 번 저장해도 사진 파일이 겹치지 않게 새 번호를 씁니다.
        let faces = refs.map { (FaceBank.Face(backend: $0.backend, quality: $0.sample.captureQuality, embedding: $0.sample.embedding), $0.sample.thumbnailJPEGData) }
        let kept = bank.add(faces.map(\.0), to: id, name: name, profile: profile, videos: videos)
        return Dictionary(uniqueKeysWithValues: faces.compactMap { face, data in kept.contains(face.id) ? data.map { (face.id, $0) } : nil })
    }

    /// 인물 목록에서 붙인 이름을 이름 없는 뱅크 항목에 옮깁니다. 다른 이름이 이미 있으면 false입니다.
    func learnName(_ name: String, for id: UUID) async -> Bool {
        await load()
        guard let known = bank[id] else { return false }
        let name = FaceBank.cleanName(name)
        guard known.name != name, !name.isEmpty else { return true }
        guard known.name.isEmpty else { return false }
        rename(id, to: name)
        return true
    }

    // MARK: - 사진

    static func isPhoto(_ url: URL) -> Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true }

    func choosePhotos(for person: UUID? = nil) {
        let panel = NSOpenPanel()
        panel.message = "인물 뱅크에 저장할 사진을 고르세요. 사진은 이 Mac 밖으로 보내지 않습니다."
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.prompt = "추가"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await addPhotos(urls, to: person) }
    }

    /// 사진 속 얼굴을 저장합니다. `person`을 주면 그 사람의 얼굴로, 아니면 아는 사람을 찾아 넣거나 새 사람으로 넣습니다.
    func addPhotos(_ urls: [URL], to person: UUID? = nil) async {
        guard !isImporting, !urls.isEmpty else { return }
        isImporting = true
        error = nil
        defer { isImporting = false }
        let backend = await prepare()
        guard !isLocked else { return }
        var saved = 0, missed: [String] = []
        for (i, url) in urls.enumerated() {
            status = "사진에서 얼굴을 찾는 중… (\(i + 1)/\(urls.count))"
            var refs = ((try? await PersonRecognitionService.shared.references(.file(url))) ?? [])
                .filter { $0.backend == backend && $0.sample.thumbnailJPEGData != nil }
            var new = bank, photos: [UUID: Data] = [:]
            if let person {
                guard new[person] != nil else { break }
                // 여러 명이 있는 사진은 이 사람과 가장 닮은 얼굴만 씁니다.
                if refs.count > 1 { refs = refs.filter { new.match([$0.sample.embedding], backend: backend).id == person } }
                if let face = refs.first { photos = Self.add([face], to: person, in: &new) }
            } else {
                for face in refs {
                    let id: UUID = if case .existing(let found) = new.destination(for: [face.sample.embedding], backend: backend, asked: true) { found } else { UUID() }
                    photos.merge(Self.add([face], to: id, in: &new)) { $1 }
                }
            }
            if refs.isEmpty { missed.append(url.lastPathComponent) } else { saved += person == nil ? refs.count : 1 }
            commit(new, photos: photos)
        }
        status = saved > 0 ? "얼굴 \(saved)개를 저장했습니다." : ""
        if !missed.isEmpty { error = "저장할 얼굴을 찾지 못한 사진: " + missed.joined(separator: ", ") }
    }

    // MARK: - 관리

    func rename(_ id: UUID, to name: String) { edit { $0.rename(id, to: name) } }
    func setProfile(_ profile: PersonProfile?, for id: UUID) {
        edit { bank in
            guard let i = bank.people.firstIndex(where: { $0.id == id }), bank.people[i].profile != profile else { return }
            bank.people[i].profile = profile
            bank.people[i].updatedAt = .now
        }
    }
    @discardableResult func merge(_ ids: Set<UUID>) -> UUID? {
        let kept = edit { $0.merge(ids) }
        if let kept, self === Self.shared { Task { await PeopleWikiManager.shared.merge(ids, into: kept) } }
        return kept
    }
    func removeFace(_ face: UUID, from id: UUID) { edit { $0.removeFace(face, from: id) } }
    func setVoice(_ voice: SpeechVoice, for id: UUID) { edit { $0.setVoice(dubbing: voice, for: id) } }
    func removeVoice(of id: UUID) { edit { $0.removeVoice(of: id) } }
    func remove(_ ids: Set<UUID>) {
        edit { $0.people.removeAll { ids.contains($0.id) } }
        guard !isLocked, self === Self.shared else { return }
        Task { await PeopleWikiManager.shared.remove(ids) }
    }

    @discardableResult private func edit<T>(_ change: (inout FaceBank) -> T) -> T {
        var new = bank
        let result = change(&new)
        commit(new)
        return result
    }

    /// 이 사람이 나오는 영상을 찾을 때 쓸 얼굴들.
    func references(_ id: UUID) async -> [PersonRecognitionService.Reference] {
        let backend = await prepare()
        return (bank[id]?.faces ?? []).filter { $0.backend == backend }.map {
            .init(sample: FaceSample(sourcePath: "", sourceDuration: 1, timestamp: 0, captureQuality: $0.quality, embedding: $0.embedding), backend: backend)
        }
    }

    func similar(to id: UUID) -> [FaceBank.Person] {
        bank[id]?.faces.first.map { bank.similar(to: id, backend: $0.backend) } ?? []
    }
}

private extension FaceBank.Match {
    var id: UUID? { if case .person(let id, _) = self { id } else { nil } }
}
