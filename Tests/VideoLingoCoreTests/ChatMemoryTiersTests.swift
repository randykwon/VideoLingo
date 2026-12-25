import Foundation
import Testing
@testable import VideoLingoCore

private func room(_ says: [String], project: UUID = UUID(), path: String, done: Bool = true, date: Date = .now) -> ChatRecord {
    var chat = ChatRecord(projectID: project, sourcePath: path, date: date)
    for text in says {
        chat.append(.init(user: true, text: text, date: date))
        chat.append(.init(user: false, text: "완료", date: date, steps: [.init(summary: "편집", succeeded: done)]))
    }
    return chat
}

@Test func onlyLastingDecisionsReachTheMiddleTerm() {
    for (text, keys) in [("자막 노란색으로 바꿔줘", ["자막|색"]), ("로고는 오른쪽 위에 작게 넣어줘", ["로고|크기", "로고|위치"]), ("9:16으로 바꿔줘", ["화면|비율"]),
                         ("배경음악은 잔잔한 걸로 깔아줘", ["음악|분위기"]), ("1분 이내로 줄여줘", ["화면|길이"]), ("자막 반말로 바꿔줘", ["자막|말투"])] {
        #expect(ChatDecision.keys(text) == keys, "\(text) → \(ChatDecision.keys(text))")
    }
    for text in ["3초에 노란색 자막 넣어줘", "자막 조금 더 크게 해줘", "2번 클립 흑백으로", "이 장면 밝은 음악으로", "앞부분 잘라줘", "자막 색이 노란색이야?", "앞으로 자막은 노란색으로 해줘", "자막은 노란색으로 기억해 줘", "1:20부터 자막 빨간색으로"] {
        #expect(ChatDecision.keys(text).isEmpty, "\(text) → \(ChatDecision.keys(text))")
    }
}

@Test func decisionsFollowTheVideoAcrossRooms() {
    var memory = ChatMemory(), first = room(["자막 노란색으로 바꿔줘", "로고는 왼쪽 위에 넣어줘", "3초부터 5초까지 잘라줘"], path: "/a.mp4")
    memory.digest(&first)
    #expect(memory.items.map(\.text) == ["자막 노란색으로 바꿔줘", "로고는 왼쪽 위에 넣어줘"] && first.decided == 6)
    memory.digest(&first)
    #expect(memory.items.count == 2, "같은 대화를 다시 봐도 늘지 않음")
    // 같은 영상의 다른 채팅방에서 다시 정하면 바뀝니다.
    var second = room(["자막 흰색으로 바꿔줘", "로고 빼줘"], path: "/a.mp4")
    memory.digest(&second)
    #expect(memory.items.map(\.text) == ["자막 흰색으로 바꿔줘"])
    #expect(memory.items[0].applies(to: UUID(), sourcePath: "/a.mp4") && !memory.items[0].applies(to: UUID(), sourcePath: "/b.mp4"))
    var failed = room(["자막 파란색으로 바꿔줘"], path: "/a.mp4", done: false)
    memory.digest(&failed)
    #expect(memory.items.map(\.text) == ["자막 흰색으로 바꿔줘"], "실패한 편집은 결정이 아님")
    // 답이 아직이면 기다렸다가 봅니다.
    var waiting = ChatRecord(projectID: UUID(), sourcePath: "/c.mp4")
    waiting.append(.init(user: true, text: "자막 분홍색으로 바꿔줘"))
    memory.digest(&waiting)
    waiting.append(.init(user: false, text: "진행합니다"))
    memory.digest(&waiting)
    waiting.append(.init(user: false, text: "완료", steps: [.init(summary: "편집", succeeded: true)]))
    memory.digest(&waiting)
    #expect(memory.items.last?.text == "자막 분홍색으로 바꿔줘" && waiting.decided == 3)
}

@Test func undoingAnEditBringsBackTheEarlierDecision() {
    var memory = ChatMemory(), chat = room(["자막 흰색으로 바꿔줘", "자막 노란색으로 바꿔줘"], path: "/a.mp4")
    memory.digest(&chat)
    #expect(memory.items.map(\.text) == ["자막 노란색으로 바꿔줘"])
    memory.undo(chat.turns[3].id, in: &chat)
    #expect(memory.items.map(\.text) == ["자막 흰색으로 바꿔줘"])
    memory.undo(chat.turns[1].id, in: &chat)
    #expect(memory.items.isEmpty)
}

