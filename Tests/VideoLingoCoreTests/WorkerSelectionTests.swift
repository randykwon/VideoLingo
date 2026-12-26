import Foundation
import Testing
@testable import VideoLingoCore

private let a = UUID(), b = UUID(), c = UUID()

private func candidate(_ id: UUID, slots: Int = 2, leases: Int = 0, total: Int = 0) -> WorkerDispatch.Candidate {
    .init(id: id, slots: slots, leases: leases, totalLeases: total)
}

private func worker(_ id: UUID, _ name: String, _ connection: WorkerSelectionStatus.Connection) -> WorkerSelectionStatus.Worker {
    .init(id: id, name: name, connection: connection)
}

@Test func workerSelectionDefaultsToEveryWorkerAndSurvivesRelaunch() throws {
    let suite = "WorkerSelectionTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    // 설정한 적이 없거나 값이 깨졌으면 예전처럼 전체를 씁니다.
    #expect(WorkerSelection.load(from: defaults, key: "k") == .all)
    defaults.set(Data("깨진 값".utf8), forKey: "k")
    #expect(WorkerSelection.load(from: defaults, key: "k") == .all)

    let chosen = WorkerSelection(mode: .selected, workerIDs: [a, c])
    chosen.save(to: defaults, key: "k")
    let reopened = try #require(UserDefaults(suiteName: suite))
    #expect(WorkerSelection.load(from: reopened, key: "k") == chosen)
    #expect(WorkerSelection.load(from: reopened, key: "other") == .all)
}

@Test func workNeverGoesToUnselectedWorkers() {
    let all = [candidate(a, leases: 1), candidate(b), candidate(c, leases: 1, total: 3)]
    #expect(WorkerDispatch.pick(from: all, selection: .all) == b)
    let selection = WorkerSelection(mode: .selected, workerIDs: [a, c])
    #expect(WorkerDispatch.pick(from: all, selection: selection) == a)
    #expect(WorkerDispatch.pick(from: all, selection: selection, excluding: [a]) == c)
    // 고른 서버가 모두 실패했거나 꽉 차도 고르지 않은 서버로 넘어가지 않습니다.
    #expect(WorkerDispatch.pick(from: all, selection: selection, excluding: [a, c]) == nil)
    #expect(WorkerDispatch.pick(from: [candidate(a, leases: 2), candidate(b)], selection: .init(mode: .selected, workerIDs: [a])) == nil)
    #expect(WorkerDispatch.pick(from: all, selection: .init(mode: .localOnly, workerIDs: [a, b, c])) == nil)
    #expect(WorkerDispatch.pick(from: all, selection: .init(mode: .selected)) == nil)
}

@Test func dispatchFollowsReportedCapacity() {
    #expect(WorkerDispatch.pick(from: [candidate(a, slots: 1, leases: 0), candidate(b, slots: 4, leases: 1)], selection: .all) == a)
    #expect(WorkerDispatch.pick(from: [candidate(a, slots: 2, leases: 1), candidate(b, slots: 4, leases: 1)], selection: .all) == b)
    #expect(WorkerDispatch.pick(from: [candidate(a, total: 2), candidate(b, total: 1)], selection: .all) == b)
}

@Test func togglingOneWorkerKeepsTheOthersAsShown() {
    var selection = WorkerSelection.all
    selection.set(b, used: false, registered: [a, b, c])
    #expect(selection == WorkerSelection(mode: .selected, workerIDs: [a, c]))

    selection = WorkerSelection(mode: .localOnly, workerIDs: [a, b])
    selection.set(c, used: true, registered: [a, b, c])
    #expect(selection == WorkerSelection(mode: .selected, workerIDs: [c]))

    selection = .all
    selection.setMode(.selected, registered: [a, b])
    #expect(selection.workerIDs == [a, b])
    // 다른 방식에 다녀와도 골라 둔 서버를 기억하고, 새 서버는 저절로 끼지 않습니다.
    selection.set(b, used: false, registered: [a, b])
    selection.setMode(.localOnly, registered: [a, b])
    selection.setMode(.selected, registered: [a, b, c])
    #expect(selection.workerIDs == [a] && !selection.allows(c))
}

