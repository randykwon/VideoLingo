import Foundation

/// 어떤 분산 서버를 쓸지에 대한 사용자의 선택입니다. 작업 종류별로 하나씩 저장합니다.
public struct WorkerSelection: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable, CaseIterable, Identifiable {
        /// 등록된 서버를 모두 씁니다. 나중에 추가한 서버도 포함되며, 설정하지 않았을 때의 기본값입니다.
        case all
        /// 고른 서버만 씁니다. 나중에 추가한 서버는 직접 골라야 합니다.
        case selected
        /// 분산 서버를 쓰지 않습니다.
        case localOnly

        public var id: Self { self }
    }

    public var mode: Mode
    public var workerIDs: Set<UUID>

    public static let all = WorkerSelection(mode: .all)

    public init(mode: Mode = .all, workerIDs: Set<UUID> = []) {
        self.mode = mode
        self.workerIDs = workerIDs
    }

    public func allows(_ id: UUID) -> Bool {
        switch mode {
        case .all: true
        case .selected: workerIDs.contains(id)
        case .localOnly: false
        }
    }

    /// 서버 하나를 켜거나 끕니다. 화면에 보이던 상태에서 그 서버만 바뀌도록 ‘선택한 서버’로 옮깁니다.
    public mutating func set(_ id: UUID, used: Bool, registered: [UUID]) {
        var ids = Set(registered.filter(allows))
        if used { ids.insert(id) } else { ids.remove(id) }
        self = WorkerSelection(mode: .selected, workerIDs: ids)
    }

    /// 방식을 바꿉니다. ‘선택한 서버’로 처음 옮길 때 비어 있으면 지금 쓰던 서버에서 시작합니다.
    public mutating func setMode(_ newMode: Mode, registered: [UUID]) {
        if newMode == .selected, workerIDs.isDisjoint(with: registered) {
            workerIDs = Set(registered.filter(allows))
        }
        mode = newMode
    }

    // MARK: 저장

    public static func load(from defaults: UserDefaults, key: String, default fallback: WorkerSelection = .all) -> WorkerSelection {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(WorkerSelection.self, from: data) else { return fallback }
        return decoded
    }

    public func save(to defaults: UserDefaults, key: String) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: key)
    }
}

/// 선택과 서버 연결 상태를 합쳐, 작업이 실제로 어디서 처리되는지 나타냅니다.
public enum WorkerSelectionStatus: Sendable, Equatable {
    public enum Connection: Sendable, Equatable { case ready, checking, unavailable }

    public struct Worker: Sendable, Equatable {
        public let id: UUID
        public let name: String
        public let connection: Connection

        public init(id: UUID, name: String, connection: Connection) {
            self.id = id
            self.name = name
            self.connection = connection
        }
    }

    /// 사용자가 이 Mac만 쓰기로 했습니다.
    case localOnly
    /// 등록된 서버가 없습니다.
    case noWorkers
    /// 고른 서버가 하나도 없습니다(제거된 서버만 골라 둔 경우 포함). 이 Mac이 처리합니다.
    case nothingSelected
    case checking
    /// 쓸 수 있는 서버가 있습니다. `unavailable`은 골랐지만 지금 쓸 수 없는 서버입니다.
    case ready(count: Int, unavailable: [String])
    /// 고른 서버를 모두 쓸 수 없습니다. 이 Mac이 대신 처리합니다.
    case allUnavailable([String])

    public init(selection: WorkerSelection, workers: [Worker]) {
        if selection.mode == .localOnly { self = .localOnly; return }
        if workers.isEmpty { self = .noWorkers; return }
        let chosen = workers.filter { selection.allows($0.id) }
        if chosen.isEmpty { self = .nothingSelected; return }
        let ready = chosen.count { $0.connection == .ready }
        let unavailable = chosen.filter { $0.connection == .unavailable }.map(\.name)
        if ready > 0 {
            self = .ready(count: ready, unavailable: unavailable)
        } else if unavailable.count < chosen.count {
            self = .checking
        } else {
            self = .allUnavailable(unavailable)
        }
    }
}

/// 빈 자리가 있는 서버 중 어디로 보낼지 정하는 규칙입니다.
public enum WorkerDispatch {
    public struct Candidate: Sendable, Equatable {
        public let id: UUID
        public let slots: Int
        public let leases: Int
        public let totalLeases: Int

        public init(id: UUID, slots: Int, leases: Int, totalLeases: Int) {
            self.id = id
            self.slots = max(1, slots)
            self.leases = max(0, leases)
            self.totalLeases = max(0, totalLeases)
        }
    }

    /// 단순 임대 건수로 비교하면 4슬롯 서버와 1슬롯 서버가 같은 비율로 선택되어
    /// 느린 서버에 대기열이 몰립니다. 용도별 사용률을 비교해 서버가 알린 처리 용량에
    /// 비례하도록 분산하고, 동률일 때만 전체 임대 수를 보조 기준으로 사용합니다.
    public static func pick(
        from candidates: [Candidate],
        selection: WorkerSelection,
        excluding excluded: Set<UUID> = []
    ) -> UUID? {
        candidates
            .filter { selection.allows($0.id) && !excluded.contains($0.id) && $0.leases < $0.slots }
            .min { lhs, rhs in
                let left = Double(lhs.leases) / Double(lhs.slots)
                let right = Double(rhs.leases) / Double(rhs.slots)
                if left != right { return left < right }
                if lhs.leases != rhs.leases { return lhs.leases < rhs.leases }
                return lhs.totalLeases < rhs.totalLeases
            }?.id
    }
}

/// 이 Mac에서 받아쓰면 얼마나 걸릴지 어림합니다. 다른 컴퓨터로 보낼지 정할 때 씁니다.
public enum LocalSTTEstimate {
    /// `queued`는 이 Mac이 이미 맡은 영상 수입니다. 처리 중인 것과 기다리는 것을 모두 셉니다.
    public static func total(audioDuration: Double, realtimeFactor: Double, queued: Int, slots: Int) -> Double {
        audioDuration / max(0.25, realtimeFactor) * (1 + Double(max(0, queued)) / Double(max(1, slots)))
    }

    /// 새로 받아쓴 길이로만 속도를 잽니다. 거의 다 저장돼 있던 영상은 속도를 부풀리므로 nil입니다.
    public static func realtimeFactor(newAudio: Double, elapsed: Double) -> Double? {
        guard newAudio >= 60, elapsed > 0.1 else { return nil }
        return min(50, max(0.25, newAudio / elapsed))
    }
}
