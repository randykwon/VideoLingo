import Foundation

// MARK: - 편집용 영상뱅크 · BGM 뱅크 영구 소재 라이브러리 모델

public enum EditorBankKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case video
    case bgm

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .video: "영상뱅크"
        case .bgm: "BGM 뱅크"
        }
    }

    public var symbol: String {
        switch self {
        case .video: "film.stack"
        case .bgm: "music.note.list"
        }
    }
}

public enum VideoBankCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case all
    case intro
    case outro
    case bRoll
    case overlay
    case transition
    case general

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "전체"
        case .intro: "인트로"
        case .outro: "아웃트로"
        case .bRoll: "B-Roll"
        case .overlay: "오버레이"
        case .transition: "전환·효과"
        case .general: "일반"
        }
    }
}

public enum BGMBankCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case all
    case vlog
    case chill
    case upbeat
    case cinematic
    case tech
    case sfx
    case general

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "전체"
        case .vlog: "브이로그"
        case .chill: "차분·로파이"
        case .upbeat: "경쾌·업비트"
        case .cinematic: "시네마틱"
        case .tech: "뉴스·테크"
        case .sfx: "효과음(SFX)"
        case .general: "일반"
        }
    }
}

/// 여러 편집 프로젝트에서 영구적으로 재사용하는 영상·오버레이·BGM 소재 항목입니다.
public struct EditorBankItem: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var kind: EditorBankKind
    public var sourcePath: String
    public var displayName: String
    /// `VideoBankCategory.rawValue` 또는 `BGMBankCategory.rawValue`.
    public var categoryRaw: String
    public var tags: [String]
    public var isFavorite: Bool
    public var duration: TimeInterval
    public var width: Int
    public var height: Int
    public var codecName: String
    public var isImage: Bool
    public var useCount: Int
    public var addedAt: Date

    public init(
        id: UUID = UUID(),
        kind: EditorBankKind,
        sourcePath: String,
        displayName: String? = nil,
        categoryRaw: String? = nil,
        tags: [String] = [],
        isFavorite: Bool = false,
        duration: TimeInterval = 5.0,
        width: Int = 0,
        height: Int = 0,
        codecName: String = "",
        isImage: Bool = false,
        useCount: Int = 0,
        addedAt: Date = .now
    ) {
        self.id = id
        self.kind = kind
        self.sourcePath = sourcePath
        let url = URL(fileURLWithPath: sourcePath)
        self.displayName = displayName ?? url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.lowercased()
        let detectedImage = isImage || (kind == .video && ["png", "jpg", "jpeg", "webp", "heic", "tiff"].contains(ext))
        self.isImage = detectedImage
        if let cat = categoryRaw, !cat.isEmpty, cat != "all" {
            self.categoryRaw = cat
        } else {
            self.categoryRaw = kind == .video ? (detectedImage ? VideoBankCategory.overlay.rawValue : VideoBankCategory.bRoll.rawValue) : BGMBankCategory.vlog.rawValue
        }
        self.tags = tags
        self.isFavorite = isFavorite
        self.duration = max(0.2, duration.isFinite ? duration : 5.0)
        self.width = max(0, width)
        self.height = max(0, height)
        self.codecName = codecName
        self.useCount = max(0, useCount)
        self.addedAt = addedAt
    }

    public var sourceURL: URL { URL(fileURLWithPath: sourcePath) }

    public var categoryTitle: String {
        switch kind {
        case .video:
            return (VideoBankCategory(rawValue: categoryRaw) ?? .general).title
        case .bgm:
            return (BGMBankCategory(rawValue: categoryRaw) ?? .general).title
        }
    }

    public var resolutionBadge: String {
        guard kind == .video else { return "" }
        if isImage { return "IMG" }
        guard width > 0, height > 0 else { return "" }
        let longEdge = max(width, height)
        if longEdge >= 3840 { return "4K" }
        if longEdge >= 2560 { return "2.5K" }
        if longEdge >= 1920 { return "1080p" }
        if longEdge >= 1280 { return "720p" }
        return "\(width)×\(height)"
    }
}

public struct EditorAssetBankSnapshot: Codable, Sendable, Equatable {
    public var items: [EditorBankItem]
    public var updatedAt: Date

