import Foundation

// MARK: - 인물 스캔 결과 버전닝 아카이브 (VideoLingoCore)

/// 특정 시점의 인물 스캔 결과(얼굴·목소리·매핑·병합/분리 편집 상태 및 스캔 설정)를 보존하는 버전 스냅샷입니다.
public struct PersonScanVersion: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let versionNumber: Int
    public var label: String
    public var note: String
    public let createdAt: Date
    public let sourcePaths: [String]
    public let recognitionMode: PersonRecognitionMode
    public let sensitivity: Double
    public let capturePadSeconds: Double
    public let captureMinDuration: Double
    public let captureBoundaryMode: PersonCaptureBoundaryMode
    public internal(set) var people: [RecognizedPerson]
    public let facePeople: [RecognizedPerson]
    public let voicePeople: [RecognizedPerson]
    public let faceVoiceMappings: [PersonStoryEngine.FaceVoiceMappingCandidate]
    public let selectedPersonIDs: [UUID]
    public let isAutoSaved: Bool

    public var versionTag: String { "v\(versionNumber)" }
    public var personCount: Int { people.count }
    public var totalAppearanceCount: Int { people.reduce(0) { $0 + $1.appearances.count } }

    public init(
        id: UUID = UUID(),
        versionNumber: Int,
        label: String,
        note: String = "",
        createdAt: Date = Date(),
        sourcePaths: [String] = [],
        recognitionMode: PersonRecognitionMode = .face,
        sensitivity: Double = 0.24,
        capturePadSeconds: Double = 0.4,
        captureMinDuration: Double = 0.8,
        captureBoundaryMode: PersonCaptureBoundaryMode = .fixedTime,
        people: [RecognizedPerson],
        facePeople: [RecognizedPerson] = [],
        voicePeople: [RecognizedPerson] = [],
        faceVoiceMappings: [PersonStoryEngine.FaceVoiceMappingCandidate] = [],
        selectedPersonIDs: [UUID] = [],
        isAutoSaved: Bool = false
    ) {
        self.id = id
        self.versionNumber = max(1, versionNumber)
        self.label = label
        self.note = note
        self.createdAt = createdAt
        self.sourcePaths = sourcePaths
        self.recognitionMode = recognitionMode
        self.sensitivity = sensitivity
        self.capturePadSeconds = capturePadSeconds
        self.captureMinDuration = captureMinDuration
        self.captureBoundaryMode = captureBoundaryMode
        self.people = people
        self.facePeople = facePeople
        self.voicePeople = voicePeople
        self.faceVoiceMappings = faceVoiceMappings
        self.selectedPersonIDs = selectedPersonIDs
        self.isAutoSaved = isAutoSaved
    }
}

/// 단일 프로젝트/영상에 대한 인물 스캔 버전 이력 전체를 관리하는 아카이브 컨테이너입니다.
public struct PersonScanVersionArchive: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public static let maxStoredVersions = 50

    public var schemaVersion: Int
    public var nextVersionNumber: Int
    public var activeVersionID: UUID?
    /// 최신 버전이 앞에 오도록 정렬된 스냅샷 목록입니다.
    public var versions: [PersonScanVersion]

    public init(
        schemaVersion: Int = PersonScanVersionArchive.currentSchemaVersion,
        nextVersionNumber: Int = 1,
        activeVersionID: UUID? = nil,
        versions: [PersonScanVersion] = []
    ) {
        self.schemaVersion = schemaVersion
        let maxExisting = versions.map(\.versionNumber).max() ?? 0
        self.nextVersionNumber = max(nextVersionNumber, maxExisting + 1)
        self.activeVersionID = activeVersionID
        self.versions = versions.sorted { $0.versionNumber > $1.versionNumber }
    }

    public var latestVersion: PersonScanVersion? {
        versions.first
    }

    public var activeVersion: PersonScanVersion? {
        if let id = activeVersionID, let hit = versions.first(where: { $0.id == id }) {
            return hit
        }
        return versions.first
    }

    public func version(id: UUID) -> PersonScanVersion? {
        versions.first { $0.id == id }
    }

    /// 새 버전을 단조 증가하는 버전 번호(`v1`, `v2`, `v3`…)로 저장하고 활성 버전으로 지정합니다.
    @discardableResult
    public mutating func appendVersion(
        label: String? = nil,
        note: String = "",
        createdAt: Date = Date(),
        sourcePaths: [String] = [],
        recognitionMode: PersonRecognitionMode,
        sensitivity: Double,
        capturePadSeconds: Double,
        captureMinDuration: Double,
        captureBoundaryMode: PersonCaptureBoundaryMode,
        people: [RecognizedPerson],
        facePeople: [RecognizedPerson] = [],
        voicePeople: [RecognizedPerson] = [],
        faceVoiceMappings: [PersonStoryEngine.FaceVoiceMappingCandidate] = [],
        selectedPersonIDs: [UUID] = [],
        isAutoSaved: Bool = false
    ) -> PersonScanVersion {
        let verNum = max(nextVersionNumber, (versions.map(\.versionNumber).max() ?? 0) + 1)
        nextVersionNumber = verNum + 1

        let trimmedLabel = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel: String
        if !trimmedLabel.isEmpty {
            resolvedLabel = trimmedLabel
        } else if isAutoSaved {
            resolvedLabel = "자동 스캔 (\(recognitionMode.title))"
        } else {
            resolvedLabel = "저장 스냅샷 (\(people.count)명)"
        }

        let snapshot = PersonScanVersion(
            versionNumber: verNum,
            label: resolvedLabel,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAt: createdAt,
            sourcePaths: sourcePaths,
            recognitionMode: recognitionMode,
            sensitivity: sensitivity,
            capturePadSeconds: capturePadSeconds,
            captureMinDuration: captureMinDuration,
            captureBoundaryMode: captureBoundaryMode,
            people: people,
            facePeople: facePeople,
            voicePeople: voicePeople,
            faceVoiceMappings: faceVoiceMappings,
            selectedPersonIDs: selectedPersonIDs,
            isAutoSaved: isAutoSaved
        )

        versions.insert(snapshot, at: 0)
        if versions.count > Self.maxStoredVersions {
            versions = Array(versions.prefix(Self.maxStoredVersions))
        }
        activeVersionID = snapshot.id
        return snapshot
    }

    public mutating func renameVersion(id: UUID, label: String, note: String) {
        guard let idx = versions.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            versions[idx].label = trimmed
        }
        versions[idx].note = note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 저장된 버전의 한 사람에게 이름과 정보를 붙입니다. 그 버전에 없는 사람이면 false입니다.
    public mutating func setProfile(versionID: UUID, personID: UUID, name: String, profile: PersonProfile?) -> Bool {
        guard let v = versions.firstIndex(where: { $0.id == versionID }),
              let p = versions[v].people.firstIndex(where: { $0.id == personID }) else { return false }
        versions[v].people[p].name = name
        versions[v].people[p].profile = profile
        return true
    }

    public mutating func deleteVersion(id: UUID) {
        versions.removeAll { $0.id == id }
        if activeVersionID == id {
            activeVersionID = versions.first?.id
        }
    }

    public static func encode(_ archive: PersonScanVersionArchive) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(archive)
    }

    public static func decode(_ data: Data) throws -> PersonScanVersionArchive {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PersonScanVersionArchive.self, from: data)
    }
}

