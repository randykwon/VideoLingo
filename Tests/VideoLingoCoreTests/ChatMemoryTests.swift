import Foundation
import Testing
@testable import VideoLingoCore

@Test func memoryCommandsAreUnderstood() {
    typealias C = ChatMemoryCommand
    #expect(C.parse("자막은 노란색으로 기억해 줘") == .remember("자막은 노란색으로", onlyThisVideo: false))
    #expect(C.parse("나는 빠른 컷을 좋아한다고 기억해줘.") == .remember("나는 빠른 컷을 좋아한다", onlyThisVideo: false))
    #expect(C.parse("기억해: 채널 이름은 빈고TV") == .remember("채널 이름은 빈고TV", onlyThisVideo: false))
    #expect(C.parse("이 영상은 쇼츠용이라고 기억해 둬") == .remember("이 영상은 쇼츠용", onlyThisVideo: true))
    #expect(C.parse("방금 말한 거 기억해 줘") == .rememberLast(onlyThisVideo: false))
    #expect(C.parse("기억해 줘") == .rememberLast(onlyThisVideo: false))
    #expect(C.parse("노란 자막은 잊어 줘") == .forget("노란 자막"))
    #expect(C.parse("자막 색 기억 지워줘") == .forget("자막 색"))
    #expect(C.parse("전부 잊어 줘") == .forget(""))
    #expect(C.parse("기억 모두 지워줘") == .forget(""))
    #expect(C.parse("뭘 기억하고 있어?") == .show)
    #expect(C.parse("편집 기억 보기") == .show)
    #expect(C.parse("지난 대화에서 자막 색 찾아줘") == .searchChats("자막 색"))
    for t in ["자막 지워줘", "3초부터 5초까지 삭제해줘", "자막 노란색으로 바꾸고 앞으로도 이렇게 기억해줘", "지난번에 말한 거 기억해?", "장면 찾아줘", "배경 음악 빼줘", "자막 전부 지워줘"] {
        #expect(C.parse(t) == nil, "\(t) → \(String(describing: C.parse(t)))")
    }
}

