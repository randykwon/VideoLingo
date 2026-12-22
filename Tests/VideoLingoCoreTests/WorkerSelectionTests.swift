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
