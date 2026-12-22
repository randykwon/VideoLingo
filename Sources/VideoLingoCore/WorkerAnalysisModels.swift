import CryptoKit
import Foundation

/// 페어링한 Mac에 맡기는 영상 분석 종류입니다.
public enum WorkerAnalysisKind: String, Codable, Sendable, CaseIterable {
    /// 화면 전환만 찾습니다(자동 컷).
    case cuts
    /// 화면 전환·품질·소리·화면 글자·장면 설명입니다(영상 색인).
    case scenes
    /// 얼굴을 찾아 특징값을 뽑습니다(인물 분석).
    case faces
}

/// 원본 하나에 대한 분석 주문입니다. 영상은 따로 보내고, 원본 경로는 담지 않습니다.
public struct WorkerAnalysisJob: Codable, Sendable, Equatable {
    public struct CutRange: Codable, Sendable, Equatable {
        public var start: Double
        public var duration: Double
        public var threshold: Double

        public init(start: Double, duration: Double, threshold: Double) {
            self.start = start
            self.duration = duration
            self.threshold = threshold
        }
    }

    public struct Range: Codable, Sendable, Equatable {
        public var start: Double
        public var end: Double

        public init(start: Double, end: Double) {
            self.start = start
            self.end = end
        }
    }

    public var kind: WorkerAnalysisKind
    public var duration: Double
    public var cuts: [CutRange]
    public var sounds: Bool
    /// 장면마다 화면 글자와 설명까지 뽑을지입니다.
    public var frames: Bool
    public var ranges: [Range]?
    public var step: Double
    /// 얼굴 특징값은 같은 모델끼리만 비교할 수 있습니다.
    public var faceBackend: String?

    public init(kind: WorkerAnalysisKind, duration: Double, cuts: [CutRange] = [], sounds: Bool = false,
                frames: Bool = false, ranges: [Range]? = nil, step: Double = 0.8, faceBackend: String? = nil) {
        self.kind = kind
        self.duration = duration
        self.cuts = cuts
        self.sounds = sounds
        self.frames = frames
        self.ranges = ranges
        self.step = step
        self.faceBackend = faceBackend
    }
}

/// 워커의 `/health` 응답 중 영상 분석에 필요한 부분입니다. 예전에 설치한 워커에는 `analysis`가 없습니다.
public struct WorkerAnalysisHealth: Codable, Sendable, Equatable {
    public struct Analysis: Codable, Sendable, Equatable {
        public var `protocol`: Int
        public var ready: Bool
        public var checking: Bool
        public var ffmpeg: Bool
        public var faceBackend: String
        public var error: String?

        public init(protocol version: Int = 1, ready: Bool, checking: Bool = false, ffmpeg: Bool = true,
                    faceBackend: String = "", error: String? = nil) {
            self.protocol = version
            self.ready = ready
            self.checking = checking
            self.ffmpeg = ffmpeg
            self.faceBackend = faceBackend
            self.error = error
        }
    }

    public var analysis: Analysis?

    public init(analysis: Analysis?) { self.analysis = analysis }
}

/// 워커가 주어진 분석을 맡을 수 있는지입니다.
public enum WorkerAnalysisReadiness: Sendable, Equatable {
    case ready
    case checking
    case offline
    /// 분석 기능이 생기기 전에 설치한 워커입니다. 설치 명령을 한 번 더 실행해야 합니다.
    case needsReinstall
    case needsFFmpeg
    case differentFaceModel
    case failed(String)

    /// `health`가 nil이면 응답하지 않은 것입니다. `kind`가 nil이면 분석을 하나라도 할 수 있는지 봅니다.
    public init(health: WorkerAnalysisHealth?, kind: WorkerAnalysisKind? = nil, faceBackend: String? = nil) {
        guard let health else { self = .offline; return }
        guard let info = health.analysis, info.protocol == 1 else { self = .needsReinstall; return }
        guard info.ready else {
            self = info.checking ? .checking : .failed(info.error ?? "")
            return
        }
        switch kind {
        case .faces where faceBackend != nil && faceBackend != info.faceBackend: self = .differentFaceModel
        case .cuts where !info.ffmpeg, .scenes where !info.ffmpeg: self = .needsFFmpeg
        default: self = .ready
        }
    }

    public var connection: WorkerSelectionStatus.Connection {
        switch self {
        case .ready: .ready
        case .checking: .checking
        default: .unavailable
        }
    }
}

public enum WorkerAnalysisMedia {
    /// 워커에 저장할 파일 이름입니다. 원본이 바뀌면 이름도 바뀌고, 원본 경로와 제목은 드러나지 않습니다.
    public static func name(version: String, pathExtension: String) -> String {
        let digest = SHA256.hash(data: Data(version.utf8)).prefix(20).map { String(format: "%02x", $0) }.joined()
        let cleaned = pathExtension.lowercased().unicodeScalars
            .filter { ("a"..."z").contains($0) || ("0"..."9").contains($0) }.prefix(8)
        return digest + "." + (cleaned.isEmpty ? "mov" : String(String.UnicodeScalarView(cleaned)))
    }
}

/// 원본 여러 개를 워커들이 나눠 가져가는 줄입니다. 워커가 끊기면 하던 원본을 돌려놓습니다.
public struct WorkerAnalysisQueue: Sendable, Equatable {
    public private(set) var pending: [Int]

    public init(count: Int) { pending = Array(0..<max(0, count)) }

    /// 선택은 원본을 하나 가져갈 때마다 다시 봅니다. 실행 중에 뺀 워커는 다음 원본을 받지 않습니다.
    public mutating func take(for worker: UUID, selection: WorkerSelection) -> Int? {
        guard selection.allows(worker), !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }

    public mutating func putBack(_ index: Int) { pending.insert(index, at: 0) }
}