// MARK: - 인물 설정 · 민감도 기본값 및 사용자 프리셋

/// 인물 인식·민감도·캡쳐 길이·스토리 기본 설정 스냅샷입니다.
public struct PersonCapturePreferences: Codable, Sendable, Equatable {
    public var recognitionMode: PersonRecognitionMode
    public var sensitivity: Double
    public var capturePadSeconds: Double
    public var captureMinDuration: Double
    public var captureBoundaryMode: PersonCaptureBoundaryMode
    public var storyTargetDuration: TimeInterval
    public var storyTransition: VideoTransitionType
    public var storyAutoFrame: Bool

    public init(
        recognitionMode: PersonRecognitionMode = .face,
        sensitivity: Double = 0.24,
        capturePadSeconds: Double = 0.4,
        captureMinDuration: Double = 0.8,
        captureBoundaryMode: PersonCaptureBoundaryMode = .fixedTime,
        storyTargetDuration: TimeInterval = 60,
        storyTransition: VideoTransitionType = .crossDissolve,
        storyAutoFrame: Bool = false
    ) {
        self.recognitionMode = recognitionMode
        self.sensitivity = min(0.45, max(0.12, sensitivity.isFinite ? sensitivity : 0.24))
        self.capturePadSeconds = min(5.0, max(0.0, capturePadSeconds.isFinite ? capturePadSeconds : 0.4))
        self.captureMinDuration = min(10.0, max(0.5, captureMinDuration.isFinite ? captureMinDuration : 0.8))
        self.captureBoundaryMode = captureBoundaryMode
        self.storyTargetDuration = max(0, storyTargetDuration.isFinite ? storyTargetDuration : 60)
        self.storyTransition = storyTransition
        self.storyAutoFrame = storyAutoFrame
    }
}

