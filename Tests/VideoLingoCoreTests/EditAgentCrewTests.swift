import Foundation
import Testing
@testable import VideoLingoCore

private let trip = VideoEditProject(
    clips: [VideoClipSegment(sourcePath: "/tmp/trip.mp4", sourceDuration: 60, sourceStart: 0, sourceEnd: 60)],
    subtitleTracks: [EditableSubtitleTrack(name: "ko", language: "ko", cues: [
        EditableSubtitleCue(startTime: 10, endTime: 12.5, text: "먼저 시장에서 흑돼지를 먹어 볼게요"),
        EditableSubtitleCue(startTime: 30, endTime: 32.5, text: "다음은 바다로 가 보겠습니다"),
    ])])

private func tickets(_ text: String, people: [PersonIndex.Entry] = []) -> [EditAgentTicket] {
    EditAgentCrew.tickets(for: .read(text, project: trip, people: people))
}

private let ding = EditAgentAction.Kind.insertSFX(sfxID: "sfx-ding", title: "딩동", time: 7)

@Test func crewOwnsEveryToolExactlyOnce() {
    let owned = EditAgentRole.allCases.flatMap(\.tools)
    #expect(owned.count == Set(owned).count)
    #expect(Set(owned) == Set(EditAgentCatalog.tools.map(\.name)))
    // 조회 도구는 자료 조사만 씁니다.
    #expect(EditAgentCatalog.readToolNames.isSubset(of: EditAgentRole.research.tools))
}

