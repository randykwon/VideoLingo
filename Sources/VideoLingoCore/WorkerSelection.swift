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
        /// 일 하나에 걸린 시간입니다. 아직 재지 않았으면 nil입니다.
        public let seconds: Double?

        public init(id: UUID, slots: Int, leases: Int, totalLeases: Int, seconds: Double? = nil) {
            self.seconds = seconds
            self.id = id
            self.slots = max(1, slots)
            self.leases = max(0, leases)
            self.totalLeases = max(0, totalLeases)
        }
    }

    /// 단순 임대 건수로 비교하면 4슬롯 서버와 1슬롯 서버가 같은 비율로 선택되어
    /// 느린 서버에 대기열이 몰립니다. 용도별 사용률을 비교해 서버가 알린 처리 용량에
    /// 비례하도록 분산하고, 동률일 때만 전체 임대 수를 보조 기준으로 사용합니다.
    /// 응답 속도를 재 둔 서버끼리는 빠른 쪽에 더 자주 맡깁니다. 재지 않은 서버는 한 번 써 보도록 가장 빠른 서버로 칩니다.
    public static func pick(
        from candidates: [Candidate],
        selection: WorkerSelection,
        excluding excluded: Set<UUID> = []
    ) -> UUID? {
        let open = candidates.filter { selection.allows($0.id) && !excluded.contains($0.id) && $0.leases < $0.slots }
        let fastest = open.compactMap(\.seconds).min() ?? 1
        func cost(_ candidate: Candidate) -> Double {
            (1 + Double(candidate.leases) / Double(candidate.slots)) * (candidate.seconds ?? fastest) / max(fastest, 0.000_001)
        }
        return open
            .min { lhs, rhs in
                let left = cost(lhs)
                let right = cost(rhs)
                if left != right { return left < right }
                if lhs.leases != rhs.leases { return lhs.leases < rhs.leases }
                return lhs.totalLeases < rhs.totalLeases
            }?.id
    }
}

/// 이 Mac과 서버가 언어 모델 요청에 답한 속도입니다. 최근 결과를 더 많이 반영합니다.
public struct LLMSpeeds: Sendable, Equatable {
    /// 이보다 오래된 값은 버립니다. 느려서 쉬게 한 서버도 가끔 다시 써 보게 됩니다.
    public static let lifetime: TimeInterval = 3600
    private struct Entry: Sendable, Equatable { var seconds: Double; var at: Date }
    private var entries: [String: Entry] = [:]

    public init() {}

    /// `units`는 일의 양(글자 수나 묶음 수)입니다.
    public mutating func record(_ key: String, units: Double, seconds: Double, at now: Date = .now) {
        guard units > 0, seconds > 0, seconds.isFinite else { return }
        let measured = seconds / units
        let updated = self.seconds(key, at: now).map { $0 * 0.6 + measured * 0.4 } ?? measured
        entries[key] = Entry(seconds: updated, at: now)
    }

    /// 일 하나에 걸리는 시간(초)입니다. 재지 않았으면 nil입니다.
    public func seconds(_ key: String, at now: Date = .now) -> Double? {
        guard let entry = entries[key], now.timeIntervalSince(entry.at) < Self.lifetime else { return nil }
        return entry.seconds
    }
}

/// 느린 컴퓨터가 마지막 일을 쥐고 있어 모두가 기다리는 일을 막습니다.
public enum LLMShare {
    /// 일을 나눠 하는 다른 자리입니다. `freeIn`초 뒤에 비고, 일 하나에 `each`초가 걸립니다.
    public struct Other: Sendable, Equatable {
        public let freeIn: Double
        public let each: Double

        public init(freeIn: Double = 0, each: Double) {
            self.freeIn = max(0, freeIn)
            self.each = max(0.000_001, each)
        }
    }

    /// 지금 하는 일이 끝날 때까지 남은 시간입니다. 예상을 넘겼으면 멈췄을 수 있어, 걸린 만큼 더 걸린다고 봅니다.
    public static func remaining(each: Double, elapsed: Double) -> Double {
        elapsed < each ? each - elapsed : elapsed
    }

    /// 일 하나에 `each`초가 걸리는 자리가 지금 일을 가져가도 되는지입니다.
    /// 나머지 자리가 남은 일을 다 끝낼 때까지 이 자리도 끝낼 수 있으면 가져갑니다. 그래서 느릴수록 덜 자주 맡고, 끝에는 빠른 쪽만 합니다.
    public static func takes(each: Double?, pending: Int, others: [Other]) -> Bool {
        guard let each, !others.isEmpty else { return true }
        var free = others.map(\.freeIn)
        var last = 0.0
        for _ in 0..<max(1, pending) {
            let next = free.indices.min { free[$0] + others[$0].each < free[$1] + others[$1].each }!
            free[next] += others[next].each
            last = max(last, free[next])
            if each <= last * 1.1 { return true }
        }
        return false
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

/// 번역을 맡길 때 화자 이름 대신 넣는 표시(`⟦S0⟧`)입니다.
public enum SpeakerMarkers {
    /// 표시를 `[화자 1]`로 되돌립니다. 번역 모델은 닫는 괄호를 `⟦S1⟦`처럼 잘못 쓰거나 빠뜨리기도 합니다.
    public static func restore(in text: String, using labels: [String: String]) -> String {
        text.replacing(/⟦\s*[Ss]\s*([0-9]+)(?:\s*[⟧⟦\]])?/) { match in
            labels["⟦S\(match.1)⟧"].map { "[\($0)]" } ?? String(match.0)
        }
    }
}