/// 이름 붙여 저장하고 원클릭으로 불러오는 인물 설정 · 민감도 프리셋입니다.
public struct PersonCaptureSettingsPreset: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var preferences: PersonCapturePreferences
    public let createdAt: Date
    public let isBuiltIn: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        preferences: PersonCapturePreferences,
        createdAt: Date = Date(),
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.preferences = preferences
        self.createdAt = createdAt
        self.isBuiltIn = isBuiltIn
    }

    public static let builtInPresets: [PersonCaptureSettingsPreset] = [
        PersonCaptureSettingsPreset(
            id: UUID(uuidString: "A1000001-0000-4000-8000-000000000001")!,
            name: "기본 균형",
            preferences: PersonCapturePreferences(
                recognitionMode: .face, sensitivity: 0.24, capturePadSeconds: 0.4,
                captureMinDuration: 0.8, captureBoundaryMode: .fixedTime
            ),
            isBuiltIn: true
        ),
        PersonCaptureSettingsPreset(
            id: UUID(uuidString: "A1000001-0000-4000-8000-000000000002")!,
            name: "엄격 분리",
            preferences: PersonCapturePreferences(
                recognitionMode: .face, sensitivity: 0.18, capturePadSeconds: 0.4,
                captureMinDuration: 0.8, captureBoundaryMode: .fixedTime
            ),
            isBuiltIn: true
        ),
        PersonCaptureSettingsPreset(
            id: UUID(uuidString: "A1000001-0000-4000-8000-000000000003")!,
            name: "관대 병합",
            preferences: PersonCapturePreferences(
                recognitionMode: .face, sensitivity: 0.32, capturePadSeconds: 0.6,
                captureMinDuration: 1.0, captureBoundaryMode: .fixedTime
            ),
            isBuiltIn: true
        ),
        PersonCaptureSettingsPreset(
            id: UUID(uuidString: "A1000001-0000-4000-8000-000000000004")!,
            name: "대사 끝 인터뷰",
            preferences: PersonCapturePreferences(
                recognitionMode: .faceAndVoice, sensitivity: 0.24, capturePadSeconds: 0.4,
                captureMinDuration: 1.0, captureBoundaryMode: .dialogueSentence
            ),
            isBuiltIn: true
        )
    ]
}

// MARK: - 만들어진 클립 스토리 저장 · 관리 보관함

/// 사용자가 생성·편집한 클립 스토리보드(`PersonStoryDraft`)를 이름·메모·고정 상태와 함께 영구 보관하는 모델입니다.
public struct SavedClipStory: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var note: String
    public let createdAt: Date
    public var updatedAt: Date
    public var isPinned: Bool
    public var autoFrameFace: Bool
    public var draft: PersonStoryDraft

    public var beatCount: Int { draft.beats.count }
    public var totalDuration: TimeInterval { draft.totalDuration }
    public var uniqueSpeakerNames: [String] {
        var seen: Set<String> = []
        return draft.beats.compactMap { beat in
            let n = beat.personName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !n.isEmpty, seen.insert(n).inserted else { return nil }
            return n
        }
    }

    public init(
        id: UUID = UUID(),
        name: String,
        note: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        isPinned: Bool = false,
        autoFrameFace: Bool = false,
        draft: PersonStoryDraft
    ) {
        self.id = id
        self.name = name
        self.note = note
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isPinned = isPinned
        self.autoFrameFace = autoFrameFace
        self.draft = draft
    }
}

/// 단일 영상/프로젝트에 저장된 클립 스토리 보관함 컨테이너입니다.
public struct SavedClipStoryLibrary: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public static let maxStoredStories = 100

    public var schemaVersion: Int
    public var stories: [SavedClipStory]

    public init(
        schemaVersion: Int = SavedClipStoryLibrary.currentSchemaVersion,
        stories: [SavedClipStory] = []
    ) {
        self.schemaVersion = schemaVersion
        self.stories = Self.sortedStories(stories)
    }

    @discardableResult
    public mutating func save(
        draft: PersonStoryDraft,
        name: String? = nil,
        note: String = "",
        autoFrameFace: Bool = false,
        now: Date = Date()
    ) -> SavedClipStory {
        let trimmedName = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty
            ? (draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "클립 스토리 #\(stories.count + 1)" : draft.title)
            : trimmedName
        let item = SavedClipStory(
            name: resolvedName,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAt: now,
            updatedAt: now,
            isPinned: false,
            autoFrameFace: autoFrameFace,
            draft: draft
        )
        stories.insert(item, at: 0)
        stories = Self.sortedStories(stories)
        if stories.count > Self.maxStoredStories {
            stories = Array(stories.prefix(Self.maxStoredStories))
        }
        return item
    }

    public mutating func rename(id: UUID, name: String, note: String, now: Date = Date()) {
        guard let idx = stories.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { stories[idx].name = trimmed }
        stories[idx].note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        stories[idx].updatedAt = now
        stories = Self.sortedStories(stories)
    }

    public mutating func togglePin(id: UUID) {
        guard let idx = stories.firstIndex(where: { $0.id == id }) else { return }
        stories[idx].isPinned.toggle()
        stories = Self.sortedStories(stories)
    }

    @discardableResult
    public mutating func duplicate(id: UUID, now: Date = Date()) -> SavedClipStory? {
        guard let original = stories.first(where: { $0.id == id }) else { return nil }
        let copy = SavedClipStory(
            name: "\(original.name) 복사본",
            note: original.note,
            createdAt: now,
            updatedAt: now,
            isPinned: false,
            autoFrameFace: original.autoFrameFace,
            draft: original.draft
        )
        stories.insert(copy, at: 0)
        stories = Self.sortedStories(stories)
        return copy
    }

    public mutating func delete(id: UUID) {
        stories.removeAll { $0.id == id }
    }

    private static func sortedStories(_ list: [SavedClipStory]) -> [SavedClipStory] {
        list.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    public static func encode(_ library: SavedClipStoryLibrary) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(library)
    }

    public static func decode(_ data: Data) throws -> SavedClipStoryLibrary {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SavedClipStoryLibrary.self, from: data)
    }
}