@Test func selectionStatusSaysWhereWorkRuns() {
    let workers = [worker(a, "A", .ready), worker(b, "B", .unavailable), worker(c, "C", .checking)]
    func status(_ selection: WorkerSelection, _ list: [WorkerSelectionStatus.Worker]? = nil) -> WorkerSelectionStatus {
        .init(selection: selection, workers: list ?? workers)
    }
    #expect(status(.all) == .ready(count: 1, unavailable: ["B"]))
    #expect(status(.init(mode: .selected, workerIDs: [b])) == .allUnavailable(["B"]))
    #expect(status(.init(mode: .selected, workerIDs: [b, c])) == .checking)
    #expect(status(.init(mode: .localOnly)) == .localOnly)
    #expect(status(.all, []) == .noWorkers)
    // 골라 둔 서버를 목록에서 지워도 나머지 서버로 몰래 넓히지 않습니다.
    #expect(status(.init(mode: .selected, workerIDs: [UUID()])) == .nothingSelected)
}

@Test func localSTTEstimateCountsWaitingVideosAndOnlyNewAudio() {
    // 기다리는 영상이 쌓일수록 이 Mac의 예상 시간이 늘어 다른 컴퓨터로 갑니다.
    #expect(LocalSTTEstimate.total(audioDuration: 7200, realtimeFactor: 10, queued: 0, slots: 1) == 720)
    #expect(LocalSTTEstimate.total(audioDuration: 7200, realtimeFactor: 10, queued: 13, slots: 1) == 10_080)
    #expect(LocalSTTEstimate.total(audioDuration: 7200, realtimeFactor: 10, queued: 2, slots: 2) == 1440)
    #expect(LocalSTTEstimate.realtimeFactor(newAudio: 7200, elapsed: 900) == 8)
    // 저장된 결과를 다시 쓴 영상은 속도로 치지 않습니다.
    #expect(LocalSTTEstimate.realtimeFactor(newAudio: 0, elapsed: 2) == nil)
    #expect(LocalSTTEstimate.realtimeFactor(newAudio: -30, elapsed: 2) == nil)
}

@Test func fasterWorkersAreCalledMoreOften() {
    func timed(_ id: UUID, _ seconds: Double?, slots: Int = 2, leases: Int = 0) -> WorkerDispatch.Candidate {
        .init(id: id, slots: slots, leases: leases, totalLeases: leases, seconds: seconds)
    }
    // 빠른 서버가 한 자리 차도 세 배 느린 빈 서버보다 먼저입니다. 속도가 비슷하면 빈 쪽입니다.
    #expect(WorkerDispatch.pick(from: [timed(a, 3), timed(b, 1, leases: 1)], selection: .all) == b)
    #expect(WorkerDispatch.pick(from: [timed(a, 1.1), timed(b, 1, leases: 1)], selection: .all) == a)
    #expect(WorkerDispatch.pick(from: [timed(a, 3), timed(b, 1, leases: 2)], selection: .all) == a)
    // 재지 않은 서버도 한 번 써 봅니다.
    #expect(WorkerDispatch.pick(from: [timed(a, 1, leases: 1), timed(b, nil)], selection: .all) == b)
}

@Test func speedsFollowRecentAnswersAndExpire() throws {
    var speeds = LLMSpeeds()
    let now = Date.now
    #expect(speeds.seconds("x", at: now) == nil)
    speeds.record("x", units: 10, seconds: 20, at: now)
    #expect(speeds.seconds("x", at: now) == 2)
    speeds.record("x", units: 1, seconds: 4, at: now)
    #expect(abs(try #require(speeds.seconds("x", at: now)) - 2.8) < 0.001)
    speeds.record("x", units: 0, seconds: 4, at: now)
    #expect(speeds.seconds("y", at: now) == nil && speeds.seconds("x", at: now.addingTimeInterval(LLMSpeeds.lifetime)) == nil)
}

