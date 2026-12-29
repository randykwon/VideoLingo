import Foundation
import Observation
import VideoLingoCore

/// 이 Mac과 서버의 언어 모델 응답 속도입니다. 대량 번역과 편집이 어디에 얼마나 맡길지 정할 때 씁니다.
/// 모델을 바꾸면 이름이 달라져 새로 잽니다.
@MainActor
@Observable
final class LLMSpeedBoard {
    static let shared = LLMSpeedBoard()
    static let bulk = "bulk"

    private var speeds = LLMSpeeds()

    private init() {}

    func record(_ kind: String, worker: UUID?, model: String, units: Double, seconds: Double) {
        speeds.record(key(kind, worker, model), units: units, seconds: seconds)
    }

    func seconds(_ kind: String, worker: UUID?, model: String) -> Double? {
        speeds.seconds(key(kind, worker, model))
    }

    private func key(_ kind: String, _ worker: UUID?, _ model: String) -> String {
        "\(kind)|\(worker?.uuidString ?? "here")|\(model)"
    }
}

/// 외부 STTLMMServer로 오간 요청의 성능을 서버별로 모아 둡니다.
/// 대량 번역 중 어느 서버가 느린지, 실제로 분산되고 있는지 화면에서 확인하는 용도입니다.
@MainActor
@Observable
final class RemoteServerMetrics {
    static let shared = RemoteServerMetrics()

    enum Kind: String, CaseIterable {
        case stt, translation

        var title: String {
            switch self {
            case .stt: String(localized: "STT")
            case .translation: String(localized: "번역")
            }
        }
    }

    /// 서버 한 대의 누적 기록입니다.
    struct ServerStats: Identifiable {
        let id: UUID
        var name: String
        var inFlight: [Kind: Int] = [:]
        var requests: [Kind: Int] = [:]
        var failures: [Kind: Int] = [:]
        /// 클라이언트가 측정한 왕복 시간 합계(초)입니다. 업로드·대기·처리가 모두 포함됩니다.
        var roundTripSeconds: [Kind: Double] = [:]
        /// 서버가 보고한 순수 처리 시간 합계(초)입니다. 왕복과의 차이가 전송·대기 비용입니다.
        var serverSeconds: [Kind: Double] = [:]
        var uploadedBytes: Int64 = 0
        /// STT 오디오와 번역 텍스트의 크기를 분리해 전송 시간 예측이 섞이지 않게 합니다.
        var uploadedBytesByKind: [Kind: Int64] = [:]
        /// 전사한 오디오 길이 합계(초)입니다. 처리량 계산에 씁니다.
        var audioSeconds: Double = 0
        var translatedTexts: Int = 0
        var lastRealtimeFactor: Double?
        var lastError: String?
        var lastFinishedAt: Date?
        /// 연속 실패 횟수입니다. 성공하면 0으로 돌아갑니다.
        var consecutiveFailures = 0
        /// 현재 진행 중인 요청이 시작된 시각입니다. 응답이 오지 않는 상황을 잡는 데 씁니다.
        var inFlightSince: [Kind: Date] = [:]

        var totalRequests: Int { Kind.allCases.reduce(0) { $0 + (requests[$1] ?? 0) } }
        var totalFailures: Int { Kind.allCases.reduce(0) { $0 + (failures[$1] ?? 0) } }
        var totalInFlight: Int { Kind.allCases.reduce(0) { $0 + (inFlight[$1] ?? 0) } }

        /// 오디오 길이 ÷ 왕복 시간. 서버가 보고하는 배속과 달리 전송 비용까지 반영한 체감 속도입니다.
        var effectiveRealtimeFactor: Double? {
            let wall = roundTripSeconds[.stt] ?? 0
            guard wall > 0.01, audioSeconds > 0 else { return nil }
            return audioSeconds / wall
        }

        func averageRoundTrip(_ kind: Kind) -> Double? {
            let count = requests[kind] ?? 0
            guard count > 0, let total = roundTripSeconds[kind] else { return nil }
            return total / Double(count)
        }

        /// 왕복 시간 중 서버 처리가 아닌 부분(전송·큐 대기)의 비율입니다.
        func overheadRatio(_ kind: Kind) -> Double? {
            guard let wall = roundTripSeconds[kind], wall > 0.01 else { return nil }
            let server = serverSeconds[kind] ?? 0
            return max(0, min(1, (wall - server) / wall))
        }
    }

    /// 최근 요청 한 건의 기록입니다. "요청이 실제로 나가고 있는지"를 눈으로 확인하는 용도입니다.
    struct RequestLogEntry: Identifiable {
        let id = UUID()
        let time: Date
        let server: String
        let kind: Kind
        let roundTrip: Double
        let uploadedBytes: Int64
        let succeeded: Bool
        let detail: String?
    }

    private(set) var stats: [UUID: ServerStats] = [:]
    private(set) var recentRequests: [RequestLogEntry] = []
    private(set) var startedAt: Date?