/// 도구 예시를 실제로 해석해 나온 작업이 그 도구의 담당에게 돌아가는지.
@Test func crewRecognisesActionsMadeByEachTool() {
    for spec in EditAgentCatalog.tools where spec.group == .edit || spec.group == .control {
        let raw = #"{"reply":"","actions":[{"tool":"\#(spec.name)","args":\#(spec.example)}]}"#
        let actions = EditAgentPromptBuilder.parseLLMResponse(raw, engineLabel: "", duration: 600, playhead: 0)?.actions ?? []
        #expect(!actions.isEmpty, "\(spec.name)")
        for action in actions { #expect(EditAgentRole.owner(of: action) == EditAgentRole.owner(ofTool: spec.name), "\(spec.name)") }
    }
}

@Test func crewSplitsOneSentenceByWhatChanges() {
    let made = tickets("앞 5초 잘라내고 자막은 노란색으로 하고 음악은 반으로 줄여줘")
    #expect(made.map(\.role) == [.cut, .caption, .sound])
    #expect(made.map(\.id) == [1, 2, 3] && made.allSatisfy { $0.needs.isEmpty })
    // 자막은 때를 가리킬 뿐이고 바뀌는 것은 스티커입니다.
    #expect(tickets("바다 자막이 나올 때 하트 스티커 붙이고 음악은 줄여줘").first?.role == .look)
}

@Test func crewSendsForbidsToEveryoneAndLeavesUnclearWorkOpen() {
    let made = tickets("색은 건드리지 말고 자막은 크게 하고 음악은 줄여줘")
    #expect(made.map(\.role) == [.caption, .sound])
    #expect(made.allSatisfy { $0.forbids.count == 1 && $0.forbids[0].contains("색") })
    let kept = tickets("소리는 그대로 두고 화면만 1.5배 빠르게")
    #expect(kept.map(\.role) == [.cut] && kept[0].forbids.contains { $0.contains("소리는 그대로") })
    #expect(tickets("전환은 필요 없고 자막만 노란색으로 해줘").map(\.role) == [.caption])
    // 대상이 둘이면 짐작하지 않고 총괄이 묻게 비워 둡니다.
    #expect(tickets("자막이랑 음악을 정리하고 화면은 세로로 해줘").first?.role == nil)
}

@Test func crewDoesNotGuessTheWrongAgent() {
    #expect(tickets("오른쪽 위에 ‘LIVE’ 글자를 처음부터 끝까지 띄워줘").map(\.role) == [.look])
    // 화면 속 사람 지우기는 할 수 없는 일이지 자르기가 아닙니다.
    #expect(tickets("지나가는 사람들을 화면에서 지워줘").map(\.role) == [nil])
    // 따옴표 뒤의 ‘이라고’에서 갈라지지 않습니다.
    let made = tickets("15초에 ‘점심시간’이라고 자막 넣고 딩동 소리도 같이 넣어줘")
    #expect(made.map(\.role) == [.caption, .sound] && made.first?.text.contains("‘점심시간’이라고 자막") == true)
    // 인물이 나올 때의 자막을 지우는 것이지 영상을 자르는 것이 아닙니다.
    let minji = PersonIndex.entries(people: [RecognizedPerson(name: "민지", colorHex: "#fff", appearances: [
        PersonAppearanceSegment(sourcePath: "/tmp/trip.mp4", sourceDuration: 60, startTime: 34, endTime: 38)])], in: trip)
    #expect(tickets("민지가 나올 때 자막 지워줘", people: minji).map(\.role) == [.caption])
    #expect(tickets("민지가 나오는 부분만 남겨줘", people: minji).map(\.role) == [.cut])
}

@Test func crewWaitsForNewFootageBeforeOtherEdits() throws {
    let made = tickets("v1, v2에서 랜덤하게 뽑아서 1분 영상 만들고 자막은 크게 해줘")
    let order = try #require(EditAgentCrew.waves(made))
    #expect(order.count == 2 && order[0].map(\.role) == [.cut] && order[1].map(\.role) == [.caption])
}

@Test func crewRefusesCircularOrMissingDependencies() {
    let a = EditAgentTicket(id: 1, role: .cut, text: "", needs: [2]), b = EditAgentTicket(id: 2, role: .sound, text: "", needs: [1])
    #expect(EditAgentCrew.waves([a, b]) == nil)
    #expect(EditAgentCrew.waves([.init(id: 1, role: .cut, text: "", needs: [9])]) == nil)
    let out = EditAgentCrew.merge([], tickets: [a, b], project: trip)
    #expect(out.actions.isEmpty && out.failed.count == 2)
}

@Test func crewMergesInTicketOrder() {
    let list = [EditAgentTicket(id: 1, role: .cut, text: "자르기"), .init(id: 2, role: .sound, text: "효과음")]
    let out = EditAgentCrew.merge([.init(ticket: 2, actions: [.init(kind: ding)]), .init(ticket: 1, actions: [.init(kind: .cutRange(start: 0, end: 5))])],
                                  tickets: list, project: trip)
    #expect(out.isComplete)
    #expect(out.actions.map(\.kind) == [.cutRange(start: 0, end: 5), ding])
}

@Test func crewStopsWorkOutsideARole() {
    let out = EditAgentCrew.merge([.init(ticket: 1, actions: [.init(kind: .cutRange(start: 0, end: 5))])],
                                  tickets: [.init(id: 1, role: .caption, text: "자막 정리")], project: trip)
    #expect(out.actions.isEmpty && out.failed[1]?.contains("자막·번역") == true)
}

@Test func crewBlamesOnlyTheTicketThatFailsAndHoldsItsFollowers() {
    let list = [EditAgentTicket(id: 1, role: .cut, text: "나누기"), .init(id: 2, role: .look, text: "세로"), .init(id: 3, role: .sound, text: "효과음", needs: [1])]
    let out = EditAgentCrew.merge([.init(ticket: 1, actions: [.init(kind: .cutRange(start: 50, end: 90))]),
                                   .init(ticket: 2, actions: [.init(kind: .setAspectRatio(.shortForm9x16))]),
                                   .init(ticket: 3, actions: [.init(kind: ding)])], tickets: list, project: trip)
    #expect(Array(out.failed.keys) == [1])
    #expect(out.held == [3])
    #expect(out.actions.map(\.kind) == [.setAspectRatio(.shortForm9x16)])
}

@Test func crewCatchesThingsPutIntoFootageAnotherAgentRemoves() {
    let list = [EditAgentTicket(id: 1, role: .cut, text: "자르기"), .init(id: 2, role: .sound, text: "효과음")]
    let out = EditAgentCrew.merge([.init(ticket: 1, actions: [.init(kind: .cutRange(start: 5, end: 9))]), .init(ticket: 2, actions: [.init(kind: ding)])],
                                  tickets: list, project: trip)
    #expect(out.failed[2]?.contains("지워지는 구간") == true && out.actions.count == 1)
    // 지우는 구간의 끝에 맞춘 것은 남는 화면에 들어갑니다.
    let edge = EditAgentCrew.merge([.init(ticket: 1, actions: [.init(kind: .cutRange(start: 0, end: 7))]), .init(ticket: 2, actions: [.init(kind: ding)])],
                                   tickets: list, project: trip)
    #expect(edge.isComplete)
}

@Test func crewPassesQuestionsUpAndDropsDuplicates() {
    let ask = EditAgentQuestion(question: "어느 부분?", options: ["10초", "30초"])
    let list = [EditAgentTicket(id: 1, role: .sound, text: "효과음"), .init(id: 2, role: .sound, text: "딩동"), .init(id: 3, role: .cut, text: "자르기")]
    let out = EditAgentCrew.merge([.init(ticket: 1, actions: [.init(kind: ding)]), .init(ticket: 2, actions: [.init(kind: ding)]),
                                   .init(ticket: 3, actions: [], question: ask)], tickets: list, project: trip)
    #expect(out.actions.count == 1 && out.questions == [ask] && out.failed.isEmpty && !out.isComplete)
}