/// 정한 규칙으로 일을 나눠 실제로 언제 끝나는지 흉내 냅니다.
private func finish(_ speeds: [Double], jobs: Int, rule: Bool) -> (time: Double, counts: [Int]) {
    var busy = [Double?](repeating: nil, count: speeds.count), counts = speeds.map { _ in 0 }, left = jobs, now = 0.0, last = 0.0
    while left > 0 || busy.contains(where: { $0 != nil }) {
        for i in speeds.indices where left > 0 && busy[i] == nil {
            let others = speeds.indices.filter { $0 != i }.map { LLMShare.Other(freeIn: max(0, (busy[$0] ?? now) - now), each: speeds[$0]) }
            if !rule || LLMShare.takes(each: speeds[i], pending: left, others: others) {
                busy[i] = now + speeds[i]; counts[i] += 1; left -= 1
            }
        }
        guard let next = busy.compactMap({ $0 }).min() else { return (.infinity, counts) }
        now = next; last = max(last, now)
        for i in busy.indices where busy[i] == next { busy[i] = nil }
    }
    return (last, counts)
}

@Test func slowPlacesDoNotHoldTheLastJob() {
    #expect(LLMShare.takes(each: nil, pending: 1, others: [.init(each: 1)]) && LLMShare.takes(each: 99, pending: 1, others: []))
    #expect(!LLMShare.takes(each: 10, pending: 1, others: [.init(freeIn: 1, each: 1)]))
    #expect(LLMShare.takes(each: 10, pending: 12, others: [.init(each: 1)]))
    // 답이 없는 쪽은 갈수록 오래 걸린다고 보아, 결국 느린 쪽이 가져갑니다.
    #expect(LLMShare.remaining(each: 2, elapsed: 0.5) == 1.5)
    #expect(LLMShare.takes(each: 10, pending: 1, others: [.init(freeIn: LLMShare.remaining(each: 2, elapsed: 9), each: 2)]))
    // 어떤 속도 조합이든 멈추지 않고, 규칙이 없을 때보다 늦지 않습니다.
    for speeds in [[1.0, 10], [10, 1], [1, 1], [3, 1, 1], [1, 4, 20], [30, 2, 2, 2]] {
        for jobs in 1...30 {
            let ruled = finish(speeds, jobs: jobs, rule: true), plain = finish(speeds, jobs: jobs, rule: false)
            #expect(ruled.time <= plain.time * 1.11 + 0.001 && ruled.counts.reduce(0, +) == jobs, "\(speeds) \(jobs) \(ruled) \(plain)")
        }
    }
    let shared = finish([1, 10], jobs: 5, rule: true)
    #expect(shared.counts == [5, 0] && shared.time == 5)
}

@Test("번역 모델이 화자 표시의 괄호를 틀려도 이름으로 되돌린다", arguments: [
    ("⟦S0⟧ 네\n⟦S1⟧ 정말요?", "[화자 1] 네\n[화자 2] 정말요?"),
    ("⟦S1⟦ 정말요?", "[화자 2] 정말요?"),
    ("⟦S1] 정말요?", "[화자 2] 정말요?"),
    ("⟦S1 정말요?", "[화자 2] 정말요?"),
    ("⟦S1⟧⟦S0⟧ 네", "[화자 2][화자 1] 네"),
    ("⟦S10⟧ 네", "[진행자] 네"),
    ("⟦S7⟧ 모르는 표시", "⟦S7⟧ 모르는 표시"),
    ("표시 없음 [음악]", "표시 없음 [음악]"),
])
func speakerMarkersSurviveBrokenBrackets(translated: String, expected: String) {
    #expect(SpeakerMarkers.restore(in: translated, using: ["⟦S0⟧": "화자 1", "⟦S1⟧": "화자 2", "⟦S10⟧": "진행자"]) == expected)
}