    var orderedStats: [ServerStats] {
        stats.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var hasRecords: Bool { stats.values.contains { $0.totalRequests > 0 || $0.totalInFlight > 0 } }

    // MARK: 기록

    func requestStarted(worker: RemoteWorkerConfiguration, kind: Kind) {
        if startedAt == nil { startedAt = .now }
        var entry = stats[worker.id] ?? ServerStats(id: worker.id, name: worker.name)
        entry.name = worker.name.isEmpty ? (worker.baseURL.host() ?? "STTLMMServer") : worker.name
        entry.inFlight[kind, default: 0] += 1
        if entry.inFlightSince[kind] == nil { entry.inFlightSince[kind] = .now }
        stats[worker.id] = entry
        evaluateHealth()
    }

    func requestFinished(
        worker: RemoteWorkerConfiguration,
        kind: Kind,
        roundTrip: Double,
        serverSeconds: Double?,
        uploadedBytes: Int64 = 0,
        audioSeconds: Double? = nil,
        translatedTexts: Int = 0,
        realtimeFactor: Double? = nil,
        failure: String? = nil
    ) {
        var entry = stats[worker.id] ?? ServerStats(id: worker.id, name: worker.name)
        entry.inFlight[kind] = max(0, (entry.inFlight[kind] ?? 0) - 1)
        entry.requests[kind, default: 0] += 1
        entry.roundTripSeconds[kind, default: 0] += roundTrip
        if let serverSeconds { entry.serverSeconds[kind, default: 0] += serverSeconds }
        entry.uploadedBytes += uploadedBytes
        entry.uploadedBytesByKind[kind, default: 0] += uploadedBytes
        if let audioSeconds { entry.audioSeconds += audioSeconds }
        entry.translatedTexts += translatedTexts
        if let realtimeFactor { entry.lastRealtimeFactor = realtimeFactor }
        if let failure {
            entry.failures[kind, default: 0] += 1
            entry.lastError = failure
            entry.consecutiveFailures += 1
        } else {
            entry.consecutiveFailures = 0
            entry.lastError = nil
        }
        if (entry.inFlight[kind] ?? 0) == 0 { entry.inFlightSince[kind] = nil }
        entry.lastFinishedAt = .now
        stats[worker.id] = entry

        // 최근 요청 목록에 남겨, 어느 서버로 무엇이 언제 나갔는지 바로 볼 수 있게 합니다.
        recentRequests.insert(
            RequestLogEntry(
                time: .now,
                server: entry.name,
                kind: kind,
                roundTrip: roundTrip,
                uploadedBytes: uploadedBytes,
                succeeded: failure == nil,
                detail: failure
            ),
            at: 0
        )
        if recentRequests.count > 60 { recentRequests.removeLast(recentRequests.count - 60) }

        evaluateHealth()
    }

    /// 사용자가 중지한 요청입니다. 성공으로도 실패로도 세지 않습니다.
    func requestCancelled(worker: RemoteWorkerConfiguration, kind: Kind) {
        guard var entry = stats[worker.id] else { return }
        entry.inFlight[kind] = max(0, (entry.inFlight[kind] ?? 0) - 1)
        if entry.inFlight[kind] == 0 { entry.inFlightSince[kind] = nil }
        stats[worker.id] = entry
        evaluateHealth()
    }

    func reset() {
        stats.removeAll()
        recentRequests.removeAll()
        startedAt = nil
        warnings = []
        acknowledged = []
    }

    /// 최근 실측값으로 특정 서버의 STT 완료 시간을 추정합니다.
    /// 왕복 시간에서 서버 처리 시간을 뺀 값을 업로드·큐 대기 비용으로 보므로
    /// 단순 서버 연산 속도뿐 아니라 실제 전송 지연도 경로 선택에 반영됩니다.
    func estimatedSTTDuration(
        workerID: UUID,
        audioDuration: TimeInterval,
        uploadBytes: Int64,
        fallbackRealtimeFactor: Double,
        slots: Int
    ) -> (total: TimeInterval, transferAndWait: TimeInterval) {
        guard let entry = stats[workerID] else {
            let processing = audioDuration / max(0.25, fallbackRealtimeFactor)
            // 32kbps 오디오는 작지만 Wi-Fi 상태를 고려해 첫 요청은 5MB/s로 보수적으로 계산합니다.
            let transfer = 0.5 + Double(uploadBytes) / (5 * 1_024 * 1_024)
            return (processing + transfer, transfer)
        }

        let serverSeconds = entry.serverSeconds[.stt] ?? 0
        let measuredFactor = serverSeconds > 0 && entry.audioSeconds > 0
            ? entry.audioSeconds / serverSeconds
            : fallbackRealtimeFactor
        let processing = audioDuration / max(0.25, measuredFactor)

        let roundTrip = entry.roundTripSeconds[.stt] ?? 0
        let overhead = max(0, roundTrip - serverSeconds)
        let measuredBytes = entry.uploadedBytesByKind[.stt] ?? 0
        let transfer: TimeInterval
        if overhead > 0.05, measuredBytes > 0 {
            let secondsPerByte = overhead / Double(measuredBytes)
            transfer = max(0.25, Double(uploadBytes) * secondsPerByte)
        } else {
            transfer = 0.5 + Double(uploadBytes) / (5 * 1_024 * 1_024)
        }

        let inFlight = entry.inFlight[.stt] ?? 0
        let queueWait = Double(inFlight) / Double(max(1, slots)) * processing
        return (processing + transfer + queueWait, transfer + queueWait)
    }

    // MARK: 이상 감지

    enum Severity { case failing, stalled, slow }

    struct HealthWarning: Identifiable, Equatable {
        let id: UUID
        let serverName: String
        let severity: Severity
        let reasons: [String]
        /// 같은 상황에서 경고를 반복해 띄우지 않도록 쓰는 서명입니다.
        let signature: String
    }

    private(set) var warnings: [HealthWarning] = []
    private var acknowledged: Set<String> = []

    /// 아직 사용자가 확인하지 않은 경고 중 가장 심각한 하나입니다. 화면은 이것만 띄웁니다.
    var pendingWarning: HealthWarning? {
        warnings
            .filter { !acknowledged.contains($0.signature) }
            .min { severityRank($0.severity) < severityRank($1.severity) }
    }

    func acknowledge(_ warning: HealthWarning) {
        acknowledged.insert(warning.signature)
    }

    private func severityRank(_ severity: Severity) -> Int {
        switch severity {
        case .failing: 0
        case .stalled: 1
        case .slow: 2
        }
    }

    /// 실패·무응답·지연을 판정합니다. 오디오 길이에 따라 정상 소요가 크게 달라서 기준을 넉넉히 둡니다.
    func evaluateHealth() {
        let now = Date.now
        var found: [HealthWarning] = []
        for entry in stats.values {
            var reasons: [String] = []
            var severity: Severity?

            if entry.consecutiveFailures >= 3 {
                severity = .failing
                reasons.append(String(localized: "요청이 연속 \(entry.consecutiveFailures)회 실패했습니다."))
                if let error = entry.lastError { reasons.append(error) }
            }

            // 응답이 오지 않는 경우. STT는 긴 오디오에서 수 분이 정상이라 기준을 크게 잡습니다.
            for kind in Kind.allCases {
                guard (entry.inFlight[kind] ?? 0) > 0, let since = entry.inFlightSince[kind] else { continue }
                let waited = now.timeIntervalSince(since)
                let limit: TimeInterval = kind == .stt ? 900 : 300
                if waited > limit {
                    if severity == nil { severity = .stalled }
                    reasons.append(String(localized: "\(kind.title) 요청이 \(Int(waited / 60))분째 응답이 없습니다."))
                }
            }

            // 체감 속도가 실시간의 2배 미만이면 전송이나 서버가 막혀 있다고 봅니다.
            if severity == nil, (entry.requests[.stt] ?? 0) >= 2, let factor = entry.effectiveRealtimeFactor, factor < 2 {
                severity = .slow
                reasons.append(String(localized: "체감 처리 속도가 실시간의 \(String(format: "%.1f", factor))배로 느립니다."))
            }
            if severity == nil, (entry.requests[.translation] ?? 0) >= 3,
               let overhead = entry.overheadRatio(.translation), overhead > 0.8 {
                severity = .slow
                reasons.append(String(localized: "번역 요청 시간의 \(Int(overhead * 100))%가 전송·대기에 쓰이고 있습니다."))
            }

            guard let severity, !reasons.isEmpty else { continue }
            // 서명에 실패 횟수를 넣어, 상황이 더 나빠지면 다시 알립니다.
            let signature = "\(entry.id)-\(severity)-\(entry.consecutiveFailures)-\(entry.totalFailures)"
            found.append(
                HealthWarning(
                    id: entry.id,
                    serverName: entry.name,
                    severity: severity,
                    reasons: reasons,
                    signature: signature
                )
            )
        }
        warnings = found
    }

    // MARK: 합계

    var totalRequests: Int { stats.values.reduce(0) { $0 + $1.totalRequests } }
    var totalFailures: Int { stats.values.reduce(0) { $0 + $1.totalFailures } }
    var totalInFlight: Int { stats.values.reduce(0) { $0 + $1.totalInFlight } }
    var totalUploadedBytes: Int64 { stats.values.reduce(0) { $0 + $1.uploadedBytes } }
    var totalAudioSeconds: Double { stats.values.reduce(0) { $0 + $1.audioSeconds } }
    var totalTranslatedTexts: Int { stats.values.reduce(0) { $0 + $1.translatedTexts } }
}