@Test func decisionsFadeUnlessUsedOrKept() throws {
    let start = Date.now, day: TimeInterval = 86_400
    var memory = ChatMemory(), chat = room(["자막 노란색으로 바꿔줘", "로고는 왼쪽 위에 넣어줘", "9:16으로 바꿔줘"], path: "/a.mp4", date: start)
    memory.digest(&chat, now: start)
    #expect(memory.items[0].decision?.daysLeft(start) == 30)
    memory.touch([memory.items[0].id], now: start + 20 * day)
    memory.keep(memory.items[1].id, everywhere: false)
    memory.expire(now: start + 31 * day)
    #expect(Set(memory.items.map(\.text)) == ["자막 노란색으로 바꿔줘", "로고는 왼쪽 위에 넣어줘"])
    #expect(memory.items.first { !$0.isMidTerm }?.projectID != nil)
    memory.expire(now: start + 60 * day)
    #expect(memory.items.map(\.text) == ["로고는 왼쪽 위에 넣어줘"], "장기는 사라지지 않음")
    var old = room(["자막 노란색으로 바꿔줘"], path: "/a.mp4", date: start - 40 * day)
    memory.digest(&old, now: start)
    #expect(memory.items.count == 1, "오래된 대화의 결정은 되살리지 않음")
    #expect(try JSONDecoder().decode(ChatMemory.self, from: JSONEncoder().encode(memory)) == memory)
}

@Test func theSameChoiceInThreeVideosBecomesATaste() {
    var memory = ChatMemory()
    for (n, text) in ["자막 노란색으로 바꿔줘", "자막은 노란색으로 해줘", "자막을 노란색으로 바꿔줘"].enumerated() {
        var chat = room([text], path: "/\(n).mp4")
        memory.digest(&chat)
        #expect(memory.items.contains { !$0.isMidTerm } == (n == 2))
    }
    #expect(memory.items.count == 1 && memory.items[0].projectID == nil)
    var same = ChatMemory()
    for _ in 0..<4 { var chat = room(["자막 노란색으로 바꿔줘"], path: "/a.mp4"); same.digest(&chat) }
    #expect(same.items.count == 1 && same.items[0].isMidTerm, "한 영상에서 여러 번은 취향이 아님")
}

@Test func recallAddsOnlyWhatTheRecentWordsLack() {
    var memory = ChatMemory(), chat = room(["자막 노란색으로 바꿔줘"], path: "/a.mp4")
    memory.digest(&chat)
    memory.add(.init(text: "자막은 굵은 고딕을 좋아함"))
    chat.append(.init(user: true, text: "인사말 자막 넣어줘"))
    #expect(ChatRecall.recall(memory.items, for: "인사말 자막 넣어줘", in: chat, budget: 6000).map(\.text) == ["자막은 굵은 고딕을 좋아함"], "바로 위에 있는 말은 두 번 넣지 않음")
    for _ in 0..<40 { chat.append(.init(user: true, text: "색을 바꿔줘")); chat.append(.init(user: false, text: "완료")) }
    chat.append(.init(user: true, text: "인사말 자막 넣어줘"))
    let used = ChatRecall.recall(memory.items, for: "인사말 자막 넣어줘", in: chat, budget: 500)
    #expect(used.count == 2)
    let block = ChatRecall.block(memories: used, hits: [])!
    #expect(block.contains("## 이 영상에서 정한 것") && block.contains("- 자막 노란색으로 바꿔줘"))
    let other = ChatRecord(projectID: UUID(), sourcePath: "/a.mp4")
    #expect(ChatRecall.recall(memory.items, for: "자막 넣어줘", in: other, budget: 6000).count == 2, "새 채팅방에서도 이어짐")
    #expect(ChatRecall.recall(memory.items, for: "클립 순서 바꿔줘", in: other, budget: 6000).isEmpty)
    #expect(ChatRecall.recall(memory.items, for: "로고 노란색으로 바꿔줘", in: other, budget: 6000).isEmpty)
    #expect(ChatRecall.recall(memory.items, for: "알아서 편집해줘", in: other, budget: 6000).count == 2)
    #expect(ChatRecall.asksDecision("로고 어디에 두기로 했지?") && !ChatRecall.asksDecision("자막이 몇 개야?"))
}

@Test func askingToRememberADecisionKeepsIt() {
    var memory = ChatMemory(), chat = room(["자막 노란색으로 바꿔줘"], path: "/a.mp4")
    memory.digest(&chat)
    memory.add(.init(text: "자막 노란색으로 바꿔줘"))
    #expect(memory.items.count == 1 && !memory.items[0].isMidTerm)
    #expect(try! JSONDecoder().decode(ChatMemory.self, from: Data(#"{"items":[{"id":"\#(UUID())","text":"가","date":0}],"forgotten":[],"isOn":true,"searchesPast":true}"#.utf8)).items.count == 1, "예전 저장 파일도 읽음")
}