    public init(items: [EditorBankItem] = [], updatedAt: Date = .now) {
        self.items = items
        self.updatedAt = updatedAt
    }
}

// MARK: - 영상뱅크 · BGM 뱅크 검색/정렬/중복제거 엔진

public enum EditorAssetBankEngine {

    public static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "ts", "m2ts", "wmv",
        "png", "jpg", "jpeg", "webp", "heic"
    ]

    public static let supportedAudioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "aac", "flac", "ogg", "opus", "aiff", "caf"
    ]

    /// 파일명에서 적절한 기본 카테고리를 추론합니다.
    public static func inferCategory(for fileName: String, kind: EditorBankKind, isImage: Bool = false) -> String {
        let lower = fileName.lowercased()
        switch kind {
        case .video:
            if isImage { return VideoBankCategory.overlay.rawValue }
            if lower.contains("intro") || lower.contains("인트로") || lower.contains("오프닝") {
                return VideoBankCategory.intro.rawValue
            }
            if lower.contains("outro") || lower.contains("아웃트로") || lower.contains("엔딩") {
                return VideoBankCategory.outro.rawValue
            }
            if lower.contains("transition") || lower.contains("전환") || lower.contains("효과") {
                return VideoBankCategory.transition.rawValue
            }
            if lower.contains("overlay") || lower.contains("logo") || lower.contains("로고") || lower.contains("구독") {
                return VideoBankCategory.overlay.rawValue
            }
            return VideoBankCategory.bRoll.rawValue

        case .bgm:
            if lower.contains("sfx") || lower.contains("effect") || lower.contains("효과음") || lower.contains("whoosh") || lower.contains("pop") || lower.contains("ding") {
                return BGMBankCategory.sfx.rawValue
            }
            if lower.contains("lofi") || lower.contains("chill") || lower.contains("ambient") || lower.contains("calm") || lower.contains("차분") || lower.contains("로파이") {
                return BGMBankCategory.chill.rawValue
            }
            if lower.contains("upbeat") || lower.contains("happy") || lower.contains("pop") || lower.contains("funk") || lower.contains("경쾌") || lower.contains("신나") {
                return BGMBankCategory.upbeat.rawValue
            }
            if lower.contains("cinema") || lower.contains("epic") || lower.contains("dramatic") || lower.contains("시네마") || lower.contains("웅장") {
                return BGMBankCategory.cinematic.rawValue
            }
            if lower.contains("tech") || lower.contains("news") || lower.contains("corporate") || lower.contains("테크") || lower.contains("뉴스") {
                return BGMBankCategory.tech.rawValue
            }
            return BGMBankCategory.vlog.rawValue
        }
    }

    /// 종류·카테고리·즐겨찾기·검색어로 필터링하고 (즐겨찾기 → 자주 사용 → 최신 순)으로 정렬합니다.
    public static func filter(
        items: [EditorBankItem],
        kind: EditorBankKind,
        categoryRaw: String = "all",
        favoritesOnly: Bool = false,
        searchQuery: String = ""
    ) -> [EditorBankItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return items
            .filter { item in
                guard item.kind == kind else { return false }
                if categoryRaw != "all" && item.categoryRaw != categoryRaw { return false }
                if favoritesOnly && !item.isFavorite { return false }
                if !query.isEmpty {
                    let inName = item.displayName.lowercased().contains(query)
                    let inCat = item.categoryTitle.lowercased().contains(query)
                    let inTags = item.tags.contains { $0.lowercased().contains(query) }
                    if !inName && !inCat && !inTags { return false }
                }
                return true
            }
            .sorted { a, b in
                if a.isFavorite != b.isFavorite { return a.isFavorite }
                if a.useCount != b.useCount { return a.useCount > b.useCount }
                return a.addedAt > b.addedAt
            }
    }

    /// 동일 경로(`sourcePath` + `kind`) 중복을 제외하고 새 항목들을 병합합니다.
    public static func merge(existing: [EditorBankItem], incoming: [EditorBankItem]) -> [EditorBankItem] {
        var seen = Set(existing.map { "\($0.kind.rawValue)|\($0.sourcePath)" })
        var result = existing
        for item in incoming {
            let key = "\(item.kind.rawValue)|\(item.sourcePath)"
            if seen.insert(key).inserted {
                result.append(item)
            }
        }
        return result
    }
}
