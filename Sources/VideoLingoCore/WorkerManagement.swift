import Foundation

// MARK: - 워커 관리: 원격 컴퓨터가 보내는 상태

/// 관리 프로그램이 알려 주는 컴퓨터 상태입니다(`GET /v1/admin/machine`).
public struct WorkerMachineReport: Codable, Sendable, Equatable {
    /// 코어 하나당 평균 부하입니다. 1이면 모든 코어가 꽉 찬 상태입니다.
    public var cpuLoad: Double
    public var cores: Int
    public var memoryTotal: Int64
    public var memoryUsed: Int64
    public var diskTotal: Int64
    public var diskFree: Int64
    public var bootSeconds: Double
    public var agentSeconds: Double
    public var serverInstalled: Bool
    public var serverRevision: String
    public var serverUsesQwen4: Bool
    public var qwen4Bytes: Int64

    public var memoryFraction: Double { memoryTotal > 0 ? min(1, Double(memoryUsed) / Double(memoryTotal)) : 0 }
}

/// STTLMMServer의 `GET /v1/system`에서 관리 화면에 쓰는 부분입니다.
public struct STTServerReport: Decodable, Sendable, Equatable {
    public struct Performance: Decodable, Sendable, Equatable {
        public var sttConcurrency: Int?
        public var llmConcurrency: Int?
    }
    public struct Defaults: Codable, Sendable, Equatable {
        public var sttModel: String?
        public var llmModel: String?
    }
    public struct Loaded: Decodable, Sendable, Equatable {
        public var modelId: String
        public var estimatedGb: Double?
        public var busy: Bool?
    }
    public struct InFlight: Decodable, Sendable, Equatable {
        public var sttWaiting: Int?
        public var llmWaiting: Int?
    }
    public struct Speech: Decodable, Sendable, Equatable {
        public var model: String?
        public var waiting: Int?
        public var loaded: Bool?
        public var models: [String]?
        public var loadedModel: String?

        /// 엔진이 하나뿐이던 때의 서버는 목록을 알려 주지 않습니다. 그때는 Qwen3-TTS만 있었습니다.
        public var engines: [SpeechEngine] { SpeechEngine.installed(models) }
        public func isLoaded(_ engine: SpeechEngine) -> Bool {
            loaded == true && (loadedModel ?? SpeechEngine.qwen.rawValue) == engine.rawValue
        }
    }
    public struct Vision: Decodable, Sendable, Equatable {
        public var models: [String]?
        public var loadedModel: String?
        public var waiting: Int?
        public var installed: [VisionModel] { (models ?? []).compactMap(VisionModel.init) }
    }
    public struct Voiceprint: Decodable, Sendable, Equatable {
        public var loaded: Bool?
        public var waiting: Int?
    }
    public struct Runtime: Decodable, Sendable, Equatable {
        /// 성문 모델을 설치한 서버만 알려 줍니다.
        public var voiceprint: Voiceprint?
        /// 그림 읽는 모델을 설치한 서버만 알려 줍니다.
        public var vision: Vision?
        /// 음성 합성을 설치한 서버만 알려 줍니다.
        public var tts: Speech?
        public var loadedModels: [Loaded]?
        public var residentGb: Double?
        public var inFlight: InFlight?
    }
    public struct Storage: Decodable, Sendable, Equatable {
        public var modelsSizeGb: Double?
        public var diskFreeGb: Double?
        public var diskTotalGb: Double?
    }
    public var version: String?
    public var uptimeSeconds: Double?
    public var effectivePerformance: Performance?
    public var defaults: Defaults?
    public var runtime: Runtime?
    public var storage: Storage?

    public var activeJobs: Int { (runtime?.inFlight?.sttWaiting ?? 0) + (runtime?.inFlight?.llmWaiting ?? 0) + (runtime?.tts?.waiting ?? 0) + (runtime?.vision?.waiting ?? 0) + (runtime?.voiceprint?.waiting ?? 0) }
    public func isLoaded(_ model: String) -> Bool { runtime?.loadedModels?.contains { $0.modelId == model } ?? false }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}

/// 서버가 아는 모델 하나입니다(`GET /v1/models`).
public struct STTServerModelEntry: Decodable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: String
    public var displayName: String
    public var sizeGb: Double
    public var minRamGb: Double
    public var installed: Bool
    public var fitsMemory: Bool?
    public var backendAvailable: Bool?
    public var backend: String?
    public var repo: String?

    /// 중앙 Mac에서 보낸 모델은 원래 이름이 없어 등록한 이름으로 보여 줍니다.
    public var title: String { isFromCentral ? id : displayName }
    public var isFromCentral: Bool { repo?.hasPrefix("upload:") == true }
    public var isSTT: Bool { kind == "stt" }
    /// 이 컴퓨터에서 돌릴 수 있는 모델인지입니다.
    public var isUsable: Bool { fitsMemory != false && backendAvailable != false }
}