@Test func lastingWishesAreToldFromOneOffEdits() {
    for t in ["앞으로 자막은 노란색으로 해줘", "나는 컷이 빠른 걸 좋아해", "항상 9:16으로 만들어줘", "효과음 많은 건 싫어", "우리 채널 이름은 빈고TV야", "다음부터 전환은 디졸브만 써줘"] { #expect(ChatRecall.isLasting(t), "\(t)") }
    for t in ["5초 앞으로 이동해줘", "클립을 앞으로 당겨줘", "앞으로 3초 가줘", "자막을 노란색으로 바꿔줘", "9:16으로 바꿔줘", "자막은 노란색으로 기억해 줘", "인사말 자막을 내 취향 색으로 넣어줘"] { #expect(!ChatRecall.isLasting(t), "\(t)") }
    for t in ["지난번에 말한 색으로 해줘", "전에 부탁한 대로 해줘", "내가 좋아하는 자막 색이 뭐야?", "늘 하던 대로 편집해줘"] { #expect(ChatRecall.refersToPast(t), "\(t)") }
    for t in ["박수 2초 전에 했던 말 잘라줘", "3초 전에 말한 부분 잘라줘", "자막 색 바꿔줘"] { #expect(!ChatRecall.refersToPast(t), "\(t)") }
}

@Test func questionsAndTastesDoNotEdit() {
    for t in ["내가 좋아하는 자막 색이 뭐야?", "우리 채널 이름이 뭐라고 했지", "로고를 어디에 두자고 했지? 기억나?"] { #expect(ChatRecall.isQuestion(t), "\(t)") }
    for t in ["지난번에 말한 색으로 해줘", "자막 넣어줄래?", "장면 찾아줘"] { #expect(!ChatRecall.isQuestion(t), "\(t)") }
    for t in ["나는 화면이 빨리 바뀌는 편집을 좋아해", "우리 채널 이름은 빈고TV야", "이제부터 자막은 하늘색이 좋아", "이 영상은 항상 1분을 넘기지 말아줘"] { #expect(ChatRecall.isStatement(t), "\(t)") }
    for t in ["앞으로 자막은 노란색으로 해줘", "나는 노란색이 좋아 자막 바꿔줘", "자막을 노란색으로"] { #expect(!ChatRecall.isStatement(t), "\(t)") }
    let items = ["자막은 노란색을 좋아함", "빠른 컷을 좋아함"].map { ChatMemoryItem(text: $0) }
    #expect(ChatRecall.relevant(items, to: "3초에 자막 넣어줘").map(\.text) == ["자막은 노란색을 좋아함"])
    #expect(ChatRecall.relevant(items, to: "알아서 편집해줘").count == 2 && ChatRecall.relevant(items, to: "9:16으로 바꿔줘").isEmpty)
}

@Test func memoryKeepsWhatTheUserSaidAndRespectsForgetting() {
    let project = UUID(), chat = UUID()
    var memory = ChatMemory(), added = false
    added = memory.add(.init(text: "자막은 노란색을 좋아함", chatID: chat))
    #expect(added)
    added = memory.add(.init(text: "자막은 노란색을 좋아함."))
    #expect(!added)
    added = memory.add(.init(text: "자막은 흰색을 좋아함"))
    #expect(added, "비슷해도 색이 다르면 다른 기억")
    added = memory.add(.init(text: "이 영상은 쇼츠용", projectID: project, sourcePath: "/a.mp4"))
    #expect(added)
    #expect(memory.items.filter { $0.applies(to: UUID(), sourcePath: "/b.mp4") }.count == 2)
    #expect(memory.items.filter { $0.applies(to: UUID(), sourcePath: "/a.mp4") }.count == 3)
    #expect(memory.matching("노란 자막", among: memory.items).map(\.text) == ["자막은 노란색을 좋아함"])
    memory.forget([memory.items[0].id])
    added = memory.add(.init(text: "자막은 노란색을 좋아함", chatID: chat))
    #expect(!added, "잊으라고 한 것은 대화에서 다시 만들지 않음")
    added = memory.add(.init(text: "자막은 노란색을 좋아함"))
    #expect(added, "직접 말하면 다시 기억")
    for n in 0..<80 { memory.add(.init(text: "자동 \(n)번째 \(UUID().uuidString)", chatID: chat)) }
    #expect(memory.items.count == ChatMemory.maxItems && memory.items.contains { $0.text == "자막은 노란색을 좋아함" })
}

@Test func modelAnswersThatInventThingsAreDropped() {
    let says = ["앞으로 자막은 48pt 노란색으로 해줘", "나는 빠른 컷을 좋아해"]
    let known = [ChatMemoryItem(text: "자막은 흰색을 좋아함"), ChatMemoryItem(text: "배경 음악은 재즈")]
    let raw = #"{"remember":[{"from":1,"text":"자막은 48pt 노란색","replaces":1},{"from":1,"text":"자막은 52pt","replaces":0},{"from":2,"text":"빠른 컷을 좋아함","replaces":2},{"from":2,"text":"고양이를 키움","replaces":0},{"from":2,"text":"빠른 컷과 재즈를 좋아함","replaces":0},{"from":7,"text":"빠른 컷","replaces":0}]}"#
    let facts = ChatRecall.learned(from: raw, says: says, known: known)!
    #expect(facts.map(\.text) == ["자막은 48pt 노란색", "빠른 컷을 좋아함"])
    #expect(facts.map(\.replaces) == [known[0].id, nil])
    #expect(ChatRecall.learned(from: "모르겠어요", says: says, known: []) == nil)
}

@Test func longChatsKeepRecentWordsAndTheSummary() {
    var chat = ChatRecord(projectID: UUID(), sourcePath: "/a/여행 영상.mp4")
    for n in 0..<60 {
        chat.append(.init(user: true, text: "\(n)번째 요청 " + (n == 2 ? "로고는 왼쪽 위에" : "색을 조금 바꿔줘")))
        chat.append(.init(user: false, text: "완료", steps: [.init(summary: "색 보정", succeeded: true)]))
    }
    chat.append(.init(user: true, text: "로고 다시 넣어줘"))
    #expect(chat.title == "0번째 요청 색을 조금 바꿔줘" && chat.projectName == "여행 영상")
    let all = ChatRecall.history(chat, request: "로고 다시 넣어줘", budget: 100_000)
    #expect(all.omitted == 0 && !all.text.contains("로고 다시") && all.text.contains("실행함: 색 보정"))
    chat.summary = "로고 위치를 정함"
    let short = ChatRecall.history(chat, request: "로고 다시 넣어줘", budget: 600)
    #expect(short.omitted > 90 && short.text.contains("앞부분 요약: 로고 위치를 정함") && short.text.contains("로고는 왼쪽 위에") && short.text.contains("59번째"))
    let part = ChatRecall.summaryPrompt(chat, upTo: 10, budget: 4000), cut = ChatRecall.summaryPrompt(chat, upTo: 100, budget: 200)
    #expect(part.text.contains("4번째") && !part.text.contains("5번째") && part.through == 10)
    #expect((1..<20).contains(cut.through), "못 넣은 말은 다음 요약으로 넘깁니다")
}

@Test func pastChatsAreFoundByTopic() {
    func chat(_ texts: [String], _ age: Double) -> ChatRecord {
        var c = ChatRecord(projectID: UUID(), date: .now - age)
        for t in texts { c.append(.init(user: true, text: t, date: .now - age)); c.append(.init(user: false, text: "완료했습니다", date: .now - age)) }
        return c
    }
    let old = chat(["자막 색은 하늘색으로 해줘", "음악은 재즈로"], 9000), new = chat(["클립 순서 바꿔줘"], 100), now = chat(["자막 색 뭐였지"], 0)
    let hits = ChatRecall.search([now, new, old], query: "지난번에 말한 자막 색으로 해줘", excluding: now.id)
    #expect(hits.map(\.chat) == [old.id] && hits[0].text.contains("하늘색"))
    #expect(ChatRecall.search([now, new, old], query: "지난번처럼 해줘", excluding: now.id).map(\.chat) == [new.id])
    #expect(ChatRecall.search([now], query: "자막 색", excluding: now.id).isEmpty)
    #expect(ChatRecall.block(memories: [], hits: []) == nil)
    #expect(ChatRecall.block(memories: [.init(text: "가")], hits: hits)!.contains("## 기억"))
}

@Test func chatRecordsSurviveSaving() throws {
    var chat = ChatRecord(projectID: UUID(), sourcePath: "/a.mp4")
    chat.append(.init(user: true, text: "안녕"))
    chat.append(.init(user: false, text: "네", steps: [.init(summary: "가", succeeded: false, detail: "나")], options: ["1"], people: [UUID()], chats: [UUID()]))
    #expect(try JSONDecoder().decode(ChatRecord.self, from: JSONEncoder().encode(chat)) == chat)
}

@Test func automaticPersonLookupOnlyUsesNamesThatWereSeen() throws {
    let hints = [PersonLookup.NameHint(name: "하하", isLikely: true), .init(name: "지쳤던", isLikely: true)]
    #expect(PersonAutoLookup.names(from: #"{"names":["하하","유재석","하하"]}"#, among: hints) == ["하하"])
    #expect(PersonAutoLookup.names(from: "몰라요", among: hints) == nil)
    #expect(PersonAutoLookup.pick(from: #"{"pick":2}"#, count: 2) == 1 && PersonAutoLookup.pick(from: #"{"pick":0}"#, count: 2) == nil && PersonAutoLookup.pick(from: #"{"pick":3}"#, count: 2) == nil)
    let schema = PersonAutoLookup.nameSchema(["하\"하"]).schemaJSON
    #expect(try JSONSerialization.jsonObject(with: Data(schema.utf8)) is [String: Any])
    #expect(EditAgentPromptBuilder.decodeForTesting(tool: "find_people_info", args: [:], duration: 10, playhead: 0)?.kind == .findPeopleInfo(who: nil))
    #expect(EditAgentPromptBuilder.decodeForTesting(tool: "find_people_info", args: ["who": "인물 2"], duration: 10, playhead: 0)?.kind == .findPeopleInfo(who: "인물 2"))
}