public struct STTServerModelList: Decodable, Sendable {
    public var data: [STTServerModelEntry]
}

public struct STTServerDownload: Decodable, Sendable, Equatable, Identifiable {
    public var jobId: String
    public var modelId: String
    public var state: String
    public var progress: Double?
    public var downloadedGb: Double?
    public var totalGb: Double?
    public var etaSeconds: Double?
    public var error: String?

    public var id: String { jobId }
    public var isActive: Bool { state == "pending" || state == "downloading" }
}

/// 서버에 최근 쌓인 오류입니다(`GET /v1/admin/errors`).
public struct STTServerErrorEntry: Decodable, Sendable, Equatable {
    public var timestamp: Double
    public var path: String
    public var status: Int
    public var message: String
    public var count: Int
}

// MARK: - 규칙

public enum WorkerManagementRules {
    /// 지울 수 없는 모델이면 이유를 돌려줍니다.
    public static func deletionProblem(_ model: STTServerModelEntry, in report: STTServerReport) -> String? {
        if [report.defaults?.sttModel, report.defaults?.llmModel].contains(model.id) {
            return String(localized: "지금 쓰는 모델입니다. 다른 모델로 바꾼 뒤 지울 수 있습니다")
        }
        if report.runtime?.loadedModels?.contains(where: { $0.modelId == model.id && $0.busy == true }) == true {
            return String(localized: "작업 중입니다. 끝난 뒤 지울 수 있습니다")
        }
        return nil
    }

    /// 화면에서 먼저 알려야 할 문제입니다.
    public static func problems(machine: WorkerMachineReport?, server: STTServerReport?) -> [String] {
        var out: [String] = []
        if let machine {
            if machine.memoryFraction > 0.92 {
                out.append(String(localized: "메모리가 거의 찼습니다 (\(Int(machine.memoryFraction * 100))%)"))
            }
            if machine.diskTotal > 0, machine.diskFree < 10_000_000_000 {
                out.append(String(localized: "디스크가 \(machine.diskFree.formatted(.byteCount(style: .file)))밖에 남지 않았습니다"))
            }
        } else if let free = server?.storage?.diskFreeGb, free > 0, free < 10 {
            out.append(String(localized: "디스크가 \(Int(free))GB밖에 남지 않았습니다"))
        }
        return out
    }
}

// MARK: - 기록

/// 그래프 한 점입니다. 연결되지 않은 때는 `online`이 false입니다.
public struct WorkerSample: Sendable, Equatable {
    public var at: Date
    public var online: Bool
    public var cpu: Double?
    public var memory: Double?
    public var jobs: Int

    public init(at: Date = .now, online: Bool, cpu: Double? = nil, memory: Double? = nil, jobs: Int = 0) {
        self.at = at
        self.online = online
        self.cpu = cpu
        self.memory = memory
        self.jobs = jobs
    }
}

/// 최근 상태만 남깁니다.
public struct WorkerHistory: Sendable, Equatable {
    public static let keep: TimeInterval = 3600
    public private(set) var samples: [WorkerSample] = []

    public init() {}

    /// 연결 상태가 바뀌었으면 true입니다. 첫 확인은 바뀐 것으로 치지 않습니다.
    @discardableResult
    public mutating func add(_ sample: WorkerSample) -> Bool {
        let before = samples.last?.online
        samples.removeAll { sample.at.timeIntervalSince($0.at) > Self.keep }
        samples.append(sample)
        return before.map { $0 != sample.online } ?? false
    }

    /// 한 시간 안에서 연결돼 있던 비율입니다.
    public var uptimeFraction: Double? {
        samples.isEmpty ? nil : Double(samples.filter(\.online).count) / Double(samples.count)
    }
}

/// 언제 무엇이 바뀌었는지 남기는 기록입니다.
public struct WorkerEvent: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable { case connected, disconnected, action, failure }

    public static let limit = 300
    public var id: UUID
    public var at: Date
    public var machine: String
    public var kind: Kind
    public var text: String

    public init(id: UUID = UUID(), at: Date = .now, machine: String, kind: Kind, text: String) {
        self.id = id
        self.at = at
        self.machine = machine
        self.kind = kind
        self.text = text
    }
}
